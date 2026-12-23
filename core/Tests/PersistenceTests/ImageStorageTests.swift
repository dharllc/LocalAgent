import AppCore
import Foundation
import Persistence
import Testing

/// Image attachments in storage (M7): the stored copy of an image is binary, far larger than
/// a database page, and must come back byte for byte, be gone from the file when its
/// message is, and never be written for an anonymous chat. See docs/spec/attachments.md,
/// "Images", and docs/spec/privacy-and-storage.md.
enum ImageSamples {
    /// Bytes shaped like a stored image: a PNG's first eight bytes, then `count` bytes that
    /// do not repeat and take every value, zero included. Different seeds share no run.
    static func bytes(seed: UInt64, count: Int = 300_000) -> Data {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 1
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        data.reserveCapacity(count + 8)
        for _ in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            data.append(UInt8(truncatingIfNeeded: state >> 33))
        }
        return data
    }

    static func image(_ name: String, seed: UInt64, count: Int = 300_000) -> Attachment {
        let data = bytes(seed: seed, count: count)
        return Attachment(kind: .image, fileName: name, data: data, mediaType: "image/png", byteCount: data.count)
    }

    /// Runs of an image's bytes from its start, its middle and near its end: found wherever
    /// the database's page boundaries fall, and found nowhere by chance.
    static func signatures(of image: Attachment, length: Int = 64) -> [Data] {
        let data = image.data ?? Data()
        return [16, data.count / 2, data.count - length - 16].map { offset in
            data[(data.startIndex + offset)..<(data.startIndex + offset + length)]
        }
    }
}

extension TemporaryDirectory {
    /// Names of the files whose raw bytes contain `bytes`.
    func filesContaining(bytes: Data) throws -> [String] {
        try fileNames().filter { name in
            try Data(contentsOf: url.appending(path: name, directoryHint: .notDirectory)).range(of: bytes) != nil
        }
    }

    /// Names of the files that contain any of the runs of bytes.
    func filesContaining(anyOf runs: [Data]) throws -> Set<String> {
        try runs.reduce(into: Set<String>()) { $0.formUnion(try filesContaining(bytes: $1)) }
    }
}

@Suite struct ImageStorageTests {
    @Test(arguments: StoreKind.allCases)
    func anImagesBytesReadBackExactlyAsSaved(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let first = ImageSamples.image("chart.png", seed: 1)
        var second = ImageSamples.image("photo \"final\" 🙂.jpg", seed: 2, count: 70_001)
        second.mediaType = "image/jpeg"
        let tiny = Attachment(kind: .image, fileName: "dot.png", data: Data([0]), mediaType: "image/png", byteCount: 1)
        let question = ChatMessage(
            role: .user,
            content: "",
            createdAt: preciseDate(1),
            attachments: [first, AttachmentSamples.text(), second, tiny]
        )
        let answer = ChatMessage(role: .assistant, content: "A chart and a photo.", createdAt: preciseDate(2))
        let again = ChatMessage(role: .user, content: "And this?", createdAt: preciseDate(3), attachments: [first])

        try await harness.store.append(question)
        try await harness.store.append(answer)
        // The same picture attached again is another attachment, with its own identifier.
        var repeated = again
        repeated.attachments[0].id = UUID()
        try await harness.store.append(repeated)

        let loaded = try await harness.store.messages()
        #expect(loaded == [question, answer, repeated])
        let images = loaded[0].attachments.filter { $0.kind == .image }
        #expect(images.map(\.data) == [first.data, second.data, Data([0])])
        #expect(images.map(\.mediaType) == ["image/png", "image/jpeg", "image/png"])
        #expect(images.map(\.byteCount) == [300_008, 70_009, 1])
        #expect(images.map(\.text) == ["", "", ""])
        #expect(loaded[0].promptImages == [first, second, tiny])
        #expect(loaded[0].promptText.isEmpty == false, "The text file's block is still the message's text")
    }

    @Test func aStoredImageIsInTheDatabaseFileAndNowhereBesideIt() async throws {
        let disk = try await DiskDatabase()
        let image = ImageSamples.image("IMAGE-NAME-R6D1.png", seed: 3)
        let store = disk.database.chatLibrary.store(forChatID: UUID())

        try await store.append(ChatMessage(role: .user, content: "Look.", attachments: [image]))

        for signature in ImageSamples.signatures(of: image) {
            #expect(try disk.directory.filesContaining(bytes: signature) == ["localagent.sqlite"])
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"], "No file beside the database holds an image")
        #expect(try disk.count("message_attachments") == 1)
        // The row holds the bytes and their type, and no text.
        let row = try #require(
            try RawDatabase.rows(
                disk.url,
                "SELECT kind, file_name, text, length(data), media_type, byte_count FROM message_attachments"
            ).first
        )
        #expect(row == ["image", "IMAGE-NAME-R6D1.png", "", "300008", "image/png", "300008"])
        #expect(
            try RawDatabase.columns(disk.url, table: "message_attachments").count == 10,
            "No column was added for images: the tenth, `hidden`, is for generated ones"
        )
        #expect(try RawDatabase.rows(disk.url, "SELECT hidden FROM message_attachments") == [["0"]])
    }

    @Test(arguments: DeletedTextTests.Deletion.allCases)
    func aDeletedChatsImageIsInNoFile(deletion: DeletedTextTests.Deletion) async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let image = ImageSamples.image("DELETED-IMAGE-R6D1.png", seed: 4)
        let survivor = ImageSamples.image("SURVIVOR-IMAGE-R6D1.png", seed: 5)
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        try await store.append(ChatMessage(role: .user, content: "Look.", attachments: [image]))
        try await store.append(ChatMessage(role: .assistant, content: "A chart."))
        try await disk.database.chatLibrary.store(forChatID: UUID())
            .append(ChatMessage(role: .user, content: "Keep", attachments: [survivor]))
        // The search can find a stored image.
        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: image)) == ["localagent.sqlite"])
        let sizeBefore = try disk.directory.databaseFileSize()

        switch deletion {
        case .deleteChat: try await disk.database.chatLibrary.deleteChat(chatID)
        case .deleteAllChats: try await disk.database.eraser.deleteAllChats()
        case .deleteEverything: try await disk.database.eraser.deleteEverything()
        }

        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: image)).isEmpty)
        #expect(try disk.directory.filesContaining("DELETED-IMAGE-R6D1").isEmpty)
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try disk.directory.databaseFileSize() < sizeBefore - 250_000, "The file gave the image's room back")
        let kept = try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: survivor))
        #expect(kept == (deletion == .deleteChat ? ["localagent.sqlite"] : []))
    }

    /// Regenerate, edit-and-resend and replacing a message remove rows without compacting.
    /// An image's bytes must still be overwritten in the file straight away.
    @Test func removedAndReplacedImagesAreOverwrittenWithoutWaitingForCompaction() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let replacedImage = ImageSamples.image("replaced.png", seed: 6)
        let keptImage = ImageSamples.image("kept.png", seed: 7)
        let editedImage = ImageSamples.image("edited.png", seed: 8)
        var replaced = ChatMessage(role: .user, content: "One", attachments: [replacedImage])
        let kept = ChatMessage(role: .user, content: "Two", attachments: [keptImage])
        let answer = ChatMessage(role: .assistant, content: "An answer")
        let edited = ChatMessage(role: .user, content: "Three", attachments: [editedImage])
        for message in [replaced, kept, answer, edited, ChatMessage(role: .assistant, content: "Another")] {
            try await store.append(message)
        }
        for image in [replacedImage, keptImage, editedImage] {
            #expect(
                try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: image)) == ["localagent.sqlite"]
            )
        }
        let sizeBefore = try disk.directory.databaseFileSize()

        // Edit-and-resend: the message and what follows it go. The edit keeps its image,
        // which is stored again with the new message, so here the edit takes the image off.
        try await store.removeMessages(startingAt: edited.id)
        try await store.append(ChatMessage(role: .user, content: "Three, in words"))
        // Replacing a message replaces its attachments.
        replaced.attachments = []
        try await store.update(replaced)

        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: editedImage)).isEmpty)
        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: replacedImage)).isEmpty)
        #expect(
            try disk.directory.databaseFileSize() == sizeBefore,
            "Nothing was compacted: the bytes were zeroed in place"
        )
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])

        // Regenerate: the answer goes, and the message it answered keeps its image.
        try await store.removeMessages(startingAt: answer.id)
        #expect(
            try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: keptImage)) == ["localagent.sqlite"]
        )
        #expect(try await store.messages() == [replaced, kept])
        #expect(try disk.count("message_attachments") == 1)
    }

    @Test func anAnonymousExchangeWithAnImageLeavesNothingOnDisk() async throws {
        let disk = try await DiskDatabase()
        // A persisted chat with an image in the same database, so the search is shown to
        // find an image that is stored.
        let control = ImageSamples.image("CONTROL-IMAGE-W2F6.png", seed: 9)
        try await disk.database.chatLibrary.store(forChatID: UUID())
            .append(ChatMessage(role: .user, content: "Control", attachments: [control]))
        #expect(
            try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: control)) == ["localagent.sqlite"]
        )
        let tables = ["chats", "messages", "message_attachments", "generations"]
        #expect(try tables.map(disk.count) == [1, 1, 1, 0])

        // The anonymous exchange, and every way its store is written to.
        let image = ImageSamples.image("ANON-IMAGE-W2F6.png", seed: 10)
        let other = ImageSamples.image("ANON-OTHER-W2F6.jpg", seed: 11)
        let record = sampleRecord(anonymous: true)
        let store = InMemoryChatStore(chat: Chat(title: "ANON-TITLE-W2F6"))
        var question = ChatMessage(role: .user, content: "ANON-QUESTION-W2F6", attachments: [image])
        try await store.append(question)
        let answer = ChatMessage(
            role: .assistant,
            content: "ANON-ANSWER-W2F6",
            generationID: record.id,
            metrics: record.metrics
        )
        try await store.append(answer)
        question.attachments.append(other)
        try await store.update(question)
        try await store.removeMessages(startingAt: answer.id)
        try await store.append(answer)
        // The one thing allowed to reach disk.
        try await disk.database.metrics.record(record)

        #expect(await store.messages() == [question, answer])
        #expect(await store.messages().first?.attachments.map(\.data) == [image.data, other.data])
        #expect(store.privacyMode == .anonymous)

        #expect(try tables.map(disk.count) == [1, 1, 1, 1])
        for anonymous in [image, other] {
            #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: anonymous)).isEmpty)
        }
        for marker in [
            "ANON-IMAGE-W2F6", "ANON-OTHER-W2F6", "ANON-TITLE-W2F6", "ANON-QUESTION-W2F6", "ANON-ANSWER-W2F6",
            "W2F6.jpg",
        ] {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(
            try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: control)) == ["localagent.sqlite"]
        )
    }
}
