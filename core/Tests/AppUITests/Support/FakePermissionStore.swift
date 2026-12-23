import AppCore
import Foundation
import Persistence
import Synchronization

/// The saved folder permissions, held in memory: both the `PermissionStore` a tool session
/// is handed and the `PermissionCatalog` Settings lists. Like the database's, it keeps a
/// folder only while it is set to "always allow", and signals `changes()` when a setting
/// really changes.
///
/// It keeps its own record of calls instead of adding to the shared event log, so tests
/// that pin the order of a chat's storage calls are not affected.
final class FakePermissionStore: PermissionStore, PermissionCatalog {
    private struct State {
        var allowed: Set<String> = []
        var calls: [String] = []
        var failing: Set<String> = []
        var subscribers: [AsyncStream<Void>.Continuation] = []
        var isFinished = false
    }

    private let state = Mutex(State())

    /// Every call, as `get <folder>`, `set <folder> <mode>`, `list` or `revoke <folder>`.
    var calls: [String] { state.withLock { $0.calls } }
    /// Calls that write.
    var writes: [String] { calls.filter { $0.hasPrefix("set ") || $0.hasPrefix("revoke ") } }
    /// The folders set to "always allow".
    var allowed: Set<String> { state.withLock { $0.allowed } }
    var subscriberCount: Int { state.withLock { $0.subscribers.count } }

    /// Put "always allow" in place without it counting as a call or signalling.
    func seed(alwaysAllow folders: String...) {
        state.withLock { $0.allowed.formUnion(folders) }
    }

    /// Make the named operations (`get`, `set`, `list`, `revoke`) throw.
    func fail(_ operations: String...) {
        state.withLock { $0.failing = Set(operations) }
    }

    /// Signals every `changes()` subscriber, as the database does after a write.
    func signalChange() {
        for subscriber in state.withLock({ $0.subscribers }) {
            subscriber.yield()
        }
    }

    /// Ends every `changes()` stream, those there are and any asked for later, so a view
    /// model's `run()` returns.
    func finishChanges() {
        let subscribers = state.withLock { state in
            state.isFinished = true
            return state.subscribers
        }
        for subscriber in subscribers {
            subscriber.finish()
        }
    }

    private func perform<T: Sendable>(_ operation: String, _ detail: String?, _ body: (inout State) -> T) throws -> T {
        try state.withLock { state in
            state.calls.append(detail.map { "\(operation) \($0)" } ?? operation)
            if state.failing.contains(operation) { throw FakeFailure() }
            return body(&state)
        }
    }

    func permissionMode(forWorkingFolder path: String) async throws -> PermissionMode {
        try perform("get", path) { $0.allowed.contains(path) ? .alwaysAllow : .ask }
    }

    func setPermissionMode(_ mode: PermissionMode, forWorkingFolder path: String) async throws {
        let changed = try perform("set", "\(path) \(mode.rawValue)") { state in
            switch mode {
            case .alwaysAllow: state.allowed.insert(path).inserted
            case .ask: state.allowed.remove(path) != nil
            }
        }
        if changed { signalChange() }
    }

    func foldersWithAlwaysAllow() async throws -> [String] {
        try perform("list", nil) { $0.allowed.sorted() }
    }

    func revokeAlwaysAllow(forWorkingFolder path: String) async throws {
        let changed = try perform("revoke", path) { $0.allowed.remove(path) != nil }
        if changed { signalChange() }
    }

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let isFinished = state.withLock { state in
            state.subscribers.append(continuation)
            return state.isFinished
        }
        if isFinished { continuation.finish() }
        return stream
    }
}
