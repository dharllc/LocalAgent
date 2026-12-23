import AppCore
import Foundation
import Persistence
import Synchronization

/// A `ModelSettingsStore` held in memory. It keeps its own record of calls instead of adding
/// to the shared event log, so tests that pin the order of a chat's storage calls are not
/// affected by a chat reading its model's settings.
final class FakeModelSettingsStore: ModelSettingsStore {
    private struct State {
        var settings: [String: ModelSettings] = [:]
        var calls: [String] = []
        var failing: Set<String> = []
        var gate: Gate?
        var readGate: Gate?
    }

    private let state = Mutex(State())

    /// Every call, as `get <key>`, `set <key>`, `remove <key>` or `all`.
    var calls: [String] { state.withLock { $0.calls } }
    /// Calls that write.
    var writes: [String] { calls.filter { $0.hasPrefix("set ") || $0.hasPrefix("remove ") } }
    var stored: [String: ModelSettings] { state.withLock { $0.settings } }

    /// Put settings in place without it counting as a call.
    func seed(_ settings: ModelSettings, for model: ModelDescriptor) {
        state.withLock { $0.settings[model.ref.settingsKey] = settings }
    }

    func seed(_ settings: ModelSettings, forKey key: String) {
        state.withLock { $0.settings[key] = settings }
    }

    /// Make the named operations (`get`, `set`, `remove`, `all`) throw.
    func fail(_ operations: String...) {
        state.withLock { $0.failing = Set(operations) }
    }

    /// Make every write wait at the returned gate.
    func holdWrites() -> Gate {
        let gate = Gate()
        state.withLock { $0.gate = gate }
        return gate
    }

    /// Make every read of one model's settings wait at the returned gate, from now until
    /// `releaseReads()`. A chat reads them while it prepares a request, so this holds a
    /// send between the moment it was asked for and the moment its request is built.
    func holdReads() -> Gate {
        let gate = Gate()
        state.withLock { $0.readGate = gate }
        return gate
    }

    /// Lets the reads that wait go on, and stops holding new ones.
    func releaseReads() {
        state.withLock { state in
            defer { state.readGate = nil }
            return state.readGate
        }?.open()
    }

    private func perform<T: Sendable>(_ operation: String, _ key: String?, _ body: (inout State) -> T) throws -> T {
        try state.withLock { state in
            state.calls.append(key.map { "\(operation) \($0)" } ?? operation)
            if state.failing.contains(operation) { throw FakeFailure() }
            return body(&state)
        }
    }

    func settings(forKey key: String) async throws -> ModelSettings? {
        await state.withLock { $0.readGate }?.pass()
        return try perform("get", key) { $0.settings[key] }
    }

    func setSettings(_ settings: ModelSettings, forKey key: String) async throws {
        await state.withLock { $0.gate }?.pass()
        try perform("set", key) { $0.settings[key] = settings.isEmpty ? nil : settings }
    }

    func removeSettings(forKey key: String) async throws {
        await state.withLock { $0.gate }?.pass()
        try perform("remove", key) { $0.settings[key] = nil }
    }

    func allSettings() async throws -> [String: ModelSettings] {
        try perform("all", nil) { $0.settings }
    }
}
