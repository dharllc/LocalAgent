import AppCore
import Foundation
import Persistence
import Testing

/// The `folder_permissions` table: "always allow", per working folder.
/// See docs/spec/agent-tools.md, "Managing permissions".
@Suite(.timeLimit(.minutes(1))) struct PermissionStoreTests {
    static let folder = "/Users/someone/Projects/app"
    static let otherFolder = "/Users/someone/Projects/My App (v2)/émoji 🙂"

    @Test func aFolderNobodyHasSetAsks() async throws {
        let permissions = try AppDatabase.inMemory().permissions

        #expect(try await permissions.permissionMode(forWorkingFolder: Self.folder) == .ask)
        #expect(try await permissions.foldersWithAlwaysAllow().isEmpty)
    }

    @Test func alwaysAllowIsSavedPerFolder() async throws {
        let permissions = try AppDatabase.inMemory().permissions

        try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)

        #expect(try await permissions.permissionMode(forWorkingFolder: Self.folder) == .alwaysAllow)
        #expect(try await permissions.permissionMode(forWorkingFolder: Self.otherFolder) == .ask)
        // A folder inside it, its parent, and another spelling are other folders: the
        // tool session resolves the path, and the store compares what it is given.
        for path in [Self.folder + "/Sources", "/Users/someone/Projects", Self.folder + "/", Self.folder.uppercased()] {
            #expect(try await permissions.permissionMode(forWorkingFolder: path) == .ask, "\(path)")
        }

        try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.otherFolder)
        #expect(try await permissions.permissionMode(forWorkingFolder: Self.otherFolder) == .alwaysAllow)
        #expect(try await permissions.foldersWithAlwaysAllow() == [Self.otherFolder, Self.folder])
    }

    /// The store is what a tool session is handed, as the protocol from AppCore.
    @Test func itIsThePermissionStoreAToolSessionUses() async throws {
        let database = try AppDatabase.inMemory()
        let store: any PermissionStore = database.permissions
        let catalog: any PermissionCatalog = database.permissions

        try await store.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)
        #expect(try await store.permissionMode(forWorkingFolder: Self.folder) == .alwaysAllow)
        // The store and the catalog are the same saved settings.
        #expect(try await catalog.foldersWithAlwaysAllow() == [Self.folder])

        try await catalog.revokeAlwaysAllow(forWorkingFolder: Self.folder)
        #expect(try await store.permissionMode(forWorkingFolder: Self.folder) == .ask)
    }

    @Test func theRowHoldsThePathAndTheDocumentedMode() async throws {
        let disk = try await DiskDatabase()

        try await disk.database.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.otherFolder)
        // Saving it again keeps one row.
        try await disk.database.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.otherFolder)

        #expect(
            try RawDatabase.rows(disk.url, "SELECT working_dir, mode FROM folder_permissions")
                == [[Self.otherFolder, "always_allow"]]
        )
        #expect(try RawDatabase.columns(disk.url, table: "folder_permissions") == ["working_dir", "mode"])
        // Nothing ties a permission to a chat, and saving one creates no chat.
        #expect(try RawDatabase.foreignKeyTargets(disk.url, table: "folder_permissions").isEmpty)
        #expect(try disk.count("chats") == 0)
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
    }

    /// "Ask" is the default, so it is stored as no row at all: the table never keeps a
    /// folder the user did not grant, and the path leaves the file when it is revoked.
    @Test func askRemovesTheRowAndThePathFromTheFile() async throws {
        let disk = try await DiskDatabase()
        let permissions = disk.database.permissions
        let revoked = "/work/REVOKED-FOLDER-J4N7"
        let set = "/work/SET-TO-ASK-FOLDER-J4N7"
        let kept = "/work/KEPT-FOLDER-X2C5"

        // Setting "ask" for a folder that has nothing stores nothing.
        try await permissions.setPermissionMode(.ask, forWorkingFolder: "/work/NEVER-GRANTED-J4N7")
        #expect(try disk.count("folder_permissions") == 0)
        #expect(try disk.directory.filesContaining("NEVER-GRANTED-J4N7").isEmpty)

        for folder in [revoked, set, kept] {
            try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: folder)
        }
        for marker in ["REVOKED-FOLDER-J4N7", "SET-TO-ASK-FOLDER-J4N7", "KEPT-FOLDER-X2C5"] {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }

        try await permissions.revokeAlwaysAllow(forWorkingFolder: revoked)
        try await permissions.setPermissionMode(.ask, forWorkingFolder: set)

        #expect(
            try RawDatabase.rows(disk.url, "SELECT working_dir, mode FROM folder_permissions") == [
                [kept, "always_allow"]
            ]
        )
        #expect(try await permissions.permissionMode(forWorkingFolder: revoked) == .ask)
        #expect(try await permissions.permissionMode(forWorkingFolder: set) == .ask)
        #expect(try await permissions.foldersWithAlwaysAllow() == [kept])
        // Overwritten at once, without waiting for a compaction.
        #expect(try disk.directory.filesContaining("J4N7").isEmpty)
        #expect(try disk.directory.filesContaining("KEPT-FOLDER-X2C5") == ["localagent.sqlite"])
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])

        // Revoking again, or a folder that never had a setting, is not an error.
        try await permissions.revokeAlwaysAllow(forWorkingFolder: revoked)
        try await permissions.revokeAlwaysAllow(forWorkingFolder: "/work/unknown")
        #expect(try await permissions.foldersWithAlwaysAllow() == [kept])
    }

    @Test func foldersAreListedSortedByPath() async throws {
        let permissions = try AppDatabase.inMemory().permissions
        let folders = ["/b/project", "/a/zeta", "/a/alpha", "/a/alpha/nested", "/A/upper"]

        for folder in folders {
            try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: folder)
        }

        #expect(
            try await permissions.foldersWithAlwaysAllow()
                == ["/A/upper", "/a/alpha", "/a/alpha/nested", "/a/zeta", "/b/project"]
        )
    }

    @Test func permissionsSurviveClosingAndReopening() async throws {
        let directory = try TemporaryDirectory()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            try await database.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)
            try await database.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.otherFolder)
            try await database.permissions.revokeAlwaysAllow(forWorkingFolder: Self.otherFolder)
        }

        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        #expect(try await reopened.permissions.permissionMode(forWorkingFolder: Self.folder) == .alwaysAllow)
        #expect(try await reopened.permissions.permissionMode(forWorkingFolder: Self.otherFolder) == .ask)
        #expect(try await reopened.permissions.foldersWithAlwaysAllow() == [Self.folder])
    }

    /// A row this version cannot read (written by a later one, say) must not allow
    /// anything: the folder asks, is not listed, and can be granted or revoked as usual.
    @Test func aRowWithAnUnknownModeCountsAsAsk() async throws {
        let disk = try await DiskDatabase()
        let permissions = disk.database.permissions
        try RawDatabase.execute(
            disk.url,
            """
            INSERT INTO folder_permissions VALUES ('/work/sometimes', 'sometimes');
            INSERT INTO folder_permissions VALUES ('/work/ask', 'ask');
            """
        )

        #expect(try await permissions.permissionMode(forWorkingFolder: "/work/sometimes") == .ask)
        #expect(try await permissions.permissionMode(forWorkingFolder: "/work/ask") == .ask)
        #expect(try await permissions.foldersWithAlwaysAllow().isEmpty)

        // Granting replaces the row; it does not add a second one.
        var changes = permissions.changes().makeAsyncIterator()
        try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: "/work/sometimes")
        await expectSignal(&changes)
        #expect(try await permissions.permissionMode(forWorkingFolder: "/work/sometimes") == .alwaysAllow)
        #expect(try await permissions.foldersWithAlwaysAllow() == ["/work/sometimes"])
        try await permissions.revokeAlwaysAllow(forWorkingFolder: "/work/ask")
        await expectSignal(&changes)
        #expect(
            try RawDatabase.rows(disk.url, "SELECT working_dir, mode FROM folder_permissions")
                == [["/work/sometimes", "always_allow"]]
        )
    }

    // MARK: Change notifications

    @Test func everyChangeToASettingSignals() async throws {
        let database = try AppDatabase.inMemory()
        let permissions = database.permissions
        var changes = permissions.changes().makeAsyncIterator()
        var viaTheProtocol = (permissions as any PermissionCatalog).changes().makeAsyncIterator()

        // Each step would wait forever (until the time limit) if the write did not signal.
        try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)
        await expectSignal(&changes)
        await expectSignal(&viaTheProtocol)

        try await permissions.setPermissionMode(.ask, forWorkingFolder: Self.folder)
        await expectSignal(&changes)

        try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)
        await expectSignal(&changes)

        try await permissions.revokeAlwaysAllow(forWorkingFolder: Self.folder)
        await expectSignal(&changes)

        // "Delete everything" removes the settings, so it signals too.
        try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)
        await expectSignal(&changes)
        try await database.eraser.deleteEverything()
        await expectSignal(&changes)
        #expect(try await permissions.foldersWithAlwaysAllow().isEmpty)
    }

    /// Runs what must not signal, and returns a subscription made before it. When this
    /// returns, the database is released, which ends the stream.
    private func subscriptionAcrossQuietCalls() async throws -> AsyncStream<Void> {
        let database = try AppDatabase.inMemory()
        let permissions = database.permissions
        try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)

        let stream = permissions.changes()
        // Saving the setting a folder already has.
        try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)
        try await permissions.setPermissionMode(.ask, forWorkingFolder: Self.otherFolder)
        try await permissions.revokeAlwaysAllow(forWorkingFolder: Self.otherFolder)
        // Reads.
        _ = try await permissions.permissionMode(forWorkingFolder: Self.folder)
        _ = try await permissions.foldersWithAlwaysAllow()
        // Chats, analytics, and the commands that delete only those.
        try await database.chatLibrary.store(forChatID: UUID()).append(ChatMessage(role: .user, content: "Hello"))
        try await database.metrics.record(sampleRecord())
        try await database.eraser.deleteAllChats()
        try await database.eraser.deleteAllAnalytics()
        return stream
    }

    @Test func callsThatChangeNoSettingDoNotSignal() async throws {
        let stream = try await subscriptionAcrossQuietCalls()

        #expect(await drain(stream) == 0)
    }

    /// Permissions are not chats or analytics: saving one refreshes neither the sidebar
    /// nor the dashboard.
    @Test func permissionWritesSignalNeitherTheChatLibraryNorTheMetricsReader() async throws {
        func quietStreams() async throws -> (AsyncStream<Void>, AsyncStream<Void>) {
            let database = try AppDatabase.inMemory()
            let streams = (database.chatLibrary.changes(), database.metrics.changes())
            try await database.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)
            try await database.permissions.revokeAlwaysAllow(forWorkingFolder: Self.folder)
            return streams
        }

        let (library, metrics) = try await quietStreams()

        #expect(await drain(library) == 0)
        #expect(await drain(metrics) == 0)
    }

    // MARK: Cancellation

    /// "Always allow" is saved from the task that ran the tool call. A grant or a revoke
    /// that was asked for still happens if that task has been cancelled meanwhile.
    @Test func settingsAreSavedAndReadFromACancelledTask() async throws {
        let permissions = try AppDatabase.inMemory().permissions

        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(Task.isCancelled)
            try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.folder)
            try await permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: Self.otherFolder)
            try await permissions.revokeAlwaysAllow(forWorkingFolder: Self.otherFolder)
            #expect(try await permissions.permissionMode(forWorkingFolder: Self.folder) == .alwaysAllow)
            #expect(try await permissions.foldersWithAlwaysAllow() == [Self.folder])
        }.value

        #expect(try await permissions.foldersWithAlwaysAllow() == [Self.folder])
    }
}

/// What the deletion commands do to folder permissions.
/// See docs/spec/privacy-and-storage.md, "Deleting data".
@Suite struct PermissionDeletionTests {
    private func seeded() async throws -> DiskDatabase {
        let disk = try await DiskDatabase()
        for index in 0..<200 {
            try await disk.database.permissions.setPermissionMode(
                .alwaysAllow,
                forWorkingFolder: "/Users/someone/ERASE-PERMISSION-G7H3/project-\(index)"
            )
        }
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        try await store.updateChat(
            Chat(
                id: chatID,
                sessionType: .agent,
                workingDirectory: "/Users/someone/ERASE-PERMISSION-G7H3/project-0"
            )
        )
        try await store.append(ChatMessage(role: .user, content: "Hello"))
        try await disk.database.metrics.record(sampleRecord())
        return disk
    }

    /// Permissions are neither chats nor analytics, so those commands leave them: deleting
    /// a chat does not take away what the user granted its folder.
    @Test func deletingChatsOrAnalyticsLeavesPermissionsAlone() async throws {
        let disk = try await seeded()
        let granted = try await disk.database.permissions.foldersWithAlwaysAllow()
        #expect(granted.count == 200)

        let chatID = try #require(try await disk.database.chatLibrary.summaries(matching: "").first?.id)
        try await disk.database.chatLibrary.deleteChat(chatID)
        #expect(try await disk.database.permissions.foldersWithAlwaysAllow() == granted)

        try await disk.database.eraser.deleteAllChats()
        #expect(try await disk.database.permissions.foldersWithAlwaysAllow() == granted)

        try await disk.database.eraser.deleteAllAnalytics()
        #expect(try await disk.database.permissions.foldersWithAlwaysAllow() == granted)
        #expect(try disk.count("folder_permissions") == 200)
        #expect(try disk.directory.filesContaining("ERASE-PERMISSION-G7H3") == ["localagent.sqlite"])
        #expect(
            try await disk.database.permissions.permissionMode(
                forWorkingFolder: "/Users/someone/ERASE-PERMISSION-G7H3/project-0"
            ) == .alwaysAllow
        )
    }

    /// "Delete everything" removes them: a permission names a folder the user worked in.
    @Test func deleteEverythingRemovesPermissionsFromTheFile() async throws {
        let disk = try await seeded()
        #expect(try disk.directory.filesContaining("ERASE-PERMISSION-G7H3") == ["localagent.sqlite"])
        let sizeBefore = try disk.directory.databaseFileSize()

        try await disk.database.eraser.deleteEverything()

        #expect(try disk.count("folder_permissions") == 0)
        #expect(try await disk.database.permissions.foldersWithAlwaysAllow().isEmpty)
        // Every folder asks again.
        #expect(
            try await disk.database.permissions.permissionMode(
                forWorkingFolder: "/Users/someone/ERASE-PERMISSION-G7H3/project-0"
            ) == .ask
        )
        #expect(try disk.directory.filesContaining("ERASE-PERMISSION-G7H3").isEmpty)
        #expect(try disk.directory.filesContaining("G7H3").isEmpty)
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try disk.directory.databaseFileSize() < sizeBefore)
    }
}
