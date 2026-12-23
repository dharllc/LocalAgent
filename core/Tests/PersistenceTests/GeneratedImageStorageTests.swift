import AppCore
import Foundation
import Persistence
import Testing

/// The image `generate_image` made, in storage: it is kept with the tool message that
/// answers the call, comes back as part of that message's result, is gone from the file
/// when the chat is, and is never written for an anonymous chat. See
/// docs/spec/image-generation.md, "What is kept", and docs/spec/privacy-and-storage.md.
@Suite struct GeneratedImageStorageTests {
    /// A turn in which the model made one image: the question, the call, its result with
    /// the picture, and the answer.
    static func turn(image: Attachment, prompt: String = "PROMPT-TEXT-K7Q2 a red kite") -> [ChatMessage] {
        let call = ToolCall(id: "call-1", name: "generate_image", arguments: ["prompt": .string(prompt)])
        let result = ToolResult(
            callID: "call-1",
            toolName: "generate_image",
            content: "One square image was made.",
            durationMs: 24_500.5,
            attachments: [image]
        )
        return [
            ChatMessage(role: .user, content: "Draw a red kite.", createdAt: preciseDate(1)),
            ChatMessage(role: .assistant, content: "Making it.", createdAt: preciseDate(2), toolCalls: [call]),
            ChatMessage(role: .tool, content: result.content, createdAt: preciseDate(3), toolResult: result),
            ChatMessage(role: .assistant, content: "Here is your kite.", createdAt: preciseDate(4)),
        ]
    }

    @Test(arguments: StoreKind.allCases)
    func theImageReadsBackWithItsResultExactlyAsSaved(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let image = ImageSamples.image("image.png", seed: 21)
        let turn = Self.turn(image: image)
        for message in turn {
            try await harness.store.append(message)
        }

        let loaded = try await harness.store.messages()
        #expect(loaded == turn)
        let result = try #require(loaded[2].toolResult)
        #expect(result.attachments == [image])
        #expect(result.attachments.first?.data == image.data)
        #expect(result.durationMs == 24_500.5)
        // It is the result's, not an attachment of a user's: no model is ever shown it.
        #expect(loaded[2].attachments.isEmpty)
        #expect(loaded.allSatisfy { $0.promptImages.isEmpty })
        // The other tool results hold none.
        #expect(loaded[1].toolResult == nil)
    }

    @Test func aStoredImageIsARowOfItsToolMessageAndNotInTheResultsText() async throws {
        let disk = try await DiskDatabase()
        let image = ImageSamples.image("image.png", seed: 22)
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let turn = Self.turn(image: image)
        for message in turn {
            try await store.append(message)
        }

        for signature in ImageSamples.signatures(of: image) {
            #expect(try disk.directory.filesContaining(bytes: signature) == ["localagent.sqlite"])
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"], "No file beside the database holds the image")
        let rows = try RawDatabase.rows(
            disk.url,
            """
            SELECT m.role, a.kind, a.file_name, a.text, length(a.data), a.media_type
            FROM message_attachments a JOIN messages m ON m.id = a.message_id
            """
        )
        #expect(rows == [["tool", "image", "image.png", "", "300008", "image/png"]])
        // The result's own text column says nothing of the picture.
        let stored = try #require(
            try RawDatabase.rows(disk.url, "SELECT tool_result_json FROM messages WHERE role = 'tool'").first?.first
                ?? nil
        )
        #expect(
            stored
                == #"{"call_id":"call-1","content":"One square image was made.","duration_ms":24500.5,"is_error":false,"#
                + #""tool_name":"generate_image","was_denied":false}"#
        )
        #expect(
            try RawDatabase.columns(disk.url, table: "message_attachments").count == 10,
            "One column was added for generated images: whether one is hidden"
        )
        #expect(try RawDatabase.rows(disk.url, "SELECT hidden FROM message_attachments") == [["0"]])
    }

    /// Hiding an image (docs/spec/image-generation.md, "Hiding an image") is kept with it,
    /// in the tool message's own row of it, and showing it again is kept the same way.
    @Test(arguments: StoreKind.allCases)
    func aHiddenImageReadsBackHiddenAndShownAgainReadsBackShown(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let image = ImageSamples.image("image.png", seed: 27)
        var turn = Self.turn(image: image)
        for message in turn {
            try await harness.store.append(message)
        }

        turn[2].toolResult?.attachments[0].isHidden = true
        try await harness.store.update(turn[2])
        var loaded = try await harness.store.messages()
        #expect(loaded == turn)
        #expect(loaded[2].toolResult?.attachments.map(\.isHidden) == [true])
        // Hidden is not gone: the picture is all still there.
        #expect(loaded[2].toolResult?.attachments.first?.data == image.data)

        turn[2].toolResult?.attachments[0].isHidden = false
        try await harness.store.update(turn[2])
        loaded = try await harness.store.messages()
        #expect(loaded == turn)
        #expect(loaded[2].toolResult?.attachments.map(\.isHidden) == [false])
    }

    @Test func aHiddenImageIsAFlagOnItsRowAndNothingElseChanges() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let image = ImageSamples.image("image.png", seed: 28)
        var turn = Self.turn(image: image)
        for message in turn {
            try await store.append(message)
        }
        let everything = "SELECT id, message_id, seq, kind, file_name, text, hex(data), media_type, byte_count"
        let before = try RawDatabase.rows(disk.url, everything + " FROM message_attachments")
        let resultText = "SELECT tool_result_json FROM messages WHERE role = 'tool'"
        let textBefore = try RawDatabase.rows(disk.url, resultText)

        turn[2].toolResult?.attachments[0].isHidden = true
        try await store.update(turn[2])

        #expect(try RawDatabase.rows(disk.url, "SELECT hidden FROM message_attachments") == [["1"]])
        #expect(try RawDatabase.rows(disk.url, everything + " FROM message_attachments") == before)
        // The result's own text still says nothing of the picture, hidden or not.
        #expect(try RawDatabase.rows(disk.url, resultText) == textBefore)
        #expect(try disk.count("message_attachments") == 1)
    }

    @Test func replacingAToolMessageReplacesItsImage() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let first = ImageSamples.image("image.png", seed: 23)
        var turn = Self.turn(image: first)
        for message in turn {
            try await store.append(message)
        }
        let second = ImageSamples.image("image.png", seed: 24)
        turn[2].toolResult?.attachments = [second]
        try await store.update(turn[2])

        #expect(try await store.messages() == turn)
        #expect(try disk.count("message_attachments") == 1)
        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: first)).isEmpty)
    }

    @Test(arguments: DeletedTextTests.Deletion.allCases)
    func aDeletedChatsGeneratedImageIsInNoFile(deletion: DeletedTextTests.Deletion) async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let image = ImageSamples.image("image.png", seed: 25)
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        for message in Self.turn(image: image) {
            try await store.append(message)
        }
        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: image)) == ["localagent.sqlite"])
        #expect(try disk.directory.filesContaining("PROMPT-TEXT-K7Q2") == ["localagent.sqlite"])

        switch deletion {
        case .deleteChat: try await disk.database.chatLibrary.deleteChat(chatID)
        case .deleteAllChats: try await disk.database.eraser.deleteAllChats()
        case .deleteEverything: try await disk.database.eraser.deleteEverything()
        }

        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: image)).isEmpty)
        #expect(try disk.directory.filesContaining("PROMPT-TEXT-K7Q2").isEmpty)
        #expect(try disk.count("message_attachments") == 0)
    }

    /// Hard rule 3: an anonymous chat's image, like its prompt, is in no file.
    @Test func anAnonymousChatsGeneratedImageIsInNoFile() async throws {
        let disk = try await DiskDatabase()
        let image = ImageSamples.image("image.png", seed: 26)
        let store = InMemoryChatStore(chat: Chat(title: "ANON-TITLE-G4M8"))
        for message in Self.turn(image: image) {
            try await store.append(message)
        }
        #expect(try await store.messages()[2].toolResult?.attachments == [image])
        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: image)).isEmpty)
        #expect(try disk.directory.filesContaining("PROMPT-TEXT-K7Q2").isEmpty)
        #expect(try disk.count("message_attachments") == 0)
        #expect(try disk.count("messages") == 0)
    }
}
