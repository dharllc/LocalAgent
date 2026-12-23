import AppCore
import Foundation
import Synchronization
import Testing

@testable import MCPClient

/// Waits, checking every few milliseconds, until `condition` holds. Used to wait for the
/// client to reach a known point, instead of guessing how long that takes. Gives up after
/// a minute so that a broken test fails instead of hanging.
func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
    for _ in 0..<30_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("The condition never held")
}

/// A clock a test moves by hand. A sleep ends when the clock is moved to its deadline, or
/// when its task is cancelled.
final class ManualClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (left: Instant, right: Instant) -> Bool { left.offset < right.offset }
    }

    private struct Sleeper {
        var deadline: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Duration.zero
        var sleepers: [UUID: Sleeper] = [:]
    }

    private let state = Mutex(State())

    var now: Instant { Instant(offset: state.withLock { $0.now }) }
    var minimumResolution: Duration { .zero }

    /// Sleeps that have not ended.
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    /// The time left on each sleep that has not ended, shortest first.
    var remaining: [Duration] {
        state.withLock { state in state.sleepers.values.map { $0.deadline - state.now }.sorted() }
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = state.withLock { state in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline.offset <= state.now { return .success(()) }
                    state.sleepers[id] = Sleeper(deadline: deadline.offset, continuation: continuation)
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves the clock on, ending every sleep whose deadline is reached.
    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Waits until exactly `count` sleeps are waiting.
    func waitForSleepers(_ count: Int) async throws {
        try await waitUntil { self.sleeperCount == count }
    }
}

/// How a scripted server answers a tool call.
enum CallReply: Sendable {
    case result(JSONValue)
    case error(code: Int, message: String, data: JSONValue? = nil)
    /// It says nothing.
    case silence

    static func text(_ text: String, isError: Bool = false) -> CallReply {
        .result(["content": [["type": "text", "text": .string(text)]], "isError": .bool(isError)])
    }
}

/// A server that answers by itself, for the tests that are not about the wire.
struct ServerScript: Sendable {
    enum Era: Sendable {
        case modern
        /// Answers the probe with "method not found", then the handshake.
        case legacy
        /// Never answers the probe; answers the handshake.
        case legacySilent
    }

    var era = Era.legacy
    /// The tool list, a page at a time.
    var pages: [[JSONValue]] = [[ServerScript.tool("echo")]]
    /// `ttlMs` on each page of a modern server's list.
    var ttlMs: JSONValue? = 60_000
    /// By tool name. A tool not named here echoes its arguments.
    var calls: [String: CallReply] = [:]
    /// When set, `tools/list` is answered with this error.
    var listError: (code: Int, message: String)?
    /// When set, the handshake (or, for a modern server, the probe) is answered with it.
    var startError: (code: Int, message: String)?
    /// When set, `tools/list` is not answered at all.
    var listIsSilent = false

    static func tool(_ name: String, description: String = "A tool.") -> JSONValue {
        ["name": .string(name), "description": .string(description), "inputSchema": ["type": "object"]]
    }

    func replies(to message: JSONValue) -> [JSONValue] {
        guard let fields = message.objectValue, let id = fields["id"], let method = fields["method"]?.stringValue
        else { return [] }
        let parameters = fields["params"]?.objectValue ?? [:]
        func result(_ result: JSONValue) -> [JSONValue] { [["jsonrpc": "2.0", "id": id, "result": result]] }
        func error(_ code: Int, _ text: String, _ data: JSONValue? = nil) -> [JSONValue] {
            var error: [String: JSONValue] = ["code": .int(code), "message": .string(text)]
            error["data"] = data
            return [["jsonrpc": "2.0", "id": id, "error": .object(error)]]
        }
        switch (method, era) {
        case ("server/discover", .modern):
            if let startError { return error(startError.code, startError.message) }
            return result([
                "resultType": "complete", "supportedVersions": ["2026-07-28"], "capabilities": ["tools": [:]],
            ])
        case ("server/discover", .legacy):
            return error(-32601, "Method not found")
        case ("server/discover", .legacySilent):
            return []
        case ("initialize", .modern):
            return error(-32601, "Method not found")
        case ("initialize", _):
            if let startError { return error(startError.code, startError.message) }
            return result([
                "protocolVersion": "2025-11-25", "capabilities": ["tools": ["listChanged": true]],
                "serverInfo": ["name": "scripted", "version": "1"],
            ])
        case ("tools/list", _):
            if listIsSilent { return [] }
            if let listError { return error(listError.code, listError.message) }
            let index = parameters["cursor"]?.stringValue.flatMap { Int($0) } ?? 0
            var page: [String: JSONValue] = ["tools": .array(pages.indices.contains(index) ? pages[index] : [])]
            if index + 1 < pages.count { page["nextCursor"] = .string(String(index + 1)) }
            if era == .modern {
                page["resultType"] = "complete"
                page["ttlMs"] = ttlMs
                page["cacheScope"] = "public"
            }
            return result(.object(page))
        case ("tools/call", _):
            let name = parameters["name"]?.stringValue ?? ""
            switch calls[name] ?? .text(parameters["arguments"]?.jsonString() ?? "") {
            case .result(let value): return result(value)
            case .error(let code, let text, let data): return error(code, text, data)
            case .silence: return []
            }
        default:
            return error(-32601, "Method not found")
        }
    }
}

/// A transport with no process behind it: the test reads what the client wrote and writes
/// what the server would have.
final class ScriptedTransport: MCPTransport {
    private struct State {
        var lines: [String] = []
        var script: ServerScript?
        var closeCount = 0
        var errorText = ""
        var isCloseHeld = false
        var closing: [CheckedContinuation<Void, Never>] = []
    }

    let events: AsyncStream<MCPTransportEvent>
    private let continuation: AsyncStream<MCPTransportEvent>.Continuation
    private let state: Mutex<State>

    init(script: ServerScript? = nil) {
        (events, continuation) = AsyncStream.makeStream(of: MCPTransportEvent.self)
        state = Mutex(State(script: script))
    }

    // MARK: MCPTransport

    func send(_ line: String) {
        let replies = state.withLock { state in
            state.lines.append(line)
            return JSONValue(jsonString: line).flatMap { state.script?.replies(to: $0) } ?? []
        }
        for reply in replies { receive(reply) }
    }

    func close() async {
        state.withLock { $0.closeCount += 1 }
        continuation.finish()
        // A process that takes its time to end: `close()` returns when it has gone.
        await withCheckedContinuation { (gone: CheckedContinuation<Void, Never>) in
            let isHeld = state.withLock { state in
                if state.isCloseHeld { state.closing.append(gone) }
                return state.isCloseHeld
            }
            if !isHeld { gone.resume() }
        }
    }

    var errorOutput: String {
        get { state.withLock { $0.errorText } }
        set { state.withLock { $0.errorText = newValue } }
    }

    // MARK: The server's side

    /// From now on the process does not end when it is closed, until ``letClose()``.
    func holdClose() {
        state.withLock { $0.isCloseHeld = true }
    }

    /// The process ends: every `close()` that was waiting returns.
    func letClose() {
        let closing = state.withLock { state in
            defer { state.closing = [] }
            state.isCloseHeld = false
            return state.closing
        }
        for gone in closing { gone.resume() }
    }

    /// Changes how the server answers from now on.
    func updateScript(_ change: @Sendable (inout ServerScript) -> Void) {
        state.withLock { state in
            var script = state.script ?? ServerScript()
            change(&script)
            state.script = script
        }
    }

    func receive(_ message: JSONValue) {
        continuation.yield(.line(message.jsonString()))
    }

    func receive(line: String) {
        continuation.yield(.line(line))
    }

    func receiveOversizedLine() {
        continuation.yield(.oversizedLine)
    }

    /// The server's process ends.
    func end() {
        continuation.finish()
    }

    // MARK: What the client wrote

    /// Every line the client wrote, exactly.
    var lines: [String] { state.withLock { $0.lines } }

    /// Every message the client wrote.
    var sent: [JSONValue] { lines.compactMap { JSONValue(jsonString: $0) } }

    /// The messages the client wrote with this method.
    func sent(_ method: String) -> [JSONValue] {
        sent.filter { $0.objectValue?["method"]?.stringValue == method }
    }

    /// The methods of the messages the client wrote, in order. A response has none.
    var methods: [String] {
        sent.map { $0.objectValue?["method"]?.stringValue ?? "(response)" }
    }

    var closeCount: Int { state.withLock { $0.closeCount } }

    /// Waits until the client has written `count` messages with this method, and returns
    /// the last of them.
    @discardableResult
    func waitForSent(_ method: String, count: Int = 1) async throws -> JSONValue {
        try await waitUntil { self.sent(method).count >= count }
        return try #require(sent(method).last)
    }
}

extension JSONValue {
    /// A member of an object, or `.null`.
    subscript(key: String) -> JSONValue {
        objectValue?[key] ?? .null
    }

    /// A request's identifier.
    var id: JSONValue { self["id"] }
}

/// A launcher that starts nothing: each launch makes a scripted transport.
final class ScriptedLauncher: MCPServerLaunching {
    struct Launch: Sendable {
        var configuration: MCPServerConfiguration
        var transport: ScriptedTransport
    }

    private struct State {
        var launches: [Launch] = []
        var script: ServerScript?
        var failure: MCPError?
    }

    private let state: Mutex<State>

    /// - Parameter script: How every server launched answers. `nil` for servers the test
    ///   answers for by hand.
    init(script: ServerScript? = ServerScript()) {
        state = Mutex(State(script: script))
    }

    func launch(_ configuration: MCPServerConfiguration) throws(MCPError) -> any MCPTransport {
        let launched: Result<ScriptedTransport, MCPError> = state.withLock { state in
            if let failure = state.failure { return .failure(failure) }
            let transport = ScriptedTransport(script: state.script)
            state.launches.append(Launch(configuration: configuration, transport: transport))
            return .success(transport)
        }
        return try launched.get()
    }

    /// The script of servers launched from now on.
    var script: ServerScript? {
        get { state.withLock { $0.script } }
        set { state.withLock { $0.script = newValue } }
    }

    /// When set, launching fails with it.
    var failure: MCPError? {
        get { state.withLock { $0.failure } }
        set { state.withLock { $0.failure = newValue } }
    }

    var launches: [Launch] { state.withLock { $0.launches } }

    /// The transport of the most recent launch.
    var latest: ScriptedTransport {
        get throws { try #require(launches.last).transport }
    }

    func waitForLaunches(_ count: Int) async throws {
        try await waitUntil { self.launches.count >= count }
    }
}

let testClient = MCPClientInfo(name: "LocalAgent Tests", version: "1.2.3")

/// A launcher for the tests of what may be launched when: it can hold one server's launch
/// until the test lets it go, which holds the manager with it, and it notes every launch
/// made for a start that had already been stopped.
final class ProbeLauncher: MCPServerLaunching {
    private struct State {
        var heldName: String?
        var isHolding = false
        var launchedAfterStop: [String] = []
    }

    let scripted = ScriptedLauncher()
    private let state: Mutex<State>
    private let gate = DispatchSemaphore(value: 0)

    /// - Parameter holding: The name of the server whose first launch waits for ``release()``.
    init(holding name: String) {
        state = Mutex(State(heldName: name))
    }

    func launch(_ configuration: MCPServerConfiguration) throws(MCPError) -> any MCPTransport {
        // A start runs in a task of its own, and stopping the server cancels that task. A
        // launch from a cancelled task is therefore one for a start that was stopped first.
        let isStopped = Task.isCancelled
        let waits = state.withLock { state in
            if isStopped { state.launchedAfterStop.append(configuration.name) }
            guard state.heldName == configuration.name else { return false }
            state.heldName = nil
            state.isHolding = true
            return true
        }
        if waits { gate.wait() }
        return try scripted.launch(configuration)
    }

    /// Whether the held launch has been reached: the manager is inside it, and whatever
    /// asks the manager for anything now waits its turn.
    var isHolding: Bool { state.withLock { $0.isHolding } }

    func release() {
        gate.signal()
    }

    /// The servers launched for a start that had been stopped before it launched.
    var launchedAfterStop: [String] { state.withLock { $0.launchedAfterStop } }
}
