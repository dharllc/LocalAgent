import GRDB

/// The deletion commands offered in Settings. Get it from `AppDatabase.eraser`.
///
/// Each command deletes rows (their content is zeroed in the file at commit), signals
/// `ChatLibrary.changes()` (and `MetricsReader.changes()` when analytics are deleted, and
/// the settings' own signals when "Delete everything" removes them), then rebuilds the
/// database file so the freed pages are gone.
/// See docs/spec/privacy-and-storage.md, "Deleting data".
public struct DatabaseEraser: DataEraser {
    let database: AppDatabase

    /// Deletes every chat and message, tool calls and results included, every message's
    /// attachments with it (the `message_attachments` foreign key), and with each chat which
    /// MCP servers were switched on in it. Analytics, per-model settings, folder
    /// permissions, the MCP servers and their tools' permissions stay.
    public func deleteAllChats() async throws {
        try await database.deleteThenCompact { db in
            try Self.deleteChats(db)
        }
    }

    /// Deletes every `generations` row and every `tool_runs` row. Chats, messages, per-model settings, folder
    /// permissions, the MCP servers and their tools' permissions stay; the messages load
    /// with `metrics` set to `nil`.
    public func deleteAllAnalytics() async throws {
        try await database.deleteThenCompact(deletesMetrics: true) { db in
            try Self.deleteAnalytics(db)
        }
    }

    /// Deletes chats, analytics, what the user saved for each model, every folder's
    /// "always allow", the MCP servers, and every "always allow" given to a server's tool.
    /// The settings are neither chats nor analytics, so the two commands above leave them.
    /// This one does not: a model's settings can hold a system prompt the user typed, a
    /// folder permission names a folder the user worked in, and a server's configuration
    /// can hold secrets. Afterwards every folder and every tool asks again and no server is
    /// left, and `PermissionCatalog.changes()`, `MCPServerStore.serverChanges()` and
    /// `ServerToolPermissionCatalog.toolPermissionChanges()` are signalled.
    public func deleteEverything() async throws {
        try await database.deleteThenCompact(
            deletesMetrics: true,
            deletesPermissions: true,
            deletesServers: true
        ) { db in
            try Self.deleteChats(db)
            try Self.deleteAnalytics(db)
            try db.execute(sql: "DELETE FROM model_settings")
            try db.execute(sql: "DELETE FROM folder_permissions")
            try db.execute(sql: "DELETE FROM mcp_tool_permissions")
        }
    }

    private static func deleteChats(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM messages")
        try db.execute(sql: "DELETE FROM chats")
    }

    private static func deleteAnalytics(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM generations")
        try db.execute(sql: "DELETE FROM tool_runs")
    }
}
