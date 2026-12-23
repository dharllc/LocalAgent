import AppCore
import Foundation

/// One live MCP server: the protocol spoken over a transport.
///
/// It finds out which era the server speaks (``start()``), lists its tools and calls
/// them. Every wait is on the injected clock. See docs/spec/mcp.md, "The client".
public actor MCPConnection {
    /// What ``start()`` found out about the server.
    public struct Negotiation: Hashable, Sendable {
        public var era: MCPProtocolEra
        /// The revision both sides speak.
        public var protocolVersion: String
        /// Whether the server declared the `tools` capability. One that did not is never
        /// asked for a tool list: it has none.
        public var offersTools: Bool

        public init(era: MCPProtocolEra, protocolVersion: String, offersTools: Bool = true) {
            self.era = era
            self.protocolVersion = protocolVersion
            self.offersTools = offersTools
        }
    }

    /// A server's whole tool list, every page of it.
    public struct ToolListing: Hashable, Sendable {
        public var tools: [MCPToolDescriptor]
        /// How long the list may be used before it is asked for again. `nil` for a legacy
        /// server, whose list is good until the server says it changed.
        public var freshFor: Duration?

        public init(tools: [MCPToolDescriptor], freshFor: Duration?) {
            self.tools = tools
            self.freshFor = freshFor
        }
    }

    /// What a connection reports without being asked.
    public enum Notification: Hashable, Sendable {
        /// The server said its tool list changed: a list fetched earlier is stale.
        case toolListChanged
        /// The server ended by itself. Not sent when ``close()`` ended it.
        case closed
    }

    private enum State {
        case idle
        case starting
        case ready(Negotiation)
        case closed
    }

    /// A request that is waiting for its answer.
    private struct Waiter {
        var continuation: CheckedContinuation<Result<[String: JSONValue], MCPError>, Never>
        var timer: Task<Void, Never>
        var delivery: MCPRequestDelivery
    }

    /// The waits that end part of the era detection.
    private enum StartupTimer {
        /// The probe has had ``MCPLimits/probeWait``: send `initialize` as well.
        case probeWait
        /// `initialize` was refused and the probe has had its extra time.
        case refusalGrace
        /// The server has had ``MCPLimits/startupLimit`` in all.
        case startupLimit
    }

    /// The era detection while it runs.
    private struct Startup {
        var continuation: CheckedContinuation<Result<Negotiation, MCPError>, Never>
        /// The `server/discover` request, while it is unanswered.
        var probeID: Int?
        /// The `initialize` request, while it is unanswered.
        var initializeID: Int?
        var didSendInitialize = false
        /// Why `initialize` failed, when it did while the probe was still unanswered.
        var refusal: MCPError?
        var timers: [Task<Void, Never>] = []
    }

    /// Reports from the server. Read by one consumer; it ends when the connection does.
    /// Only the newest report is kept for a consumer that has not read the one before.
    public nonisolated let notifications: AsyncStream<Notification>

    private let serverID: UUID
    private let transport: any MCPTransport
    private let clock: MCPClock
    private let limits: MCPLimits
    private let versions: MCPProtocolVersions
    private let client: MCPClientInfo
    private let notificationContinuation: AsyncStream<Notification>.Continuation

    private var state = State.idle
    private var startup: Startup?
    private var waiters: [Int: Waiter] = [:]
    private var lastID = 0
    private var reading: Task<Void, Never>?

    /// - Parameter serverID: Stamped on the tools the server lists.
    public init(
        serverID: UUID,
        transport: any MCPTransport,
        client: MCPClientInfo,
        clock: MCPClock = .continuous,
        limits: MCPLimits = MCPLimits(),
        versions: MCPProtocolVersions = .supported
    ) {
        self.serverID = serverID
        self.transport = transport
        self.client = client
        self.clock = clock
        self.limits = limits
        self.versions = versions
        // Only the newest report waits to be read. A server that says its list changed a
        // thousand times has said it once, and `closed`, the last there is, replaces
        // whatever waited: so a server cannot make reports pile up either.
        (notifications, notificationContinuation) = AsyncStream.makeStream(
            of: Notification.self,
            bufferingPolicy: .bufferingNewest(1)
        )
    }

    // MARK: Starting

    /// Finds out which era the server speaks and, for a legacy server, completes the
    /// `initialize` handshake. Call once, before anything else.
    ///
    /// The procedure is the specification's (revision 2026-07-28, stdio, "Backward
    /// Compatibility"). `server/discover` is sent in the modern form. A result, or a
    /// recognized modern error, means a modern server. Any other error means a legacy one,
    /// and `initialize` follows. A server that says nothing for ``MCPLimits/probeWait`` is
    /// sent `initialize` as well, and whichever is answered decides: some legacy servers
    /// never answer a method they do not know, and a server started through a package
    /// runner can take a long time to read anything at all. The whole of it is bounded by
    /// ``MCPLimits/startupLimit``.
    ///
    /// On failure the connection is closed.
    public func start() async throws(MCPError) -> Negotiation {
        guard case .idle = state else { throw .notRunning }
        state = .starting
        reading = Task { [transport] in
            for await event in transport.events { self.receive(event) }
            await self.transportEnded()
        }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                startup = Startup(continuation: continuation)
                beginStartup()
            }
        } onCancel: {
            Task { await self.finishStartup(.failure(.cancelled)) }
        }
        if case .failure = outcome { await close() }
        return try outcome.get()
    }

    private func beginStartup() {
        let (id, line) = makeRequest("server/discover", [:], modernVersion: versions.modern.first)
        startup?.probeID = id
        transport.send(line)
        schedule(.probeWait, after: limits.probeWait)
        schedule(.startupLimit, after: limits.startupLimit)
    }

    private func schedule(_ timer: StartupTimer, after delay: Duration) {
        let task = Task { [clock] in
            guard (try? await clock.sleep(delay)) != nil else { return }
            self.startupTimerFired(timer)
        }
        startup?.timers.append(task)
    }

    /// Does nothing once the start is over: the timers are given up then, and one that had
    /// already run out finds nothing to act on.
    private func startupTimerFired(_ timer: StartupTimer) {
        switch timer {
        case .probeWait:
            if startup?.didSendInitialize == false { sendInitialize() }
        case .refusalGrace:
            if let refusal = startup?.refusal { finishStartup(.failure(refusal)) }
        case .startupLimit:
            finishStartup(.failure(.startupTimedOut))
        }
    }

    private func sendInitialize() {
        startup?.didSendInitialize = true
        var parameters: [String: JSONValue] = [
            "capabilities": [:],
            "clientInfo": ["name": .string(client.name), "version": .string(client.version)],
        ]
        parameters["protocolVersion"] = versions.legacy.first.map { .string($0) }
        let (id, line) = makeRequest("initialize", parameters, modernVersion: nil)
        startup?.initializeID = id
        transport.send(line)
    }

    /// The probe was answered. A result that lists versions, or a recognized modern
    /// error, settles it. Anything else is a legacy server's answer to a method it does
    /// not know: the fallback is not tied to one error code.
    private func probeAnswered(_ outcome: IncomingMessage.Outcome) {
        startup?.probeID = nil
        switch outcome {
        case .result(let result):
            if let offered = ToolPayload.strings(result["supportedVersions"]) {
                return chooseModern(from: offered, offersTools: Self.declaresTools(result))
            }
        case .error(ErrorCode.unsupportedProtocolVersion, _, let data):
            // The error does not say what the server can do. Its tool list will.
            return chooseModern(from: ToolPayload.strings(data?.objectValue?["supported"]) ?? [], offersTools: true)
        case .error(ErrorCode.missingClientCapability, _, _):
            return finishStartup(.failure(.missingClientCapability))
        default:
            break
        }
        if let refusal = startup?.refusal {
            finishStartup(.failure(refusal))
        } else if startup?.didSendInitialize == false {
            sendInitialize()
        }
    }

    /// The server is modern and speaks `offered`. There is no falling back to
    /// `initialize` from here.
    private func chooseModern(from offered: [String], offersTools: Bool) {
        if let version = versions.modern.first(where: offered.contains) {
            finishStartup(
                .success(Negotiation(era: .modern, protocolVersion: version, offersTools: offersTools))
            )
        } else {
            finishStartup(.failure(.unsupportedProtocolVersion(serverSupports: offered)))
        }
    }

    private func initializeAnswered(_ outcome: IncomingMessage.Outcome) {
        startup?.initializeID = nil
        let failure: MCPError
        switch outcome {
        case .result(let result):
            guard let version = result["protocolVersion"]?.stringValue else {
                return finishStartup(.failure(.invalidResponse(detail: "the handshake named no protocol version")))
            }
            guard versions.legacy.contains(version) else {
                return finishStartup(.failure(.unsupportedProtocolVersion(serverSupports: [version])))
            }
            transport.send(OutgoingMessage.notification(method: "notifications/initialized"))
            return finishStartup(
                .success(Negotiation(era: .legacy, protocolVersion: version, offersTools: Self.declaresTools(result)))
            )
        case .error(_, let message, _):
            failure = .handshakeRefused(message: clipped(message))
        case .malformed:
            failure = .invalidResponse(detail: "the handshake's answer was neither a result nor an error")
        }
        if startup?.probeID == nil {
            finishStartup(.failure(failure))
        } else {
            // A modern server refuses `initialize`. Its answer to the probe, sent first,
            // may still be on its way.
            startup?.refusal = failure
            schedule(.refusalGrace, after: limits.probeWait)
        }
    }

    /// Whether a discover result, or a handshake's, declares the `tools` capability.
    private static func declaresTools(_ result: [String: JSONValue]) -> Bool {
        result["capabilities"]?.objectValue?["tools"] != nil
    }

    private func finishStartup(_ outcome: Result<Negotiation, MCPError>) {
        guard let startup else { return }
        self.startup = nil
        startup.timers.forEach { $0.cancel() }
        if case .success(let negotiation) = outcome { state = .ready(negotiation) }
        startup.continuation.resume(returning: outcome)
    }

    // MARK: Tools

    /// The server's tools, following the list's pages to the end. A name listed twice is
    /// kept once. A server that did not declare the `tools` capability has none, and is
    /// not asked.
    public func listTools() async throws(MCPError) -> ToolListing {
        guard case .ready(let negotiation) = state else { throw .notRunning }
        guard negotiation.offersTools else { return ToolListing(tools: [], freshFor: nil) }
        var tools: [MCPToolDescriptor] = []
        var names = Set<String>()
        var freshFor: Duration?
        var cursor: String?
        var pages = 0
        repeat {
            guard pages < limits.maxToolListPages else { throw .invalidResponse(detail: "the tool list did not end") }
            pages += 1
            let parameters: [String: JSONValue] = cursor.map { ["cursor": .string($0)] } ?? [:]
            let result = try Self.complete(try await request("tools/list", parameters, timeout: limits.listTimeout))
            for tool in try ToolPayload.tools(in: result, serverID: serverID) where names.insert(tool.name).inserted {
                tools.append(tool)
            }
            if negotiation.era == .modern {
                // Each page says how long it is fresh; the list is as fresh as its stalest page.
                let page = ToolPayload.freshness(of: result)
                freshFor = freshFor.map { min($0, page) } ?? page
            }
            cursor = result["nextCursor"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        } while cursor != nil
        return ToolListing(tools: tools, freshFor: freshFor)
    }

    /// Calls a tool and returns its result as text for the model.
    ///
    /// A tool that ran and failed is a result with `isError` set. A call that could not be
    /// made, was refused by the server as a request, ran out of time or was cancelled
    /// throws. On Stop or timeout the client withdraws an unsent request. If writing
    /// has started it sends `notifications/cancelled` and ignores a later answer.
    ///
    /// A call whose task is cancelled before the request is written sends nothing at all
    /// and throws ``MCPError/cancelled``. One cancelled later throws
    /// ``MCPError/cancelledAfterSending``.
    ///
    /// - Parameter timeout: ``MCPLimits/callTimeout`` when `nil`.
    public func callTool(
        name: String,
        arguments: [String: JSONValue],
        timeout: Duration? = nil
    ) async throws(MCPError) -> MCPToolCallResult {
        let parameters: [String: JSONValue] = ["name": .string(name), "arguments": .object(arguments)]
        let result = try await request("tools/call", parameters, timeout: timeout ?? limits.callTimeout)
        return ToolPayload.flatten(try Self.complete(result))
    }

    /// A result's `resultType`: absent or `complete` is a result; `input_required` asks
    /// for input the app does not supply; anything else is invalid.
    private static func complete(_ result: [String: JSONValue]) throws(MCPError) -> [String: JSONValue] {
        switch result["resultType"] ?? "complete" {
        case "complete": return result
        case "input_required": throw .inputRequired
        default: throw .invalidResponse(detail: "the result was of a type this app does not know")
        }
    }

    // MARK: Stopping

    /// Fails everything that is waiting and shuts the server down. Returns when its
    /// process has gone. Safe to call more than once.
    public func close() async {
        if !isClosed {
            shutDown(failingWith: .serverStopped)
            notificationContinuation.finish()
        }
        await transport.close()
    }

    private var isClosed: Bool {
        if case .closed = state { true } else { false }
    }

    /// The server closed its output, or its process ended.
    private func transportEnded() async {
        guard !isClosed else { return }
        shutDown(failingWith: .serverExited)
        await transport.close()
        notificationContinuation.yield(.closed)
        notificationContinuation.finish()
    }

    private func shutDown(failingWith error: MCPError) {
        state = .closed
        finishStartup(.failure(error))
        for waiter in waiters.values {
            waiter.timer.cancel()
            waiter.delivery.withdraw()
            waiter.continuation.resume(returning: .failure(error))
        }
        waiters = [:]
    }

    // MARK: Requests

    /// Assigns a request its identifier and encodes the line to send.
    ///
    /// - Parameter modernVersion: When given, the request carries the modern era's
    ///   metadata for that revision.
    private func makeRequest(_ method: String, _ parameters: [String: JSONValue], modernVersion: String?) -> (
        Int, String
    ) {
        lastID += 1
        var parameters = parameters
        if let modernVersion {
            parameters["_meta"] = OutgoingMessage.requestMetadata(version: modernVersion, client: client)
        }
        return (lastID, OutgoingMessage.request(id: lastID, method: method, params: parameters))
    }

    /// Sends a request and waits for its answer, its time limit, or the caller's
    /// cancellation, whichever is first.
    ///
    /// The cancellation handler can withdraw a queued write immediately, even while
    /// this actor is busy. The waiter and timer are installed before anything is sent.
    private func request(
        _ method: String,
        _ parameters: [String: JSONValue],
        timeout: Duration
    ) async throws(MCPError) -> [String: JSONValue] {
        guard case .ready(let negotiation) = state else { throw .notRunning }
        guard !Task.isCancelled else { throw .cancelled }
        let (id, line) = makeRequest(
            method,
            parameters,
            modernVersion: negotiation.era == .modern ? negotiation.protocolVersion : nil
        )
        let delivery = MCPRequestDelivery()
        let outcome: Result<[String: JSONValue], MCPError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: .failure(.cancelled)) }
                let timer = Task.detached { [clock] in
                    guard (try? await clock.sleep(timeout)) != nil else { return }
                    delivery.withdraw()
                    await self.abandon(id, because: .timedOut)
                }
                waiters[id] = Waiter(continuation: continuation, timer: timer, delivery: delivery)
                transport.send(line, tracking: delivery)
            }
        } onCancel: {
            delivery.withdraw()
            Task { await self.abandon(id, because: .cancelled) }
        }
        return try outcome.get()
    }

    /// Only a request whose first byte reached the pipe needs a cancellation on the wire.
    private func abandon(_ id: Int, because error: MCPError) {
        if let waiter = waiters.removeValue(forKey: id) {
            waiter.timer.cancel()
            let unsent = waiter.delivery.withdraw()
            if !unsent {
                transport.send(
                    OutgoingMessage.notification(
                        method: "notifications/cancelled",
                        params: ["requestId": .int(id), "reason": .string(error.message)]
                    )
                )
            }
            let outcome = error == .cancelled && !unsent ? MCPError.cancelledAfterSending : error
            waiter.continuation.resume(returning: .failure(outcome))
        }
    }

    // MARK: Receiving

    private func receive(_ event: MCPTransportEvent) {
        switch event {
        case .oversizedLine:
            // The line could have been the answer to anything that is waiting.
            let error = MCPError.responseTooLarge(limitBytes: limits.maxLineBytes)
            finishStartup(.failure(error))
            for id in waiters.keys.sorted() { abandon(id, because: error) }
        case .line(let line):
            // A line that is not a message is skipped: a server that writes something
            // else to its output is broken, but need not be unusable.
            switch IncomingMessage(line: line) {
            case .response(let id, let outcome): respond(to: id, with: outcome)
            case .request(let id, let method): answer(id, method: method)
            case .notification("notifications/tools/list_changed"): notificationContinuation.yield(.toolListChanged)
            case .notification, nil: break
            }
        }
    }

    /// An answer that matches nothing that is waiting is ignored: it is late, for a
    /// request that was given up, or was never asked for.
    private func respond(to id: Int, with outcome: IncomingMessage.Outcome) {
        if id == startup?.probeID {
            probeAnswered(outcome)
        } else if id == startup?.initializeID {
            initializeAnswered(outcome)
        } else if let waiter = waiters.removeValue(forKey: id) {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: result(of: outcome))
        }
    }

    private func result(of outcome: IncomingMessage.Outcome) -> Result<[String: JSONValue], MCPError> {
        switch outcome {
        case .result(let result):
            .success(result)
        case .error(ErrorCode.missingClientCapability, _, _):
            .failure(.missingClientCapability)
        case .error(ErrorCode.unsupportedProtocolVersion, _, let data):
            .failure(
                .unsupportedProtocolVersion(serverSupports: ToolPayload.strings(data?.objectValue?["supported"]) ?? [])
            )
        case .error(let code, let message, _):
            .failure(.serverError(code: code, message: clipped(message)))
        case .malformed:
            .failure(.invalidResponse(detail: "the answer was neither a result nor an error"))
        }
    }

    /// A request from the server. A legacy server may send them: `ping` gets an empty
    /// result and everything else "method not found", since the app declares no client
    /// capabilities. A modern server must not send requests, and the client must not
    /// write responses, so there it is ignored.
    private func answer(_ id: JSONValue, method: String) {
        if case .ready(let negotiation) = state, negotiation.era == .modern { return }
        transport.send(
            method == "ping"
                ? OutgoingMessage.emptyResult(id: id)
                : OutgoingMessage.error(id: id, code: ErrorCode.methodNotFound, message: "Method not found")
        )
    }

    /// A server's own message, cut to a length that is reasonable to show.
    private func clipped(_ message: String) -> String {
        message.count > limits.maxErrorMessageCharacters
            ? String(message.prefix(limits.maxErrorMessageCharacters)) + "…"
            : message
    }
}
