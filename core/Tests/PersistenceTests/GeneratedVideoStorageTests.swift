import AppCore
import Foundation
import Persistence
import Testing

/// Bytes shaped like a video the video tool made: an MP4's first box, then bytes that do not
/// repeat, as `ImageSamples` makes for a picture.
enum VideoSamples {
    static func video(seed: UInt64, count: Int = 400_000) -> Attachment {
        // An MP4 begins with its `ftyp` box.
        var data = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypiso5".utf8)
        data.append(ImageSamples.bytes(seed: seed, count: count).dropFirst(8))
        return Attachment(
            kind: .video,
            fileName: "video.mp4",
            data: data,
            mediaType: "video/mp4",
            byteCount: data.count
        )
    }
}

/// The video `generate_video` made, in storage: it is kept with the tool message that
/// answers the call, comes back as part of that message's result, is gone from the file
/// when the chat is, and is never written for an anonymous chat. See
/// docs/spec/video-generation.md, "What is kept", and docs/spec/privacy-and-storage.md.
@Suite struct GeneratedVideoStorageTests {
    /// A turn in which the model made one video: the question, the call, its result with
    /// the video, and the answer.
    static func turn(video: Attachment, prompt: String = "PROMPT-TEXT-V8R3 a red kite") -> [ChatMessage] {
        let call = ToolCall(id: "call-1", name: "generate_video", arguments: ["prompt": .string(prompt)])
        let result = ToolResult(
            callID: "call-1",
            toolName: "generate_video",
            content: "One landscape video was made.",
            durationMs: 72_500.5,
            attachments: [video]
        )
        return [
            ChatMessage(role: .user, content: "Make a video of a red kite.", createdAt: preciseDate(1)),
            ChatMessage(role: .assistant, content: "Making it.", createdAt: preciseDate(2), toolCalls: [call]),
            ChatMessage(role: .tool, content: result.content, createdAt: preciseDate(3), toolResult: result),
            ChatMessage(role: .assistant, content: "Here is your kite.", createdAt: preciseDate(4)),
        ]
    }

    @Test(arguments: StoreKind.allCases)
    func theVideoReadsBackWithItsResultExactlyAsSaved(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let video = VideoSamples.video(seed: 31)
        let turn = Self.turn(video: video)
        for message in turn {
            try await harness.store.append(message)
        }

        let loaded = try await harness.store.messages()
        #expect(loaded == turn)
        let result = try #require(loaded[2].toolResult)
        #expect(result.attachments == [video])
        #expect(result.attachments.first?.data == video.data)
        #expect(result.attachments.first?.kind == .video)
        #expect(result.durationMs == 72_500.5)
        // It is the result's, not an attachment of a user's: no model is ever shown it.
        #expect(loaded[2].attachments.isEmpty)
        #expect(loaded.allSatisfy { $0.promptImages.isEmpty })
        #expect(loaded[2].promptText == "One landscape video was made.")
    }

    @Test func aStoredVideoIsARowOfItsToolMessageAndNotInTheResultsText() async throws {
        let disk = try await DiskDatabase()
        let video = VideoSamples.video(seed: 32)
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        for message in Self.turn(video: video) {
            try await store.append(message)
        }

        for signature in ImageSamples.signatures(of: video) {
            #expect(try disk.directory.filesContaining(bytes: signature) == ["localagent.sqlite"])
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"], "No file beside the database holds the video")
        let rows = try RawDatabase.rows(
            disk.url,
            """
            SELECT m.role, a.kind, a.file_name, a.text, length(a.data), a.media_type, a.hidden
            FROM message_attachments a JOIN messages m ON m.id = a.message_id
            """
        )
        #expect(rows == [["tool", "video", "video.mp4", "", "\(video.byteCount)", "video/mp4", "0"]])
        // The result's own text column says nothing of the video.
        let stored = try #require(
            try RawDatabase.rows(disk.url, "SELECT tool_result_json FROM messages WHERE role = 'tool'").first?.first
                ?? nil
        )
        #expect(
            stored
                == #"{"call_id":"call-1","content":"One landscape video was made.","duration_ms":72500.5,"#
                + #""is_error":false,"tool_name":"generate_video","was_denied":false}"#
        )
        // No column was added for videos: a video is an attachment of its tool message.
        #expect(try RawDatabase.columns(disk.url, table: "message_attachments").count == 10)
    }

    /// Hiding a video (docs/spec/video-generation.md, "Hiding a video") is kept with it, in
    /// the tool message's own row of it, as hiding an image is.
    @Test(arguments: StoreKind.allCases)
    func aHiddenVideoReadsBackHiddenAndShownAgainReadsBackShown(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let video = VideoSamples.video(seed: 33)
        var turn = Self.turn(video: video)
        for message in turn {
            try await harness.store.append(message)
        }

        turn[2].toolResult?.attachments[0].isHidden = true
        try await harness.store.update(turn[2])
        var loaded = try await harness.store.messages()
        #expect(loaded == turn)
        #expect(loaded[2].toolResult?.attachments.map(\.isHidden) == [true])
        // Hidden is not gone: the video is all still there.
        #expect(loaded[2].toolResult?.attachments.first?.data == video.data)

        turn[2].toolResult?.attachments[0].isHidden = false
        try await harness.store.update(turn[2])
        loaded = try await harness.store.messages()
        #expect(loaded == turn)
        #expect(loaded[2].toolResult?.attachments.map(\.isHidden) == [false])
    }

    @Test func aHiddenVideoIsAFlagOnItsRowAndNothingElseChanges() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        var turn = Self.turn(video: VideoSamples.video(seed: 34))
        for message in turn {
            try await store.append(message)
        }
        let everything = "SELECT id, message_id, seq, kind, file_name, text, hex(data), media_type, byte_count"
        let before = try RawDatabase.rows(disk.url, everything + " FROM message_attachments")

        turn[2].toolResult?.attachments[0].isHidden = true
        try await store.update(turn[2])

        #expect(try RawDatabase.rows(disk.url, "SELECT hidden FROM message_attachments") == [["1"]])
        #expect(try RawDatabase.rows(disk.url, everything + " FROM message_attachments") == before)
        #expect(try disk.count("message_attachments") == 1)
    }

    @Test func replacingAToolMessageReplacesItsVideo() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let first = VideoSamples.video(seed: 35)
        var turn = Self.turn(video: first)
        for message in turn {
            try await store.append(message)
        }
        let second = VideoSamples.video(seed: 36)
        turn[2].toolResult?.attachments = [second]
        try await store.update(turn[2])

        #expect(try await store.messages() == turn)
        #expect(try disk.count("message_attachments") == 1)
        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: first)).isEmpty)
    }

    @Test(arguments: DeletedTextTests.Deletion.allCases)
    func aDeletedChatsGeneratedVideoIsInNoFile(deletion: DeletedTextTests.Deletion) async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let video = VideoSamples.video(seed: 37)
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        for message in Self.turn(video: video) {
            try await store.append(message)
        }
        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: video)) == ["localagent.sqlite"])
        #expect(try disk.directory.filesContaining("PROMPT-TEXT-V8R3") == ["localagent.sqlite"])

        switch deletion {
        case .deleteChat: try await disk.database.chatLibrary.deleteChat(chatID)
        case .deleteAllChats: try await disk.database.eraser.deleteAllChats()
        case .deleteEverything: try await disk.database.eraser.deleteEverything()
        }

        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: video)).isEmpty)
        #expect(try disk.directory.filesContaining("PROMPT-TEXT-V8R3").isEmpty)
        #expect(try disk.count("message_attachments") == 0)
    }

    /// Hard rule 3: an anonymous chat's video, like its prompt, is in no file.
    @Test func anAnonymousChatsGeneratedVideoIsInNoFile() async throws {
        let disk = try await DiskDatabase()
        let video = VideoSamples.video(seed: 38)
        let store = InMemoryChatStore(chat: Chat(title: "ANON-TITLE-V2Q5"))
        for message in Self.turn(video: video) {
            try await store.append(message)
        }
        #expect(try await store.messages()[2].toolResult?.attachments == [video])
        #expect(try disk.directory.filesContaining(anyOf: ImageSamples.signatures(of: video)).isEmpty)
        #expect(try disk.directory.filesContaining("PROMPT-TEXT-V8R3").isEmpty)
        #expect(try disk.count("message_attachments") == 0)
        #expect(try disk.count("messages") == 0)
    }
}
