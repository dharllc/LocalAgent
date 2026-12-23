import AppCore
import Foundation
import Persistence
import SQLite3
import Testing

/// The `model_settings` table: what the user saved for each model.
@Suite struct ModelSettingsStoreTests {
    static let key = ModelRef(sourceFolder: "/models/hub", repoID: "mlx-community/Example-7B-8bit", revision: "r1")
        .settingsKey
    static let otherKey = "/models/hub|org/Other's \"Model\" 3B"

    /// Settings that use every kind of value a layer can hold.
    static var sample: ModelSettings {
        var settings = ModelSettings(
            generation: GenerationSettingsOverrides(temperature: 0.3, maxTokens: 1024, seed: .max),
            systemPrompt: "MODEL-PROMPT-V2K7 answer briefly"
        )
        settings.generation.repetitionPenalty = .off
        return settings
    }

    @Test func nothingIsSavedToBeginWith() async throws {
        let store = try AppDatabase.inMemory().modelSettings

        #expect(try await store.settings(forKey: Self.key) == nil)
        #expect(try await store.allSettings().isEmpty)
    }

    @Test func settingsRoundTripAndAreKeptPerKey() async throws {
        let store = try AppDatabase.inMemory().modelSettings
        let other = ModelSettings(systemPromptOff: true)

        try await store.setSettings(Self.sample, forKey: Self.key)
        try await store.setSettings(other, forKey: Self.otherKey)

        #expect(try await store.settings(forKey: Self.key) == Self.sample)
        #expect(try await store.settings(forKey: Self.otherKey) == other)
        #expect(try await store.settings(forKey: "/models/hub|org/Unknown") == nil)
        #expect(try await store.allSettings() == [Self.key: Self.sample, Self.otherKey: other])
    }

    @Test func savingAgainReplacesWhatWasThere() async throws {
        let store = try AppDatabase.inMemory().modelSettings
        try await store.setSettings(Self.sample, forKey: Self.key)

        let replacement = ModelSettings(generation: GenerationSettingsOverrides(topP: 0.8))
        try await store.setSettings(replacement, forKey: Self.key)

        #expect(try await store.allSettings() == [Self.key: replacement])
    }

    /// Settings that set nothing are not worth a row: the model simply has none.
    @Test func savingEmptySettingsRemovesTheEntry() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.modelSettings
        try await store.setSettings(Self.sample, forKey: Self.key)
        #expect(try disk.count("model_settings") == 1)

        try await store.setSettings(ModelSettings(), forKey: Self.key)

        #expect(try disk.count("model_settings") == 0)
        #expect(try await store.settings(forKey: Self.key) == nil)

        // Saving nothing for a model that had nothing is fine too.
        try await store.setSettings(ModelSettings(systemPrompt: "  "), forKey: Self.otherKey)
        #expect(try disk.count("model_settings") == 0)
    }

    @Test func removingDeletesOneEntryAndIsHarmlessWhenThereIsNone() async throws {
        let store = try AppDatabase.inMemory().modelSettings
        try await store.setSettings(Self.sample, forKey: Self.key)
        try await store.setSettings(Self.sample, forKey: Self.otherKey)

        try await store.removeSettings(forKey: Self.key)
        try await store.removeSettings(forKey: Self.key)
        try await store.removeSettings(forKey: "never saved")

        #expect(try await store.allSettings() == [Self.otherKey: Self.sample])
    }

    /// The row is the key and one JSON column. "Off" is `null`; what inherits is left out.
    @Test func theRowHoldsTheSettingsKeyAndTheSettingsAsJSON() async throws {
        let disk = try await DiskDatabase()
        try await disk.database.modelSettings.setSettings(Self.sample, forKey: Self.key)

        #expect(try RawDatabase.columns(disk.url, table: "model_settings") == ["model_key", "settings_json"])
        #expect(try RawDatabase.foreignKeyTargets(disk.url, table: "model_settings").isEmpty)
        let rows = try RawDatabase.rows(disk.url, "SELECT model_key, settings_json FROM model_settings")
        #expect(rows.count == 1)
        #expect(rows.first?.first == Self.key)

        let json = try #require(rows.first?.last ?? nil)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["systemPrompt"] as? String == Self.sample.systemPrompt)
        #expect(object["systemPromptOff"] as? Bool == false)
        let generation = try #require(object["generation"] as? [String: Any])
        #expect(Set(generation.keys) == ["temperature", "maxTokens", "seed", "repetitionPenalty"])
        #expect(generation["repetitionPenalty"] is NSNull)
        #expect(generation["maxTokens"] as? Int == 1024)
    }

    @Test func settingsSurviveClosingAndReopening() async throws {
        let directory = try TemporaryDirectory()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            try await database.modelSettings.setSettings(Self.sample, forKey: Self.key)
        }

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(try await reopened.modelSettings.allSettings() == [Self.key: Self.sample])
    }

    /// Like a chat's saves, these complete even if the task that asked is cancelled.
    @Test func readsAndWritesCompleteFromACancelledTask() async throws {
        let store = try AppDatabase.inMemory().modelSettings

        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(Task.isCancelled)
            try await store.setSettings(Self.sample, forKey: Self.key)
            try await store.setSettings(Self.sample, forKey: Self.otherKey)
            try await store.removeSettings(forKey: Self.otherKey)
            #expect(try await store.settings(forKey: Self.key) == Self.sample)
            #expect(try await store.allSettings().count == 1)
        }.value

        #expect(try await store.allSettings() == [Self.key: Self.sample])
    }

    /// A model's saved settings are not a chat, so saving them does not refresh the sidebar.
    @Test func savingDoesNotSignalTheChatLibrary() async throws {
        // The subscription ends when the database is released, so what it delivered can
        // then be counted.
        func subscriptionAcrossSettingsWrites() async throws -> AsyncStream<Void> {
            let database = try AppDatabase.inMemory()
            let stream = database.chatLibrary.changes()
            try await database.modelSettings.setSettings(Self.sample, forKey: Self.key)
            try await database.modelSettings.setSettings(ModelSettings(), forKey: Self.otherKey)
            try await database.modelSettings.removeSettings(forKey: Self.key)
            _ = try await database.modelSettings.allSettings()
            return stream
        }

        #expect(await drain(try await subscriptionAcrossSettingsWrites()) == 0)
    }

    // MARK: Deleting

    private func seeded() async throws -> DiskDatabase {
        let disk = try await DiskDatabase()
        try await disk.database.modelSettings.setSettings(Self.sample, forKey: Self.key)
        try await disk.database.chatLibrary.store(forChatID: UUID()).append(ChatMessage(role: .user, content: "Hello"))
        try await disk.database.metrics.record(sampleRecord())
        return disk
    }

    /// Per-model settings are neither chats nor analytics, so those two commands leave them.
    @Test func deletingChatsOrAnalyticsLeavesModelSettingsAlone() async throws {
        let disk = try await seeded()

        try await disk.database.eraser.deleteAllChats()
        #expect(try await disk.database.modelSettings.allSettings() == [Self.key: Self.sample])

        try await disk.database.eraser.deleteAllAnalytics()
        #expect(try await disk.database.modelSettings.allSettings() == [Self.key: Self.sample])
        #expect(try disk.directory.filesContaining("MODEL-PROMPT-V2K7") == ["localagent.sqlite"])
    }

    /// "Delete everything" removes them, and the prompt the user typed is gone from the file.
    @Test func deleteEverythingRemovesModelSettingsFromTheFile() async throws {
        let disk = try await seeded()
        #expect(try disk.directory.filesContaining("MODEL-PROMPT-V2K7") == ["localagent.sqlite"])

        try await disk.database.eraser.deleteEverything()

        #expect(try disk.count("model_settings") == 0)
        #expect(try await disk.database.modelSettings.allSettings().isEmpty)
        #expect(try disk.directory.filesContaining("MODEL-PROMPT-V2K7").isEmpty)
        #expect(try disk.directory.filesContaining("Example-7B-8bit").isEmpty)
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
    }

    /// Removing or replacing a model's settings overwrites the old prompt straight away,
    /// without waiting for a compaction.
    @Test func removedAndReplacedPromptsAreOverwrittenInTheFile() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.modelSettings
        try await store.setSettings(Self.sample, forKey: Self.key)
        try await store.setSettings(ModelSettings(systemPrompt: "OTHER-PROMPT-H3D9"), forKey: Self.otherKey)
        #expect(try disk.directory.filesContaining("MODEL-PROMPT-V2K7") == ["localagent.sqlite"])
        #expect(try disk.directory.filesContaining("OTHER-PROMPT-H3D9") == ["localagent.sqlite"])

        try await store.removeSettings(forKey: Self.key)
        try await store.setSettings(ModelSettings(systemPrompt: "Replaced"), forKey: Self.otherKey)

        #expect(try disk.directory.filesContaining("MODEL-PROMPT-V2K7").isEmpty)
        #expect(try disk.directory.filesContaining("OTHER-PROMPT-H3D9").isEmpty)
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
    }
}

/// What M2's generation settings add to a chat's own row.
@Suite struct ChatSettingsStorageTests {
    /// A chat can turn settings off and say "no system prompt", in every kind of store.
    @Test(arguments: StoreKind.allCases)
    func offSettingsAndNoSystemPromptRoundTrip(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        var chat = Chat(id: harness.chatID, systemPrompt: "Kept for later", systemPromptOff: true)
        chat.settings.maxTokens = .off
        chat.settings.seed = .off
        chat.settings.temperature = 0

        try await harness.store.updateChat(chat)
        #expect(try await harness.store.chat() == chat)

        try await harness.store.append(ChatMessage(role: .user, content: "Hello", createdAt: preciseDate(1)))
        #expect(try await harness.store.chat() == chat)

        chat.systemPromptOff = false
        chat.settings.maxTokens = .value(256)
        chat.settings.seed = .inherit
        try await harness.store.updateChat(chat)
        #expect(try await harness.store.chat() == chat)
    }

    @Test func theChatRowHoldsOffAsNullAndTheFlagAsAColumn() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        var chat = Chat(id: chatID, systemPromptOff: true)
        chat.settings.maxTokens = .off
        try await store.updateChat(chat)
        try await store.append(ChatMessage(role: .user, content: "Hello"))

        let rows = try RawDatabase.rows(disk.url, "SELECT settings_json, system_prompt_off FROM chats")
        #expect(rows == [[#"{"maxTokens":null}"#, "1"]])
    }

    // MARK: Upgrading an M1 database

    /// The schema as M1's only migration left it, with one chat as M1 stored it: settings as
    /// an object of plain numbers, and no `system_prompt_off` column.
    static let m1Database = """
        CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
        INSERT INTO grdb_migrations VALUES ('v1');
        CREATE TABLE "chats" ("id" BLOB PRIMARY KEY NOT NULL, "title" TEXT NOT NULL, "created_at" DOUBLE NOT NULL, \
        "updated_at" DOUBLE NOT NULL, "session_type" TEXT NOT NULL, "model_ref" TEXT, "system_prompt" TEXT NOT NULL, \
        "settings_json" TEXT NOT NULL, "working_dir" TEXT);
        CREATE INDEX "chats_on_updated_at" ON "chats"("updated_at");
        CREATE TABLE "messages" ("id" BLOB PRIMARY KEY NOT NULL, "chat_id" BLOB NOT NULL REFERENCES "chats"("id") \
        ON DELETE CASCADE, "seq" INTEGER NOT NULL, "role" TEXT NOT NULL, "content" TEXT NOT NULL, \
        "thinking" TEXT NOT NULL, "status" TEXT NOT NULL, "error_description" TEXT, "created_at" DOUBLE NOT NULL, \
        "generation_id" BLOB, UNIQUE ("chat_id", "seq"));
        CREATE TABLE "generations" ("id" BLOB PRIMARY KEY NOT NULL, "created_at" DOUBLE NOT NULL, \
        "model_ref" TEXT NOT NULL, "engine_version" TEXT NOT NULL, "quantization" TEXT, "anonymous" BOOLEAN NOT NULL, \
        "prompt_tokens" INTEGER NOT NULL, "prompt_tokens_cached" INTEGER NOT NULL, "output_tokens" INTEGER NOT NULL, \
        "load_ms" DOUBLE, "ttft_ms" DOUBLE, "prompt_ms" DOUBLE, "generation_ms" DOUBLE NOT NULL, "prompt_tps" DOUBLE, \
        "generation_tps" DOUBLE, "peak_memory_bytes" INTEGER, "stop_reason" TEXT NOT NULL, "context_window" INTEGER, \
        "app_version" TEXT NOT NULL);
        CREATE INDEX "generations_on_model_ref" ON "generations"("model_ref");
        CREATE INDEX "generations_on_created_at" ON "generations"("created_at");
        INSERT INTO chats VALUES (x'00112233445566778899AABBCCDDEEFF', 'From M1', 700000000.5, 700000001.5, 'chat', \
        NULL, 'Be brief.', '{"maxTokens":99,"temperature":0.2,"topK":40}', NULL);
        INSERT INTO chats VALUES (x'FFEEDDCCBBAA99887766554433221100', 'Plain', 700000002.5, 700000003.5, 'chat', \
        NULL, '', '{}', NULL);
        INSERT INTO messages VALUES (x'000102030405060708090A0B0C0D0E0F', x'00112233445566778899AABBCCDDEEFF', 0, \
        'user', 'Hello from M1', '', 'complete', NULL, 700000001.5, NULL);
        INSERT INTO messages VALUES (x'101112131415161718191A1B1C1D1E1F', x'FFEEDDCCBBAA99887766554433221100', 0, \
        'user', 'Plain hello', '', 'complete', NULL, 700000003.5, NULL);
        """

    private func execute(_ sql: String, at url: URL) throws {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        var code = sqlite3_open_v2(url.path(percentEncoded: false), &connection, flags, nil)
        guard code == SQLITE_OK else { throw RawDatabase.Failure(code: code) }
        code = sqlite3_exec(connection, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw RawDatabase.Failure(code: code) }
    }

    @Test func aDatabaseFromM1IsUpgradedAndItsChatsReadAsBefore() async throws {
        let directory = try TemporaryDirectory()
        try execute(Self.m1Database, at: directory.databaseURL)
        #expect(try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations") == [["v1"]])

        let database = try await AppDatabase.open(at: directory.databaseURL)

        let migrations = try RawDatabase.rows(directory.databaseURL, "SELECT identifier FROM grdb_migrations")
        #expect(migrations.contains(["v1"]))
        #expect(migrations.contains(["m2-generation-settings"]))

        // The chat M1 saved reads exactly as it did: its numbers set, nothing off.
        let chatID = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        let store = database.chatLibrary.store(forChatID: chatID)
        let chat = try await store.chat()
        #expect(chat.title == "From M1")
        #expect(chat.systemPrompt == "Be brief.")
        #expect(!chat.systemPromptOff)
        #expect(chat.settings == GenerationSettingsOverrides(temperature: 0.2, topK: 40, maxTokens: 99))
        #expect(try await store.messages().map(\.content) == ["Hello from M1"])

        let plainID = try #require(UUID(uuidString: "FFEEDDCC-BBAA-9988-7766-554433221100"))
        let plain = try await database.chatLibrary.store(forChatID: plainID).chat()
        #expect(plain.settings.isEmpty)
        #expect(plain.systemPromptOverride.isInherited)

        // And the new parts work on the upgraded file.
        try await database.modelSettings.setSettings(ModelSettingsStoreTests.sample, forKey: "k")
        #expect(try await database.modelSettings.settings(forKey: "k") == ModelSettingsStoreTests.sample)
        var updated = chat
        updated.systemPromptOff = true
        updated.settings.maxTokens = .off
        try await store.updateChat(updated)
        #expect(try await store.chat() == updated)
    }
}
