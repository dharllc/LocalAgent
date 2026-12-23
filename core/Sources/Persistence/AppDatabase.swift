import Foundation
import GRDB

/// The app's SQLite database. The only type that opens it; everything else in the app
/// reaches it through the repositories below. See docs/spec/privacy-and-storage.md.
///
/// Open it once per process and share the value: change signals, and the cleanup done
/// when opening, assume a single open database.
///
/// All access runs on GRDB's own serial queue, never on the caller's actor.
///
/// Nothing here logs. Do not add statement tracing or set
/// `Configuration.publicStatementArguments`: both would put conversation text in logs
/// and error descriptions.
public struct AppDatabase: Sendable {
    private let queue: DatabaseQueue
    let changes = ChangeBroadcaster()
    /// Signals `MetricsReader.changes()`: a `generations` row was written, or rows were deleted.
    let metricsChanges = ChangeBroadcaster()
    /// Signals `PermissionCatalog.changes()`: a folder's "always allow" was granted or removed.
    let permissionChanges = ChangeBroadcaster()
    /// Signals `ServerToolPermissionCatalog.toolPermissionChanges()`: "always allow" was
    /// granted to a server's tool, or removed from one.
    let toolPermissionChanges = ChangeBroadcaster()

    /// `~/Library/Application Support/LocalAgent/localagent.sqlite`
    public static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "LocalAgent/localagent.sqlite", directoryHint: .notDirectory)
    }

    /// Opens the database file at `url`, creating it and its parent directory if needed,
    /// and brings its schema up to date. Always runs off the caller's actor.
    @concurrent
    public static func open(at url: URL) async throws -> AppDatabase {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try AppDatabase(DatabaseQueue(path: url.path(percentEncoded: false), configuration: configuration))
    }

    /// A database that lives in memory and is gone when released. For tests and previews.
    public static func inMemory() throws -> AppDatabase {
        try AppDatabase(DatabaseQueue(configuration: configuration))
    }

    /// The persisted chats: what the sidebar shows, and the stores for individual chats.
    public var chatLibrary: DatabaseChatLibrary { DatabaseChatLibrary(database: self) }

    /// Writes and reads the `generations` table.
    public var metrics: DatabaseMetricsStore { DatabaseMetricsStore(database: self) }

    /// What the user saved for each model: the `model_settings` table.
    public var modelSettings: DatabaseModelSettingsStore { DatabaseModelSettingsStore(database: self) }

    /// "Always allow" per working folder: the `folder_permissions` table. It is both the
    /// `PermissionStore` a tool session is given and the `PermissionCatalog` Settings lists.
    public var permissions: DatabasePermissionStore { DatabasePermissionStore(database: self) }

    /// "Always allow" per tool of an MCP server: the `mcp_tool_permissions` table. The
    /// servers themselves are in the file `mcp.json` (`ServerFileStore`).
    public var toolPermissions: DatabaseToolPermissionStore { DatabaseToolPermissionStore(database: self) }

    /// The deletion commands offered in Settings.
    public var eraser: DatabaseEraser { DatabaseEraser(database: self) }

    private init(_ queue: DatabaseQueue) throws {
        self.queue = queue
        try Schema.migrator.migrate(queue)
        // A chat whose messages were all removed and never replaced is invisible in the
        // sidebar, so the user could not delete it. Do not keep its title and prompt.
        try queue.write { db in
            try db.execute(sql: "DELETE FROM chats WHERE NOT EXISTS (SELECT 1 FROM messages WHERE chat_id = chats.id)")
        }
    }

    /// Connection settings that keep deleted text from lingering on disk.
    private static var configuration: Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            // A rollback journal, not a write-ahead log: the journal is removed at every
            // commit, so at rest the database is one file. A WAL would keep old page
            // images (including deleted text) until its next truncating checkpoint.
            try db.execute(sql: "PRAGMA journal_mode = DELETE")
            // Overwrite deleted content with zeros at commit, before any compaction.
            try db.execute(sql: "PRAGMA secure_delete = ON")
            // Sorting and VACUUM scratch space stays in memory, not in temporary files.
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
        }
        return configuration
    }

    // MARK: - Access for the repositories

    // GRDB abandons a database access when the calling task is cancelled. That is wrong
    // for this app's saves: stopping a response cancels its task, and the partial answer
    // is saved from that same task. So writes, and the reads a `ChatStore` makes, run in
    // their own task and always complete, which also keeps the database-backed store
    // behaving exactly like the in-memory one.

    /// A write transaction that completes even if the calling task is cancelled.
    func write<T: Sendable>(_ updates: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await Task { try await queue.write(updates) }.value
    }

    /// A read that completes even if the calling task is cancelled.
    func read<T: Sendable>(_ value: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await Task { try await queue.read(value) }.value
    }

    /// A read that throws `CancellationError` if the calling task is cancelled. For list
    /// queries, where a cancelled caller no longer wants the result.
    func cancellableRead<T: Sendable>(_ value: @Sendable (Database) throws -> T) async throws -> T {
        try await queue.read(value)
    }

    /// Runs `deletions` in a transaction, signals subscribers, then rebuilds the database
    /// file so the freed pages are dropped from it. Completes even if the calling task is
    /// cancelled, so a deletion is never left uncompacted.
    ///
    /// - Parameter deletesMetrics: Whether `generations` rows are deleted, in which case
    ///   `MetricsReader.changes()` is signalled as well.
    /// - Parameter deletesPermissions: Whether `folder_permissions` rows are deleted, in
    ///   which case `PermissionCatalog.changes()` is signalled as well.
    /// - Parameter deletesServers: Whether `mcp_tool_permissions` rows are deleted, in which
    ///   case `ServerToolPermissionCatalog.toolPermissionChanges()` is signalled as well.
    func deleteThenCompact(
        deletesMetrics: Bool = false,
        deletesPermissions: Bool = false,
        deletesServers: Bool = false,
        _ deletions: @escaping @Sendable (Database) throws -> Void
    ) async throws {
        try await Task {
            try await queue.write(deletions)
            changes.notify()
            if deletesMetrics {
                metricsChanges.notify()
            }
            if deletesPermissions {
                permissionChanges.notify()
            }
            if deletesServers {
                toolPermissionChanges.notify()
            }
            try await queue.vacuum()
        }.value
    }
}
