import AppCore
import Foundation
import Persistence
import Testing

/// M6's migration (`m6-message-attachments`) runs on databases that M1, M2 and M3 wrote,
/// with their rows in them. See docs/spec/privacy-and-storage.md, "Database".
@Suite struct AttachmentSchemaUpgradeTests {
    /// A database as M3 left it: M2's, then what M3's two migrations did to it statement
    /// for statement, then what a user of M3 saved: a coding-agent chat with its working
    /// folder, a response that called a tool, the tool's result, and a folder set to
    /// "always allow".
    static let m3Database =
        SchemaUpgradeTests.m2Database + "\n"
            + """
            ALTER TABLE "messages" ADD COLUMN "tool_calls_json" TEXT;
            ALTER TABLE "messages" ADD COLUMN "tool_result_json" TEXT;
            INSERT INTO grdb_migrations VALUES ('m3-message-tools');
            CREATE TABLE "folder_permissions" ("working_dir" TEXT PRIMARY KEY NOT NULL, "mode" TEXT NOT NULL) \
            WITHOUT ROWID;
            INSERT INTO grdb_migrations VALUES ('m3-folder-permissions');
            INSERT INTO chats VALUES (x'A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3', 'From M3', 700000020.5, 700000023.5, \
            'coding_agent', NULL, '', '{}', '/work/m3-project', NULL, 0);
            INSERT INTO messages VALUES (x'B3B3B3B3B3B3B3B3B3B3B3B3B3B3B3B3', x'A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3', 0, \
            'user', 'Read the notes', '', 'complete', NULL, 700000021.5, NULL, NULL, NULL);
            INSERT INTO messages VALUES (x'C3C3C3C3C3C3C3C3C3C3C3C3C3C3C3C3', x'A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3', 1, \
            'assistant', 'Let me look.', '', 'complete', NULL, 700000022.5, NULL, \
            '[{"arguments":{"path":{"string":"notes.txt"},"start_line":{"int":3}},"id":"call-1","name":"read_file"}]', \
            NULL);
            INSERT INTO messages VALUES (x'D3D3D3D3D3D3D3D3D3D3D3D3D3D3D3D3', x'A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3', 2, \
            'tool', '', '', 'complete', NULL, 700000023.5, NULL, NULL, \
            '{"call_id":"call-1","content":"third line","is_error":false,"tool_name":"read_file","was_denied":false}');
            INSERT INTO folder_permissions VALUES ('/work/m3-project', 'always_allow');
            """

    static let m3ChatID = UUID(uuidString: "A3A3A3A3-A3A3-A3A3-A3A3-A3A3A3A3A3A3")!

    static let m3Messages = [
        ChatMessage(
            id: UUID(uuidString: "B3B3B3B3-B3B3-B3B3-B3B3-B3B3B3B3B3B3")!,
            role: .user,
            content: "Read the notes",
            createdAt: Date(timeIntervalSinceReferenceDate: 700_000_021.5)
        ),
        ChatMessage(
            id: UUID(uuidString: "C3C3C3C3-C3C3-C3C3-C3C3-C3C3C3C3C3C3")!,
            role: .assistant,
            content: "Let me look.",
            createdAt: Date(timeIntervalSinceReferenceDate: 700_000_022.5),
            toolCalls: [ToolCall(id: "call-1", name: "read_file", arguments: ["path": "notes.txt", "start_line": 3])]
        ),
        ChatMessage(
            id: UUID(uuidString: "D3D3D3D3-D3D3-D3D3-D3D3-D3D3D3D3D3D3")!,
            role: .tool,
            content: "",
            createdAt: Date(timeIntervalSinceReferenceDate: 700_000_023.5),
            toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: "third line")
        ),
    ]

    @Test func aDatabaseFromM3IsUpgradedAndEverythingInItReadsAsBefore() async throws {
        let directory = try TemporaryDirectory()
        try RawDatabase.execute(directory.databaseURL, Self.m3Database)
        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
                == Array(SchemaUpgradeTests.allMigrations.prefix(5))
        )
        #expect(
            try RawDatabase.rows(
                directory.databaseURL,
                "SELECT COUNT(*) FROM sqlite_master WHERE name = 'message_attachments'"
            ) == [["0"]]
        )

        let database = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
                == SchemaUpgradeTests.allMigrations
        )
        // No row was lost or added by the upgrade, and the new table starts empty.
        let tables = [
            "chats", "messages", "generations", "model_settings", "folder_permissions", "message_attachments",
        ]
        let counts = try tables.map { try RawDatabase.count(directory.databaseURL, table: $0) }
        #expect(counts == [4, 7, 2, 1, 1, 0])

        // The tool chat M3 saved reads exactly as it did, and its messages have no attachments.
        let store = database.chatLibrary.store(forChatID: Self.m3ChatID)
        let expectedChat = Chat(
            id: Self.m3ChatID,
            title: "From M3",
            createdAt: Date(timeIntervalSinceReferenceDate: 700_000_020.5),
            updatedAt: Date(timeIntervalSinceReferenceDate: 700_000_023.5),
            sessionType: .agent,
            workingDirectory: "/work/m3-project"
        )
        #expect(try await store.chat() == expectedChat)
        let messages = try await store.messages()
        #expect(messages == Self.m3Messages)
        #expect(messages.allSatisfy { $0.attachments.isEmpty })
        #expect(try await database.permissions.foldersWithAlwaysAllow() == ["/work/m3-project"])

        // What M1 and M2 saved is still there too.
        #expect(
            try await database.chatLibrary.summaries(matching: "").map(\.title)
                == ["From M3", "From M2", "Plain", "From M1"]
        )
        #expect(
            try await database.chatLibrary.store(forChatID: SchemaUpgradeTests.m2ChatID).messages().map(\.content)
                == ["Hello from M2", "A partial ans"]
        )
        #expect(try await database.metrics.allRecords().count == 2)

        // And M6's part works on the upgraded file: a message with attachments in the old
        // chat, removed again with them.
        let question = AttachmentSamples.question(at: 100)
        try await store.append(question)
        #expect(try await store.messages() == Self.m3Messages + [question])
        #expect(try RawDatabase.count(directory.databaseURL, table: "message_attachments") == 4)
        try await store.removeMessages(startingAt: question.id)
        #expect(try await store.messages() == Self.m3Messages)
        #expect(try RawDatabase.count(directory.databaseURL, table: "message_attachments") == 0)
    }

    /// Whichever version a database began with, its old messages read without attachments
    /// and new ones can have them.
    @Test(arguments: [
        ChatSettingsStorageTests.m1Database, SchemaUpgradeTests.m2Database, AttachmentSchemaUpgradeTests.m3Database,
    ])
    func anOlderDatabaseTakesAttachments(older: String) async throws {
        let directory = try TemporaryDirectory()
        try RawDatabase.execute(directory.databaseURL, older)
        let messagesBefore = try RawDatabase.count(directory.databaseURL, table: "messages")

        let database = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
                == SchemaUpgradeTests.allMigrations
        )
        #expect(try RawDatabase.count(directory.databaseURL, table: "messages") == messagesBefore)
        let chatID = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        let store = database.chatLibrary.store(forChatID: chatID)
        let old = try await store.messages()
        #expect(old.map(\.content) == ["Hello from M1"])
        #expect(old.allSatisfy { $0.attachments.isEmpty })

        let question = AttachmentSamples.question(at: 100)
        try await store.append(question)
        #expect(try await store.messages() == old + [question])
    }

    /// An upgraded database ends with the schema a new one starts with.
    @Test func aDatabaseFromM3HasTheSchemaOfANewOneOnceUpgraded() async throws {
        let upgraded = try TemporaryDirectory()
        try RawDatabase.execute(upgraded.databaseURL, Self.m3Database)
        _ = try await AppDatabase.open(at: upgraded.databaseURL)
        let fresh = try await DiskDatabase()

        #expect(try RawDatabase.schema(upgraded.databaseURL) == RawDatabase.schema(fresh.url))
        #expect(
            try RawDatabase.rows(
                fresh.url,
                "SELECT sql FROM sqlite_master WHERE name = 'message_attachments'"
            ) == [
                [
                    """
                    CREATE TABLE "message_attachments" ("id" BLOB PRIMARY KEY NOT NULL, "message_id" BLOB NOT NULL \
                    REFERENCES "messages"("id") ON DELETE CASCADE, "seq" INTEGER NOT NULL, "kind" TEXT NOT NULL, \
                    "file_name" TEXT NOT NULL, "text" TEXT NOT NULL, "data" BLOB, "media_type" TEXT, \
                    "byte_count" INTEGER NOT NULL, "hidden" BOOLEAN NOT NULL DEFAULT 0, UNIQUE ("message_id", "seq"))
                    """
                ]
            ]
        )
    }

    /// Opening an up-to-date database again applies nothing a second time.
    @Test func reopeningKeepsAttachmentsAndAppliesNothingTwice() async throws {
        let directory = try TemporaryDirectory()
        let question = AttachmentSamples.question()
        let chatID = UUID()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            try await database.chatLibrary.store(forChatID: chatID).append(question)
        }
        let schema = try RawDatabase.schema(directory.databaseURL)

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
                == SchemaUpgradeTests.allMigrations
        )
        #expect(try RawDatabase.schema(directory.databaseURL) == schema)
        #expect(try await reopened.chatLibrary.store(forChatID: chatID).messages() == [question])
    }
}
