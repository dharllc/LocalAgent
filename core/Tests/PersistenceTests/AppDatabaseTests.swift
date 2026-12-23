import AppCore
import Foundation
import Persistence
import Testing

@Suite struct AppDatabaseTests {
    @Test func theDefaultLocationIsInApplicationSupport() {
        let path = AppDatabase.defaultURL.path(percentEncoded: false)

        #expect(path.hasSuffix("/Library/Application Support/LocalAgent/localagent.sqlite"))
        #expect(AppDatabase.defaultURL.isFileURL)
    }

    @Test func openingCreatesTheFileAndItsParentDirectories() async throws {
        let directory = try TemporaryDirectory()
        let url = directory.url.appending(path: "Nested/With Space/localagent.sqlite", directoryHint: .notDirectory)

        _ = try await AppDatabase.open(at: url)

        #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        let migrations = try RawDatabase.rows(url, "SELECT identifier FROM grdb_migrations")
        #expect(migrations.first == ["v1"])
        #expect(migrations.contains(["context-trim-marker"]))
        #expect(migrations.contains(["m2-generation-settings"]))
        #expect(migrations.contains(["m3-message-tools"]))
        #expect(migrations.contains(["m3-folder-permissions"]))
        #expect(migrations.contains(["m5-mcp-tool-permissions"]))
        #expect(migrations.contains(["m5-mcp-tool-permissions"]))
        #expect(migrations.contains(["m5-chat-servers"]))
        #expect(migrations.last == SchemaUpgradeTests.allMigrations.last)
    }

    @Test func theSchemaMatchesTheSpecification() async throws {
        let disk = try await DiskDatabase()

        #expect(
            try RawDatabase.columns(disk.url, table: "chats") == [
                "id", "title", "created_at", "updated_at", "session_type", "model_ref", "system_prompt",
                "settings_json",
                "working_dir",
                "context_start_message_id",
                "system_prompt_off",
                "mcp_servers_json",
            ]
        )
        #expect(
            try RawDatabase.columns(disk.url, table: "messages") == [
                "id", "chat_id", "seq", "role", "content", "thinking", "status", "error_description", "created_at",
                "generation_id",
                "tool_calls_json",
                "tool_result_json",
            ]
        )
        #expect(try RawDatabase.columns(disk.url, table: "folder_permissions") == ["working_dir", "mode"])
        #expect(try RawDatabase.columns(disk.url, table: "model_settings") == ["model_key", "settings_json"])
        #expect(
            try RawDatabase.columns(disk.url, table: "mcp_tool_permissions") == ["server_id", "tool_name", "mode"]
        )
        // The permission's key is the server and the tool together, in a table with no
        // other index.
        #expect(
            try RawDatabase.rows(
                disk.url,
                "SELECT name, pk FROM pragma_table_info('mcp_tool_permissions') ORDER BY cid"
            ) == [["server_id", "1"], ["tool_name", "2"], ["mode", "0"]]
        )
        let created = try #require(
            try RawDatabase.rows(disk.url, "SELECT sql FROM sqlite_master WHERE name = 'mcp_tool_permissions'")
                .first?.first ?? nil
        )
        #expect(created.hasSuffix("WITHOUT ROWID"))
    }

    @Test func enumColumnsHoldTheDocumentedValues() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        try await store.updateChat(Chat(id: chatID, sessionType: .agent))
        try await store.append(ChatMessage(role: .assistant, content: "Stopped", status: .cancelled))

        #expect(try RawDatabase.rows(disk.url, "SELECT session_type FROM chats") == [["agent"]])
        #expect(try RawDatabase.rows(disk.url, "SELECT role, status FROM messages") == [["assistant", "cancelled"]])
    }

    @Test func theDatabaseIsASingleFileAtRestWithARollbackJournal() async throws {
        let disk = try await DiskDatabase()
        try await disk.database.chatLibrary.store(forChatID: UUID()).append(ChatMessage(role: .user, content: "Hello"))
        try await disk.database.metrics.record(sampleRecord())

        #expect(try RawDatabase.rows(disk.url, "PRAGMA journal_mode") == [["delete"]])
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
    }

    @Test func dataSurvivesClosingAndReopening() async throws {
        let directory = try TemporaryDirectory()
        let chatID = UUID()
        let message = ChatMessage(role: .user, content: "Remember me", createdAt: preciseDate(1))
        let record = sampleRecord()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            let store = database.chatLibrary.store(forChatID: chatID)
            try await store.updateChat(
                Chat(id: chatID, title: "Kept", createdAt: preciseDate(), updatedAt: preciseDate())
            )
            try await store.append(message)
            try await database.metrics.record(record)
        }

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try await reopened.chatLibrary.summaries(matching: "") == [
                ChatSummary(id: chatID, title: "Kept", updatedAt: preciseDate(1))
            ]
        )
        #expect(try await reopened.chatLibrary.store(forChatID: chatID).messages() == [message])
        #expect(try await reopened.metrics.allRecords() == [record])
        // Reopening applies no migration a second time.
        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
                == SchemaUpgradeTests.allMigrations
        )
    }

    @Test func aChatLeftWithNoMessagesIsDroppedWhenTheDatabaseIsNextOpened() async throws {
        let directory = try TemporaryDirectory()
        let keptID = UUID()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            let emptiedID = UUID()
            let emptied = database.chatLibrary.store(forChatID: emptiedID)
            try await emptied.updateChat(Chat(id: emptiedID, title: "EMPTIED-TITLE-C6J2"))
            let message = ChatMessage(role: .user, content: "Only message")
            try await emptied.append(message)
            try await emptied.removeMessages(startingAt: message.id)
            try await database.chatLibrary.store(forChatID: keptID).append(ChatMessage(role: .user, content: "Kept"))
            // Still there while the app runs, so the open chat keeps its title and model.
            #expect(try RawDatabase.count(directory.databaseURL, table: "chats") == 2)
            #expect(try directory.filesContaining("EMPTIED-TITLE-C6J2") == ["localagent.sqlite"])
        }

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(try RawDatabase.count(directory.databaseURL, table: "chats") == 1)
        #expect(try directory.filesContaining("EMPTIED-TITLE-C6J2").isEmpty)
        #expect(try await reopened.chatLibrary.summaries(matching: "").map(\.id) == [keptID])
    }

    @Test func openingFailsWhenTheDirectoryCannotBeCreated() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "not-a-directory", directoryHint: .notDirectory)
        try Data("x".utf8).write(to: file)

        await #expect(throws: (any Error).self) {
            _ = try await AppDatabase.open(at: file.appending(path: "localagent.sqlite", directoryHint: .notDirectory))
        }
    }

    @Test func openingFailsOnAFileThatIsNotADatabase() async throws {
        let directory = try TemporaryDirectory()
        let garbage = Data(repeating: 0x5A, count: 8192)
        try garbage.write(to: directory.databaseURL)

        await #expect(throws: (any Error).self) {
            _ = try await AppDatabase.open(at: directory.databaseURL)
        }
        // The file is left as it was, not replaced with a fresh database.
        #expect(try Data(contentsOf: directory.databaseURL) == garbage)
    }

    @Test func inMemoryDatabasesAreIndependent() async throws {
        let first = try AppDatabase.inMemory()
        let second = try AppDatabase.inMemory()

        try await first.chatLibrary.store(forChatID: UUID()).append(ChatMessage(role: .user, content: "Hello"))
        try await first.metrics.record(sampleRecord())

        #expect(try await first.chatLibrary.summaries(matching: "").count == 1)
        #expect(try await second.chatLibrary.summaries(matching: "").isEmpty)
        #expect(try await second.metrics.allRecords().isEmpty)
    }
}
