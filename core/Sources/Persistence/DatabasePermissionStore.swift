import AppCore
import GRDB

/// The `folder_permissions` table: "always allow", per working folder. Get it from
/// `AppDatabase.permissions`.
///
/// A folder set to "ask" has no row: "ask" is the default, and a row would only be a record
/// of a folder the user once worked in. So the table names exactly the folders the user
/// granted, and revoking removes the path from the file.
///
/// Paths are compared exactly as given. A tool session reports its working folder as an
/// absolute path with symbolic links resolved, and that is the spelling to pass here.
///
/// These rows are not chats: nothing here refers to one, and nothing here signals the chat
/// library. Reads and writes complete even if the calling task is cancelled, like a chat's
/// saves.
///
/// This store is for persisted chats. An anonymous chat's tool session never reads or
/// writes it (docs/spec/agent-tools.md, "Managing permissions").
public struct DatabasePermissionStore: PermissionStore, PermissionCatalog {
    let database: AppDatabase

    public func permissionMode(forWorkingFolder path: String) async throws -> PermissionMode {
        try await database.read { db in
            try Self.isAlwaysAllowed(path, db) ? .alwaysAllow : .ask
        }
    }

    /// Saves "always allow" for the folder, or removes its row for "ask".
    public func setPermissionMode(_ mode: PermissionMode, forWorkingFolder path: String) async throws {
        let changed = try await database.write { db in
            switch mode {
            case .alwaysAllow:
                let wasAllowed = try Self.isAlwaysAllowed(path, db)
                try db.execute(
                    sql: """
                        INSERT INTO folder_permissions (working_dir, mode) VALUES (?, ?)
                        ON CONFLICT (working_dir) DO UPDATE SET mode = excluded.mode
                        """,
                    arguments: [path, PermissionMode.alwaysAllow.rawValue]
                )
                return !wasAllowed
            case .ask:
                try db.execute(sql: "DELETE FROM folder_permissions WHERE working_dir = ?", arguments: [path])
                return db.changesCount > 0
            }
        }
        if changed { database.permissionChanges.notify() }
    }

    /// Whether the folder has a row that says "always allow". A row with a mode this
    /// version does not know is not one, so such a folder asks.
    private static func isAlwaysAllowed(_ path: String, _ db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS (SELECT 1 FROM folder_permissions WHERE working_dir = ? AND mode = ?)",
            arguments: [path, PermissionMode.alwaysAllow.rawValue]
        ) == true
    }

    public func foldersWithAlwaysAllow() async throws -> [String] {
        try await database.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT working_dir FROM folder_permissions WHERE mode = ? ORDER BY working_dir",
                arguments: [PermissionMode.alwaysAllow.rawValue]
            )
        }
    }

    public func revokeAlwaysAllow(forWorkingFolder path: String) async throws {
        try await setPermissionMode(.ask, forWorkingFolder: path)
    }

    /// Emits after a folder's setting changes, and after "Delete everything". Saving the
    /// setting a folder already has does not emit.
    public func changes() -> AsyncStream<Void> {
        database.permissionChanges.stream()
    }
}
