import AppCore
import Foundation
import Persistence
import Testing

/// Which rows each deletion command removes.
@Suite struct DataEraserTests {
    /// Two chats, one of whose answers has metrics, plus an anonymous chat's metrics row.
    /// Beside them one of each kind of setting: a model's settings, a folder's "always
    /// allow", an MCP server, and "always allow" for one of its tools.
    private struct Fixture {
        let disk: DiskDatabase
        let chatID = UUID()
        let answer: ChatMessage
        let record = sampleRecord()
        let server = ServerSamples.awkward()

        init() async throws {
            disk = try await DiskDatabase()
            answer = ChatMessage(
                role: .assistant,
                content: "Answer",
                createdAt: preciseDate(2),
                generationID: record.id
            )
            let store = disk.database.chatLibrary.store(forChatID: chatID)
            try await store.append(ChatMessage(role: .user, content: "Question", createdAt: preciseDate(1)))
            try await store.append(answer)
            try await disk.database.chatLibrary.store(forChatID: UUID()).append(
                ChatMessage(role: .user, content: "Other")
            )
            try await disk.database.metrics.record(record)
            try await disk.database.metrics.record(sampleRecord(anonymous: true))
            try await disk.database.modelSettings.setSettings(
                ModelSettings(generation: GenerationSettingsOverrides(topK: 40), systemPrompt: "Be brief."),
                forKey: "/models|mlx-community/Example-7B-8bit"
            )
            try await disk.database.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: "/work/project")
            try await servers.saveServer(server)
            try await disk.database.toolPermissions.setPermissionMode(
                .alwaysAllow,
                forTool: ServerSamples.tool(server, "search")
            )
        }

        /// The servers file, beside the database, and the store over it.
        var serversFile: URL { disk.url.deletingLastPathComponent().appending(path: "mcp.json") }
        var servers: ServerFileStore {
            ServerFileStore(fileURL: serversFile, permissions: disk.database.toolPermissions)
        }
        /// The deletion commands as the app has them: the database's, and the servers file.
        var eraser: AppDataEraser { AppDataEraser(database: disk.database.eraser, servers: servers) }

        func counts() throws -> [Int] {
            try ["chats", "messages", "generations"].map(disk.count)
        }

        /// The tables that are neither chats nor analytics.
        func settingsCounts() throws -> [Int] {
            try ["model_settings", "folder_permissions", "mcp_tool_permissions"].map(disk.count)
                + [FileManager.default.fileExists(atPath: serversFile.path(percentEncoded: false)) ? 1 : 0]
        }

        /// The settings read through the stores, as the app sees them.
        func settingsAreAllThere() async throws -> Bool {
            let models = try await disk.database.modelSettings.allSettings()
            let folders = try await disk.database.permissions.foldersWithAlwaysAllow()
            let servers = await servers.servers()
            let tools = try await disk.database.toolPermissions.toolsWithAlwaysAllow()
            return models.count == 1 && folders == ["/work/project"] && servers == [server]
                && tools == [ServerSamples.tool(server, "search")]
        }
    }

    @Test func deleteAllChatsRemovesChatsAndMessagesAndKeepsAnalytics() async throws {
        let fixture = try await Fixture()
        #expect(try fixture.counts() == [2, 3, 2])
        #expect(try fixture.settingsCounts() == [1, 1, 1, 1])

        try await fixture.eraser.deleteAllChats()

        #expect(try fixture.counts() == [0, 0, 2])
        #expect(try await fixture.disk.database.chatLibrary.summaries(matching: "").isEmpty)
        #expect(try await fixture.disk.database.metrics.allRecords().count == 2)
        // Settings are not chats: the model's, the folder's, the servers and their tools'.
        #expect(try fixture.settingsCounts() == [1, 1, 1, 1])
        #expect(try await fixture.settingsAreAllThere())
    }

    @Test func deleteAllAnalyticsKeepsChatsWhoseMetricsThenLoadAsNil() async throws {
        let fixture = try await Fixture()
        let store = fixture.disk.database.chatLibrary.store(forChatID: fixture.chatID)
        #expect(try await store.messages().map(\.metrics) == [nil, fixture.record.metrics])

        try await fixture.eraser.deleteAllAnalytics()

        #expect(try fixture.counts() == [2, 3, 0])
        let messages = try await store.messages()
        #expect(messages.map(\.content) == ["Question", "Answer"])
        #expect(messages.map(\.metrics) == [nil, nil])
        // The message still says which generation it came from; the row is just gone.
        #expect(messages[1].generationID == fixture.record.id)
        #expect(try await fixture.disk.database.metrics.medianGenerationSpeeds().isEmpty)
        // Settings are not analytics either.
        #expect(try fixture.settingsCounts() == [1, 1, 1, 1])
        #expect(try await fixture.settingsAreAllThere())
    }

    @Test func deleteEverythingEmptiesEveryTable() async throws {
        let fixture = try await Fixture()

        try await fixture.eraser.deleteEverything()

        #expect(try fixture.counts() == [0, 0, 0])
        #expect(try fixture.settingsCounts() == [0, 0, 0, 0])
        // Every table the schema has, so that one added later cannot be forgotten. Only
        // the list of applied migrations is kept: it says nothing about the user.
        let tables = try RawDatabase.rows(
            fixture.disk.url,
            "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"
        ).map { try #require($0[0]) }
        #expect(tables.count == 9)
        for table in tables where table != "grdb_migrations" {
            #expect(try fixture.disk.count(table) == 0, "\(table)")
        }
        #expect(await fixture.servers.servers().isEmpty)
        #expect(try await fixture.disk.database.toolPermissions.toolsWithAlwaysAllow().isEmpty)
    }

    @Test func deletingFromAnEmptyDatabaseSucceeds() async throws {
        let eraser = try AppDatabase.inMemory().eraser

        try await eraser.deleteAllChats()
        try await eraser.deleteAllAnalytics()
        try await eraser.deleteEverything()
    }
}

/// Deleted text must be gone from the bytes on disk, not merely from query results.
@Suite struct DeletedTextTests {
    enum Deletion: String, CaseIterable, Sendable {
        case deleteChat
        case deleteAllChats
        case deleteEverything
    }

    /// Distinctive text in every conversation-bearing column of `chats` and `messages`.
    private static let chatMarkers = [
        "ERASE-TITLE-K4W9", "ERASE-PROMPT-K4W9", "ERASE-FOLDER-K4W9", "ERASE-MODEL-K4W9", "ERASE-CONTENT-K4W9",
        "ERASE-THINKING-K4W9", "ERASE-ERROR-K4W9", "ERASE-FILLER-K4W9",
    ]

    /// Saves a chat carrying every marker, large enough that deleting it frees whole pages.
    private func saveMarkedChat(in database: AppDatabase) async throws -> UUID {
        let chatID = UUID()
        let store = database.chatLibrary.store(forChatID: chatID)
        try await store.updateChat(
            Chat(
                id: chatID,
                title: "ERASE-TITLE-K4W9",
                modelRef: ModelRef(sourceFolder: "/models", repoID: "org/ERASE-MODEL-K4W9", revision: "r1"),
                systemPrompt: "ERASE-PROMPT-K4W9",
                workingDirectory: "/tmp/ERASE-FOLDER-K4W9"
            )
        )
        try await store.append(
            ChatMessage(
                role: .assistant,
                content: "ERASE-CONTENT-K4W9",
                thinking: "ERASE-THINKING-K4W9",
                status: .interrupted,
                errorDescription: "ERASE-ERROR-K4W9"
            )
        )
        // Each row stays well under a page, so its marker is never split across pages.
        let filler = String(repeating: "lorem ipsum ", count: 50)
        for index in 0..<300 {
            try await store.append(ChatMessage(role: .user, content: "ERASE-FILLER-K4W9 \(index) \(filler)"))
        }
        return chatID
    }

    @Test(arguments: Deletion.allCases)
    func deletedChatsLeaveNoTextInTheDatabaseOrItsSideFiles(deletion: Deletion) async throws {
        let disk = try await DiskDatabase()
        let chatID = try await saveMarkedChat(in: disk.database)
        try await disk.database.chatLibrary.store(forChatID: UUID()).append(
            ChatMessage(role: .user, content: "SURVIVOR-CONTENT-P8L3")
        )
        // The scan can see text: before deleting, every marker is in the database file.
        for marker in Self.chatMarkers + ["SURVIVOR-CONTENT-P8L3"] {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }
        let sizeBefore = try disk.directory.databaseFileSize()

        switch deletion {
        case .deleteChat: try await disk.database.chatLibrary.deleteChat(chatID)
        case .deleteAllChats: try await disk.database.eraser.deleteAllChats()
        case .deleteEverything: try await disk.database.eraser.deleteEverything()
        }

        for marker in Self.chatMarkers {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        // No journal, `-wal` or `-shm` file is left beside the database.
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        // Compacted: the freed pages were dropped from the file, not just zeroed.
        #expect(try disk.directory.databaseFileSize() < sizeBefore / 3)
        // Deleting one chat leaves the others' text alone.
        let survivors = try disk.directory.filesContaining("SURVIVOR-CONTENT-P8L3")
        #expect(survivors == (deletion == .deleteChat ? ["localagent.sqlite"] : []))
    }

    @Test(arguments: [Deletion.deleteAllChats, .deleteEverything])
    func deletedAnalyticsLeaveNoTraceWhenAskedFor(deletion: Deletion) async throws {
        let disk = try await DiskDatabase()
        for index in 0..<200 {
            try await disk.database.metrics.record(sampleRecord(modelRef: "org/ERASE-ANALYTICS-K4W9@\(index)"))
        }
        #expect(try disk.directory.filesContaining("ERASE-ANALYTICS-K4W9") == ["localagent.sqlite"])
        let sizeBefore = try disk.directory.databaseFileSize()

        switch deletion {
        case .deleteAllChats:
            // Not an analytics command: the rows and their bytes stay.
            try await disk.database.eraser.deleteAllChats()
            #expect(try disk.directory.filesContaining("ERASE-ANALYTICS-K4W9") == ["localagent.sqlite"])
            try await disk.database.eraser.deleteAllAnalytics()
        default:
            try await disk.database.eraser.deleteEverything()
        }

        #expect(try disk.directory.filesContaining("ERASE-ANALYTICS-K4W9").isEmpty)
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try disk.directory.databaseFileSize() < sizeBefore)
    }

    /// Regenerate and edit remove or replace rows without compacting. Their old text must
    /// still be overwritten in the file straight away.
    @Test func removedAndReplacedMessagesAreOverwrittenWithoutWaitingForCompaction() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        try await store.append(ChatMessage(role: .user, content: "Question"))
        var answer = ChatMessage(role: .assistant, content: "REPLACED-CONTENT-Z7T1", thinking: "REPLACED-THINKING-Z7T1")
        try await store.append(answer)
        let followUp = ChatMessage(role: .user, content: "REMOVED-CONTENT-Z7T1")
        try await store.append(followUp)
        for marker in ["REPLACED-CONTENT-Z7T1", "REPLACED-THINKING-Z7T1", "REMOVED-CONTENT-Z7T1"] {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }

        try await store.removeMessages(startingAt: followUp.id)
        answer.content = "Regenerated"
        answer.thinking = ""
        try await store.update(answer)

        for marker in ["REPLACED-CONTENT-Z7T1", "REPLACED-THINKING-Z7T1", "REMOVED-CONTENT-Z7T1"] {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try await store.messages().map(\.content) == ["Question", "Regenerated"])
    }

    @Test func aRenamedChatsOldTitleIsOverwritten() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        try await store.updateChat(Chat(id: chatID, title: "OLD-TITLE-M3X5", systemPrompt: "OLD-PROMPT-M3X5"))
        try await store.append(ChatMessage(role: .user, content: "Hello"))
        #expect(try disk.directory.filesContaining("OLD-TITLE-M3X5") == ["localagent.sqlite"])

        try await store.updateChat(Chat(id: chatID, title: "New title"))

        #expect(try disk.directory.filesContaining("OLD-TITLE-M3X5").isEmpty)
        #expect(try disk.directory.filesContaining("OLD-PROMPT-M3X5").isEmpty)
    }
}
