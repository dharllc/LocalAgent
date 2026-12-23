import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// File attachments through the whole app (docs/spec/attachments.md): read by the real
/// reader from real files, sent by the real view model through the real inference service to
/// a scripted engine, and kept by the real database or the real in-memory store.
///
/// The files to attach live in a folder of their own, outside the sandbox whose every file
/// is searched, and that folder's name is a marker: where a file was must be in no file and
/// not in preferences, for a persisted chat as much as for an anonymous one.
@MainActor
@Suite("Attachments, end to end", .hangBackstop)
struct AttachmentEndToEndTests {
    static let notesBlock = "<attachment name=\"P6K2-NOTES.txt\">\nP6K2-TEXT milk\neggs\n</attachment>"
    static let reportBlock = "<attachment name=\"P6K2-REPORT.pdf\">\nP6K2-PDFTEXT Sales rose.\n</attachment>"

    /// Attaches files to whatever is being written and waits until they have been read.
    private func attach(_ urls: [URL], to chat: ChatViewModel) async {
        chat.attach(urls)
        await chat.attachments.settle()
        await chat.editAttachments.settle()
    }

    private func send(_ text: String, in chat: ChatViewModel, reply: ScriptedEngine.Response, on harness: LiveHarness)
        async
    {
        await harness.engine.enqueue(reply)
        chat.draft = text
        chat.send()
        await chat.generationTask?.value
    }

    // MARK: Persisted

    @Test("A persisted chat's attachments are shown to the model, saved, and there after a relaunch")
    func persistedRoundTrip() async throws {
        let sandbox = try LiveSandbox()
        let files = try ScratchFiles(marker: "P6K2-SOURCE-FOLDER")
        let notes = try files.write("P6K2-NOTES.txt", "P6K2-TEXT milk\neggs\n")
        let report = try files.writePDF("P6K2-REPORT.pdf", pages: ["P6K2-PDFTEXT Sales rose."])
        let chatID = UUID()
        var firstPrompt = ""
        var saved: [Attachment] = []

        // The first launch: two files attached, a question, a reply, and a follow-up.
        do {
            let harness = try await LiveHarness(sandbox: sandbox)
            await harness.environment.applyPreferences()
            let window = await harness.openWindow(chatID: chatID)
            let chat = window.chat
            try await harness.selectChatModel(in: chat)
            await attach([notes, report], to: chat)
            #expect(chat.attachments.items.map(\.fileName) == ["P6K2-NOTES.txt", "P6K2-REPORT.pdf"])
            // Attaching alone saves nothing: no chat, no message, no attachment.
            #expect(try sandbox.count("chats") == 0)
            #expect(try sandbox.count("message_attachments") == 0)
            #expect(try sandbox.filesContaining("P6K2").isEmpty)

            await send(
                "What should I buy?",
                in: chat,
                reply: .reply("Milk ", "and eggs.", promptTokens: 30),
                on: harness
            )

            // The engine was shown exactly this, and nothing else, for the message.
            let request = try #require(await harness.engine.requests.first)
            firstPrompt = ScriptedEngine.promptText(for: request)
            #expect(firstPrompt == "[user]\n\(Self.notesBlock)\n\n\(Self.reportBlock)\n\nWhat should I buy?\n")
            #expect(chat.messages.map(\.content) == ["What should I buy?", "Milk and eggs."])
            saved = try #require(chat.messages.first?.attachments)
            #expect(saved.map(\.kind) == [.text, .pdf])

            // A follow-up continues the same rendered history: the first prompt, byte for
            // byte, then the reply and the new message.
            await send("And to drink?", in: chat, reply: .reply("Tea."), on: harness)
            let followUp = try #require(await harness.engine.requests.last)
            #expect(
                ScriptedEngine.promptText(for: followUp)
                    == firstPrompt + "[assistant]\nMilk and eggs.\n[user]\nAnd to drink?\n"
            )
            #expect(followUp.conversationID == chatID)

            // In the database: the attachments with their message, by name and text.
            #expect(try sandbox.count("chats") == 1)
            #expect(try sandbox.count("messages") == 4)
            #expect(
                try sandbox.rows("SELECT seq, kind, file_name, text, hex(data) FROM message_attachments ORDER BY seq")
                    == [
                        ["0", "text", "P6K2-NOTES.txt", "P6K2-TEXT milk\neggs\n", ""],
                        ["1", "pdf", "P6K2-REPORT.pdf", "P6K2-PDFTEXT Sales rose.", ""],
                    ]
            )
            for stored in ["P6K2-NOTES.txt", "P6K2-TEXT", "P6K2-REPORT.pdf", "P6K2-PDFTEXT"] {
                #expect(try sandbox.filesContaining(stored) == ["Database/localagent.sqlite"], "\(stored)")
            }
            try assertNoPath(of: files, in: sandbox)
            await harness.endWindowTasks()
        }

        // The files are deleted. The chat has their snapshot and does not need them.
        try FileManager.default.removeItem(at: notes)
        try FileManager.default.removeItem(at: report)

        // Relaunch: a new database connection, catalog, engine and preferences object over
        // what the first launch left on disk.
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        let window = await harness.openWindow(chatID: chatID)
        let chat = window.chat
        #expect(chat.messages.map(\.content) == ["What should I buy?", "Milk and eggs.", "And to drink?", "Tea."])
        #expect(chat.messages.first?.attachments == saved)
        #expect(chat.messages.dropFirst().allSatisfy { $0.attachments.isEmpty })
        #expect(chat.attachments.isEmpty, "A draft's attachments are not saved, and none come back")

        // The next turn hands the new engine the same rendered history, from storage.
        await send("Anything else?", in: chat, reply: .reply("Bread."), on: harness)
        let request = try #require(await harness.engine.requests.last)
        #expect(
            ScriptedEngine.promptText(for: request)
                == firstPrompt + "[assistant]\nMilk and eggs.\n[user]\nAnd to drink?\n[assistant]\nTea.\n"
                + "[user]\nAnything else?\n"
        )

        // Regenerate keeps the attachments; edit-and-resend keeps them unless they are removed.
        await harness.engine.enqueue(.reply("Butter."))
        chat.regenerate()
        await chat.generationTask?.value
        #expect(chat.messages.first?.attachments == saved)
        #expect(try sandbox.count("message_attachments") == 2)
        try assertNoPath(of: files, in: sandbox)
        await harness.endWindowTasks()
    }

    @Test("Removing an attachment in an edit, and deleting the chat, leave none of it in any file")
    func editedAwayAndDeleted() async throws {
        let sandbox = try LiveSandbox()
        let files = try ScratchFiles(marker: "P6K2-SOURCE-FOLDER")
        let notes = try files.write(
            "P6K2-NOTES.txt",
            "P6K2-TEXT milk\neggs\n" + String(repeating: "P6K2-FILLER line\n", count: 600)
        )
        let report = try files.writePDF("P6K2-REPORT.pdf", pages: ["P6K2-PDFTEXT Sales rose."])
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        let chatID = UUID()
        let window = await harness.openWindow(chatID: chatID)
        let chat = window.chat
        try await harness.selectChatModel(in: chat)
        await attach([notes, report], to: chat)
        await send("P6K2-QUESTION what should I buy?", in: chat, reply: .reply("P6K2-ANSWER milk"), on: harness)
        #expect(chat.messages.map(\.content) == ["P6K2-QUESTION what should I buy?", "P6K2-ANSWER milk"])
        let stored = ["P6K2-NOTES.txt", "P6K2-TEXT", "P6K2-FILLER", "P6K2-REPORT.pdf", "P6K2-PDFTEXT", "P6K2-ANSWER"]
        for stored in stored {
            #expect(try sandbox.filesContaining(stored) == ["Database/localagent.sqlite"], "\(stored)")
        }

        // Edit-and-resend with the text file taken off: it is gone from the file at once,
        // with no compaction, and the PDF that was kept is still there.
        chat.beginEdit()
        #expect(chat.editAttachments.items.map(\.fileName) == ["P6K2-NOTES.txt", "P6K2-REPORT.pdf"])
        chat.editAttachments.remove(chat.editAttachments.items[0].id)
        chat.editDraft = "P6K2-EDITED what does the report say?"
        await harness.engine.enqueue(.reply("P6K2-SECOND sales rose"))
        chat.commitEdit()
        await chat.generationTask?.value

        #expect(chat.messages.first?.attachments.map(\.fileName) == ["P6K2-REPORT.pdf"])
        let request = try #require(await harness.engine.requests.last)
        #expect(
            ScriptedEngine.promptText(for: request)
                == "[user]\n\(Self.reportBlock)\n\nP6K2-EDITED what does the report say?\n"
        )
        // (The chat keeps the title it took from the first wording of the message.)
        for removed in ["P6K2-NOTES.txt", "P6K2-TEXT", "P6K2-FILLER", "P6K2-ANSWER"] {
            #expect(try sandbox.filesContaining(removed).isEmpty, "\(removed)")
        }
        for kept in ["P6K2-REPORT.pdf", "P6K2-PDFTEXT", "P6K2-EDITED", "P6K2-SECOND"] {
            #expect(try sandbox.filesContaining(kept) == ["Database/localagent.sqlite"], "\(kept)")
        }
        #expect(try sandbox.count("message_attachments") == 1)
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])

        // Deleting the chat removes what is left, from every file.
        try await harness.environment.library.deleteChat(chatID)
        #expect(try sandbox.count("message_attachments") == 0)
        #expect(try sandbox.filesContaining("P6K2").isEmpty)
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])
        try assertNoPath(of: files, in: sandbox)
        await harness.endWindowTasks()
    }

    // MARK: Anonymous

    @Test("An anonymous exchange with attachments leaves none of them on disk: no text, no name, no path")
    func anonymous() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()

        // A persisted chat with an attachment first, in the same database, so the baseline is
        // not an empty table and the byte search is shown to find attachments that are stored.
        let controls = try ScratchFiles(marker: "W3N8-CONTROL-FOLDER")
        let persisted = await harness.openWindow()
        try await harness.selectChatModel(in: persisted.chat)
        await attach([try controls.write("W3N8-CONTROL-NAME.txt", "W3N8-CONTROL-TEXT")], to: persisted.chat)
        await send("W3N8-CONTROL-QUESTION", in: persisted.chat, reply: .reply("W3N8-CONTROL-ANSWER"), on: harness)
        for control in ["W3N8-CONTROL-NAME.txt", "W3N8-CONTROL-TEXT", "W3N8-CONTROL-QUESTION"] {
            #expect(try sandbox.filesContaining(control) == ["Database/localagent.sqlite"], "\(control)")
        }
        let before = try ["chats", "messages", "message_attachments", "generations"].map(sandbox.count)
        #expect(before == [1, 2, 1, 1])
        let filesBefore = try sandbox.files()

        // The anonymous exchange: a text file and a PDF attached, a question, a reply; an
        // edit that swaps a file; then a file left pending and an edit left open.
        let files = try ScratchFiles(marker: "P6K2-SOURCE-FOLDER")
        let notes = try files.write("P6K2-NOTES.txt", "P6K2-TEXT milk\neggs\n")
        let report = try files.writePDF("P6K2-REPORT.pdf", pages: ["P6K2-PDFTEXT Sales rose."])
        let sourceListing = try FileManager.default.contentsOfDirectory(atPath: files.path).sorted()
        let window = await harness.openAnonymousWindow()
        let chat = window.chat
        let anonymousID = chat.chat.id
        #expect(chat.isAnonymous)
        try await harness.selectChatModel(in: chat)
        await attach([notes, report], to: chat)
        try assertNothingAnonymousOnDisk(sandbox, files: files, before: before, anonymousRows: 0)

        await send("P6K2-QUESTION what should I buy?", in: chat, reply: .reply("P6K2-ANSWER milk"), on: harness)
        let request = try #require(await harness.engine.requests.last)
        #expect(request.conversationID == anonymousID)
        #expect(
            ScriptedEngine.promptText(for: request)
                == "[user]\n\(Self.notesBlock)\n\n\(Self.reportBlock)\n\nP6K2-QUESTION what should I buy?\n"
        )
        try assertNothingAnonymousOnDisk(sandbox, files: files, before: before, anonymousRows: 1)

        chat.beginEdit()
        chat.editAttachments.remove(chat.editAttachments.items[1].id)
        await attach([try files.write("P6K2-EXTRA.md", "P6K2-EXTRATEXT")], to: chat)
        chat.editDraft = "P6K2-EDITED and now?"
        await harness.engine.enqueue(.reply("P6K2-SECOND eggs"))
        chat.commitEdit()
        await chat.generationTask?.value
        #expect(chat.messages.first?.attachments.map(\.fileName) == ["P6K2-NOTES.txt", "P6K2-EXTRA.md"])
        await attach([try files.write("P6K2-PENDING.txt", "P6K2-PENDINGTEXT")], to: chat)
        chat.draft = "P6K2-DRAFT"
        chat.beginEdit()
        await attach([try files.write("P6K2-INEDIT.txt", "P6K2-INEDITTEXT")], to: chat)
        // A refused file leaves nothing either.
        await attach([try files.write("P6K2-PHOTO.png", data: Data("P6K2-IMAGEBYTES".utf8))], to: chat)
        #expect(chat.composerNotice == "P6K2-PHOTO.png could not be opened as an image. It may be damaged.")

        // The conversation exists, in memory: in the one store the live factory handed out.
        let store = try #require(harness.anonymousStores.all.first as? InMemoryChatStore)
        #expect(await store.messages().first?.attachments.map(\.text) == ["P6K2-TEXT milk\neggs\n", "P6K2-EXTRATEXT"])
        #expect(chat.attachments.items.map(\.fileName) == ["P6K2-PENDING.txt"])
        #expect(chat.editAttachments.items.map(\.fileName) == ["P6K2-NOTES.txt", "P6K2-EXTRA.md", "P6K2-INEDIT.txt"])
        // On disk: what was there before, and one metrics row per anonymous response.
        try assertNothingAnonymousOnDisk(sandbox, files: files, before: before, anonymousRows: 2)
        // Reading the files created nothing: not in the sandbox, and not beside the files.
        #expect(try sandbox.files() == filesBefore)
        let added = ["P6K2-EXTRA.md", "P6K2-INEDIT.txt", "P6K2-PENDING.txt", "P6K2-PHOTO.png"]
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() == (sourceListing + added).sorted()
        )
        // The sidebar's search knows nothing of it.
        #expect(try await harness.environment.library.summaries(matching: "P6K2").isEmpty)

        // Closing the window drops the attachments with the conversation.
        window.close()
        await chat.closeTask?.value
        #expect(chat.messages.isEmpty)
        #expect(chat.attachments.isEmpty)
        #expect(chat.editAttachments.isEmpty)
        #expect(await store.messages().isEmpty)
        try assertNothingAnonymousOnDisk(sandbox, files: files, before: before, anonymousRows: 2)

        // The persisted chat is untouched, attachment included.
        #expect(persisted.chat.messages.first?.attachments.map(\.text) == ["W3N8-CONTROL-TEXT"])
        #expect(try sandbox.filesContaining("W3N8-CONTROL-TEXT") == ["Database/localagent.sqlite"])
        try assertNoPath(of: controls, in: sandbox)
        await harness.endWindowTasks()
    }

    // MARK: What must not be on disk

    /// Where the attached files were is in no file of the sandbox and not in preferences.
    private func assertNoPath(
        of files: ScratchFiles,
        in sandbox: LiveSandbox,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let folderName = files.folder.lastPathComponent
        for needle in [files.path, folderName, "SOURCE-FOLDER", "CONTROL-FOLDER"] {
            #expect(try sandbox.filesContaining(needle).isEmpty, "\(needle)", sourceLocation: sourceLocation)
            #expect(try !sandbox.preferencesDump().contains(needle), "\(needle)", sourceLocation: sourceLocation)
        }
    }

    /// The disk half of the anonymous guarantee, checked without going through the app: the
    /// rows in the database file, the raw bytes of every file in the sandbox, and the
    /// preferences suite.
    private func assertNothingAnonymousOnDisk(
        _ sandbox: LiveSandbox,
        files: ScratchFiles,
        before: [Int],
        anonymousRows: Int,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        // No new rows in `chats`, `messages` or `message_attachments`.
        let after = try ["chats", "messages", "message_attachments"].map(sandbox.count)
        #expect(after == Array(before.prefix(3)), sourceLocation: sourceLocation)
        #expect(
            try sandbox.rows("SELECT anonymous, COUNT(*) FROM generations GROUP BY anonymous ORDER BY anonymous")
                == [["0", "\(before[3])"]] + (anonymousRows > 0 ? [["1", "\(anonymousRows)"]] : []),
            sourceLocation: sourceLocation
        )
        // Every metrics row is the documented columns' values and nothing else. Of the
        // attachments a row could hold only a count of images, and text files and PDFs
        // are not images.
        #expect(try sandbox.metricsProblems() == [], sourceLocation: sourceLocation)
        #expect(
            try sandbox.metricsCounts().map { Array($0.dropFirst()) }
                == Array(repeating: ["0", "0", "0", "0", "window"], count: before[3] + anonymousRows),
            sourceLocation: sourceLocation
        )
        // Not an attachment's text, not its name, not the folder it came from, and nothing
        // else of the exchange, in the bytes of any file.
        #expect(try sandbox.filesContaining("P6K2").isEmpty, sourceLocation: sourceLocation)
        for marker in ["milk\neggs", "Sales rose", "NOTES.txt", "REPORT.pdf"] {
            #expect(try sandbox.filesContaining(marker).isEmpty, "\(marker)", sourceLocation: sourceLocation)
        }
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"], sourceLocation: sourceLocation)
        let preferences = try sandbox.preferencesDump()
        #expect(!preferences.contains("P6K2"), sourceLocation: sourceLocation)
        try assertNoPath(of: files, in: sandbox, sourceLocation: sourceLocation)
    }
}
