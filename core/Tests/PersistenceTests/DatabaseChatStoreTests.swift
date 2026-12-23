import AppCore
import Foundation
import Persistence
import Testing

/// What is specific to the database-backed store: when rows are written, and how
/// metrics are joined in.
@Suite struct DatabaseChatStoreTests {
    @Test func aChatThatIsOpenedAndConfiguredButNeverUsedWritesNothing() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)

        _ = try await store.chat()
        _ = try await store.messages()
        try await store.updateChat(Chat(id: chatID, title: "UNSAVED-TITLE-7Q2", systemPrompt: "UNSAVED-PROMPT-7Q2"))

        #expect(try disk.count("chats") == 0)
        #expect(try disk.count("messages") == 0)
        #expect(try disk.directory.filesContaining("UNSAVED-TITLE-7Q2").isEmpty)
        #expect(try disk.directory.filesContaining("UNSAVED-PROMPT-7Q2").isEmpty)
    }

    @Test func theFirstAppendSavesTheChatAsConfigured() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        let model = ModelRef(sourceFolder: "/models", repoID: "mlx-community/Example-7B-8bit", revision: "abc123")
        let configured = Chat(
            id: chatID,
            title: "Chosen before typing",
            createdAt: preciseDate(),
            updatedAt: preciseDate(),
            modelRef: model
        )
        try await store.updateChat(configured)

        try await store.append(ChatMessage(role: .user, content: "Hello", createdAt: preciseDate(1)))

        #expect(try disk.count("chats") == 1)
        #expect(try disk.count("messages") == 1)
        // A different store for the same chat reads what was saved.
        var expected = configured
        expected.updatedAt = preciseDate(1)
        #expect(try await disk.database.chatLibrary.store(forChatID: chatID).chat() == expected)
        // The model reference is stored as JSON.
        let stored = try RawDatabase.rows(disk.url, "SELECT model_ref, settings_json FROM chats")
        let json = try #require(stored.first?[0])
        #expect(try JSONDecoder().decode(ModelRef.self, from: Data(json.utf8)) == model)
        #expect(stored.first?[1] == "{}")
    }

    @Test func aChatWithNoModelStoresNull() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())

        try await store.append(ChatMessage(role: .user, content: "Hello"))

        #expect(try RawDatabase.rows(disk.url, "SELECT model_ref, working_dir FROM chats") == [[nil, nil]])
    }

    /// `chats.mcp_servers_json` (M5): NULL until the choice is made, then a JSON array of
    /// each server's identifier and name, which is `[]` for "none".
    @Test func theChatsServersAreStoredAsTheDocumentedText() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        var chat = Chat(id: chatID, sessionType: .agent)
        try await store.updateChat(chat)
        try await store.append(ChatMessage(role: .user, content: "Hello"))
        let stored = "SELECT mcp_servers_json FROM chats"
        #expect(try RawDatabase.rows(disk.url, stored) == [[nil]])

        chat = try await store.chat()
        chat.servers = []
        try await store.updateChat(chat)
        #expect(try RawDatabase.rows(disk.url, stored) == [["[]"]])

        let second = try #require(UUID(uuidString: "A0A1A2A3-A4A5-A6A7-A8A9-AAABACADAEAF"))
        let first = try #require(UUID(uuidString: "F0F1F2F3-F4F5-F6F7-F8F9-FAFBFCFDFEFF"))
        chat.servers = [ChatServer(id: first, name: "Notes-X1Z4"), ChatServer(id: second, name: "Files \"local\"")]
        try await store.updateChat(chat)
        #expect(
            try RawDatabase.rows(disk.url, stored) == [
                [
                    #"[{"id":"F0F1F2F3-F4F5-F6F7-F8F9-FAFBFCFDFEFF","name":"Notes-X1Z4"},"#
                        + #"{"id":"A0A1A2A3-A4A5-A6A7-A8A9-AAABACADAEAF","name":"Files \"local\""}]"#
                ]
            ]
        )
        #expect(try await store.chat() == chat)
        #expect(try disk.directory.filesContaining("Notes-X1Z4") == ["localagent.sqlite"])

        chat.servers = nil
        try await store.updateChat(chat)
        #expect(try RawDatabase.rows(disk.url, stored) == [[nil]])
        // The names a chat no longer holds are overwritten in the file at once.
        #expect(try disk.directory.filesContaining("Notes-X1Z4").isEmpty)
    }

    @Test func theChatsServersSurviveClosingAndReopening() async throws {
        let directory = try TemporaryDirectory()
        let chosenID = UUID()
        let noneID = UUID()
        let undecidedID = UUID()
        let servers = [ChatServer(id: UUID(), name: "Notes"), ChatServer(id: UUID(), name: "Files")]
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            for (id, choice) in [(chosenID, servers), (noneID, []), (undecidedID, nil)] {
                let store = database.chatLibrary.store(forChatID: id)
                try await store.updateChat(Chat(id: id, sessionType: .agent, servers: choice))
                try await store.append(ChatMessage(role: .user, content: "Hello"))
            }
        }

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(try await reopened.chatLibrary.store(forChatID: chosenID).chat().servers == servers)
        #expect(try await reopened.chatLibrary.store(forChatID: noneID).chat().servers == [])
        #expect(try await reopened.chatLibrary.store(forChatID: undecidedID).chat().servers == nil)
    }

    @Test func sequenceNumbersFollowAppendOrderAndAreReusedAfterRemoval() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let messages = (0..<3).map { ChatMessage(role: .user, content: "m\($0)") }
        for message in messages {
            try await store.append(message)
        }
        #expect(
            try RawDatabase.rows(disk.url, "SELECT seq, content FROM messages ORDER BY seq") == [
                ["0", "m0"], ["1", "m1"], ["2", "m2"],
            ]
        )

        try await store.removeMessages(startingAt: messages[1].id)
        try await store.append(ChatMessage(role: .user, content: "m3"))

        #expect(
            try RawDatabase.rows(disk.url, "SELECT seq, content FROM messages ORDER BY seq") == [
                ["0", "m0"], ["1", "m3"],
            ]
        )
    }

    @Test func storesForTheSameChatShareItsSavedState() async throws {
        let database = try AppDatabase.inMemory()
        let chatID = UUID()
        let first = database.chatLibrary.store(forChatID: chatID)
        let second = database.chatLibrary.store(forChatID: chatID)
        let message = ChatMessage(role: .user, content: "From the first window", createdAt: preciseDate())
        try await first.append(message)

        var chat = try await second.chat()
        chat.title = "Renamed in the second window"
        try await second.updateChat(chat)

        #expect(try await second.messages() == [message])
        #expect(try await first.chat().title == "Renamed in the second window")
    }

    @Test func aStoreCannotTouchAnotherChatsMessages() async throws {
        let database = try AppDatabase.inMemory()
        let mine = database.chatLibrary.store(forChatID: UUID())
        let theirs = database.chatLibrary.store(forChatID: UUID())
        let myMessage = ChatMessage(role: .user, content: "Mine", createdAt: preciseDate())
        var theirMessage = ChatMessage(role: .user, content: "Theirs", createdAt: preciseDate())
        try await mine.append(myMessage)
        try await theirs.append(theirMessage)

        theirMessage.content = "Overwritten"
        await #expect(throws: ChatStoreError.messageNotFound(theirMessage.id)) {
            try await mine.update(theirMessage)
        }
        await #expect(throws: ChatStoreError.messageNotFound(theirMessage.id)) {
            try await mine.removeMessages(startingAt: theirMessage.id)
        }
        // Message ids are unique across the whole database.
        await #expect(throws: ChatStoreError.duplicateMessage(theirMessage.id)) {
            try await mine.append(theirMessage)
        }

        #expect(try await mine.messages() == [myMessage])
        #expect(try await theirs.messages().map(\.content) == ["Theirs"])
    }

    @Test func metricsAreLoadedFromTheGenerationsTable() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let recorded = sampleRecord()
        let other = sampleRecord(outputTokens: 7, generationTPS: nil)
        try await disk.database.metrics.record(recorded)
        try await disk.database.metrics.record(other)
        let question = ChatMessage(role: .user, content: "Question", createdAt: preciseDate(1))
        let answer = ChatMessage(
            role: .assistant,
            content: "Answer",
            createdAt: preciseDate(2),
            generationID: recorded.id
        )
        // Its generation row was never recorded (or has since been deleted).
        let orphan = ChatMessage(role: .assistant, content: "Orphan", createdAt: preciseDate(3), generationID: UUID())
        for message in [question, answer, orphan] {
            try await store.append(message)
        }

        let loaded = try await store.messages()

        #expect(loaded.map(\.metrics) == [nil, recorded.metrics, nil])
        #expect(loaded.map(\.generationID) == [nil, recorded.id, orphan.generationID])
    }

    @Test func metricsGivenOnAMessageAreNotStoredWithIt() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        var message = ChatMessage(
            role: .assistant,
            content: "Answer",
            createdAt: preciseDate(),
            generationID: UUID(),
            metrics: sampleRecord().metrics
        )

        try await store.append(message)
        try await store.update(message)

        // Nothing was recorded through the metrics recorder, so there is nothing to load.
        message.metrics = nil
        #expect(try await store.messages() == [message])
        #expect(try disk.count("generations") == 0)
        #expect(
            try RawDatabase.columns(disk.url, table: "messages") == [
                "id", "chat_id", "seq", "role", "content", "thinking", "status", "error_description", "created_at",
                "generation_id", "tool_calls_json", "tool_result_json",
            ]
        )
    }

    @Test func aStoreWhoseChatWasDeletedStartsOver() async throws {
        let database = try AppDatabase.inMemory()
        let chatID = UUID()
        let store = database.chatLibrary.store(forChatID: chatID)
        try await store.append(ChatMessage(role: .user, content: "Hello"))
        var chat = try await store.chat()
        chat.title = "Saved title"
        try await store.updateChat(chat)

        try await database.chatLibrary.deleteChat(chatID)

        #expect(try await store.messages().isEmpty)
        #expect(try await store.chat().title.isEmpty)
        #expect(try await store.chat().id == chatID)
    }
}
