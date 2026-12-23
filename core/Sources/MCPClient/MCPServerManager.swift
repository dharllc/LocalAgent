import AppCore
import Foundation
import Synchronization

/// The app-wide owner of MCP servers: one process per configured server, shared by every
/// chat, started when first used.
///
/// Nothing here is written to disk. See docs/spec/mcp.md, "The client".
public actor MCPServerManager {
    /// One server's tools, or why they could not be had. A server that fails does not
    /// keep the others' tools from being offered.
    public struct ServerTools: Hashable, Sendable {
        public var serverID: UUID
        public var tools: [MCPToolDescriptor]
        /// The configured program that supplied these tools. Replacing or removing the
        /// entry invalidates its token, even if the same program is later added back.
        public fileprivate(set) var definition: Definition?
        /// Set when the server could not be started or did not give its list.
        public var failure: MCPError?

        public init(serverID: UUID, tools: [MCPToolDescriptor], failure: MCPError? = nil) {
            self.serverID = serverID
            self.tools = tools
            self.failure = failure
        }
    }

    /// The lifetime of one configured program, shared by all its process restarts.
    public final class Definition: Hashable, Sendable {
        public let id = UUID()
        public let launchFingerprint: String
        private let valid = Mutex(true)

        fileprivate init(_ configuration: MCPServerConfiguration) {
            launchFingerprint = configuration.launchFingerprint
        }

        public var isCurrent: Bool { valid.withLock { $0 } }
        fileprivate func invalidate() { valid.withLock { $0 = false } }

        public static func == (lhs: Definition, rhs: Definition) -> Bool { lhs === rhs }
        public func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    /// Calls made to one server since the app was launched. Held in memory only.
    public struct CallStatistics: Hashable, Sendable {
        public var callCount = 0
        /// Calls that threw, other than by being cancelled, or whose result was an error.
        public var failureCount = 0
        /// Over the most recent ``MCPLimits/statisticsSampleCount`` calls. `nil` before
        /// the first call.
        public var medianDuration: Duration?

        public init(callCount: Int = 0, failureCount: Int = 0, medianDuration: Duration? = nil) {
            self.callCount = callCount
            self.failureCount = failureCount
            self.medianDuration = medianDuration
        }
    }

    private struct ToolCache {
        var tools: [MCPToolDescriptor]
        var fetchedAt: Duration
        /// `nil`: until the server says the list changed.
        var freshFor: Duration?
        var isStale = false
    }

    /// A server that is answering.
    private struct Live {
        var connection: MCPConnection
        var transport: any MCPTransport
        var negotiation: MCPConnection.Negotiation
        var cache: ToolCache
        var watching: Task<Void, Never>
        /// Counts the times the server said its tool list changed. A list that was being
        /// read when the count moved may be the old one, or half of each.
        var listChanges = 0
    }

    private typealias Start = Task<Result<MCPConnection, MCPError>, Never>

    private struct Entry {
        var configuration: MCPServerConfiguration
        var definition: Definition
        var status = MCPServerStatus.stopped
        /// Unique to one start, including across removal and re-addition of this name.
        var generation: UUID?
        var starting: Start?
        var live: Live?
        var callCount = 0
        var failureCount = 0
        /// In seconds, oldest first.
        var durations: [Double] = []
        /// What the last process that failed had written to its error stream.
        var lastErrorOutput = ""
    }

    /// What ``detach(_:)`` took out of an entry, still to be shut down (``end(_:)``).
    private struct Detached {
        var live: Live?
        var starting: Start?
    }

    private let launcher: any MCPServerLaunching
    private let client: MCPClientInfo
    private let clock: MCPClock
    private let limits: MCPLimits
    private let versions: MCPProtocolVersions

    private var entries: [UUID: Entry] = [:]
    /// Set by ``shutDown()``, and never cleared.
    private var isShutDown = false
    /// The shutting down of processes that is still under way, whoever asked for it: a
    /// stop, a restart, a changed configuration. ``shutDown()`` waits for every one.
    private var ending: [UUID: Task<Void, Never>] = [:]
    private var subscribers: [UUID: AsyncStream<[UUID: MCPServerStatus]>.Continuation] = [:]

    /// - Parameters:
    ///   - client: How the app names itself to servers.
    ///   - launcher: `nil` for the app's own: child processes, with the same limits and clock.
    public init(
        client: MCPClientInfo,
        launcher: (any MCPServerLaunching)? = nil,
        clock: MCPClock = .continuous,
        limits: MCPLimits = MCPLimits(),
        versions: MCPProtocolVersions = .supported
    ) {
        self.client = client
        self.launcher = launcher ?? ProcessLauncher(limits: limits, clock: clock)
        self.clock = clock
        self.limits = limits
        self.versions = versions
    }

    // MARK: Configuration

    /// Makes the manager's servers match `configurations`.
    ///
    /// - A server no longer listed is stopped and forgotten, its statistics with it.
    /// - A server that was switched off is stopped.
    /// - A server whose command, arguments or environment changed is stopped; it starts
    ///   again, as now configured, when it is next used.
    /// - Any other change (the name, the tools switched off) leaves the process alone.
    /// - A new server is not started until it is used.
    public func setConfigurations(_ configurations: [MCPServerConfiguration]) async {
        let incoming = Dictionary(configurations.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var detached: [Detached] = []
        for id in entries.keys where incoming[id] == nil {
            entries[id]?.definition.invalidate()
            detached.append(detach(id))
            entries[id] = nil
        }
        for configuration in incoming.values {
            guard let existing = entries[configuration.id] else {
                entries[configuration.id] = Entry(configuration: configuration, definition: Definition(configuration))
                continue
            }
            entries[configuration.id]?.configuration = configuration
            let changed = existing.definition.launchFingerprint != configuration.launchFingerprint
            if changed {
                existing.definition.invalidate()
                entries[configuration.id]?.definition = Definition(configuration)
            }
            if !configuration.isEnabled || changed {
                detached.append(detach(configuration.id))
            }
        }
        publish()
        await end(detached)
    }

    /// The servers the manager knows, as last set.
    public var configurations: [MCPServerConfiguration] {
        entries.values.map(\.configuration)
    }

    // MARK: Status

    /// `.stopped` for a server that is not configured.
    public func status(of serverID: UUID) -> MCPServerStatus {
        entries[serverID]?.status ?? .stopped
    }

    /// Every configured server's status.
    public var statuses: [UUID: MCPServerStatus] {
        entries.mapValues(\.status)
    }

    /// Every configured server's status, now and again after each change. Only the latest
    /// is kept for a reader that falls behind.
    ///
    /// It also emits when a running server's tool list was read again and came back
    /// different in any way: a name, a title, a description, a schema, a hint, or the
    /// order. The status carries only the number of tools, and would not show that. A
    /// reader that shows tools reads them again (``knownTools(of:)``) on every element.
    public func statusUpdates() -> AsyncStream<[UUID: MCPServerStatus]> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: [UUID: MCPServerStatus].self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let token = UUID()
        subscribers[token] = continuation
        continuation.onTermination = { _ in Task { await self.unsubscribe(token) } }
        continuation.yield(statuses)
        return stream
    }

    private func unsubscribe(_ token: UUID) {
        subscribers[token] = nil
    }

    /// For tests: readers of ``statusUpdates()`` that have not gone away.
    var subscriberCount: Int { subscribers.count }

    /// - Returns: Whether the status changed, and so was published.
    @discardableResult
    private func setStatus(_ status: MCPServerStatus, of serverID: UUID) -> Bool {
        guard let current = entries[serverID]?.status, current != status else { return false }
        entries[serverID]?.status = status
        publish()
        return true
    }

    private func publish() {
        let statuses = statuses
        for subscriber in subscribers.values { subscriber.yield(statuses) }
    }

    /// The end of what the server's process wrote to its error stream: the running
    /// process's, or else that of the last one that failed. For showing in Settings why a
    /// server does not start. It is whatever the server chose to write, is held in memory
    /// only, and must not be stored or logged.
    public func errorOutput(of serverID: UUID) -> String {
        entries[serverID]?.live?.transport.errorOutput ?? entries[serverID]?.lastErrorOutput ?? ""
    }

    // MARK: Starting and stopping

    /// Starts the server now if it is not running, waits until it answers or fails, and
    /// reports. For a Test button. A server that is switched off is not started.
    @discardableResult
    public func start(_ serverID: UUID) async -> MCPServerStatus {
        _ = try? await running(serverID)
        return status(of: serverID)
    }

    /// Stops the server, starts it again, and reports.
    @discardableResult
    public func restart(_ serverID: UUID) async -> MCPServerStatus {
        await stop(serverID)
        return await start(serverID)
    }

    /// Stops the server's process. It starts again when it is next used.
    public func stop(_ serverID: UUID) async {
        let detached = detach(serverID)
        await end([detached])
    }

    /// Stops every server's process, all at once, and returns when they have gone. Each
    /// starts again when it is next used; ``shutDown()`` is the one that is final.
    public func stopAll() async {
        let detached = entries.keys.map { detach($0) }
        await end(detached)
    }

    /// Stops every server's process like ``stopAll()``, for good. For when the app quits.
    ///
    /// From the moment this is called, and for the rest of the manager's life, nothing is
    /// started: ``start(_:)``, ``restart(_:)``, ``tools(of:includingDisabled:refresh:)`` and
    /// ``callTool(serverID:name:arguments:timeout:)`` fail with ``MCPError/shutDown``. A
    /// tool turn still running while the app quits can therefore not bring a server back
    /// in the moments before the app's process ends.
    ///
    /// Why nothing can be started afterwards, whatever was under way:
    ///
    /// - A process is launched in one place, the head of ``start(_:generation:)``, and only
    ///   for a start that is still its server's current one. This marks every start there
    ///   is as no longer current before it first waits for anything, so a start that had
    ///   been asked for and had not yet launched its process launches none.
    /// - A new start is made in one place, ``running(_:)``, which refuses from now on. So a
    ///   call, a listing or a restart that was waiting inside the manager when this ran
    ///   finds, when it goes on, that there is nothing to start.
    ///
    /// It returns when every process has gone: the ones it stopped, and the ones a stop, a
    /// restart or a changed configuration was still shutting down when it was called.
    public func shutDown() async {
        isShutDown = true
        await stopAll()
        for underWay in Array(ending.values) { await underWay.value }
    }

    /// Takes the server's process, running or starting, out of its entry, and marks the
    /// server stopped. Requests waiting on it fail with ``MCPError/serverStopped``.
    private func detach(_ serverID: UUID) -> Detached {
        let detached = Detached(live: entries[serverID]?.live, starting: entries[serverID]?.starting)
        entries[serverID]?.generation = nil
        entries[serverID]?.live = nil
        entries[serverID]?.starting = nil
        detached.live?.watching.cancel()
        detached.starting?.cancel()
        setStatus(.stopped, of: serverID)
        return detached
    }

    /// Shuts down what was detached, all at once, and returns when the processes have gone.
    /// While it is under way it is listed in ``ending``, for ``shutDown()`` to wait for.
    private func end(_ detached: [Detached]) async {
        let processes = detached.filter { $0.live != nil || $0.starting != nil }
        guard !processes.isEmpty else { return }
        let underWay = Task {
            await withTaskGroup(of: Void.self) { group in
                for item in processes {
                    group.addTask {
                        await item.live?.connection.close()
                        // A start that was under way closes its own connection.
                        _ = await item.starting?.value
                    }
                }
            }
        }
        let token = UUID()
        ending[token] = underWay
        await underWay.value
        ending[token] = nil
    }

    /// The server's connection, starting the server if it is not running. Callers that
    /// arrive while it is starting wait for the same start.
    private func running(_ serverID: UUID) async throws(MCPError) -> (connection: MCPConnection, isNew: Bool) {
        guard !isShutDown else { throw .shutDown }
        guard let entry = entries[serverID] else { throw .unknownServer }
        guard entry.configuration.isEnabled else { throw .serverDisabled }
        if let live = entry.live { return (live.connection, false) }
        let starting = entry.starting ?? beginStart(entry.configuration)
        return (try await Self.outcome(of: starting).get(), true)
    }

    /// How a start ends, or ``MCPError/cancelled`` as soon as the caller is cancelled.
    ///
    /// A caller that is cancelled (Stop was pressed) stops waiting at once. The start
    /// itself goes on: the process is every chat's, and others may be waiting for it.
    private static func outcome(of starting: Start) async -> Result<MCPConnection, MCPError> {
        let waiter = StartWaiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.wait(continuation)
                Task { waiter.finish(await starting.value) }
            }
        } onCancel: {
            waiter.finish(.failure(.cancelled))
        }
    }

    /// One caller's wait for a start: answered once, by the start or by the caller's
    /// cancellation, whichever is first.
    private final class StartWaiter: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Result<MCPConnection, MCPError>, Never>?
            /// Set when the answer came before the wait began: the caller was already cancelled.
            var early: Result<MCPConnection, MCPError>?
            var isAnswered = false
        }

        private let state = Mutex(State())

        func wait(_ continuation: CheckedContinuation<Result<MCPConnection, MCPError>, Never>) {
            let early = state.withLock { state -> Result<MCPConnection, MCPError>? in
                if state.early == nil { state.continuation = continuation }
                return state.early
            }
            if let early { continuation.resume(returning: early) }
        }

        func finish(_ outcome: Result<MCPConnection, MCPError>) {
            let continuation = state.withLock { state -> CheckedContinuation<Result<MCPConnection, MCPError>, Never>? in
                guard !state.isAnswered else { return nil }
                state.isAnswered = true
                if state.continuation == nil { state.early = outcome }
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume(returning: outcome)
        }
    }

    private func beginStart(_ configuration: MCPServerConfiguration) -> Start {
        let generation = UUID()
        let starting = Start { await self.start(configuration, generation: generation) }
        entries[configuration.id]?.generation = generation
        entries[configuration.id]?.starting = starting
        setStatus(.starting, of: configuration.id)
        return starting
    }

    /// Starts the process, finds out what it speaks, and takes its tool list.
    ///
    /// This is the only place a process is launched. It runs in a task of its own, which
    /// may get its turn after the server was stopped, removed or reconfigured, or after
    /// ``shutDown()``: each of those makes this start no longer the server's current one,
    /// and a start that is not current launches nothing. The check and the launch are one
    /// stretch of the actor, with no wait between them.
    private func start(
        _ configuration: MCPServerConfiguration,
        generation: UUID
    ) async -> Result<MCPConnection, MCPError> {
        let id = configuration.id
        guard !isShutDown, entries[id]?.generation == generation else { return .failure(.serverStopped) }
        let transport: any MCPTransport
        do throws(MCPError) {
            transport = try launcher.launch(configuration)
        } catch {
            return startFailed(id, generation: generation, error: error, errorOutput: "")
        }
        let connection = MCPConnection(
            serverID: id,
            transport: transport,
            client: client,
            clock: clock,
            limits: limits,
            versions: versions
        )
        // What the start fails with if the server was stopped, removed or reconfigured
        // while it was starting.
        var failure = MCPError.serverStopped
        do throws(MCPError) {
            let negotiation = try await connection.start()
            let listing = try await connection.listTools()
            if entries[id]?.generation == generation {
                let watching = Task {
                    for await notification in connection.notifications {
                        self.received(notification, from: id, generation: generation)
                    }
                }
                let cache = ToolCache(tools: listing.tools, fetchedAt: clock.now(), freshFor: listing.freshFor)
                entries[id]?.live = Live(
                    connection: connection,
                    transport: transport,
                    negotiation: negotiation,
                    cache: cache,
                    watching: watching
                )
                entries[id]?.starting = nil
                setRunning(id)
                return .success(connection)
            }
        } catch {
            failure = error
        }
        await connection.close()
        return startFailed(id, generation: generation, error: failure, errorOutput: transport.errorOutput)
    }

    private func startFailed(
        _ serverID: UUID,
        generation: UUID,
        error: MCPError,
        errorOutput: String
    ) -> Result<MCPConnection, MCPError> {
        guard entries[serverID]?.generation == generation else { return .failure(.serverStopped) }
        entries[serverID]?.starting = nil
        entries[serverID]?.lastErrorOutput = errorOutput
        // Nothing from a conversation has been sent to this process, so whatever the
        // server said in refusing is safe to show.
        setStatus(.failed(reason: error.message), of: serverID)
        return .failure(error)
    }

    /// - Returns: Whether the status changed, and so was published.
    @discardableResult
    private func setRunning(_ serverID: UUID) -> Bool {
        guard let live = entries[serverID]?.live else { return false }
        return setStatus(
            .running(
                toolCount: live.cache.tools.count,
                era: live.negotiation.era,
                protocolVersion: live.negotiation.protocolVersion
            ),
            of: serverID
        )
    }

    private func received(_ notification: MCPConnection.Notification, from serverID: UUID, generation: UUID) {
        // Only from the process that is the server's current one.
        if let entry = entries[serverID], entry.generation == generation, let live = entry.live {
            switch notification {
            case .toolListChanged:
                entries[serverID]?.live?.cache.isStale = true
                // For a list that is being read at this moment: see `list(_:from:)`.
                entries[serverID]?.live?.listChanges += 1
            case .closed:
                entries[serverID]?.lastErrorOutput = live.transport.errorOutput
                entries[serverID]?.live = nil
                // The app's own words: by now the process may have been sent a conversation's
                // tool arguments, so nothing it wrote goes into the reason.
                setStatus(.failed(reason: MCPError.serverExited.message), of: serverID)
            }
        }
    }

    // MARK: Tools

    /// The tools of each of these servers, in the order asked for, starting any server
    /// that is not running.
    ///
    /// A list is cached and asked for again when it is stale: for a modern server, when
    /// the time the server gave it (`ttlMs`) has passed; for a legacy one, when the
    /// server has said it changed (`notifications/tools/list_changed`).
    ///
    /// - Parameters:
    ///   - includingDisabled: Also the tools switched off in the server's configuration.
    ///     For Settings, which shows the switches.
    ///   - refresh: Ask every server again, whatever is cached.
    public func tools(
        of serverIDs: [UUID],
        includingDisabled: Bool = false,
        refresh: Bool = false
    ) async -> [ServerTools] {
        await withTaskGroup(of: ServerTools.self) { group in
            for serverID in Set(serverIDs) {
                group.addTask { await self.tools(of: serverID, includingDisabled: includingDisabled, refresh: refresh) }
            }
            var found: [UUID: ServerTools] = [:]
            for await tools in group { found[tools.serverID] = tools }
            return serverIDs.compactMap { found[$0] }
        }
    }

    private func tools(of serverID: UUID, includingDisabled: Bool, refresh: Bool) async -> ServerTools {
        do throws(MCPError) {
            let (connection, isNew) = try await running(serverID)
            var tools: [MCPToolDescriptor] = []
            if let cached = entries[serverID]?.live?.cache.tools { tools = cached }
            // A server just started has just given its list.
            if !isNew, refresh || !isFresh(entries[serverID]?.live?.cache) {
                tools = try await list(serverID, from: connection)
            }
            guard let entry = entries[serverID], entry.live?.connection === connection else { throw .serverStopped }
            if !includingDisabled { tools.removeAll { entry.configuration.disabledTools.contains($0.name) } }
            var result = ServerTools(serverID: serverID, tools: tools)
            result.definition = entry.definition
            return result
        } catch {
            return ServerTools(serverID: serverID, tools: [], failure: error)
        }
    }

    /// Asks a running server for its tool list and keeps it.
    ///
    /// **A change the server announces while the list is being read is not lost.** A list
    /// comes a page at a time. If the server says in the middle that its list changed
    /// (`notifications/tools/list_changed`), what was read may be the old list, or pages of
    /// both. So the list is asked for again at once, up to ``MCPLimits/toolListAttempts``
    /// times in all; and if the server was still announcing changes during the last of
    /// them, that list is used and kept marked as stale, so the next use asks again.
    ///
    /// **Whoever shows the tools is told of any change to them**, not only of a change in
    /// their number: see ``statusUpdates()``.
    private func list(
        _ serverID: UUID,
        from connection: MCPConnection,
        attempt: Int = 1
    ) async throws(MCPError) -> [MCPToolDescriptor] {
        let changesBefore = entries[serverID]?.live?.listChanges
        let listing = try await connection.listTools()
        // Another process has taken this one's place meanwhile. Its list is its own.
        guard let live = entries[serverID]?.live, live.connection === connection else { return listing.tools }
        let changedMeanwhile = live.listChanges != changesBefore
        if changedMeanwhile, attempt < limits.toolListAttempts {
            return try await list(serverID, from: connection, attempt: attempt + 1)
        }
        entries[serverID]?.live?.cache = ToolCache(
            tools: listing.tools,
            fetchedAt: clock.now(),
            freshFor: listing.freshFor,
            isStale: changedMeanwhile
        )
        // The status tells of a change in the number of tools. Any other change to the
        // list is told here.
        if !setRunning(serverID), live.cache.tools != listing.tools { publish() }
        return listing.tools
    }

    /// The tools a running server last listed, switched off or not, without asking it and
    /// without starting it. `nil` for a server that is not running. For Settings and the
    /// chat's menu, which show what is known and must not start anything.
    public func knownTools(of serverID: UUID) -> [MCPToolDescriptor]? {
        entries[serverID]?.live?.cache.tools
    }

    /// For tests: how often the server's running process has said its tool list changed.
    /// `nil` for a server that is not running.
    func toolListChangeCount(of serverID: UUID) -> Int? {
        entries[serverID]?.live?.listChanges
    }

    private func isFresh(_ cache: ToolCache?) -> Bool {
        guard let cache, !cache.isStale else { return false }
        guard let freshFor = cache.freshFor else { return true }
        return clock.now() < cache.fetchedAt + freshFor
    }

    /// Calls a tool of a server, starting the server if it is not running.
    ///
    /// The caller is responsible for the permission gate: this performs the call.
    ///
    /// - Parameters:
    ///   - timeout: ``MCPLimits/callTimeout`` when `nil`.
    ///   - launch: What the server started when the call was made
    ///     (`MCPServerConfiguration.launchFingerprint`), when the caller knows. The user
    ///     was asked about a call to that program. If the server has since been given
    ///     another command, other arguments or another environment, the call is not sent
    ///     to the program that took its place: it fails with ``MCPError/serverChanged``.
    /// - Throws: ``MCPError``. Its ``MCPError/message`` is fit to give the model as the
    ///   result; ``AppCore/MCPToolCallResult/init(failure:)`` makes that result.
    public func callTool(
        serverID: UUID,
        name: String,
        arguments: [String: JSONValue],
        timeout: Duration? = nil,
        launching launch: String? = nil,
        definition: Definition? = nil
    ) async throws(MCPError) -> MCPToolCallResult {
        guard let entry = entries[serverID] else { throw .unknownServer }
        // A process is only ever its server's present configuration's (a change of what is
        // started stops it at once), so checking the configuration here is checking the
        // process the call would reach.
        if let definition, entry.definition != definition { throw .serverChanged }
        if let launch, entry.definition.launchFingerprint != launch { throw .serverChanged }
        guard !entry.configuration.disabledTools.contains(name) else { throw .toolDisabled(name: name) }
        let connection = try await running(serverID).connection
        guard let current = entries[serverID], current.definition === entry.definition,
            current.live?.connection === connection
        else { throw .serverStopped }
        guard !current.configuration.disabledTools.contains(name) else { throw .toolDisabled(name: name) }
        let began = clock.now()
        let outcome: Result<MCPToolCallResult, MCPError>
        do throws(MCPError) {
            outcome = .success(try await connection.callTool(name: name, arguments: arguments, timeout: timeout))
        } catch {
            outcome = .failure(error)
        }
        // A call that was cancelled before it was written never reached the server, and is
        // not counted.
        if outcome != .failure(.cancelled) { record(outcome, taking: clock.now() - began, for: serverID) }
        return try outcome.get()
    }

    // MARK: Statistics

    /// Calls made to the server since the app was launched, or since the server was added.
    public func statistics(of serverID: UUID) -> CallStatistics {
        guard let entry = entries[serverID] else { return CallStatistics() }
        return CallStatistics(
            callCount: entry.callCount,
            failureCount: entry.failureCount,
            medianDuration: Statistics.median(entry.durations).map { .seconds($0) }
        )
    }

    private func record(_ outcome: Result<MCPToolCallResult, MCPError>, taking duration: Duration, for serverID: UUID) {
        let failed =
            switch outcome {
            case .success(let result): result.isError
            case .failure(let error): error != .cancelledAfterSending
            }
        entries[serverID]?.callCount += 1
        entries[serverID]?.failureCount += failed ? 1 : 0
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        entries[serverID]?.durations.append(seconds)
        if let count = entries[serverID]?.durations.count, count > limits.statisticsSampleCount {
            entries[serverID]?.durations.removeFirst(count - limits.statisticsSampleCount)
        }
    }
}
