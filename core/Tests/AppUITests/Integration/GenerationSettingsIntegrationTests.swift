import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// Generation settings through the whole app (docs/spec/inference.md): the live wiring's
/// settings store is the database, every layer reaches the engine, what is saved survives a
/// relaunch, and an anonymous chat's own settings reach no file.
@MainActor
@Suite("Generation settings, end to end", .hangBackstop)
struct GenerationSettingsIntegrationTests {
    static let defaultPrompt = "D5R2-DEFAULT-PROMPT answer briefly"
    static let modelPrompt = "D5R2-MODEL-PROMPT you are a careful prover"
    static let chatPrompt = "D5R2-CHAT-PROMPT reply in French"
    static let anonymousPrompt = "Z8Q4-ANON-PROMPT the user has a diagnosis"

    /// Gives the sandbox's model a `generation_config.json`, as a real model folder has.
    private func addModelDefaults(to sandbox: LiveSandbox) throws {
        let snapshot = sandbox.modelFolder.appending(
            path: "models--" + LiveSandbox.chatModel.replacingOccurrences(of: "/", with: "--")
                + "/snapshots/\(LiveSandbox.revision)",
            directoryHint: .isDirectory
        )
        try Data(#"{"temperature": 0.6, "top_k": 20, "repetition_penalty": 1.05}"#.utf8)
            .write(to: snapshot.appending(path: "generation_config.json", directoryHint: .notDirectory))
    }

    /// What every request in these tests should resolve to once all four layers are set.
    static var resolved: GenerationSettings {
        GenerationSettings(
            // The model's own file wins over the user's default of 0.3.
            temperature: 0.6,
            // The user's setting for the model.
            topP: 0.8,
            topK: 20,
            // From the model's file, turned off for this chat.
            repetitionPenalty: nil,
            // The user's default.
            maxTokens: 2000,
            contextWindow: nil,
            // The chat's own.
            seed: 42
        )
    }

    @Test("Defaults, a model's settings and a chat's settings are saved, reach the engine, and survive a relaunch")
    func roundTrip() async throws {
        let sandbox = try LiveSandbox()
        try addModelDefaults(to: sandbox)
        let chatID = UUID()
        let modelKey: String

        do {
            let harness = try await LiveHarness(sandbox: sandbox)
            await harness.environment.applyPreferences()
            #expect(harness.environment.modelSettings is DatabaseModelSettingsStore)

            // Settings > Models: the defaults, then the model.
            let settings = harness.session.makeSettings()
            await settings.load()
            let generation = settings.generation
            await generation.load()
            let choice = try #require(generation.choices.first)
            modelKey = choice.key
            #expect(generation.choices.map(\.name) == [LiveSandbox.chatModel])
            #expect(
                choice.descriptor?.generationDefaults
                    == GenerationSettingsOverrides(temperature: 0.6, topK: 20, repetitionPenalty: 1.05)
            )

            generation.editor.temperature = 0.3
            generation.editor.maxTokens = 2000
            generation.systemPromptEditor.text = Self.defaultPrompt
            generation.scope = choice.scope
            #expect(generation.editor.sourceLabel(for: .temperature) == "Model's default")
            #expect(generation.modelDefaults.map(\.title) == ["Temperature", "Top-k", "Repetition penalty"])
            generation.editor.topP = 0.8
            generation.systemPromptEditor.text = Self.modelPrompt
            await generation.saveTask?.value
            #expect(generation.errorMessage == nil)
            #expect(try sandbox.rows("SELECT model_key FROM model_settings") == [[modelKey]])
            #expect(try sandbox.filesContaining(Self.modelPrompt) == ["Database/localagent.sqlite"])
            #expect(try sandbox.preferencesDump().contains(Self.defaultPrompt))

            // A chat: its own seed, the model's repetition penalty turned off, its own prompt.
            let window = await harness.openWindow(chatID: chatID)
            let chat = window.chat
            try await harness.selectChatModel(in: chat)
            chat.presentSettings()
            await chat.settingsTask?.value
            #expect(chat.settingsEditor.sourceLabel(for: .topP) == "Your model setting")
            #expect(chat.systemPromptEditor.placeholder == Self.modelPrompt)

            await harness.exchange(in: chat, "First", reply: .reply("One"))
            var request = try #require(await harness.engine.requests.last)
            #expect(request.messages.map(\.content) == [Self.modelPrompt, "First"])
            #expect(request.settings.seed == nil)
            #expect(request.settings.repetitionPenalty == 1.05)

            // Changed mid-chat: applies from the next message.
            chat.settingsEditor.isSeedOn = true
            chat.settingsEditor.isRepetitionPenaltyOn = false
            chat.systemPromptEditor.text = Self.chatPrompt
            await harness.exchange(in: chat, "Second", reply: .reply("Two"))
            request = try #require(await harness.engine.requests.last)
            #expect(request.messages.map(\.content) == [Self.chatPrompt, "First", "One", "Second"])
            #expect(request.settings == Self.resolved)
            await chat.saveTask?.value
            #expect(chat.storageError == nil)
            #expect(
                try sandbox.rows("SELECT system_prompt, system_prompt_off, settings_json FROM chats")
                    == [[Self.chatPrompt, "0", #"{"repetitionPenalty":null,"seed":42}"#]]
            )
            await harness.endWindowTasks()
        }

        // Relaunch over what was left on disk.
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        #expect(harness.environment.preferences.defaultSystemPrompt == Self.defaultPrompt)
        #expect(
            harness.environment.preferences.defaultGenerationSettings
                == GenerationSettingsOverrides(temperature: 0.3, maxTokens: 2000)
        )
        let saved = try await harness.environment.modelSettings.allSettings()
        #expect(
            saved == [
                modelKey: ModelSettings(
                    generation: GenerationSettingsOverrides(topP: 0.8),
                    systemPrompt: Self.modelPrompt
                )
            ]
        )

        let window = await harness.openWindow(chatID: chatID)
        let chat = window.chat
        var expectedChatSettings = GenerationSettingsOverrides(seed: 42)
        expectedChatSettings.repetitionPenalty = .off
        #expect(chat.chat.settings == expectedChatSettings)
        #expect(chat.chat.systemPrompt == Self.chatPrompt)
        await harness.exchange(in: chat, "Third", reply: .reply("Three"))
        var request = try #require(await harness.engine.requests.last)
        #expect(request.settings == Self.resolved)
        #expect(request.messages.first?.content == Self.chatPrompt)

        // "No system prompt" in the chat, and it is saved as such.
        chat.systemPromptEditor.isOff = true
        await harness.exchange(in: chat, "Fourth", reply: .reply("Four"))
        request = try #require(await harness.engine.requests.last)
        #expect(!request.messages.contains { $0.role == .system })
        await chat.saveTask?.value
        #expect(try sandbox.rows("SELECT system_prompt_off FROM chats") == [["1"]])

        // Delete Everything takes the chats, the model's settings and the defaults.
        let settings = harness.session.makeSettings()
        await settings.load()
        await settings.generation.load()
        #expect(settings.generation.choices.first?.isCustomized == true)
        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await settings.deleteTask?.value

        #expect(settings.statusMessage == PrivacyAction.deleteEverything.doneMessage)
        #expect(try sandbox.count("model_settings") == 0)
        #expect(try sandbox.count("chats") == 0)
        #expect(settings.generation.saved.isEmpty)
        #expect(settings.generation.choices.first?.isCustomized == false)
        #expect(harness.environment.preferences.defaultSystemPrompt.isEmpty)
        #expect(harness.environment.preferences.defaultGenerationSettings.isEmpty)
        for prompt in [Self.defaultPrompt, Self.modelPrompt, Self.chatPrompt, "D5R2"] {
            #expect(try sandbox.filesContaining(prompt).isEmpty, "\(prompt)")
        }
        #expect(try !sandbox.preferencesDump().contains("D5R2"))
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])
        await harness.endWindowTasks()
    }

    @Test("An anonymous chat uses the saved defaults, and its own system prompt and settings reach no file")
    func anonymousChatSettingsStayInMemory() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()

        // Saved settings, which an anonymous chat may read like any other.
        let settings = harness.session.makeSettings()
        await settings.generation.load()
        let choice = try #require(settings.generation.choices.first)
        settings.generation.systemPromptEditor.text = Self.defaultPrompt
        settings.generation.scope = choice.scope
        settings.generation.editor.maxTokens = 1500
        await settings.generation.saveTask?.value
        let modelRowsBefore = try sandbox.rows("SELECT model_key, settings_json FROM model_settings")
        #expect(modelRowsBefore.count == 1)

        let window = await harness.openAnonymousWindow()
        let chat = window.chat
        let anonymousID = chat.chat.id
        try await harness.selectChatModel(in: chat)
        await harness.exchange(in: chat, "Z8Q4-ANON-QUESTION one", reply: .reply("Z8Q4-ANON-ANSWER one"))
        var request = try #require(await harness.engine.requests.last)
        #expect(request.messages.first?.content == Self.defaultPrompt)
        #expect(request.settings.maxTokens == 1500)

        // The chat's own prompt and settings.
        chat.presentSettings()
        chat.systemPromptEditor.text = Self.anonymousPrompt
        chat.settingsEditor.maxTokens = 3131
        chat.settingsEditor.temperature = 1.25
        await chat.saveTask?.value
        await harness.exchange(in: chat, "Z8Q4-ANON-QUESTION two", reply: .reply("Z8Q4-ANON-ANSWER two"))
        request = try #require(await harness.engine.requests.last)
        #expect(request.messages.first?.content == Self.anonymousPrompt)
        #expect(request.settings.maxTokens == 3131)
        #expect(request.settings.temperature == 1.25)

        // They are in the window's in-memory store, and nowhere on disk.
        let store = try #require(harness.anonymousStores.all.first as? InMemoryChatStore)
        #expect(await store.chat().systemPrompt == Self.anonymousPrompt)
        #expect(await store.chat().settings == GenerationSettingsOverrides(temperature: 1.25, maxTokens: 3131))
        func assertNothingOnDisk(sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(try sandbox.filesContaining("Z8Q4").isEmpty, sourceLocation: sourceLocation)
            #expect(try sandbox.filesContaining("3131").isEmpty, sourceLocation: sourceLocation)
            #expect(try sandbox.filesContaining(anyOf: [anonymousID.bytes]).isEmpty, sourceLocation: sourceLocation)
            #expect(try sandbox.count("chats") == 0, sourceLocation: sourceLocation)
            #expect(try sandbox.count("messages") == 0, sourceLocation: sourceLocation)
            #expect(
                try sandbox.rows("SELECT model_key, settings_json FROM model_settings") == modelRowsBefore,
                sourceLocation: sourceLocation
            )
            let preferences = try sandbox.preferencesDump()
            #expect(!preferences.contains("Z8Q4"), sourceLocation: sourceLocation)
            #expect(!preferences.contains("3131"), sourceLocation: sourceLocation)
            #expect(preferences.contains(Self.defaultPrompt), sourceLocation: sourceLocation)
            #expect(try sandbox.databaseFiles() == ["localagent.sqlite"], sourceLocation: sourceLocation)
        }
        try assertNothingOnDisk()
        #expect(try sandbox.count("generations") == 2)
        #expect(harness.environment.preferences.defaultSystemPrompt == Self.defaultPrompt)

        // Closing forgets them with the rest of the conversation.
        window.close()
        await chat.closeTask?.value
        #expect(await store.chat().systemPrompt.isEmpty)
        #expect(await store.chat().settings.isEmpty)
        try assertNothingOnDisk()
        await harness.endWindowTasks()
    }
}
