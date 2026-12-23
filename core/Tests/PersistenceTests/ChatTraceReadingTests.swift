import AppCore
import Foundation
import Persistence
import Testing

/// What a chat's trace is read from: everything saved about one chat, in one read, with each
/// response's metrics row and none of the bytes of an image or a video.
/// See docs/spec/trace-export.md, "Which chat, and how much of it".
@Suite struct ChatTraceReadingTests {
    /// A saved agent turn: a question with a text file and an image, a call, its result with
    /// a picture the image tool made, and the answer, each response with its metrics row.
    struct SavedTurn {
        let disk: DiskDatabase
        let chatID = UUID()
        let callingID = UUID()
        let answerID = UUID()
        let messages: [ChatMessage]
        let picture: Attachment
        let photo: Attachment

        init() async throws {
            disk = try await DiskDatabase()
            photo = ImageSamples.image("photo.png", seed: 41, count: 4_000)
            picture = Attachment(
                kind: .image,
                fileName: "image.png",
                data: ImageSamples.bytes(seed: 42, count: 5_000),
                mediaType: "image/png",
                byteCount: 5_008,
                isHidden: true
            )
            let notes = Attachment(kind: .text, fileName: "notes.txt", text: "TRACE-NOTES line", byteCount: 16)
            let call = ToolCall(id: "call-1", name: "generate_image", arguments: ["prompt": .string("a kite")])
            let result = ToolResult(
                callID: "call-1",
                toolName: "generate_image",
                content: "One square image was made.",
                durationMs: 812.5,
                attachments: [picture]
            )
            messages = [
                ChatMessage(
                    role: .user,
                    content: "Draw a kite from my notes.",
                    createdAt: preciseDate(1),
                    attachments: [notes, photo]
                ),
                ChatMessage(
                    role: .assistant,
                    content: "Making it.",
                    thinking: "PRIVATE-THINKING",
                    createdAt: preciseDate(2),
                    generationID: callingID,
                    toolCalls: [call]
                ),
                ChatMessage(role: .tool, content: "", createdAt: preciseDate(3), toolResult: result),
                ChatMessage(
                    role: .assistant,
                    content: "Here is your kite.",
                    createdAt: preciseDate(4),
                    generationID: answerID
                ),
            ]
            let store = disk.database.chatLibrary.store(forChatID: chatID)
            var chat = try await store.chat()
            chat.title = "Kite"
            chat.sessionType = .agent
            try await store.updateChat(chat)
            for message in messages {
                try await store.append(message)
            }
            try await disk.database.metrics.record(sampleRecord(id: callingID, toolsOffered: 3, toolCalls: 1))
            try await disk.database.metrics.record(
                sampleRecord(id: answerID, modelRef: "mlx-community/Other-4bit@def456")
            )
        }
    }

    @Test func readsEverythingSavedInOrderWithEachResponsesRow() async throws {
        let saved = try await SavedTurn()

        let source = try #require(try await saved.disk.database.chatLibrary.traceSource(forChatID: saved.chatID))

        #expect(source.chat.id == saved.chatID)
        #expect(source.chat.title == "Kite")
        #expect(source.chat.sessionType == .agent)
        #expect(source.messages.map(\.id) == saved.messages.map(\.id))
        #expect(source.messages.map(\.content) == saved.messages.map(\.content))
        #expect(source.messages[1].thinking == "PRIVATE-THINKING")
        #expect(source.messages[1].toolCalls == saved.messages[1].toolCalls)
        #expect(source.messages[2].toolResult?.durationMs == 812.5)
        // Each response's row, with the model that gave it.
        #expect(source.generations.count == 2)
        #expect(source.generations[saved.callingID]?.modelRef == "mlx-community/Example-7B-8bit@abc123")
        #expect(source.generations[saved.answerID]?.modelRef == "mlx-community/Other-4bit@def456")
        #expect(source.generations[saved.callingID]?.metrics.toolCalls == 1)
        #expect(source.messages[1].metrics == source.generations[saved.callingID]?.metrics)
        #expect(source.messages[3].metrics?.outputTokens == 64)
    }

    @Test func noImageOrVideoBytesAreRead() async throws {
        let saved = try await SavedTurn()

        let source = try #require(try await saved.disk.database.chatLibrary.traceSource(forChatID: saved.chatID))

        let attached = source.messages[0].attachments
        #expect(attached.map(\.fileName) == ["notes.txt", "photo.png"])
        #expect(attached.map(\.kind) == [.text, .image])
        #expect(attached[0].text == "TRACE-NOTES line")
        #expect(attached.allSatisfy { $0.data == nil })
        #expect(attached[1].byteCount == saved.photo.byteCount)
        #expect(attached[1].mediaType == "image/png")
        // The picture the tool made is its result's, described and not read.
        let made = try #require(source.messages[2].toolResult?.attachments)
        #expect(made.map(\.fileName) == ["image.png"])
        #expect(made.first?.data == nil)
        #expect(made.first?.byteCount == 5_008)
        #expect(made.first?.isHidden == true)
        #expect(source.messages[2].attachments.isEmpty)
    }

    @Test func aChatWithNothingSavedHasNoSource() async throws {
        let saved = try await SavedTurn()
        let library = saved.disk.database.chatLibrary

        // Never saved, as an anonymous chat never is.
        #expect(try await library.traceSource(forChatID: UUID()) == nil)
        // Its row is kept while the app runs after every message was removed.
        let store = library.store(forChatID: saved.chatID)
        try await store.removeMessages(startingAt: saved.messages[0].id)
        #expect(try await library.traceSource(forChatID: saved.chatID) == nil)
    }

    @Test func aDeletedChatHasNoSource() async throws {
        let saved = try await SavedTurn()
        let library = saved.disk.database.chatLibrary

        try await library.deleteChat(saved.chatID)

        #expect(try await library.traceSource(forChatID: saved.chatID) == nil)
    }

    @Test func deletedMetricsLeaveTheMessagesAndTheirLinks() async throws {
        let saved = try await SavedTurn()
        try await saved.disk.database.eraser.deleteAllAnalytics()

        let source = try #require(try await saved.disk.database.chatLibrary.traceSource(forChatID: saved.chatID))

        #expect(source.generations.isEmpty)
        #expect(source.messages.count == 4)
        #expect(source.messages[1].generationID == saved.callingID)
        #expect(source.messages[1].metrics == nil)
    }

    @Test func onlyTheChatAskedForIsRead() async throws {
        let saved = try await SavedTurn()
        let library = saved.disk.database.chatLibrary
        let otherID = UUID()
        let other = library.store(forChatID: otherID)
        try await other.append(ChatMessage(role: .user, content: "OTHER-CHAT question", createdAt: preciseDate(5)))
        let otherAnswer = ChatMessage(
            role: .assistant,
            content: "OTHER-CHAT answer",
            createdAt: preciseDate(6),
            generationID: UUID()
        )
        try await other.append(otherAnswer)
        try await saved.disk.database.metrics.record(sampleRecord(id: try #require(otherAnswer.generationID)))
        // An anonymous response's row, which no message points to.
        try await saved.disk.database.metrics.record(sampleRecord(anonymous: true))

        let source = try #require(try await library.traceSource(forChatID: saved.chatID))
        let otherSource = try #require(try await library.traceSource(forChatID: otherID))

        #expect(source.messages.allSatisfy { !$0.content.contains("OTHER-CHAT") })
        #expect(Set(source.generations.keys) == [saved.callingID, saved.answerID])
        #expect(otherSource.messages.map(\.content) == ["OTHER-CHAT question", "OTHER-CHAT answer"])
        #expect(Set(otherSource.generations.keys) == [try #require(otherAnswer.generationID)])
    }

    @Test func toolColumnsThatCannotBeReadFailTheRead() async throws {
        let saved = try await SavedTurn()
        try RawDatabase.execute(
            saved.disk.url,
            "UPDATE messages SET tool_calls_json = 'not json' WHERE tool_calls_json IS NOT NULL"
        )

        await #expect(throws: (any Error).self) {
            _ = try await saved.disk.database.chatLibrary.traceSource(forChatID: saved.chatID)
        }
    }

    @Test func aCancelledReadThrows() async throws {
        let saved = try await SavedTurn()
        let library = saved.disk.database.chatLibrary
        let chatID = saved.chatID

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await library.traceSource(forChatID: chatID)
        }

        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }
}
