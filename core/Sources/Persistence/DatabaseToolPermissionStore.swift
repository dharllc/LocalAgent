import AppCore
import Foundation
import GRDB

/// The `mcp_tool_permissions` table: "always allow", per tool of an MCP server. Get it from
/// `AppDatabase.toolPermissions`.
///
/// A tool set to "ask" has no row, as in `folder_permissions`. The servers themselves are
/// not in the database: they are in the file `mcp.json` (`ServerFileStore`), and
/// `server_id` here is the identifier a server's name gives (`MCPServerIdentity`).
///
/// These rows are not chats: nothing here refers to one. Reads and writes complete even if
/// the calling task is cancelled, like a chat's saves.
///
/// This store is for persisted chats. An anonymous chat's tool session never reads or
/// writes it (docs/spec/mcp.md, "Permissions").
public struct DatabaseToolPermissionStore: ServerToolPermissionCatalog {
    let database: AppDatabase

    /// Removes every "always allow" given to the tools of one server: when the server is
    /// removed or renamed.
    public func removePermissions(ofServer serverID: UUID) async throws {
        let removed = try await database.write { db in
            try db.execute(sql: "DELETE FROM mcp_tool_permissions WHERE server_id = ?", arguments: [serverID])
            return db.changesCount > 0
        }
        if removed { database.toolPermissionChanges.notify() }
    }

    public func permissionMode(forTool tool: MCPToolDescriptor.ID) async throws -> PermissionMode {
        try await database.read { db in
            try Self.isAlwaysAllowed(tool, db) ? .alwaysAllow : .ask
        }
    }

    /// Saves "always allow" for the tool, or removes its row for "ask".
    public func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) async throws {
        let changed = try await database.write { db in
            switch mode {
            case .alwaysAllow:
                let wasAllowed = try Self.isAlwaysAllowed(tool, db)
                try db.execute(
                    sql: """
                        INSERT INTO mcp_tool_permissions (server_id, tool_name, mode) VALUES (?, ?, ?)
                        ON CONFLICT (server_id, tool_name) DO UPDATE SET mode = excluded.mode
                        """,
                    arguments: [tool.serverID, tool.name, PermissionMode.alwaysAllow.rawValue]
                )
                return !wasAllowed
            case .ask:
                try db.execute(
                    sql: "DELETE FROM mcp_tool_permissions WHERE server_id = ? AND tool_name = ?",
                    arguments: [tool.serverID, tool.name]
                )
                return db.changesCount > 0
            }
        }
        if changed { database.toolPermissionChanges.notify() }
    }

    /// Whether the tool has a row that says "always allow". A row with a mode this version
    /// does not know is not one, so such a tool asks.
    private static func isAlwaysAllowed(_ tool: MCPToolDescriptor.ID, _ db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql:
                "SELECT EXISTS (SELECT 1 FROM mcp_tool_permissions WHERE server_id = ? AND tool_name = ? AND mode = ?)",
            arguments: [tool.serverID, tool.name, PermissionMode.alwaysAllow.rawValue]
        ) == true
    }

    public func toolsWithAlwaysAllow() async throws -> Set<MCPToolDescriptor.ID> {
        try await database.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT server_id, tool_name FROM mcp_tool_permissions WHERE mode = ?",
                arguments: [PermissionMode.alwaysAllow.rawValue]
            )
            return Set(rows.map { MCPToolDescriptor.ID(serverID: $0["server_id"], name: $0["tool_name"]) })
        }
    }

    /// Emits after a tool's setting changes, after a server that had settings is removed,
    /// and after "Delete everything". Saving the setting a tool already has does not emit.
    public func toolPermissionChanges() -> AsyncStream<Void> {
        database.toolPermissionChanges.stream()
    }
}
