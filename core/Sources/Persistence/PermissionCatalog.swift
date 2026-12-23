import AppCore

/// What Settings needs to list and revoke "always allow". See docs/spec/agent-tools.md,
/// "Managing permissions".
///
/// `PermissionStore` (in AppCore) answers for one folder, which is all a tool session
/// needs. This is the view across folders. Both are the same saved settings: a change made
/// through either is seen through the other.
///
/// Like the store, this holds persisted chats' settings only. An anonymous chat's "always
/// allow" is never saved, so it is never listed here and there is nothing to revoke.
public protocol PermissionCatalog: Sendable {
    /// The working folders set to "always allow", sorted by path. Includes folders that no
    /// longer exist on disk and folders no chat uses any more.
    func foldersWithAlwaysAllow() async throws -> [String]

    /// Sets a folder back to "ask". Takes effect at the next modifying call, also in chats
    /// that are already open. Revoking a folder that has no setting is not an error.
    func revokeAlwaysAllow(forWorkingFolder path: String) async throws

    /// Signals when a folder's setting has changed: granted, revoked, or removed by "Delete
    /// everything". It carries no data; read again to see what changed. It does not emit
    /// an initial value. Each subscription buffers at most one pending signal.
    func changes() -> AsyncStream<Void>
}
