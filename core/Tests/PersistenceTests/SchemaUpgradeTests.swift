import AppCore
import Foundation
import Persistence
import Testing

/// The migrations of M3 and M5 run on databases that M1, M2 and M6 wrote, with their rows
/// in them. See docs/spec/privacy-and-storage.md, "Database". A database that M3 wrote, and
/// the migration M6 adds, are in `AttachmentSchemaUpgradeTests`. The migration that adds the
/// counts and the origin to `generations`, and the one that lets a generated image be
/// hidden, are tested at the end of this suite.
@Suite struct SchemaUpgradeTests {
    /// In the order they are applied, which is the order they were released in:
    /// `one-agent-session-type` shipped before M5 and M6 did, and M6 was built before M5.
    static let allMigrations = [
        ["v1"], ["context-trim-marker"], ["m2-generation-settings"], ["m3-message-tools"], ["m3-folder-permissions"],
        ["one-agent-session-type"],
        ["m6-message-attachments"], ["m5-mcp-tool-permissions"], ["m5-chat-servers"],
        ["generations-counts-and-origin"], ["tool-runs"], ["hidden-images"],
    ]

    /// The tables that hold what the user saved, which an upgrade must neither lose from
    /// nor add to.
    static let dataTables = [
        "chats", "messages", "generations", "model_settings", "folder_permissions", "message_attachments",
        "mcp_tool_permissions",
    ]

    static func counts(_ url: URL) throws -> [Int] {
        try dataTables.map { try RawDatabase.count(url, table: $0) }
    }

    /// The five columns `generations-counts-and-origin` adds, in order.
    static let countColumns = ["tools_offered", "tool_calls", "tool_calls_rejected", "images", "origin"]

    /// A database as M2 left it: M1's (with its two chats), then what M2's two migrations
    /// did to it statement for statement, then what a user of M2 saved. That is a chat with
    /// "no system prompt", a setting turned off and a context marker; a stopped response
    /// with thinking and metrics; an anonymous response's metrics row; and a model's
    /// settings.
    static let m2Database =
        ChatSettingsStorageTests.m1Database + "\n"
            + """
            ALTER TABLE "chats" ADD COLUMN "context_start_message_id" BLOB;
            INSERT INTO grdb_migrations VALUES ('context-trim-marker');
            CREATE TABLE "model_settings" ("model_key" TEXT PRIMARY KEY NOT NULL, "settings_json" TEXT NOT NULL) \
            WITHOUT ROWID;
            ALTER TABLE "chats" ADD COLUMN "system_prompt_off" BOOLEAN NOT NULL DEFAULT 0;
            INSERT INTO grdb_migrations VALUES ('m2-generation-settings');
            INSERT INTO chats VALUES (x'A0A1A2A3A4A5A6A7A8A9AAABACADAEAF', 'From M2', 700000010.5, 700000012.5, 'chat', \
            '{"sourceFolder":"/models","repoID":"mlx-community/Example-7B-8bit","revision":"abc123"}', 'Kept for later', \
            '{"maxTokens":null,"temperature":0.7}', NULL, x'B0B1B2B3B4B5B6B7B8B9BABBBCBDBEBF', 1);
            INSERT INTO messages VALUES (x'B0B1B2B3B4B5B6B7B8B9BABBBCBDBEBF', x'A0A1A2A3A4A5A6A7A8A9AAABACADAEAF', 0, \
            'user', 'Hello from M2', '', 'complete', NULL, 700000011.5, NULL);
            INSERT INTO messages VALUES (x'C0C1C2C3C4C5C6C7C8C9CACBCCCDCECF', x'A0A1A2A3A4A5A6A7A8A9AAABACADAEAF', 1, \
            'assistant', 'A partial ans', 'The user said hello.', 'cancelled', NULL, 700000012.5, \
            x'D0D1D2D3D4D5D6D7D8D9DADBDCDDDEDF');
            INSERT INTO generations VALUES (x'D0D1D2D3D4D5D6D7D8D9DADBDCDDDEDF', 700000012.5, \
            'mlx-community/Example-7B-8bit@abc123', '0.32.3', '8bit', 0, 120, 100, 64, 1234.5, 87.25, 60.5, 1600.125, \
            330.5, 40.0, 9876543210, 'cancelled', 8192, '0.1.0');
            INSERT INTO generations VALUES (x'E0E1E2E3E4E5E6E7E8E9EAEBECEDEEEF', 700000013.5, \
            'mlx-community/Example-7B-8bit@abc123', '0.32.3', '8bit', 1, 10, 0, 5, NULL, NULL, NULL, 100.0, NULL, NULL, \
            NULL, 'end', NULL, '0.1.0');
            INSERT INTO model_settings VALUES ('/models|mlx-community/Example-7B-8bit', \
            '{"generation":{"topK":40},"systemPrompt":"MODEL-PROMPT-FROM-M2","systemPromptOff":false}');
            """

    static let m2ChatID = UUID(uuidString: "A0A1A2A3-A4A5-A6A7-A8A9-AAABACADAEAF")!
    static let m2QuestionID = UUID(uuidString: "B0B1B2B3-B4B5-B6B7-B8B9-BABBBCBDBEBF")!
    static let m2AnswerID = UUID(uuidString: "C0C1C2C3-C4C5-C6C7-C8C9-CACBCCCDCECF")!
    static let m2GenerationID = UUID(uuidString: "D0D1D2D3-D4D5-D6D7-D8D9-DADBDCDDDEDF")!

    /// A database as the released app left it (version 0.4.0, the last before attachments
    /// and MCP servers): M3's, which has a tool chat with a call and its result in the form
    /// M3 wrote them and its folder's "always allow", then what the migration that made the
    /// two tool types one did to it, statement for statement. This is what the owner's own
    /// database is.
    static let releasedDatabase =
        AttachmentSchemaUpgradeTests.m3Database + "\n"
            + """
            UPDATE chats SET session_type = 'agent' WHERE session_type IN ('chat_with_tools', 'coding_agent');
            INSERT INTO grdb_migrations VALUES ('one-agent-session-type');
            """

    /// The migrations a database has, in the order they were applied to it.
    static func appliedMigrations(_ url: URL) throws -> [[String?]] {
        try RawDatabase.rows(url, "SELECT identifier FROM grdb_migrations ORDER BY rowid")
    }

    /// A database as M6 left it, which is the schema before M5: the released one, then
    /// what M6's migration did to it statement for statement, then what a user of M6
    /// saved: a further question in the tool chat, with a file attached.
    static let m6Database =
        releasedDatabase + "\n"
            + """
            CREATE TABLE "message_attachments" ("id" BLOB PRIMARY KEY NOT NULL, "message_id" BLOB NOT NULL \
            REFERENCES "messages"("id") ON DELETE CASCADE, "seq" INTEGER NOT NULL, "kind" TEXT NOT NULL, \
            "file_name" TEXT NOT NULL, "text" TEXT NOT NULL, "data" BLOB, "media_type" TEXT, \
            "byte_count" INTEGER NOT NULL, UNIQUE ("message_id", "seq"));
            INSERT INTO grdb_migrations VALUES ('m6-message-attachments');
            INSERT INTO messages VALUES (x'E6E6E6E6E6E6E6E6E6E6E6E6E6E6E6E6', x'A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3', 3, \
            'user', 'And this file?', '', 'complete', NULL, 700000024.5, NULL, NULL, NULL);
            INSERT INTO message_attachments VALUES (x'F6F6F6F6F6F6F6F6F6F6F6F6F6F6F6F6', \
            x'E6E6E6E6E6E6E6E6E6E6E6E6E6E6E6E6', 0, 'text', 'notes.txt', 'remember the milk', NULL, NULL, 17);
            UPDATE chats SET updated_at = 700000024.5 WHERE id = x'A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3A3';
            """

    /// The question M6 saved in the tool chat, after the three messages M3 saved.
    static let m6Question = ChatMessage(
        id: UUID(uuidString: "E6E6E6E6-E6E6-E6E6-E6E6-E6E6E6E6E6E6")!,
        role: .user,
        content: "And this file?",
        createdAt: Date(timeIntervalSinceReferenceDate: 700_000_024.5),
        attachments: [
            Attachment(
                id: UUID(uuidString: "F6F6F6F6-F6F6-F6F6-F6F6-F6F6F6F6F6F6")!,
                kind: .text,
                fileName: "notes.txt",
                text: "remember the milk",
                byteCount: 17
            )
        ]
    )

    /// M5's parts work on an upgraded file: a server, a tool's "always allow", a chat's
    /// choice of servers, and a call that says which server's tool it was for.
    private func expectTheServerPartsWork(in database: AppDatabase, chatID: UUID) async throws {
        let server = ServerSamples.awkward()
        let tool = ServerSamples.tool(server, "search")
        try await database.toolPermissions.setPermissionMode(.alwaysAllow, forTool: tool)
        #expect(try await database.toolPermissions.toolsWithAlwaysAllow() == [tool])

        let store = database.chatLibrary.store(forChatID: chatID)
        var chat = try await store.chat()
        #expect(chat.servers == nil)
        chat.servers = [ChatServer(id: server.id, name: server.name)]
        try await store.updateChat(chat)
        #expect(try await store.chat() == chat)

        let before = try await store.messages()
        let message = ChatMessage(
            role: .assistant,
            content: "",
            createdAt: preciseDate(9),
            toolCalls: [ToolSamples.serverCall(serverID: server.id)]
        )
        try await store.append(message)
        #expect(try await store.messages() == before + [message])
    }

    @Test func aDatabaseFromM2IsUpgradedAndEverythingInItReadsAsBefore() async throws {
        let directory = try TemporaryDirectory()
        try RawDatabase.execute(directory.databaseURL, Self.m2Database)
        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
                == Array(Self.allMigrations.prefix(3))
        )
        #expect(try !RawDatabase.columns(directory.databaseURL, table: "messages").contains("tool_calls_json"))
        #expect(try RawDatabase.count(directory.databaseURL, table: "messages") == 4)

        let database = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations") == Self.allMigrations
        )
        // No row was lost or added by the upgrade.
        #expect(try Self.counts(directory.databaseURL) == [3, 4, 2, 1, 0, 0, 0])
        // No chat has had its servers chosen: the new column is empty in every old row.
        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT COUNT(*) FROM chats WHERE mcp_servers_json IS NOT NULL")
                == [["0"]]
        )

        // The chat M2 saved reads exactly as it did.
        let store = database.chatLibrary.store(forChatID: Self.m2ChatID)
        var settings = GenerationSettingsOverrides(temperature: 0.7)
        settings.maxTokens = .off
        let expectedChat = Chat(
            id: Self.m2ChatID,
            title: "From M2",
            createdAt: Date(timeIntervalSinceReferenceDate: 700_000_010.5),
            updatedAt: Date(timeIntervalSinceReferenceDate: 700_000_012.5),
            sessionType: .chat,
            modelRef: ModelRef(sourceFolder: "/models", repoID: "mlx-community/Example-7B-8bit", revision: "abc123"),
            systemPrompt: "Kept for later",
            systemPromptOff: true,
            settings: settings,
            workingDirectory: nil,
            contextStartMessageID: Self.m2QuestionID
        )
        #expect(try await store.chat() == expectedChat)
        #expect(try await store.chat().servers == nil)

        // So do its messages, metrics included, and none of them has tool activity.
        let metrics = GenerationMetrics(
            promptTokens: 120,
            promptTokensCached: 100,
            outputTokens: 64,
            loadMs: 1234.5,
            ttftMs: 87.25,
            promptMs: 60.5,
            generationMs: 1600.125,
            promptTPS: 330.5,
            generationTPS: 40,
            peakMemoryBytes: 9_876_543_210,
            stopReason: .cancelled,
            contextWindow: 8192
        )
        let expectedMessages = [
            ChatMessage(
                id: Self.m2QuestionID,
                role: .user,
                content: "Hello from M2",
                createdAt: Date(timeIntervalSinceReferenceDate: 700_000_011.5)
            ),
            ChatMessage(
                id: Self.m2AnswerID,
                role: .assistant,
                content: "A partial ans",
                thinking: "The user said hello.",
                createdAt: Date(timeIntervalSinceReferenceDate: 700_000_012.5),
                status: .cancelled,
                generationID: Self.m2GenerationID,
                metrics: metrics
            ),
        ]
        let messages = try await store.messages()
        #expect(messages == expectedMessages)
        #expect(messages.allSatisfy { $0.toolCalls.isEmpty && $0.toolResult == nil })
        #expect(
            try RawDatabase.rows(
                directory.databaseURL,
                "SELECT COUNT(*) FROM messages WHERE tool_calls_json IS NOT NULL OR tool_result_json IS NOT NULL"
            ) == [["0"]]
        )

        // The chats M1 saved, the analytics and the model's settings are all still there.
        let m1ChatID = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        #expect(
            try await database.chatLibrary.store(forChatID: m1ChatID).messages().map(\.content) == ["Hello from M1"]
        )
        #expect(try await database.chatLibrary.summaries(matching: "").map(\.title) == ["From M2", "Plain", "From M1"])
        #expect(try await database.chatLibrary.summaries(matching: "hello from m2").map(\.id) == [Self.m2ChatID])
        #expect(try await database.metrics.allRecords().map(\.anonymous) == [false, true])
        #expect(
            try await database.modelSettings.settings(forKey: "/models|mlx-community/Example-7B-8bit")
                == ModelSettings(
                    generation: GenerationSettingsOverrides(topK: 40),
                    systemPrompt: "MODEL-PROMPT-FROM-M2"
                )
        )

        // And M3's parts work on the upgraded file: a tool turn in the old chat, a tool
        // chat of its own, and a folder permission.
        let turn = ToolSamples.turn()
        for message in turn {
            try await store.append(message)
        }
        #expect(try await store.messages() == expectedMessages + turn)
        var asAgent = try await store.chat()
        asAgent.sessionType = .agent
        asAgent.workingDirectory = "/work/project"
        try await store.updateChat(asAgent)
        #expect(try await store.chat() == asAgent)
        try await database.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: "/work/project")
        #expect(try await database.permissions.foldersWithAlwaysAllow() == ["/work/project"])

        // And so do M5's.
        try await expectTheServerPartsWork(in: database, chatID: Self.m2ChatID)
    }

    @Test func aDatabaseFromM1IsUpgradedStraightToTheCurrentSchema() async throws {
        let directory = try TemporaryDirectory()
        try RawDatabase.execute(directory.databaseURL, ChatSettingsStorageTests.m1Database)

        let database = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations") == Self.allMigrations
        )
        #expect(try Self.counts(directory.databaseURL) == [2, 2, 0, 0, 0, 0, 0])
        let chatID = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        let store = database.chatLibrary.store(forChatID: chatID)
        #expect(try await store.chat().servers == nil)
        let messages = try await store.messages()
        #expect(messages.map(\.content) == ["Hello from M1"])
        #expect(messages.allSatisfy { $0.toolCalls.isEmpty && $0.toolResult == nil })
        let turn = ToolSamples.turn()
        for message in turn {
            try await store.append(message)
        }
        #expect(try await store.messages() == messages + turn)
        #expect(try await database.permissions.permissionMode(forWorkingFolder: "/work/project") == .ask)
        try await expectTheServerPartsWork(in: database, chatID: chatID)
    }

    /// The schema before M5 is M6's. What it saved reads exactly as it did: a tool chat
    /// with its calls, its results, a file attached to a question, and its folder's
    /// permission. No call has a server, and no chat's servers have been chosen.
    @Test func aDatabaseFromM6IsUpgradedAndEverythingInItReadsAsBefore() async throws {
        let directory = try TemporaryDirectory()
        try RawDatabase.execute(directory.databaseURL, Self.m6Database)
        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
                == Array(Self.allMigrations.prefix(7))
        )
        #expect(try !RawDatabase.columns(directory.databaseURL, table: "chats").contains("mcp_servers_json"))
        let tables = "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'mcp%' ORDER BY name"
        #expect(try RawDatabase.rows(directory.databaseURL, tables).isEmpty)
        let storedToolText = "SELECT tool_calls_json, tool_result_json FROM messages ORDER BY chat_id, seq"
        let toolTextBefore = try RawDatabase.rows(directory.databaseURL, storedToolText)

        let database = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations") == Self.allMigrations
        )
        #expect(try RawDatabase.rows(directory.databaseURL, tables) == [["mcp_tool_permissions"]])
        // No row was lost or added by the upgrade, and no stored text was rewritten.
        #expect(try Self.counts(directory.databaseURL) == [4, 8, 2, 1, 1, 1, 0])
        #expect(try RawDatabase.rows(directory.databaseURL, storedToolText) == toolTextBefore)
        // The file M6 attached is not hidden: only a generated image can be.
        #expect(try RawDatabase.rows(directory.databaseURL, "SELECT hidden FROM message_attachments") == [["0"]])
        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT COUNT(*) FROM chats WHERE mcp_servers_json IS NOT NULL")
                == [["0"]]
        )

        // The tool chat reads exactly as it did.
        let chatID = AttachmentSchemaUpgradeTests.m3ChatID
        let store = database.chatLibrary.store(forChatID: chatID)
        let expectedChat = Chat(
            id: chatID,
            title: "From M3",
            createdAt: Date(timeIntervalSinceReferenceDate: 700_000_020.5),
            updatedAt: Date(timeIntervalSinceReferenceDate: 700_000_024.5),
            sessionType: .agent,
            workingDirectory: "/work/m3-project",
            servers: nil
        )
        #expect(try await store.chat() == expectedChat)
        #expect(try await store.chat().servers == nil)
        let expectedMessages = AttachmentSchemaUpgradeTests.m3Messages + [Self.m6Question]
        let messages = try await store.messages()
        #expect(messages == expectedMessages)
        #expect(messages[1].toolCalls.map(\.server) == [nil])
        #expect(messages[3].attachments.map(\.fileName) == ["notes.txt"])
        #expect(try await database.permissions.foldersWithAlwaysAllow() == ["/work/m3-project"])

        // What M1 and M2 saved is all still there too.
        #expect(
            try await database.chatLibrary.summaries(matching: "").map(\.title)
                == ["From M3", "From M2", "Plain", "From M1"]
        )
        #expect(try await database.chatLibrary.store(forChatID: Self.m2ChatID).messages().count == 2)
        #expect(try await database.metrics.allRecords().count == 2)
        #expect(try await database.modelSettings.allSettings().count == 1)

        // And M5's parts work on the upgraded file, in the old tool chat.
        try await expectTheServerPartsWork(in: database, chatID: chatID)
        #expect(try await Array(store.messages().prefix(4)) == expectedMessages)
        // The folder's permission and the tool's are separate settings.
        #expect(try await database.permissions.foldersWithAlwaysAllow() == ["/work/m3-project"])
        #expect(try Self.counts(directory.databaseURL) == [4, 9, 2, 1, 1, 1, 1])
    }

    /// An upgraded database ends with the schema a new one starts with, so nothing depends
    /// on which version a user began with.
    @Test(arguments: [
        ChatSettingsStorageTests.m1Database, SchemaUpgradeTests.m2Database, AttachmentSchemaUpgradeTests.m3Database,
        SchemaUpgradeTests.m6Database,
    ])
    func anUpgradedDatabaseHasTheSchemaOfANewOne(older: String) async throws {
        let upgraded = try TemporaryDirectory()
        try RawDatabase.execute(upgraded.databaseURL, older)
        _ = try await AppDatabase.open(at: upgraded.databaseURL)
        let fresh = try await DiskDatabase()

        #expect(try RawDatabase.schema(upgraded.databaseURL) == RawDatabase.schema(fresh.url))
        for table in Self.dataTables {
            #expect(
                try RawDatabase.columns(upgraded.databaseURL, table: table)
                    == RawDatabase.columns(fresh.url, table: table),
                "\(table)"
            )
            #expect(try !RawDatabase.columns(fresh.url, table: table).isEmpty, "\(table)")
        }
    }

    // MARK: The counts and the origin on `generations`

    /// Metrics rows written before the counts existed are kept, and read back with the
    /// documented defaults: 0 for each count and `window` for the origin. For those rows
    /// the values were not measured (docs/spec/analytics.md).
    @Test(arguments: [
        ChatSettingsStorageTests.m1Database, SchemaUpgradeTests.m2Database, AttachmentSchemaUpgradeTests.m3Database,
        SchemaUpgradeTests.m6Database,
    ])
    func oldMetricsRowsReadBackWithZeroCountsAndAWindowAsTheirOrigin(older: String) async throws {
        let directory = try TemporaryDirectory()
        // Every older fixture gets the two rows M2's has, so that M1's is not an empty table.
        let rows = older.contains("INSERT INTO generations") ? "" : Self.m2GenerationRows
        try RawDatabase.execute(directory.databaseURL, older + "\n" + rows)
        let columnsBefore = try RawDatabase.columns(directory.databaseURL, table: "generations")
        #expect(columnsBefore.count == 19)
        #expect(columnsBefore.last == "app_version")
        let before = try RawDatabase.rows(directory.databaseURL, "SELECT * FROM generations ORDER BY created_at")
        #expect(before.count == 2)

        let database = try await AppDatabase.open(at: directory.databaseURL)

        // The five columns are added after the ones that were there, which stay in place.
        let columns = try RawDatabase.columns(directory.databaseURL, table: "generations")
        #expect(columns == columnsBefore + Self.countColumns)
        // Each old row is what it was, followed by the defaults.
        let after = try RawDatabase.rows(directory.databaseURL, "SELECT * FROM generations ORDER BY created_at")
        #expect(after == before.map { $0 + ["0", "0", "0", "0", "window"] })

        // Through the app's own reader: everything measured is as it was, and the new
        // fields are the defaults.
        let records = try await database.metrics.allRecords()
        #expect(records.map(\.id) == [Self.m2GenerationID, Self.m2AnonymousGenerationID])
        #expect(records.map(\.anonymous) == [false, true])
        #expect(
            records.first?.metrics
                == GenerationMetrics(
                    promptTokens: 120,
                    promptTokensCached: 100,
                    outputTokens: 64,
                    loadMs: 1234.5,
                    ttftMs: 87.25,
                    promptMs: 60.5,
                    generationMs: 1600.125,
                    promptTPS: 330.5,
                    generationTPS: 40,
                    peakMemoryBytes: 9_876_543_210,
                    stopReason: .cancelled,
                    contextWindow: 8192,
                    toolsOffered: 0,
                    toolCalls: 0,
                    toolCallsRejected: 0,
                    images: 0,
                    origin: .window
                )
        )
        #expect(records.last?.metrics == GenerationMetrics(promptTokens: 10, outputTokens: 5, generationMs: 100))
        #expect(try await database.metrics.medianGenerationSpeeds() == ["mlx-community/Example-7B-8bit@abc123": 40])

        // A row written now sits beside them with its own values.
        var record = sampleRecord(createdAt: Date(timeIntervalSinceReferenceDate: 700_000_099))
        record.metrics.toolsOffered = 6
        record.metrics.toolCalls = 2
        record.metrics.toolCallsRejected = 1
        record.metrics.images = 3
        record.metrics.origin = .quickAsk
        try await database.metrics.record(record)
        #expect(try await database.metrics.allRecords().last == record)
        #expect(
            try RawDatabase.rows(
                directory.databaseURL,
                "SELECT \(Self.countColumns.joined(separator: ", ")) FROM generations ORDER BY created_at"
            ) == [
                ["0", "0", "0", "0", "window"], ["0", "0", "0", "0", "window"], ["6", "2", "1", "3", "quick_ask"],
            ]
        )
    }

    /// The two metrics rows of the M2 fixture, for a fixture that has none.
    static let m2GenerationRows = """
        INSERT INTO generations VALUES (x'D0D1D2D3D4D5D6D7D8D9DADBDCDDDEDF', 700000012.5, \
        'mlx-community/Example-7B-8bit@abc123', '0.32.3', '8bit', 0, 120, 100, 64, 1234.5, 87.25, 60.5, 1600.125, \
        330.5, 40.0, 9876543210, 'cancelled', 8192, '0.1.0');
        INSERT INTO generations VALUES (x'E0E1E2E3E4E5E6E7E8E9EAEBECEDEEEF', 700000013.5, \
        'mlx-community/Example-7B-8bit@abc123', '0.32.3', '8bit', 1, 10, 0, 5, NULL, NULL, NULL, 100.0, NULL, NULL, \
        NULL, 'end', NULL, '0.1.0');
        """

    static let m2AnonymousGenerationID = UUID(uuidString: "E0E1E2E3-E4E5-E6E7-E8E9-EAEBECEDEEEF")!

    /// The migration adds columns to `generations` and nothing else: no table, no index,
    /// no trigger, and nothing of what M6 left is changed but that one table, `chats`,
    /// which M5's own migration adds a column to, and `message_attachments`, which
    /// `hidden-images` adds one to.
    @Test func theMigrationAddsFiveColumnsAndNothingElse() async throws {
        let directory = try TemporaryDirectory()
        try RawDatabase.execute(directory.databaseURL, Self.m6Database)
        let before = try RawDatabase.schema(directory.databaseURL)
        let columnsBefore = try RawDatabase.columns(directory.databaseURL, table: "generations")

        _ = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations") == Self.allMigrations
        )
        let after = try RawDatabase.schema(directory.databaseURL)
        // Everything that was there is still there, as it was.
        for object in before where !["generations", "chats", "message_attachments"].contains(object[1]) {
            #expect(after.contains(object), "\(object[1] ?? "")")
        }
        #expect(
            try RawDatabase.columns(directory.databaseURL, table: "generations") == columnsBefore + Self.countColumns
        )
        // What is new by name is M5's two tables with their indexes and the `tool_runs`
        // table with its own, and nothing of this migration's: it made no table, no index,
        // no trigger and no view.
        let added = Set(after.compactMap { $0[1] }).subtracting(before.compactMap { $0[1] })
        #expect(added.allSatisfy { $0.contains("mcp_") || $0.contains("tool_runs") }, "\(added)")
        #expect(after.allSatisfy { $0[0] == "table" || $0[0] == "index" })
        let fresh = try await DiskDatabase()
        #expect(after == (try RawDatabase.schema(fresh.url)))
    }

    /// The owner's database was written by the released app: its chats are `chat` and
    /// `agent`, it has the migration that made the tool types one, and none of the tables
    /// and columns that attachments, MCP servers, the tool metrics and hidden images add.
    /// It is upgraded by exactly those six migrations, in order, and everything in it reads
    /// as before.
    @Test func aDatabaseTheReleasedAppWroteIsUpgraded() async throws {
        let directory = try TemporaryDirectory()
        try RawDatabase.execute(directory.databaseURL, Self.releasedDatabase)
        #expect(try Self.appliedMigrations(directory.databaseURL) == Array(Self.allMigrations.prefix(6)))
        let types = "SELECT session_type, working_dir FROM chats ORDER BY session_type, working_dir"
        let typesBefore = try RawDatabase.rows(directory.databaseURL, types)
        #expect(typesBefore.contains(["agent", "/work/m3-project"]))
        #expect(typesBefore.allSatisfy { $0[0] == "chat" || $0[0] == "agent" })
        let rows = ["chats", "messages", "generations", "model_settings", "folder_permissions"]
        let countsBefore = try rows.map { try RawDatabase.count(directory.databaseURL, table: $0) }
        let storedText =
            "SELECT content, thinking, tool_calls_json, tool_result_json FROM messages ORDER BY chat_id, seq"
        let textBefore = try RawDatabase.rows(directory.databaseURL, storedText)
        let metrics = "SELECT * FROM generations ORDER BY created_at"
        let metricsBefore = try RawDatabase.rows(directory.databaseURL, metrics)

        let database = try await AppDatabase.open(at: directory.databaseURL)

        // The six it lacked, in their order, after the six it had.
        #expect(try Self.appliedMigrations(directory.databaseURL) == Self.allMigrations)
        // Nothing lost, nothing added, nothing rewritten; the metrics rows gain the
        // documented defaults in their new columns.
        #expect(try rows.map { try RawDatabase.count(directory.databaseURL, table: $0) } == countsBefore)
        #expect(try RawDatabase.rows(directory.databaseURL, types) == typesBefore)
        #expect(try RawDatabase.rows(directory.databaseURL, storedText) == textBefore)
        #expect(
            try RawDatabase.rows(directory.databaseURL, metrics)
                == metricsBefore.map { $0 + ["0", "0", "0", "0", "window"] }
        )
        for table in ["message_attachments", "mcp_tool_permissions", "tool_runs"] {
            #expect(try RawDatabase.count(directory.databaseURL, table: table) == 0, "\(table)")
        }
        // It ends with exactly the schema of a new database.
        let fresh = try await DiskDatabase()
        #expect(try RawDatabase.schema(directory.databaseURL) == (try RawDatabase.schema(fresh.url)))

        // The agent chat opens as one, with its folder and its tool calls, and takes what
        // the new version adds: an attachment, servers, a tool call's row.
        let summaries = try await database.chatLibrary.summaries(matching: "")
        let agent = try #require(summaries.first { $0.sessionType == .agent })
        let store = database.chatLibrary.store(forChatID: agent.id)
        let chat = try await store.chat()
        #expect(chat.sessionType == .agent)
        #expect(chat.workingDirectory == "/work/m3-project")
        #expect(chat.servers == nil, "its servers have not been chosen")
        let before = try await store.messages()
        #expect(before.contains { !$0.toolCalls.isEmpty })
        #expect(before.allSatisfy { $0.attachments.isEmpty })
        try await store.append(Self.m6Question)
        #expect(try await store.messages() == before + [Self.m6Question])
        try await expectTheServerPartsWork(in: database, chatID: agent.id)
        let run = ToolRunRecord(
            id: UUID(),
            createdAt: preciseDate(11),
            run: ToolRun(kind: .mcp, outcome: .done, durationMs: 12),
            anonymous: false,
            appVersion: "0.5.0"
        )
        try await database.metrics.record(run)
        #expect(try await database.metrics.allToolRuns() == [run])
    }

    /// "Chat with tools" and "coding agent" became one type, "agent". A chat saved as
    /// either opens as an agent chat, and nothing else about it changes.
    @Test func chatsOfTheTwoFormerToolTypesBecomeAgentChats() async throws {
        let directory = try TemporaryDirectory()
        let (plainID, toolsID, agentID) = (UUID(), UUID(), UUID())
        let turn = ToolSamples.turn()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            let plain = database.chatLibrary.store(forChatID: plainID)
            try await plain.updateChat(Chat(id: plainID, title: "Plain"))
            try await plain.append(ChatMessage(role: .user, content: "Hello"))
            let tools = database.chatLibrary.store(forChatID: toolsID)
            try await tools.updateChat(
                Chat(id: toolsID, title: "Tools", sessionType: .agent, workingDirectory: "/work/tools")
            )
            try await tools.append(ChatMessage(role: .user, content: "Look here"))
            let agent = database.chatLibrary.store(forChatID: agentID)
            try await agent.updateChat(
                Chat(id: agentID, title: "Agent", sessionType: .agent, workingDirectory: "/work/agent")
            )
            for message in turn { try await agent.append(message) }
        }
        // As the version before left it: each tool chat under its own type's name, and the
        // migration not run. It changes no table, so the rest of the file is as it was then.
        try RawDatabase.execute(
            directory.databaseURL,
            """
            UPDATE chats SET session_type = 'chat_with_tools' WHERE working_dir = '/work/tools';
            UPDATE chats SET session_type = 'coding_agent' WHERE working_dir = '/work/agent';
            DELETE FROM grdb_migrations WHERE identifier = 'one-agent-session-type';
            """
        )
        let types = "SELECT session_type, working_dir FROM chats WHERE working_dir IS NOT NULL ORDER BY working_dir"
        #expect(
            try RawDatabase.rows(directory.databaseURL, types)
                == [["coding_agent", "/work/agent"], ["chat_with_tools", "/work/tools"]]
        )

        let database = try await AppDatabase.open(at: directory.databaseURL)

        // The one migration the file lacked was run, after the ones it already had. This is
        // also a database this branch wrote before the two tool types became one: it has
        // the later migrations and not this one, and is brought up to date all the same.
        let others = Self.allMigrations.filter { $0 != ["one-agent-session-type"] }
        #expect(try Self.appliedMigrations(directory.databaseURL) == others + [["one-agent-session-type"]])
        #expect(
            try RawDatabase.rows(directory.databaseURL, types) == [
                ["agent", "/work/agent"], ["agent", "/work/tools"],
            ]
        )
        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT session_type FROM chats WHERE working_dir IS NULL")
                == [["chat"]]
        )
        let agent = database.chatLibrary.store(forChatID: agentID)
        #expect(try await agent.chat().sessionType == .agent)
        #expect(try await agent.chat().workingDirectory == "/work/agent")
        #expect(try await agent.chat().title == "Agent")
        #expect(try await agent.messages() == turn)
        let tools = database.chatLibrary.store(forChatID: toolsID)
        #expect(try await tools.chat().sessionType == .agent)
        #expect(try await tools.messages().map(\.content) == ["Look here"])
        #expect(try await database.chatLibrary.store(forChatID: plainID).chat().sessionType == .chat)
        let summaries = try await database.chatLibrary.summaries(matching: "")
        #expect(
            Dictionary(uniqueKeysWithValues: summaries.map { ($0.title, $0.sessionType) }) == [
                "Plain": .chat, "Tools": .agent, "Agent": .agent,
            ]
        )
    }

    /// Opening an up-to-date database again applies nothing a second time.
    @Test func reopeningAppliesNoMigrationTwice() async throws {
        let directory = try TemporaryDirectory()
        let message = ChatMessage(role: .assistant, content: "", toolCalls: [ToolSamples.call()])
        let chatID = UUID()
        let server = ServerSamples.awkward()
        let tool = ServerSamples.tool(server, "search")
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            try await database.chatLibrary.store(forChatID: chatID).append(message)
            try await database.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: "/work/project")
            try await database.toolPermissions.setPermissionMode(.alwaysAllow, forTool: tool)
        }
        let schema = try RawDatabase.schema(directory.databaseURL)

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations") == Self.allMigrations
        )
        #expect(try RawDatabase.schema(directory.databaseURL) == schema)
        #expect(try await reopened.chatLibrary.store(forChatID: chatID).messages() == [message])
        #expect(try await reopened.permissions.foldersWithAlwaysAllow() == ["/work/project"])
        #expect(try await reopened.toolPermissions.toolsWithAlwaysAllow() == [tool])
    }

    /// `hidden-images` adds one column to `message_attachments`, and nothing else. A
    /// generated image saved before it reads as shown, and can then be hidden. The database
    /// as it was before is made from a new one: its row of the image, then the column and
    /// the migration's record taken away again, which leaves the table as M6 made it.
    @Test func theMigrationThatHidesImagesAddsOneColumnAndNothingElse() async throws {
        let directory = try TemporaryDirectory()
        let chatID = UUID()
        let image = ImageSamples.image("image.png", seed: 31)
        let turn = GeneratedImageStorageTests.turn(image: image)
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            for message in turn { try await database.chatLibrary.store(forChatID: chatID).append(message) }
        }
        try RawDatabase.execute(
            directory.databaseURL,
            """
            ALTER TABLE "message_attachments" DROP COLUMN "hidden";
            DELETE FROM grdb_migrations WHERE identifier = 'hidden-images';
            """
        )
        #expect(
            try RawDatabase.rows(
                directory.databaseURL,
                "SELECT sql FROM sqlite_master WHERE name = 'message_attachments'"
            )
                == [
                    [
                        """
                        CREATE TABLE "message_attachments" ("id" BLOB PRIMARY KEY NOT NULL, "message_id" BLOB NOT NULL \
                        REFERENCES "messages"("id") ON DELETE CASCADE, "seq" INTEGER NOT NULL, "kind" TEXT NOT NULL, \
                        "file_name" TEXT NOT NULL, "text" TEXT NOT NULL, "data" BLOB, "media_type" TEXT, \
                        "byte_count" INTEGER NOT NULL, UNIQUE ("message_id", "seq"))
                        """
                    ]
                ],
            "the table as M6 made it"
        )
        let before = try RawDatabase.schema(directory.databaseURL)
        let columnsBefore = try RawDatabase.columns(directory.databaseURL, table: "message_attachments")

        let database = try await AppDatabase.open(at: directory.databaseURL)

        #expect(try Self.appliedMigrations(directory.databaseURL) == Self.allMigrations)
        #expect(
            try RawDatabase.columns(directory.databaseURL, table: "message_attachments") == columnsBefore + ["hidden"]
        )
        let after = try RawDatabase.schema(directory.databaseURL)
        for object in before where object[1] != "message_attachments" {
            #expect(after.contains(object), "\(object[1] ?? "")")
        }
        #expect(after.count == before.count, "no table, index or trigger was added")
        let fresh = try await DiskDatabase()
        #expect(after == (try RawDatabase.schema(fresh.url)))

        // The image saved before reads as shown, and can be hidden on the upgraded file.
        let store = database.chatLibrary.store(forChatID: chatID)
        #expect(try await store.messages() == turn)
        var hidden = turn[2]
        hidden.toolResult?.attachments[0].isHidden = true
        try await store.update(hidden)
        #expect(try await store.messages()[2].toolResult?.attachments.map(\.isHidden) == [true])
    }
}
