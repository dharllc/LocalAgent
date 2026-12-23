import AppCore
import Foundation
import Testing

@testable import AppUI

/// A chat's generation settings: how each request is resolved from the layers, and where a
/// chat's own settings and system prompt are kept.
@MainActor
@Suite("Chat settings", .hangBackstop)
struct ChatSettingsTests {
    let harness = Harness()

    static let defaultPrompt = "Answer briefly."
    static let modelPrompt = "You are a careful prover."
    static let chatPrompt = "Reply in French."

    /// One complete, successful turn. Returns the request the model was sent.
    @discardableResult
    private func exchange(_ chat: ChatViewModel, _ text: String = "Hello") async throws -> GenerationRequest {
        let run = harness.inference.enqueueRun()
        chat.send(text)
        await run.emit(.started, .text("Reply"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        return try #require(harness.inference.calls.last).request
    }

    private func updateChatCalls(_ store: FakeChatStore) -> Int {
        store.calls.count { $0 == .updateChat }
    }

    // MARK: Resolving a request

    @Test("A request is resolved from every layer: defaults, the model's own, the model's saved, the chat's")
    func requestUsesEveryLayer() async throws {
        let model = ModelDescriptor.fixture(defaults: .init(temperature: 0.6, topK: 20))
        harness.catalog.setModels([model])
        harness.preferences.defaultGenerationSettings = GenerationSettingsOverrides(temperature: 0.3, maxTokens: 2000)
        harness.modelSettings.seed(
            ModelSettings(generation: GenerationSettingsOverrides(repetitionPenalty: 1.2, seed: 7)),
            for: model
        )
        var chatSettings = GenerationSettingsOverrides(topP: 0.5)
        chatSettings.repetitionPenalty = .off
        let store = FakeChatStore(mode: .persisted, chat: Chat(settings: chatSettings), log: harness.log)
        let (chat, _) = await harness.makeChat(store: store, selecting: model)
        await chat.settingsTask?.value

        let request = try await exchange(chat)

        #expect(
            request.settings
                == GenerationSettings(
                    // The model's own value wins over the user's default.
                    temperature: 0.6,
                    topP: 0.5,
                    topK: 20,
                    // The model's saved setting, turned off again by the chat.
                    repetitionPenalty: nil,
                    maxTokens: 2000,
                    contextWindow: nil,
                    seed: 7
                )
        )
        #expect(chat.settingsLayers.source(of: .temperature) == .modelDefaults)
        #expect(chat.settingsLayers.source(of: .maxTokens) == .userDefaults)
        #expect(chat.settingsLayers.source(of: .seed) == .perModel)
        #expect(chat.settingsLayers.source(of: .repetitionPenalty) == .perChat)
        #expect(chat.settingsLayers.source(of: .contextWindow) == .appDefaults)
    }

    @Test("With nothing set anywhere a request uses the app defaults and has no system prompt")
    func requestWithNothingSet() async throws {
        let (chat, _) = await harness.makeChat()
        let request = try await exchange(chat)

        #expect(request.settings == .appDefaults)
        #expect(request.messages.map(\.role) == [.user])
        #expect(!chat.hasChatSettings)
    }

    @Test("The system prompt comes from the chat, else the model's saved prompt, else the default")
    func systemPromptLayers() async throws {
        harness.preferences.defaultSystemPrompt = Self.defaultPrompt
        let (chat, _) = await harness.makeChat()

        var request = try await exchange(chat, "One")
        #expect(request.messages.first?.role == .system)
        #expect(request.messages.first?.content == Self.defaultPrompt)
        #expect(request.messages.first?.id == chat.chat.id, "The system message keeps one id across turns")

        // Saved in Settings while the chat is open: used from the next message.
        harness.modelSettings.seed(ModelSettings(systemPrompt: Self.modelPrompt), for: .primary)
        request = try await exchange(chat, "Two")
        #expect(request.messages.first?.content == Self.modelPrompt)
        // The popover shows it once it has looked again.
        #expect(chat.systemPromptLayers.resolved().source == .userDefaults)
        chat.presentSettings()
        await chat.settingsTask?.value
        #expect(chat.systemPromptLayers.resolved().source == .perModel)

        chat.systemPromptEditor.text = Self.chatPrompt
        request = try await exchange(chat, "Three")
        #expect(request.messages.first?.content == Self.chatPrompt)
        #expect(request.messages.count { $0.role == .system } == 1)

        // A blank prompt inherits again.
        chat.systemPromptEditor.text = "  \n"
        request = try await exchange(chat, "Four")
        #expect(request.messages.first?.content == Self.modelPrompt)
    }

    @Test("\"No system prompt\" in a chat sends none, even though the model and the defaults have one")
    func systemPromptOff() async throws {
        harness.preferences.defaultSystemPrompt = Self.defaultPrompt
        harness.modelSettings.seed(ModelSettings(systemPrompt: Self.modelPrompt), for: .primary)
        let (chat, store) = await harness.makeChat()

        chat.systemPromptEditor.isOff = true
        let request = try await exchange(chat)

        #expect(!request.messages.contains { $0.role == .system })
        #expect(store.storedChat.systemPromptOff)
        #expect(chat.hasChatSettings)

        // A model can say the same for all its chats.
        chat.systemPromptEditor.reset()
        harness.modelSettings.seed(ModelSettings(systemPromptOff: true), for: .primary)
        let second = try await exchange(chat, "Again")
        #expect(!second.messages.contains { $0.role == .system })
    }

    @Test("A context window at or above the model's maximum is sent as the model's maximum")
    func contextWindowIsLimitedToTheModel() async throws {
        let (chat, _) = await harness.makeChat()
        harness.preferences.defaultGenerationSettings = GenerationSettingsOverrides(contextWindow: 32_768)
        #expect(try await exchange(chat, "One").settings.contextWindow == nil)

        chat.settingsEditor.contextWindow = 2048
        #expect(try await exchange(chat, "Two").settings.contextWindow == 2048)
    }

    // MARK: Editing

    @Test("A setting changed mid-chat applies from the next message, and is saved on the chat")
    func changesApplyFromTheNextMessage() async throws {
        let (chat, store) = await harness.makeChat()
        let first = try await exchange(chat, "One")
        #expect(first.settings == .appDefaults)

        chat.settingsEditor.temperature = 0
        chat.settingsEditor.isMaxTokensOn = true
        chat.settingsEditor.maxTokens = 256
        chat.settingsEditor.isSeedOn = true
        await chat.saveTask?.value

        let expected = GenerationSettingsOverrides(temperature: 0, maxTokens: 256, seed: 42)
        #expect(chat.chat.settings == expected)
        #expect(store.storedChat.settings == expected)
        #expect(chat.hasChatSettings)
        #expect(chat.settingsEditor.sourceLabel(for: .maxTokens) == "This chat")

        let second = try await exchange(chat, "Two")
        // Temperature 0 is greedy decoding, and reaches the request as exactly 0.
        #expect(second.settings == GenerationSettings(temperature: 0, maxTokens: 256, seed: 42))
        #expect(harness.inference.calls.first?.request.settings == .appDefaults, "The earlier request is unchanged")
    }

    @Test("Settings chosen before the first message are saved with it")
    func settingsBeforeTheFirstMessage() async throws {
        let (chat, store) = await harness.makeChat()
        chat.settingsEditor.maxTokens = 512
        chat.systemPromptEditor.text = Self.chatPrompt

        let request = try await exchange(chat)

        #expect(request.settings.maxTokens == 512)
        #expect(request.messages.first?.content == Self.chatPrompt)
        #expect(store.storedChat.settings == GenerationSettingsOverrides(maxTokens: 512))
        #expect(store.storedChat.systemPrompt == Self.chatPrompt)
        #expect(store.storedChat.title == "Hello", "Saving the first message keeps the settings")
    }

    @Test("Changes made in a burst are saved once, with the last value")
    func savesAreCoalesced() async {
        let (chat, store) = await harness.makeChat()
        let before = updateChatCalls(store)

        // A slider dragged across, and a prompt typed letter by letter.
        for step in 1...20 {
            chat.settingsEditor.temperature = Double(step) / 10
        }
        for prefix in ["B", "Be", "Be b", "Be brief."] {
            chat.systemPromptEditor.text = prefix
        }
        await chat.saveTask?.value

        #expect(updateChatCalls(store) == before + 1)
        #expect(store.storedChat.settings.temperature == 2)
        #expect(store.storedChat.systemPrompt == "Be brief.")

        // The next change is saved again.
        chat.settingsEditor.temperature = 1
        await chat.saveTask?.value
        #expect(updateChatCalls(store) == before + 2)
        #expect(store.storedChat.settings.temperature == 1)
    }

    @Test("Setting a control to what it already is saves nothing")
    func unchangedValuesAreNotSaved() async {
        let (chat, store) = await harness.makeChat()
        let before = updateChatCalls(store)

        chat.systemPromptEditor.text = ""
        chat.systemPromptEditor.isOff = false
        chat.settingsEditor.reset(.temperature)
        chat.resetChatSettings()
        await chat.saveTask?.value

        #expect(updateChatCalls(store) == before)
        #expect(!chat.hasChatSettings)
    }

    @Test("Reset All goes back to inheriting everything")
    func resetAll() async {
        harness.preferences.defaultSystemPrompt = Self.defaultPrompt
        let (chat, store) = await harness.makeChat()
        chat.settingsEditor.temperature = 1.5
        chat.settingsEditor.isSeedOn = false
        chat.systemPromptEditor.text = Self.chatPrompt
        chat.systemPromptEditor.isOff = true
        #expect(chat.hasChatSettings)

        chat.resetChatSettings()
        await chat.saveTask?.value

        #expect(!chat.hasChatSettings)
        #expect(chat.chat.settings.isEmpty)
        #expect(chat.chat.systemPromptOverride == SystemPromptOverride())
        #expect(store.storedChat.settings.isEmpty)
        #expect(store.storedChat.systemPrompt.isEmpty)
        #expect(!store.storedChat.systemPromptOff)
        #expect(chat.systemPromptEditor.effective.text == Self.defaultPrompt)
    }

    @Test("A failed save shows the banner and keeps the setting in memory")
    func saveFailure() async throws {
        let (chat, store) = await harness.makeChat()
        store.fail(.updateChat)

        chat.settingsEditor.maxTokens = 128
        await chat.saveTask?.value

        #expect(chat.storageError == ChatViewModel.saveFailure)
        #expect(chat.chat.settings.maxTokens == .value(128))
    }

    @Test("Nothing changes after the window has closed")
    func editsAfterClosing() async {
        let (chat, store) = await harness.makeChat()
        await chat.shutdown()
        let before = updateChatCalls(store)

        chat.settingsEditor.temperature = 1.9
        chat.systemPromptEditor.text = Self.chatPrompt
        chat.resetChatSettings()

        #expect(chat.chat.settings.isEmpty)
        #expect(chat.chat.systemPrompt.isEmpty)
        #expect(updateChatCalls(store) == before)
    }

    // MARK: The popover

    @Test("Opening the popover reads the model's saved settings again and shows each value's source")
    func presentingReadsTheModelSettings() async {
        let model = ModelDescriptor.fixture(defaults: .init(temperature: 0.6))
        harness.catalog.setModels([model])
        let (chat, _) = await harness.makeChat(selecting: model)
        await chat.settingsTask?.value
        #expect(chat.modelSettings.isEmpty)
        #expect(!chat.isSettingsPresented)

        // Saved in Settings after the chat was opened.
        harness.modelSettings.seed(
            ModelSettings(generation: GenerationSettingsOverrides(maxTokens: 300), systemPrompt: Self.modelPrompt),
            for: model
        )
        chat.presentSettings()
        #expect(chat.isSettingsPresented)
        await chat.settingsTask?.value

        let editor = chat.settingsEditor
        #expect(editor.layer == .perChat)
        #expect(editor.contextMaximum == 8192)
        #expect(editor.maxTokens == 300)
        #expect(editor.sourceLabel(for: .maxTokens) == "Your model setting")
        #expect(editor.temperature == 0.6)
        #expect(editor.sourceLabel(for: .temperature) == "Model's default")
        #expect(editor.sourceLabel(for: .topP) == "App default")
        #expect(chat.systemPromptEditor.placeholder == Self.modelPrompt)
        #expect(chat.systemPromptEditor.layer == .perChat)
        #expect(!chat.hasChatSettings, "Inherited values are not the chat's own")
    }

    @Test("Choosing another model reads that model's saved settings")
    func selectingAModelReadsItsSettings() async {
        harness.modelSettings.seed(ModelSettings(systemPrompt: Self.modelPrompt), for: .secondary)
        let (chat, _) = await harness.makeChat()
        await chat.settingsTask?.value
        #expect(chat.modelSettings.isEmpty)

        chat.selectModel(.secondary)
        await chat.settingsTask?.value

        #expect(chat.modelSettings.systemPrompt == Self.modelPrompt)
        #expect(harness.modelSettings.calls.last == "get \(ModelDescriptor.secondary.ref.settingsKey)")
    }

    @Test("Settings are keyed by repository, so a new revision of the model keeps them")
    func settingsFollowTheRepositoryAcrossRevisions() async throws {
        harness.modelSettings.seed(ModelSettings(generation: .init(maxTokens: 77)), for: .primary)
        let newer = ModelDescriptor.fixture(revision: "newer-revision")
        harness.catalog.setModels([newer])
        let (chat, _) = await harness.makeChat(selecting: newer)

        #expect(try await exchange(chat).settings.maxTokens == 77)
    }

    @Test("With no model there are no model layers, and the controls still work")
    func noModel() async {
        let empty = Harness(models: [])
        empty.modelSettings.seed(ModelSettings(systemPrompt: Self.modelPrompt), for: .primary)
        let (chat, store) = await empty.makeChat(selecting: nil)

        chat.presentSettings()
        await chat.settingsTask?.value

        #expect(chat.selectedModel == nil)
        #expect(chat.modelSettings.isEmpty)
        #expect(empty.modelSettings.calls.isEmpty)
        #expect(chat.settingsEditor.contextMaximum == nil)
        #expect(chat.settingsLayers.modelDefaults.isEmpty)

        chat.settingsEditor.temperature = 1.1
        await chat.saveTask?.value
        #expect(store.storedChat.settings.temperature == 1.1)
    }

    @Test("If the model's saved settings cannot be read, the chat says so and carries on without them")
    func modelSettingsReadFailure() async throws {
        harness.preferences.defaultGenerationSettings = GenerationSettingsOverrides(maxTokens: 900)
        harness.modelSettings.seed(ModelSettings(generation: .init(maxTokens: 300)), for: .primary)
        let (chat, _) = await harness.makeChat()
        await chat.settingsTask?.value
        #expect(chat.modelSettings.generation.maxTokens == .value(300))

        harness.modelSettings.fail("get")
        let request = try await exchange(chat)

        #expect(chat.storageError == ChatViewModel.modelSettingsFailure)
        #expect(!ChatViewModel.modelSettingsFailure.contains(FakeFailure.secret))
        #expect(request.settings.maxTokens == 900, "The other layers still apply")
        #expect(chat.messages.count == 2, "The response was still generated")

        // The popover stops showing them too, once it has looked again.
        chat.dismissStorageError()
        chat.presentSettings()
        await chat.settingsTask?.value
        #expect(chat.modelSettings.isEmpty)
        #expect(chat.settingsEditor.maxTokens == 900)
        #expect(chat.storageError == ChatViewModel.modelSettingsFailure)
    }

    @Test("A request reads the saved settings of the model it is sent to, without disturbing what the popover shows")
    func requestsReadTheirOwnModelSettings() async throws {
        harness.modelSettings.seed(ModelSettings(generation: .init(maxTokens: 300)), for: .primary)
        let (chat, _) = await harness.makeChat()
        await chat.settingsTask?.value
        // Changed in Settings after the popover last looked.
        harness.modelSettings.seed(ModelSettings(generation: .init(maxTokens: 400)), for: .primary)

        let request = try await exchange(chat)

        #expect(request.settings.maxTokens == 400)
        #expect(chat.modelSettings.generation.maxTokens == .value(300))
    }

    @Test("Refreshes run in order, so the selected model's settings are the ones left in place")
    func refreshesRunInOrder() async {
        harness.modelSettings.seed(ModelSettings(systemPrompt: "For the first"), for: .primary)
        harness.modelSettings.seed(ModelSettings(systemPrompt: "For the second"), for: .secondary)
        let (chat, _) = await harness.makeChat()

        chat.selectModel(.secondary)
        chat.selectModel(.primary)
        chat.presentSettings()
        chat.selectModel(.secondary)
        await chat.settingsTask?.value

        #expect(chat.selectedModel == .secondary)
        #expect(chat.modelSettings.systemPrompt == "For the second")
    }

    // MARK: Privacy

    static let secretPrompt = "PRIVATE-PERSONA you are talking to someone with a diagnosis"

    @Test("An anonymous chat's system prompt and settings stay in its in-memory store and reach nothing persistent")
    func anonymousSettingsAreNeverSaved() async throws {
        let window = harness.session.makeAnonymousWindow()
        await window.chat.load()
        let chat = window.chat
        chat.picker.refresh()
        await chat.picker.refreshTask?.value
        chat.selectModel(.primary)
        await chat.saveTask?.value

        chat.presentSettings()
        chat.systemPromptEditor.text = Self.secretPrompt
        chat.settingsEditor.temperature = 1.3
        chat.settingsEditor.maxTokens = 321
        await chat.saveTask?.value
        await chat.settingsTask?.value
        let request = try await exchange(chat, "PRIVATE-QUESTION")

        // It is in use, and it lives in the window's own store.
        #expect(request.messages.first?.content == Self.secretPrompt)
        #expect(request.settings.maxTokens == 321)
        let store = try #require(harness.anonymousStores.all.first)
        #expect(harness.anonymousStores.all.count == 1)
        #expect(store.privacyMode == .anonymous)
        #expect(store.storedChat.systemPrompt == Self.secretPrompt)
        #expect(store.storedChat.settings == GenerationSettingsOverrides(temperature: 1.3, maxTokens: 321))

        // Preferences: the model's identifier, and nothing the chat set.
        let dump = harness.defaultsDump
        #expect(dump.contains("Example-7B-8bit"))
        #expect(!dump.contains("PRIVATE"))
        #expect(!dump.contains("321"))
        #expect(harness.preferences.defaultSystemPrompt.isEmpty)
        #expect(harness.preferences.defaultGenerationSettings.isEmpty)

        // The per-model settings store was read, never written.
        #expect(harness.modelSettings.writes.isEmpty)
        #expect(harness.modelSettings.stored.isEmpty)
        #expect(harness.modelSettings.calls.allSatisfy { $0.hasPrefix("get ") })

        // No database-backed store was asked for, and the metrics row carries no text.
        #expect(harness.library.storeRequests.isEmpty)
        #expect(!harness.log.all.contains { $0.hasPrefix("library.") || $0.hasPrefix("eraser.") })
        let encoded = String(decoding: try JSONEncoder().encode(harness.recorder.records), as: UTF8.self)
        #expect(harness.recorder.records.count == 1)
        #expect(!encoded.contains("PRIVATE"))

        // Closing forgets the prompt and the settings along with the conversation.
        window.close()
        await chat.closeTask?.value
        #expect(store.storedChat.systemPrompt.isEmpty)
        #expect(store.storedChat.settings.isEmpty)
        #expect(chat.chat.systemPrompt.isEmpty)
        #expect(chat.chat.settings.isEmpty)
        #expect(!harness.defaultsDump.contains("PRIVATE"))
        #expect(harness.modelSettings.writes.isEmpty)
    }

    @Test("A persisted chat's settings go to its own store, not to preferences or the model's settings")
    func persistedSettingsStayOnTheChat() async throws {
        let id = UUID()
        let window = harness.session.makeWindow(chatID: id)
        await window.chat.load()
        window.picker.refresh()
        await window.picker.refreshTask?.value
        window.chat.selectModel(.primary)

        window.chat.systemPromptEditor.text = Self.secretPrompt
        window.chat.settingsEditor.isSeedOn = true
        try await exchange(window.chat)

        let store = try #require(harness.library.existingStore(for: id))
        #expect(store.storedChat.systemPrompt == Self.secretPrompt)
        #expect(store.storedChat.settings == GenerationSettingsOverrides(seed: 42))
        #expect(!harness.defaultsDump.contains("PRIVATE"))
        #expect(harness.modelSettings.writes.isEmpty)
    }
}
