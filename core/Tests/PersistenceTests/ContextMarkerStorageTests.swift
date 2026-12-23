import AppCore
import Foundation
import Persistence
import SQLite3
import Testing

/// Where a chat's history was trimmed to fit the context window is part of the chat's
/// stored state, so the marker in the transcript is still there after a relaunch.
/// See docs/spec/privacy-and-storage.md.
@Suite struct ContextMarkerStorageTests {
    /// Runs statements that change a database file, through SQLite's C API.
    static func execute(_ url: URL, _ sql: String) throws {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        var code = sqlite3_open_v2(url.path(percentEncoded: false), &connection, SQLITE_OPEN_READWRITE, nil)
        guard code == SQLITE_OK else { throw RawDatabase.Failure(code: code) }
        code = sqlite3_exec(connection, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw RawDatabase.Failure(code: code) }
    }

    static func hex(_ id: UUID) -> String {
        id.uuidString.replacingOccurrences(of: "-", with: "")
    }

    @Test func aChatHasNoMarkerUntilItIsTrimmed() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())

        try await store.append(ChatMessage(role: .user, content: "Hello"))

        #expect(try await store.chat().contextStartMessageID == nil)
        #expect(try RawDatabase.rows(disk.url, "SELECT context_start_message_id FROM chats") == [[nil]])
    }

    @Test func theMarkerIsSavedWithTheChatAndReadBack() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        let messages = (0..<4).map { ChatMessage(role: $0 % 2 == 0 ? .user : .assistant, content: "m\($0)") }
        for message in messages {
            try await store.append(message)
        }

        var chat = try await store.chat()
        chat.contextStartMessageID = messages[2].id
        try await store.updateChat(chat)

        // Another store for the same chat, as a second window or a relaunch would have.
        #expect(
            try await disk.database.chatLibrary.store(forChatID: chatID).chat().contextStartMessageID == messages[2].id
        )
        // It is stored as the message's id, like every other identifier: 16 bytes, no text.
        #expect(
            try RawDatabase.rows(disk.url, "SELECT hex(context_start_message_id) FROM chats")
                == [[Self.hex(messages[2].id)]]
        )
        // Marking the trim deletes nothing.
        #expect(try await store.messages() == messages)

        // A later trim moves it, and it can be cleared.
        chat.contextStartMessageID = messages[3].id
        try await store.updateChat(chat)
        #expect(try await store.chat().contextStartMessageID == messages[3].id)
        chat.contextStartMessageID = nil
        try await store.updateChat(chat)
        #expect(try RawDatabase.rows(disk.url, "SELECT context_start_message_id FROM chats") == [[nil]])
    }

    @Test func theMarkerSurvivesClosingAndReopeningTheDatabase() async throws {
        let directory = try TemporaryDirectory()
        let chatID = UUID()
        let question = ChatMessage(role: .user, content: "Still here?")
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            let store = database.chatLibrary.store(forChatID: chatID)
            // Set before the chat has a row: the first append saves it with everything else.
            try await store.updateChat(Chat(id: chatID, contextStartMessageID: question.id))
            try await store.append(question)
        }

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(try await reopened.chatLibrary.store(forChatID: chatID).chat().contextStartMessageID == question.id)
    }

    /// Edit-and-resend deletes the message the marker names. The column has no foreign key,
    /// so the deletion goes through and the app moves the marker afterwards.
    @Test func deletingTheMarkedMessageIsNotBlocked() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        let first = ChatMessage(role: .user, content: "First")
        let second = ChatMessage(role: .user, content: "Second")
        try await store.append(first)
        try await store.append(second)
        try await store.updateChat(Chat(id: chatID, contextStartMessageID: second.id))

        try await store.removeMessages(startingAt: second.id)

        #expect(try await store.messages() == [first])
        #expect(try await store.chat().contextStartMessageID == second.id)
        #expect(try RawDatabase.foreignKeyTargets(disk.url, table: "chats").isEmpty)
    }

    /// A database written before the marker existed gains the column, and keeps its chats.
    @Test func aDatabaseFromBeforeTheMarkerIsUpgraded() async throws {
        let directory = try TemporaryDirectory()
        let chatID = UUID()
        let message = ChatMessage(role: .user, content: "From an older version", createdAt: preciseDate(1))
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            let store = database.chatLibrary.store(forChatID: chatID)
            try await store.updateChat(
                Chat(id: chatID, title: "Old chat", createdAt: preciseDate(), updatedAt: preciseDate())
            )
            try await store.append(message)
        }
        // Take the file back to what the first schema version wrote.
        try Self.execute(
            directory.databaseURL,
            """
            ALTER TABLE chats DROP COLUMN context_start_message_id;
            DELETE FROM grdb_migrations WHERE identifier = 'context-trim-marker';
            """
        )
        let before = try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
        #expect(before.contains(["v1"]))
        #expect(!before.contains(["context-trim-marker"]))
        #expect(try !RawDatabase.columns(directory.databaseURL, table: "chats").contains("context_start_message_id"))

        let upgraded = try await AppDatabase.open(at: directory.databaseURL)

        let after = try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
        #expect(after.contains(["context-trim-marker"]))
        #expect(try RawDatabase.columns(directory.databaseURL, table: "chats").contains("context_start_message_id"))
        let store = upgraded.chatLibrary.store(forChatID: chatID)
        let chat = try await store.chat()
        #expect(chat.title == "Old chat")
        #expect(chat.contextStartMessageID == nil)
        #expect(try await store.messages() == [message])
    }

    /// An anonymous chat keeps its marker where it keeps everything else: in memory.
    @Test func anAnonymousChatKeepsItsMarkerInMemory() async throws {
        let store: any ChatStore = InMemoryChatStore(chat: Chat())
        let question = ChatMessage(role: .user, content: "Hello")
        try await store.append(question)

        var marked = try await store.chat()
        marked.contextStartMessageID = question.id
        try await store.updateChat(marked)

        #expect(try await store.chat().contextStartMessageID == question.id)
    }
}
