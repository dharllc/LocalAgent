import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// "Delete everything" through the whole app, over the real database, while a chat is
/// still on its way out and the user is already typing in the next one
/// (docs/spec/privacy-and-storage.md, "Deleting data").
@MainActor
@Suite("Deleting everything, end to end", .hangBackstop)
struct BulkDeletionLiveTests {
    @Test("When \"Delete everything\" says it is done the database is empty, and nothing lands in it afterwards")
    func nothingLandsAfterTheErase() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        let window = await harness.openWindow()
        let doomed = window.chat
        let doomedID = window.chatID
        try await harness.selectChatModel(in: doomed)

        // A reply that has begun and cannot be hurried: it only ends when the test lets it.
        let held = Gate()
        await harness.engine.enqueue(.reply("Partial", " and the rest"))
        await harness.engine.setChunkHook { step in
            if step.chunk == 1 { await held.pass() }
        }
        doomed.draft = "Old question"
        doomed.send()
        await held.arrival()
        #expect(try sandbox.rows("SELECT content FROM messages ORDER BY seq") == [["Old question"]])

        // The chat is deleted from the sidebar. It is stopping, with a partial reply and a
        // metrics row still to write, when everything is deleted.
        window.newChat()
        let shown = window.chat
        window.deleteChat(doomedID)
        let settings = harness.session.makeSettings()
        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await eventually { shown.isClosed }
        #expect(settings.isDeleting)

        // The window is on a new chat, and the user sends the next question.
        let replacement = window.chat
        await replacement.loadTask?.value
        try await harness.selectChatModel(in: replacement)
        replacement.draft = "New question"
        replacement.send()
        #expect(replacement.draft == "New question")
        #expect(replacement.composerNotice == ChatViewModel.deletionNotice)
        #expect(try sandbox.rows("SELECT content FROM messages ORDER BY seq") == [["Old question"]])

        held.open()
        await settings.deleteTask?.value
        await window.deleteTask?.value
        #expect(settings.statusMessage == PrivacyAction.deleteEverything.doneMessage)
        #expect(doomed.isClosed)
        #expect(try sandbox.count("chats") == 0)
        #expect(try sandbox.count("messages") == 0)
        #expect(try sandbox.count("generations") == 0, "the stopped chat's row was written before the erase")
        #expect(try sandbox.filesContaining("Old question").isEmpty)

        // Now the question goes out, and it is saved with its reply.
        await harness.engine.enqueue(.reply("The answer"))
        replacement.send()
        #expect(replacement.draft.isEmpty)
        await replacement.generationTask?.value
        #expect(try sandbox.rows("SELECT content FROM messages ORDER BY seq") == [["New question"], ["The answer"]])
        #expect(try sandbox.count("chats") == 1)
        #expect(try sandbox.count("generations") == 1)
        await harness.endWindowTasks()
    }
}
