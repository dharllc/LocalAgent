import AppCore
import Foundation
import Persistence
import Testing

/// Swift Testing has an `Attachment` of its own. In this target the name means the app's.
typealias Attachment = AppCore.Attachment

/// Messages with files attached (M6). See docs/spec/attachments.md, "Storage", and
/// docs/spec/privacy-and-storage.md.
enum AttachmentSamples {
    static func text(_ name: String = "notes.txt", _ text: String = "remember the milk\n") -> Attachment {
        Attachment(kind: .text, fileName: name, text: text, byteCount: text.utf8.count)
    }

    static func pdf(_ name: String = "report.pdf", _ text: String = "Page one.\n\nPage two.") -> Attachment {
        Attachment(kind: .pdf, fileName: name, text: text, byteCount: 48_213)
    }

    /// What M7 will store: bytes and their type, and no text. Every byte value is in it.
    static func image(_ name: String = "photo.png") -> Attachment {
        Attachment(
            kind: .image,
            fileName: name,
            data: Data((0...255).map { UInt8($0) }),
            mediaType: "image/png",
            byteCount: 256
        )
    }

    /// A question with one attachment of each kind, and text that is awkward to store.
    static func question(at offset: Double = 1) -> ChatMessage {
        ChatMessage(
            role: .user,
            content: "What do these say?",
            createdAt: preciseDate(offset),
            attachments: [
                text("notes \"final\" 🙂.txt", "quote \" backslash \\ tab \t émoji 🙂 nul \u{0}\r\nlast line"),
                pdf(),
                image(),
                text("empty.txt", ""),
            ]
        )
    }
}

/// Behavior every `ChatStore` shares for messages with attachments.
@Suite struct AttachmentBehaviorTests {
    @Test(arguments: StoreKind.allCases)
    func attachmentsReadBackExactlyAsSaved(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let question = AttachmentSamples.question()
        let answer = ChatMessage(role: .assistant, content: "They say hello.", createdAt: preciseDate(2))
        // The same file attached again to a later message is another attachment.
        let followUp = ChatMessage(
            role: .user,
            content: "",
            createdAt: preciseDate(3),
            attachments: [AttachmentSamples.pdf(), AttachmentSamples.text("b.txt", "B")]
        )

        for message in [question, answer, followUp] {
            try await harness.store.append(message)
        }

        let loaded = try await harness.store.messages()
        #expect(loaded == [question, answer, followUp])
        // Spelled out: every field, in the order the files were attached.
        #expect(loaded[0].attachments.map(\.id) == question.attachments.map(\.id))
        #expect(loaded[0].attachments.map(\.kind) == [.text, .pdf, .image, .text])
        #expect(
            loaded[0].attachments.map(\.fileName) == ["notes \"final\" 🙂.txt", "report.pdf", "photo.png", "empty.txt"]
        )
        #expect(loaded[0].attachments[0].text == "quote \" backslash \\ tab \t émoji 🙂 nul \u{0}\r\nlast line")
        #expect(loaded[0].attachments.map(\.byteCount) == [question.attachments[0].byteCount, 48_213, 256, 0])
        #expect(loaded[0].attachments[2].data == Data((0...255).map { UInt8($0) }))
        #expect(loaded[0].attachments[2].mediaType == "image/png")
        #expect(loaded[0].attachments[2].text.isEmpty)
        #expect(loaded[0].attachments[1].data == nil && loaded[0].attachments[1].mediaType == nil)
        #expect(loaded[1].attachments.isEmpty)
        #expect(loaded[2].attachments.map(\.fileName) == ["report.pdf", "b.txt"])
        // What the model is shown is therefore the same before and after storage.
        #expect(loaded.map(\.promptText) == [question, answer, followUp].map(\.promptText))
    }

    @Test(arguments: StoreKind.allCases)
    func aLargeAttachmentReadsBackWhole(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        // Far more than a database page, so the text is spread over many of them.
        let text = (0..<20_000).map { "line \($0): the quick brown fox\n" }.joined()
        let message = ChatMessage(
            role: .user,
            content: "Summarize.",
            attachments: [AttachmentSamples.text("big.log", text)]
        )

        try await harness.store.append(message)

        let loaded = try #require(try await harness.store.messages().first)
        #expect(loaded == message)
        #expect(loaded.attachments.first?.text.utf8.count == text.utf8.count)
    }

    @Test(arguments: StoreKind.allCases)
    func replacingAMessageReplacesItsAttachments(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        var message = AttachmentSamples.question()
        let other = ChatMessage(role: .user, content: "Other", attachments: [AttachmentSamples.text("other.txt", "O")])
        try await harness.store.append(message)
        try await harness.store.append(other)

        // One removed, one changed, the order turned round, one added.
        var changed = message.attachments[1]
        changed.text = "Page one, corrected."
        message.attachments = [message.attachments[2], changed, AttachmentSamples.text("new.txt", "N")]
        message.content = "Edited"
        try await harness.store.update(message)
        #expect(try await harness.store.messages() == [message, other])

        // None left.
        message.attachments = []
        try await harness.store.update(message)
        #expect(try await harness.store.messages() == [message, other])
        #expect(try await harness.store.messages().first?.attachments.isEmpty == true)
    }

    @Test(arguments: StoreKind.allCases)
    func removingMessagesRemovesTheirAttachments(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let first = ChatMessage(role: .user, content: "One", attachments: [AttachmentSamples.text("one.txt", "1")])
        let answer = ChatMessage(role: .assistant, content: "Answer")
        let second = AttachmentSamples.question(at: 3)
        for message in [first, answer, second] {
            try await harness.store.append(message)
        }

        try await harness.store.removeMessages(startingAt: answer.id)
        #expect(try await harness.store.messages() == [first])

        // Edit-and-resend: the last message goes, and a new one takes its attachments on.
        // Their identifiers are free again once the old message is gone.
        try await harness.store.removeMessages(startingAt: first.id)
        let resent = ChatMessage(
            role: .user,
            content: "One, reworded",
            attachments: first.attachments + second.attachments
        )
        try await harness.store.append(resent)
        #expect(try await harness.store.messages() == [resent])
    }
}

/// How attachments are held in the database file.
@Suite struct AttachmentDatabaseTests {
    @Test func theTableHasTheDocumentedColumnsAndBelongsToItsMessage() async throws {
        let disk = try await DiskDatabase()

        #expect(
            try RawDatabase.columns(disk.url, table: "message_attachments") == [
                "id", "message_id", "seq", "kind", "file_name", "text", "data", "media_type", "byte_count", "hidden",
            ]
        )
        #expect(try RawDatabase.foreignKeyTargets(disk.url, table: "message_attachments") == ["messages"])
        #expect(
            try RawDatabase.rows(
                disk.url,
                "SELECT \"from\", \"to\", on_delete FROM pragma_foreign_key_list('message_attachments')"
            ) == [["message_id", "id", "CASCADE"]]
        )
        // No column could hold where a file was.
        let columns = try RawDatabase.columns(disk.url, table: "message_attachments")
        for word in ["path", "url", "dir", "folder", "bookmark", "location"] {
            #expect(!columns.contains { $0.contains(word) }, "a message_attachments column mentions \(word)")
        }
    }

    @Test func rowsHoldTheDocumentedValues() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let message = ChatMessage(
            role: .user,
            content: "Look",
            attachments: [
                Attachment(kind: .text, fileName: "notes.txt", text: "milk", byteCount: 4),
                Attachment(kind: .pdf, fileName: "report.pdf", text: "Page one.", byteCount: 9000),
                Attachment(
                    kind: .image,
                    fileName: "photo.png",
                    data: Data([0x89, 0x50, 0x4E, 0x47]),
                    mediaType: "image/png",
                    byteCount: 4
                ),
            ]
        )
        try await store.append(ChatMessage(role: .user, content: "No files"))
        try await store.append(message)

        let rows = try RawDatabase.rows(
            disk.url,
            """
            SELECT hex(id), hex(message_id), seq, kind, file_name, text, hex(data), media_type, byte_count,
                   typeof(data), typeof(text)
            FROM message_attachments ORDER BY seq
            """
        )
        let hex: (UUID) -> String = { $0.uuidString.replacingOccurrences(of: "-", with: "") }
        let ids = message.attachments.map { hex($0.id) }
        #expect(
            rows == [
                [ids[0], hex(message.id), "0", "text", "notes.txt", "milk", "", nil, "4", "null", "text"],
                [ids[1], hex(message.id), "1", "pdf", "report.pdf", "Page one.", "", nil, "9000", "null", "text"],
                [ids[2], hex(message.id), "2", "image", "photo.png", "", "89504E47", "image/png", "4", "blob", "text"],
            ]
        )
        // A message's own row says nothing about its attachments.
        #expect(try disk.count("messages") == 2)
    }

    @Test func attachmentsSurviveReopeningTheDatabase() async throws {
        let directory = try TemporaryDirectory()
        let chatID = UUID()
        let question = AttachmentSamples.question()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            try await database.chatLibrary.store(forChatID: chatID).append(question)
        }

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(try await reopened.chatLibrary.store(forChatID: chatID).messages() == [question])
    }

    @Test func twoStoresForTheSameChatSeeTheSameAttachments() async throws {
        let database = try AppDatabase.inMemory()
        let chatID = UUID()
        let question = AttachmentSamples.question()
        try await database.chatLibrary.store(forChatID: chatID).append(question)

        #expect(try await database.chatLibrary.store(forChatID: chatID).messages() == [question])
        // Another chat's messages do not pick them up.
        let other = database.chatLibrary.store(forChatID: UUID())
        try await other.append(ChatMessage(role: .user, content: "Unrelated"))
        #expect(try await other.messages().map(\.attachments) == [[]])
    }

    @Test func theSameAttachmentCannotBelongToTwoMessages() async throws {
        let database = try AppDatabase.inMemory()
        let store = database.chatLibrary.store(forChatID: UUID())
        let attachment = AttachmentSamples.text()
        try await store.append(ChatMessage(role: .user, content: "One", attachments: [attachment]))

        // The whole message is refused, not saved without its file.
        await #expect(throws: (any Error).self) {
            try await store.append(ChatMessage(role: .user, content: "Two", attachments: [attachment]))
        }
        #expect(try await store.messages().map(\.content) == ["One"])
    }

    @Test func aKindThisVersionDoesNotKnowFailsToLoadAndTheChatCanStillBeDeleted() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        try await store.append(ChatMessage(role: .user, content: "Look", attachments: [AttachmentSamples.text()]))
        try RawDatabase.execute(disk.url, "UPDATE message_attachments SET kind = 'hologram'")

        // A chat is never shown with attachments other than the ones that were saved.
        await #expect(throws: (any Error).self) { try await store.messages() }

        try await disk.database.chatLibrary.deleteChat(chatID)
        #expect(try disk.count("message_attachments") == 0)
        #expect(try await store.messages().isEmpty)
    }

    @Test func searchDoesNotLookInsideAttachments() async throws {
        let database = try AppDatabase.inMemory()
        let chatID = UUID()
        let store = database.chatLibrary.store(forChatID: chatID)
        try await store.updateChat(Chat(id: chatID, title: "Shopping"))
        try await store.append(
            ChatMessage(
                role: .user,
                content: "What should I buy for the picnic?",
                attachments: [
                    AttachmentSamples.text("groceries-list.txt", "sourdough and marmalade"),
                    AttachmentSamples.image("orchard.png"),
                ]
            )
        )

        // Not the text of an attachment, not its name, not its kind or media type.
        for query in ["sourdough", "marmalade", "groceries", "list.txt", "orchard", "image/png", "pdf"] {
            #expect(try await database.chatLibrary.summaries(matching: query).isEmpty, "\(query)")
        }
        // What was typed alongside is message text and is searched.
        #expect(try await database.chatLibrary.summaries(matching: "picnic").map(\.id) == [chatID])
        #expect(try await database.chatLibrary.summaries(matching: "shopping").map(\.id) == [chatID])
    }

    @Test func aChatWhoseOnlyMessageIsAnAttachmentIsListed() async throws {
        let database = try AppDatabase.inMemory()
        let chatID = UUID()
        let store = database.chatLibrary.store(forChatID: chatID)
        try await store.append(ChatMessage(role: .user, content: "", attachments: [AttachmentSamples.pdf()]))

        #expect(try await database.chatLibrary.summaries(matching: "").map(\.id) == [chatID])
        #expect(try await database.chatLibrary.summaries(matching: "Page").isEmpty)
    }

    @Test func deletingAChatDeletesItsAttachmentsAndNoOthers() async throws {
        let disk = try await DiskDatabase()
        let doomed = UUID()
        let kept = UUID()
        try await disk.database.chatLibrary.store(forChatID: doomed).append(AttachmentSamples.question())
        let survivor = ChatMessage(role: .user, content: "Keep", attachments: [AttachmentSamples.text("keep.txt", "K")])
        try await disk.database.chatLibrary.store(forChatID: kept).append(survivor)
        #expect(try disk.count("message_attachments") == 5)

        try await disk.database.chatLibrary.deleteChat(doomed)

        #expect(try disk.count("message_attachments") == 1)
        #expect(try await disk.database.chatLibrary.store(forChatID: kept).messages() == [survivor])

        // Deleting analytics leaves attachments alone; the other two commands remove them.
        try await disk.database.eraser.deleteAllAnalytics()
        #expect(try disk.count("message_attachments") == 1)
        try await disk.database.eraser.deleteAllChats()
        #expect(try disk.count("message_attachments") == 0)
    }

    /// A chat left with no messages is removed when the database is next opened. Its
    /// attachments went with its messages, so nothing is left to point at it.
    @Test func noAttachmentOutlivesItsMessage() async throws {
        let directory = try TemporaryDirectory()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            let store = database.chatLibrary.store(forChatID: UUID())
            let question = AttachmentSamples.question()
            try await store.append(question)
            try await store.removeMessages(startingAt: question.id)
            #expect(try RawDatabase.count(directory.databaseURL, table: "message_attachments") == 0)
            #expect(try RawDatabase.count(directory.databaseURL, table: "chats") == 1)
        }
        _ = try await AppDatabase.open(at: directory.databaseURL)

        #expect(try RawDatabase.count(directory.databaseURL, table: "chats") == 0)
        #expect(
            try RawDatabase.rows(
                directory.databaseURL,
                "SELECT COUNT(*) FROM message_attachments WHERE message_id NOT IN (SELECT id FROM messages)"
            ) == [["0"]]
        )
    }
}

/// Deleted attachments must be gone from the bytes on disk, not merely from query results.
@Suite struct DeletedAttachmentTests {
    /// Distinctive text in every part of an attachment that holds any.
    private static let markers = [
        "ATTACH-NAME-Q7L3", "HEAD-OF-ATTACH-BODY-Q7L3", "ATTACH-BODY-Q7L3", "ATTACH-PDFNAME-Q7L3",
        "ATTACH-PDFTEXT-Q7L3",
        "ATTACH-IMAGENAME-Q7L3", "ATTACH-BYTES-Q7L3", "ATTACH-MEDIATYPE-Q7L3", "ATTACH-TYPED-Q7L3",
    ]

    /// A text far larger than a database page: the start of it is stored with its row and
    /// the rest on pages of its own. The marker is on every line, so it is found whole
    /// wherever the page boundaries fall.
    private static func longText(_ tag: String = "ATTACH-BODY-Q7L3") -> String {
        "HEAD-OF-\(tag)\n" + (0..<4_000).map { "\(tag) line \($0) lorem ipsum dolor sit amet\n" }.joined()
    }

    private static func attachments() -> [Attachment] {
        [
            Attachment(kind: .text, fileName: "ATTACH-NAME-Q7L3.log", text: longText(), byteCount: 1),
            Attachment(kind: .pdf, fileName: "ATTACH-PDFNAME-Q7L3.pdf", text: "ATTACH-PDFTEXT-Q7L3", byteCount: 2),
            Attachment(
                kind: .image,
                fileName: "ATTACH-IMAGENAME-Q7L3.png",
                data: Data(String(repeating: "ATTACH-BYTES-Q7L3 ", count: 2_000).utf8),
                mediaType: "image/ATTACH-MEDIATYPE-Q7L3",
                byteCount: 3
            ),
        ]
    }

    private static func question() -> ChatMessage {
        ChatMessage(role: .user, content: "ATTACH-TYPED-Q7L3", attachments: attachments())
    }

    @Test(arguments: DeletedTextTests.Deletion.allCases)
    func deletedChatsLeaveNoAttachmentInTheDatabaseOrItsSideFiles(deletion: DeletedTextTests.Deletion) async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        for _ in 0..<3 {
            try await store.append(Self.question())
            try await store.append(ChatMessage(role: .assistant, content: "An answer"))
        }
        let survivor = ChatMessage(
            role: .user,
            content: "Keep",
            attachments: [
                Attachment(kind: .text, fileName: "SURVIVOR-NAME-B2X8.txt", text: "SURVIVOR-TEXT-B2X8", byteCount: 1)
            ]
        )
        try await disk.database.chatLibrary.store(forChatID: UUID()).append(survivor)
        // The scan can see attachments: before deleting, every marker is in the file.
        for marker in Self.markers + ["SURVIVOR-NAME-B2X8", "SURVIVOR-TEXT-B2X8"] {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }
        #expect(try disk.count("message_attachments") == 10)
        let sizeBefore = try disk.directory.databaseFileSize()

        switch deletion {
        case .deleteChat: try await disk.database.chatLibrary.deleteChat(chatID)
        case .deleteAllChats: try await disk.database.eraser.deleteAllChats()
        case .deleteEverything: try await disk.database.eraser.deleteEverything()
        }

        for marker in Self.markers + ["Q7L3"] {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try disk.directory.databaseFileSize() < sizeBefore / 4)
        #expect(try disk.count("message_attachments") == (deletion == .deleteChat ? 1 : 0))
        for marker in ["SURVIVOR-NAME-B2X8", "SURVIVOR-TEXT-B2X8"] {
            let survivors = try disk.directory.filesContaining(marker)
            #expect(survivors == (deletion == .deleteChat ? ["localagent.sqlite"] : []), "\(marker)")
        }
    }

    /// Regenerate, edit-and-resend and replacing a message remove rows without compacting.
    /// The attachments must still be overwritten in the file straight away.
    @Test func removedAndReplacedAttachmentsAreOverwrittenWithoutWaitingForCompaction() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        // Three messages with the same marked attachments: one will be replaced, one cut
        // off with what follows it (edit-and-resend), and one sits under a regenerate.
        var replaced = Self.question()
        let kept = ChatMessage(
            role: .user,
            content: "KEPT-TYPED-M4C9",
            attachments: [
                Attachment(
                    kind: .text,
                    fileName: "KEPT-NAME-M4C9.txt",
                    text: Self.longText("KEPT-BODY-M4C9"),
                    byteCount: 1
                )
            ]
        )
        let answer = ChatMessage(role: .assistant, content: "REGENERATED-AWAY-M4C9")
        let edited = Self.question()
        for message in [replaced, kept, answer, edited] {
            try await store.append(message)
        }
        let afterEdit = ChatMessage(role: .assistant, content: "An answer to the edited message")
        try await store.append(afterEdit)
        for marker in Self.markers + ["KEPT-NAME-M4C9", "KEPT-BODY-M4C9", "REGENERATED-AWAY-M4C9"] {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }
        let sizeBefore = try disk.directory.databaseFileSize()

        // Edit-and-resend: the message and everything after it go; a new one arrives.
        try await store.removeMessages(startingAt: edited.id)
        let resent = ChatMessage(
            role: .user,
            content: "Reworded",
            attachments: [AttachmentSamples.text("plain.txt", "P")]
        )
        try await store.append(resent)
        // Replacing a message: its attachments are replaced with it.
        replaced.content = "Replaced"
        replaced.attachments = [AttachmentSamples.text("other.txt", "O")]
        try await store.update(replaced)

        for marker in Self.markers + ["Q7L3"] {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        // Nothing was compacted: the file is as large as it was, with the old text zeroed.
        #expect(try disk.directory.databaseFileSize() == sizeBefore)
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])

        // Regenerate: the answer goes, and the message it answered keeps its attachment.
        try await store.removeMessages(startingAt: answer.id)
        #expect(try disk.directory.filesContaining("REGENERATED-AWAY-M4C9").isEmpty)
        for marker in ["KEPT-TYPED-M4C9", "KEPT-NAME-M4C9", "KEPT-BODY-M4C9", "HEAD-OF-KEPT-BODY-M4C9"] {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }
        #expect(try await store.messages() == [replaced, kept])
        #expect(try disk.count("message_attachments") == 2)
    }
}

/// Where a file was is not something storage is ever told, in either mode.
@Suite struct AttachmentPrivacyTests {
    /// A real file in a folder whose name is a marker, read the way the app's reader hands
    /// it over: the name and the text, and nothing else.
    private func attachment(inFolderNamed folder: String, file: String, text: String) throws -> (Attachment, String) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "\(folder)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: file, directoryHint: .notDirectory)
        try Data(text.utf8).write(to: url)
        let read = try String(contentsOf: url, encoding: .utf8)
        let attachment = Attachment(
            kind: .text,
            fileName: url.lastPathComponent,
            text: read,
            byteCount: read.utf8.count
        )
        return (attachment, url.path(percentEncoded: false))
    }

    @Test func anAnonymousExchangeWithAnAttachmentLeavesNothingOnDisk() async throws {
        let disk = try await DiskDatabase()
        // A persisted chat with an attachment in the same database, so the baseline is not
        // an empty file and the byte scan is shown to find attachments that are stored.
        let (control, controlPath) = try attachment(
            inFolderNamed: "CONTROL-FOLDER-V5H2",
            file: "CONTROL-NAME-V5H2.txt",
            text: "CONTROL-TEXT-V5H2"
        )
        let persisted = disk.database.chatLibrary.store(forChatID: UUID())
        try await persisted.append(ChatMessage(role: .user, content: "CONTROL-TYPED-V5H2", attachments: [control]))
        for marker in ["CONTROL-NAME-V5H2", "CONTROL-TEXT-V5H2", "CONTROL-TYPED-V5H2"] {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }
        // A persisted chat keeps the name and the text. It does not keep where the file was.
        #expect(controlPath.contains("CONTROL-FOLDER-V5H2"))
        #expect(try disk.directory.filesContaining("CONTROL-FOLDER-V5H2").isEmpty)
        #expect(try disk.directory.filesContaining(controlPath).isEmpty)
        let before = try ["chats", "messages", "message_attachments", "generations"].map(disk.count)
        #expect(before == [1, 1, 1, 0])

        // The anonymous exchange: a text file, a PDF's text and an image's bytes attached,
        // an answer, and then every way the store is written to.
        let (file, path) = try attachment(
            inFolderNamed: "ANON-FOLDER-J8P5",
            file: "ANON-NAME-J8P5.txt",
            text: "ANON-TEXT-J8P5 " + String(repeating: "private notes ", count: 2_000)
        )
        // The response's metrics say that the prompt had one image. A count is all a row
        // may say about an attachment.
        let record = sampleRecord(anonymous: true, images: 1)
        let store = InMemoryChatStore(chat: Chat(title: "ANON-TITLE-J8P5"))
        var question = ChatMessage(
            role: .user,
            content: "ANON-QUESTION-J8P5",
            attachments: [
                file,
                Attachment(kind: .pdf, fileName: "ANON-PDFNAME-J8P5.pdf", text: "ANON-PDFTEXT-J8P5", byteCount: 7),
                Attachment(
                    kind: .image,
                    fileName: "ANON-IMAGENAME-J8P5.png",
                    data: Data("ANON-BYTES-J8P5".utf8),
                    mediaType: "image/ANON-MEDIATYPE-J8P5",
                    byteCount: 15
                ),
            ]
        )
        try await store.append(question)
        let answer = ChatMessage(
            role: .assistant,
            content: "ANON-ANSWER-J8P5",
            generationID: record.id,
            metrics: record.metrics
        )
        try await store.append(answer)
        question.attachments.removeLast()
        question.attachments[1].text = "ANON-REPLACED-J8P5"
        try await store.update(question)
        try await store.removeMessages(startingAt: answer.id)
        try await store.append(answer)
        // The one thing allowed to reach disk.
        try await disk.database.metrics.record(record)

        // The in-memory store holds all of it, exactly as given.
        #expect(await store.messages() == [question, answer])
        #expect(store.privacyMode == .anonymous)

        // No new rows anywhere but the one metrics row.
        let after = try ["chats", "messages", "message_attachments", "generations"].map(disk.count)
        #expect(after == [1, 1, 1, 1])
        // That row is the documented values and nothing else: of the attachments it holds
        // the number of images, as a whole number.
        try await GenerationsTable.expectOnly([record], in: disk)
        #expect(
            try RawDatabase.rows(
                disk.url,
                "SELECT tools_offered, tool_calls, tool_calls_rejected, images, origin FROM generations"
            ) == [["0", "0", "0", "1", "window"]]
        )
        // Neither the attachment's text, its name, nor where the file was is in the bytes of
        // the database or of any file beside it.
        let markers = [
            "ANON-FOLDER-J8P5", "ANON-NAME-J8P5", "ANON-TEXT-J8P5", "ANON-TITLE-J8P5", "ANON-QUESTION-J8P5",
            "ANON-PDFNAME-J8P5", "ANON-PDFTEXT-J8P5", "ANON-IMAGENAME-J8P5", "ANON-BYTES-J8P5", "ANON-MEDIATYPE-J8P5",
            "ANON-ANSWER-J8P5", "ANON-REPLACED-J8P5", "J8P5", "private notes", path,
        ]
        for marker in markers {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try disk.directory.filesContaining("CONTROL-TEXT-V5H2") == ["localagent.sqlite"])
    }
}
