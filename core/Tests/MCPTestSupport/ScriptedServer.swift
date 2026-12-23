import AppCore
import Foundation
import MCPClient
import Synchronization

// A scripted MCP server for the tests of the modules that use the client (the tool session
// and loop, the chat and Settings view models, the whole-app tests). It has no process
// behind it: a launcher hands the client a transport that answers from a script.
//
// The client's own tests have their own, fuller version of this (`Tests/MCPClientTests/
// Support.swift`), which also speaks the modern era and lets a test write the wire by
// hand. This one speaks the legacy handshake only, which is all its users need.

/// A clock a test moves by hand. A sleep ends when the clock is moved to its deadline, or
/// when its task is cancelled.
public final class ManualClock: Clock, Sendable {
    public struct Instant: InstantProtocol {
        public var offset: Duration

        public func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        public func duration(to other: Instant) -> Duration { other.offset - offset }
        public static func < (left: Instant, right: Instant) -> Bool { left.offset < right.offset }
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

    public init() {}

    public var now: Instant { Instant(offset: state.withLock { $0.now }) }
    public var minimumResolution: Duration { .zero }

    /// The time left on each sleep that has not ended, shortest first.
    public var remaining: [Duration] {
        state.withLock { state in state.sleepers.values.map { $0.deadline - state.now }.sorted() }
    }

    public func sleep(until deadline: Instant, tolerance: Duration?) async throws {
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
    public func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// How a scripted server answers a tool call.
public enum ScriptedReply: Sendable {
    case result(JSONValue)
    case error(code: Int, message: String)
    /// It says nothing: the call waits for its time limit, or for Stop.
    case silence

    public static func text(_ text: String, isError: Bool = false) -> ScriptedReply {
        .result(["content": [["type": "text", "text": .string(text)]], "isError": .bool(isError)])
    }
}

/// What a scripted server offers and how it answers.
public struct ScriptedServer: Sendable {
    /// The tool list, as the server would send it.
    public var tools: [JSONValue]
    /// By tool name. A tool not named here answers with its arguments as JSON text.
    public var replies: [String: ScriptedReply]
    /// When set, the handshake is refused with this message and the server fails to start.
    public var startError: String?
    /// The server never answers the handshake: it stays "starting" until its time limit.
    public var isSilent = false

    public init(
        tools: [JSONValue] = [ScriptedServer.tool("echo")],
        replies: [String: ScriptedReply] = [:],
        startError: String? = nil,
        isSilent: Bool = false
    ) {
        self.tools = tools
        self.replies = replies
        self.startError = startError
        self.isSilent = isSilent
    }

    /// A tool as a server lists it.
    public static func tool(
        _ name: String,
        title: String? = nil,
        description: String = "A tool.",
        properties: [String: JSONValue] = [:],
        required: [String] = []
    ) -> JSONValue {
        var schema: [String: JSONValue] = ["type": "object"]
        if !properties.isEmpty { schema["properties"] = .object(properties) }
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        var tool: [String: JSONValue] = [
            "name": .string(name), "description": .string(description), "inputSchema": .object(schema),
        ]
        tool["title"] = title.map { .string($0) }
        return .object(tool)
    }

    func replies(to message: JSONValue) -> [JSONValue] {
        guard !isSilent, let fields = message.objectValue, let id = fields["id"],
            let method = fields["method"]?.stringValue
        else { return [] }
        let parameters = fields["params"]?.objectValue ?? [:]
        func result(_ result: JSONValue) -> [JSONValue] { [["jsonrpc": "2.0", "id": id, "result": result]] }
        func error(_ code: Int, _ text: String) -> [JSONValue] {
            [["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(text)]]]
        }
        switch method {
        case "initialize":
            if let startError { return error(-32000, startError) }
            return result([
                "protocolVersion": "2025-11-25", "capabilities": ["tools": ["listChanged": true]],
                "serverInfo": ["name": "scripted", "version": "1"],
            ])
        case "tools/list":
            return result(["tools": .array(tools)])
        case "tools/call":
            let name = parameters["name"]?.stringValue ?? ""
            switch replies[name] ?? .text(parameters["arguments"]?.jsonString() ?? "") {
            case .result(let value): return result(value)
            case .error(let code, let text): return error(code, text)
            case .silence: return []
            }
        default:
            // `server/discover` among them: this is a legacy server.
            return error(-32601, "Method not found")
        }
    }
}

/// A transport with no process behind it. It answers from its script and keeps what the
/// client wrote.
public final class ScriptedTransport: MCPTransport {
    /// A tool call the client sent.
    public struct Call: Hashable, Sendable {
        public var name: String
        public var arguments: [String: JSONValue]

        public init(name: String, arguments: [String: JSONValue] = [:]) {
            self.name = name
            self.arguments = arguments
        }
    }

    private struct State {
        var sent: [JSONValue] = []
        var script: ScriptedServer
        var closeCount = 0
        var errorText = ""
    }

    public let events: AsyncStream<MCPTransportEvent>
    private let continuation: AsyncStream<MCPTransportEvent>.Continuation
    private let state: Mutex<State>

    public init(script: ScriptedServer) {
        (events, continuation) = AsyncStream.makeStream(of: MCPTransportEvent.self)
        state = Mutex(State(script: script))
    }

    public func send(_ line: String) {
        let replies = state.withLock { state -> [JSONValue] in
            guard let message = JSONValue(jsonString: line) else { return [] }
            state.sent.append(message)
            return state.script.replies(to: message)
        }
        for reply in replies { continuation.yield(.line(reply.jsonString())) }
    }

    public func close() async {
        state.withLock { $0.closeCount += 1 }
        continuation.finish()
    }

    public var errorOutput: String {
        get { state.withLock { $0.errorText } }
        set { state.withLock { $0.errorText = newValue } }
    }

    /// Changes how the server answers from now on.
    public func updateScript(_ change: @Sendable (inout ScriptedServer) -> Void) {
        state.withLock { change(&$0.script) }
    }

    /// The server sends a message of its own.
    public func receive(_ message: JSONValue) {
        continuation.yield(.line(message.jsonString()))
    }

    /// The server's process ends.
    public func end() {
        continuation.finish()
    }

    /// The messages the client wrote with this method, in order.
    public func sent(_ method: String) -> [JSONValue] {
        state.withLock { $0.sent }.filter { $0.objectValue?["method"]?.stringValue == method }
    }

    /// The tool calls the client sent, in order.
    public var calls: [Call] {
        sent("tools/call").compactMap { message in
            guard let parameters = message.objectValue?["params"]?.objectValue,
                let name = parameters["name"]?.stringValue
            else { return nil }
            return Call(name: name, arguments: parameters["arguments"]?.objectValue ?? [:])
        }
    }

    /// How often the client closed the transport.
    public var closeCount: Int { state.withLock { $0.closeCount } }
}

/// A launcher that starts nothing: each launch makes a scripted transport. A server's
/// script is chosen by its configuration's command.
public final class ScriptedLauncher: MCPServerLaunching {
    public struct Launch: Sendable {
        public var configuration: MCPServerConfiguration
        public var transport: ScriptedTransport
    }

    private struct State {
        var launches: [Launch] = []
        var scripts: [String: ScriptedServer]
        var fallback: ScriptedServer
        var failures: [String: MCPError] = [:]
    }

    private let state: Mutex<State>

    /// - Parameters:
    ///   - scripts: How the server started by each command answers.
    ///   - fallback: How any other server answers.
    public init(_ scripts: [String: ScriptedServer] = [:], fallback: ScriptedServer = ScriptedServer()) {
        state = Mutex(State(scripts: scripts, fallback: fallback))
    }

    public func launch(_ configuration: MCPServerConfiguration) throws(MCPError) -> any MCPTransport {
        let launched: Result<ScriptedTransport, MCPError> = state.withLock { state in
            if let failure = state.failures[configuration.command] { return .failure(failure) }
            let transport = ScriptedTransport(script: state.scripts[configuration.command] ?? state.fallback)
            state.launches.append(Launch(configuration: configuration, transport: transport))
            return .success(transport)
        }
        return try launched.get()
    }

    /// Sets how the server started by `command` answers, from its next launch.
    public func setScript(_ script: ScriptedServer, for command: String) {
        state.withLock { $0.scripts[command] = script }
    }

    /// Makes launching `command` fail, or work again with `nil`.
    public func setFailure(_ failure: MCPError?, for command: String) {
        state.withLock { $0.failures[command] = failure }
    }

    public var launches: [Launch] { state.withLock { $0.launches } }

    /// The transport of the most recent launch of `command`.
    public func transport(for command: String) -> ScriptedTransport? {
        launches.last { $0.configuration.command == command }?.transport
    }

    /// Every tool call any launched server was sent, in the order of the launches.
    public var calls: [ScriptedTransport.Call] { launches.flatMap(\.transport.calls) }
}

extension MCPServerManager {
    /// A manager whose servers are scripted. Its waits are on `clock`.
    public static func scripted(
        _ launcher: ScriptedLauncher,
        clock: MCPClock = .continuous,
        limits: MCPLimits = MCPLimits()
    ) -> MCPServerManager {
        MCPServerManager(
            client: MCPClientInfo(name: "LocalAgent Tests", version: "1"),
            launcher: launcher,
            clock: clock,
            limits: limits
        )
    }
}
