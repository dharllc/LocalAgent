import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// The memory check and context overflow through the whole app: the real view models, the
/// real inference service, and the real database, with a scripted engine where the app has
/// MLX. The module tests check each layer with fakes for the others; these check that the
/// layers agree.
@MainActor
@Suite("Memory check and context overflow, end to end", .hangBackstop)
struct MemoryAndContextEndToEndTests {
    /// The fixture model's context is 4,096 tokens: 1,024 kept for the response, 3,072 for
    /// the prompt, 1,536 after a trim. With every message counted as 1,000 tokens, a third
    /// question overflows, and only it fits under the trim target.
    static func countEveryMessageAsAThousandTokens(_ engine: ScriptedEngine) async {
        await engine.setPromptTokenCounter { $0.messages.count * 1_000 }
    }

    /// A reply with no summary from the engine. The service then has no token counts of its
    /// own to go on, and asks the scripted counter on every turn.
    static func reply(_ text: String) -> ScriptedEngine.Response {
        ScriptedEngine.Response(chunks: [ScriptedEngine.Chunk(text)])
    }

    // MARK: Memory

    @Test("A model too large for the Mac is refused by the service, and loaded after Load Anyway")
    func tooLargeModel() async throws {
        let sandbox = try LiveSandbox()
        // A Mac so small that even the fixture model, a few hundred bytes, cannot fit.
        let harness = try await LiveHarness(sandbox: sandbox, physicalMemoryBytes: 1 << 30)
        await harness.environment.applyPreferences()
        let window = await harness.openWindow()
        let chat = window.chat
        let model = try await harness.selectChatModel(in: chat)
        #expect(model.sizeOnDisk > 0)

        // The picker flags it, with the service's own verdict.
        let entry = try #require(chat.picker.availableEntries.first { $0.id == model.ref })
        #expect(entry.memoryWarning?.fit == .tooLarge)
        #expect(harness.environment.inference.memoryAssessment(for: model).fit == .tooLarge)

        // The rule does not depend on the UI asking: a request without the override is
        // refused, and nothing is loaded.
        let bare = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "Hello")],
            settings: GenerationSettings()
        )
        var refused: [GenerationEvent] = []
        for await event in harness.environment.inference.generate(bare, using: model) {
            refused.append(event)
        }
        let error = InferenceError.insufficientMemory(requiredBytes: model.sizeOnDisk, availableBytes: 1 << 30)
        #expect(refused == [.failed(error, nil)])
        #expect(await harness.engine.loadRequests.isEmpty)

        // Through the chat: the question first, still nothing loaded.
        await harness.engine.enqueue(.reply("Loaded ", "anyway.", promptTokens: 4))
        chat.draft = "Hello"
        chat.send()
        #expect(chat.memoryPrompt?.confirmTitle == "Load Anyway")
        #expect(await harness.engine.loadRequests.isEmpty)
        #expect(try sandbox.count("messages") == 0)

        chat.confirmMemoryPrompt()
        await chat.generationTask?.value

        #expect(await harness.engine.loadRequests == [model])
        #expect(await harness.engine.requests.last?.allowsOversizedModel == true)
        #expect(chat.messages.map(\.content) == ["Hello", "Loaded anyway."])
        #expect(chat.generationError == nil)
        // The answer is nowhere in preferences, so the next launch asks again.
        #expect(try !sandbox.preferencesDump().contains("emory"))
        await harness.endWindowTasks()
    }

    // MARK: Context overflow

    @Test("A trim is marked in the transcript, saved, and still there after a relaunch")
    func trimSurvivesRelaunch() async throws {
        let sandbox = try LiveSandbox()
        let chatID = UUID()
        let marked: UUID
        do {
            let harness = try await LiveHarness(sandbox: sandbox)
            await harness.environment.applyPreferences()
            await Self.countEveryMessageAsAThousandTokens(harness.engine)
            let window = await harness.openWindow(chatID: chatID)
            let chat = window.chat
            try await harness.selectChatModel(in: chat)

            await harness.exchange(in: chat, "First", reply: Self.reply("One"))
            await harness.exchange(in: chat, "Second", reply: Self.reply("Two"))
            #expect(chat.contextMarkerMessageID == nil)
            #expect(try sandbox.rows("SELECT context_start_message_id FROM chats") == [[nil]])

            // Five messages are 5,000 tokens against room for 3,072.
            await harness.exchange(in: chat, "Third", reply: Self.reply("Three"))

            marked = chat.messages[4].id
            #expect(chat.messages[4].content == "Third")
            #expect(chat.contextMarkerMessageID == marked)
            // The model was sent the newest question only, and still answered.
            #expect(await harness.engine.requests.last?.messages.map(\.content) == ["Third"])
            #expect(chat.messages.map(\.content) == ["First", "One", "Second", "Two", "Third", "Three"])
            #expect(chat.generationError == nil)
            // Nothing was deleted, and the marker is in the chat's row.
            #expect(try sandbox.count("messages") == 6)
            #expect(try sandbox.rows("SELECT hex(context_start_message_id) FROM chats") == [[marked.databaseHex]])

            // The next turn sends from the marker on, and fits without another trim.
            await harness.exchange(in: chat, "Fourth", reply: Self.reply("Four"))
            #expect(await harness.engine.requests.last?.messages.map(\.content) == ["Third", "Three", "Fourth"])
            #expect(chat.contextMarkerMessageID == marked)
            await harness.endWindowTasks()
        }

        // Relaunch over what is on disk.
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        await Self.countEveryMessageAsAThousandTokens(harness.engine)
        let window = await harness.openWindow(chatID: chatID)
        let chat = window.chat

        #expect(chat.messages.map(\.content) == ["First", "One", "Second", "Two", "Third", "Three", "Fourth", "Four"])
        #expect(chat.contextMarkerMessageID == marked)

        // The reopened chat still leaves out what was trimmed. Five messages from the
        // marker on overflow again, and the marker moves forward.
        await harness.exchange(in: chat, "Fifth", reply: Self.reply("Five"))
        let counted = await harness.engine.tokenCountRequests.first
        #expect(counted?.messages.map(\.content) == ["Third", "Three", "Fourth", "Four", "Fifth"])
        #expect(await harness.engine.requests.last?.messages.map(\.content) == ["Fifth"])
        #expect(chat.contextMarkerMessageID == chat.messages[8].id)
        #expect(try sandbox.count("messages") == 10)
        await harness.endWindowTasks()
    }

    @Test("A message too long for the context window is refused in the chat, with both numbers")
    func tooLongMessage() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        await harness.engine.setPromptTokenCounter { _ in 5_000 }
        let window = await harness.openWindow()
        let chat = window.chat
        try await harness.selectChatModel(in: chat)

        await harness.exchange(in: chat, "A very long paste", reply: .reply("never"))

        #expect(chat.generationError == InferenceError.promptTooLong(promptTokens: 5_000, limit: 3_072).userMessage)
        #expect(chat.generationError?.contains("5000 tokens") == true)
        #expect(chat.generationError?.contains("room for 3072") == true)
        #expect(chat.footer == .error(try #require(chat.generationError)))
        // The message is kept; no response was started or recorded.
        #expect(chat.messages.map(\.content) == ["A very long paste"])
        #expect(await harness.engine.requests.isEmpty)
        #expect(try sandbox.count("generations") == 0)
        await harness.endWindowTasks()
    }

    @Test("An anonymous chat is trimmed and marked too, with nothing about it on disk")
    func anonymousTrim() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        await Self.countEveryMessageAsAThousandTokens(harness.engine)
        let window = await harness.openAnonymousWindow()
        let chat = window.chat
        try await harness.selectChatModel(in: chat)

        await harness.exchange(in: chat, "First", reply: Self.reply("One"))
        await harness.exchange(in: chat, "Second", reply: Self.reply("Two"))
        await harness.exchange(in: chat, "Third", reply: Self.reply("Three"))

        let marked = chat.messages[4].id
        #expect(chat.contextMarkerMessageID == marked)
        #expect(chat.messages.count == 6)
        // The marker is in the in-memory store, and nowhere on disk: no chat row, and the
        // marked message's id is in no file.
        let store = try #require(harness.anonymousStores.all.first as? InMemoryChatStore)
        #expect(await store.chat().contextStartMessageID == marked)
        #expect(try sandbox.count("chats") == 0)
        #expect(try sandbox.count("messages") == 0)
        #expect(try sandbox.filesContaining(anyOf: [marked.bytes, chat.chat.id.bytes]).isEmpty)
        #expect(try !sandbox.preferencesDump().contains(marked.uuidString))
        // Only the content-free metrics rows were written.
        #expect(try sandbox.count("generations") == 3)
        await harness.endWindowTasks()
    }
}
