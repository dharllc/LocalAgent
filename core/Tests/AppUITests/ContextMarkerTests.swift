import AppCore
import AppKit
import Foundation
import Testing

@testable import AppUI

/// Context overflow as the user meets it: a marker in the transcript where the model's
/// view of the conversation now begins. See docs/spec/inference.md, "Context overflow".
@MainActor
@Suite("Context marker", .hangBackstop)
struct ContextMarkerTests {
    let harness = Harness()

    /// Three finished exchanges.
    static func history() -> [ChatMessage] {
        [
            ChatMessage(role: .user, content: "First"),
            ChatMessage(role: .assistant, content: "One"),
            ChatMessage(role: .user, content: "Second"),
            ChatMessage(role: .assistant, content: "Two"),
            ChatMessage(role: .user, content: "Third"),
            ChatMessage(role: .assistant, content: "Three"),
        ]
    }

    /// One turn in which the service reports that it trimmed the history to `first`.
    private func exchange(
        _ chat: ChatViewModel,
        _ text: String,
        reply: String,
        trimmedTo first: UUID? = nil
    ) async {
        let run = harness.inference.enqueueRun()
        chat.send(text)
        if let first {
            await run.emit(.contextTrimmed(firstIncludedMessageID: first))
        }
        await run.emit(.started, .text(reply))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }

    // MARK: The rules

    @Test("With nothing trimmed, the whole conversation is sent and there is no marker")
    func nothingTrimmed() {
        let messages = Self.history()

        #expect(ContextMarker.resolve(nil, in: messages) == nil)
        #expect(ContextMarker.history(from: nil, in: messages) == messages)
        #expect(ContextMarker.row(for: nil, in: messages.map(\.id)) == nil)
    }

    @Test("Once trimmed, the conversation is sent from the marked message on")
    func sentFromTheMarkedMessage() {
        let messages = Self.history()
        let marked = messages[2].id

        #expect(ContextMarker.resolve(marked, in: messages) == marked)
        #expect(ContextMarker.history(from: marked, in: messages) == Array(messages[2...]))
        #expect(ContextMarker.row(for: marked, in: messages.map(\.id)) == marked)
    }

    @Test("A marker on the first message hides nothing, so no row is shown")
    func markerOnTheFirstMessage() {
        let messages = Self.history()

        #expect(ContextMarker.history(from: messages[0].id, in: messages) == messages)
        #expect(ContextMarker.row(for: messages[0].id, in: messages.map(\.id)) == nil)
    }

    @Test("If the marked message is gone, the context begins at the last user message")
    func markedMessageGone() {
        let messages = Self.history()
        let gone = UUID()

        #expect(ContextMarker.resolve(gone, in: messages) == messages[4].id)
        #expect(ContextMarker.row(for: gone, in: messages.map(\.id)) == nil)
        #expect(ContextMarker.history(from: gone, in: messages) == messages)
        // With no user message left there is nothing to mark.
        #expect(ContextMarker.resolve(gone, in: [messages[1]]) == nil)
        #expect(ContextMarker.resolve(gone, in: []) == nil)
    }

    @Test("The marker says what happened in plain words")
    func wording() {
        #expect(ContextMarker.text == "Earlier messages are no longer in the model's context")
        #expect(ContextMarker.explanation.contains("no longer sent to the model"))
    }

    // MARK: In a chat

    @Test("A trim puts a marker in the transcript and saves it, and deletes nothing")
    func trimShowsAndSavesTheMarker() async throws {
        let stored = FakeChatStore(mode: .persisted, messages: Self.history(), log: harness.log)
        let (chat, store) = await harness.makeChat(store: stored)
        #expect(chat.contextMarkerMessageID == nil)
        let third = chat.messages[4].id

        let run = harness.inference.enqueueRun()
        chat.send("Fourth")
        await run.emit(.contextTrimmed(firstIncludedMessageID: third))

        // The marker is there before the response starts, and already saved.
        #expect(chat.contextMarkerMessageID == third)
        #expect(chat.chat.contextStartMessageID == third)
        #expect(store.storedChat.contextStartMessageID == third)
        #expect(chat.phase == .preparing)

        await run.emit(.started, .text("Four"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        // Every message is still in the transcript and in the store.
        #expect(chat.messages.map(\.content) == ["First", "One", "Second", "Two", "Third", "Three", "Fourth", "Four"])
        #expect(store.storedMessages.map(\.content) == chat.messages.map(\.content))
        #expect(!store.calls.contains(.removeMessages))
        #expect(chat.contextMarkerMessageID == third)
        #expect(chat.storageError == nil)
    }

    @Test("After a trim, only the messages from the marker on are sent")
    func sendsFromTheMarker() async throws {
        let chatRecord = Chat(systemPrompt: "Be brief.")
        let stored = FakeChatStore(mode: .persisted, chat: chatRecord, messages: Self.history())
        let (chat, _) = await harness.makeChat(store: stored)
        let third = chat.messages[4].id

        // The turn that overflows still sends everything: the service does the trimming.
        await exchange(chat, "Fourth", reply: "Four", trimmedTo: third)
        #expect(
            harness.inference.calls.last?.request.messages.map(\.content)
                == ["Be brief.", "First", "One", "Second", "Two", "Third", "Three", "Fourth"]
        )

        // From then on the chat leaves out what was trimmed, and keeps the system prompt.
        await exchange(chat, "Fifth", reply: "Five")
        let request = try #require(harness.inference.calls.last?.request)
        #expect(request.messages.map(\.content) == ["Be brief.", "Third", "Three", "Fourth", "Four", "Fifth"])
        #expect(request.messages.map(\.role) == [.system, .user, .assistant, .user, .assistant, .user])

        // Regenerate does the same.
        let run = harness.inference.enqueueRun()
        chat.regenerate()
        await run.emit(.started, .text("Five again"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(
            harness.inference.calls.last?.request.messages.map(\.content)
                == ["Be brief.", "Third", "Three", "Fourth", "Four", "Fifth"]
        )
    }

    @Test("A second trim moves the marker forward")
    func secondTrim() async throws {
        let stored = FakeChatStore(mode: .persisted, messages: Self.history())
        let (chat, store) = await harness.makeChat(store: stored)
        await exchange(chat, "Fourth", reply: "Four", trimmedTo: chat.messages[2].id)
        let fourth = chat.messages[6].id

        await exchange(chat, "Fifth", reply: "Five", trimmedTo: fourth)

        #expect(chat.contextMarkerMessageID == fourth)
        #expect(store.storedChat.contextStartMessageID == fourth)
        #expect(chat.messages.count == 10)
    }

    @Test("The marker is still there when the chat is opened again")
    func survivesReloading() async throws {
        let stored = FakeChatStore(mode: .persisted, messages: Self.history())
        let (chat, store) = await harness.makeChat(store: stored)
        let third = chat.messages[4].id
        await exchange(chat, "Fourth", reply: "Four", trimmedTo: third)
        await chat.shutdown()

        // A new view model over the same store, as reopening the chat makes.
        let (reopened, _) = await harness.makeChat(store: store)

        #expect(reopened.contextMarkerMessageID == third)
        #expect(reopened.messages.count == 8)
        await exchange(reopened, "Fifth", reply: "Five")
        #expect(
            harness.inference.calls.last?.request.messages.map(\.content)
                == ["Third", "Three", "Fourth", "Four", "Fifth"]
        )
    }

    @Test("Editing the marked message moves the marker to its replacement")
    func editingTheMarkedMessage() async throws {
        let stored = FakeChatStore(mode: .persisted, messages: Array(Self.history().prefix(4)))
        let (chat, store) = await harness.makeChat(store: stored)
        // Only the newest question fitted.
        await exchange(chat, "Thrid", reply: "Three", trimmedTo: nil)
        let marked = chat.messages[4].id
        let run = harness.inference.enqueueRun()
        chat.regenerate()
        await run.emit(.contextTrimmed(firstIncludedMessageID: marked), .started, .text("Three"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.contextMarkerMessageID == marked)

        chat.beginEdit()
        chat.editDraft = "Third"
        let edit = harness.inference.enqueueRun()
        chat.commitEdit()
        await edit.emit(.started, .text("Three again"))
        await edit.end(.finished(.fixture()))
        await chat.generationTask?.value

        let replacement = chat.messages[4]
        #expect(replacement.content == "Third")
        #expect(replacement.id != marked)
        // What came before is still out of the model's context.
        #expect(chat.contextMarkerMessageID == replacement.id)
        #expect(store.storedChat.contextStartMessageID == replacement.id)
        #expect(harness.inference.calls.last?.request.messages.map(\.content) == ["Third"])
    }

    @Test("An anonymous chat shows the marker and keeps it in memory only")
    func anonymous() async throws {
        let stored = FakeChatStore(mode: .anonymous, messages: Self.history())
        let (chat, store) = await harness.makeChat(store: stored)
        let third = chat.messages[4].id

        await exchange(chat, "Fourth", reply: "Four", trimmedTo: third)

        #expect(chat.isAnonymous)
        #expect(chat.contextMarkerMessageID == third)
        // The only place it went is the chat's own in-memory store. Nothing was handed to
        // the library, the recorder has only its content-free row, and preferences are untouched.
        #expect(store.storedChat.contextStartMessageID == third)
        #expect(harness.library.storeRequests.isEmpty)
        #expect(!harness.defaultsDump.contains(third.uuidString))

        // Closing the window forgets it with the rest of the conversation.
        await chat.shutdown()
        #expect(chat.contextMarkerMessageID == nil)
        #expect(store.storedChat.contextStartMessageID == nil)
    }

    @Test("A marker that cannot be saved raises the banner and is still shown")
    func saveFailure() async throws {
        // Already titled, so the only thing this turn saves on the chat is the marker.
        let stored = FakeChatStore(mode: .persisted, chat: Chat(title: "Titled"), messages: Self.history())
        let (chat, store) = await harness.makeChat(store: stored)
        let third = chat.messages[4].id
        store.fail(.updateChat)
        let run = harness.inference.enqueueRun()
        chat.send("Fourth")

        await run.emit(.contextTrimmed(firstIncludedMessageID: third))
        await run.emit(.started, .text("Four"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        #expect(chat.storageError == ChatViewModel.saveFailure)
        #expect(chat.contextMarkerMessageID == third)
        #expect(store.storedChat.contextStartMessageID == nil)
    }
}
