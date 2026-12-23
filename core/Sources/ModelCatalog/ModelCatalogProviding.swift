import AppCore
import Foundation

/// Lists the models on disk. See docs/spec/models.md.
///
/// The catalog only reads model folders. It never writes to, moves, or deletes model files.
public protocol ModelCatalogProviding: Sendable {
    /// The folders being scanned.
    func folders() async -> [URL]

    /// Replace the folders being scanned, rescan, and watch the new set.
    func setFolders(_ folders: [URL]) async

    /// The models found by the most recent scan, scanning first if none has run. Available
    /// models first, then unavailable ones, each group sorted by name.
    func models() async -> [ModelDescriptor]

    /// Scan now and return the result.
    @discardableResult
    func refresh() async -> [ModelDescriptor]

    /// The model list, re-emitted whenever a scan finds it changed: after `refresh()`,
    /// after `setFolders(_:)`, and when a watched folder changes on disk. Emits the current
    /// list immediately on subscription.
    func updates() async -> AsyncStream<[ModelDescriptor]>
}
