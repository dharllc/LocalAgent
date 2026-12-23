import Foundation

/// Every size, count and time limit the MCP client applies. The defaults are the ones in
/// docs/spec/mcp.md, "Limits and timeouts".
public struct MCPLimits: Hashable, Sendable {
    // MARK: Reading

    /// The longest line read from a server, in bytes. A longer one is dropped and every
    /// request then waiting fails, so that a broken server cannot exhaust memory.
    public var maxLineBytes = 8 * 1_048_576
    /// Bytes kept of what a server wrote to its error stream: the end of it.
    public var errorOutputTailBytes = 8_192
    /// Lines read from a server that may wait for the client to handle them. While this
    /// many wait, or ``maxBacklogBytes`` of them, nothing more is read from the server, so
    /// that one writing faster than it is handled is slowed down instead of held in memory.
    public var maxBacklogLines = 1_024
    /// Bytes of lines that may wait for the client to handle them. The line that reaches
    /// the limit is still taken whole.
    public var maxBacklogBytes = 16 * 1_048_576

    // MARK: Writing

    /// Bytes that may wait to be written to a server that is not reading its input. While
    /// this many wait, a further line for it is dropped.
    public var maxUnsentBytes = 16 * 1_048_576

    // MARK: Starting

    /// How long the `server/discover` probe is given before `initialize` is sent as well.
    /// Also how long a probe still unanswered is waited for once `initialize` was refused.
    public var probeWait: Duration = .seconds(2)
    /// How long a server has, from being started, to answer the probe or the handshake.
    public var startupLimit: Duration = .seconds(60)

    // MARK: Requests

    /// How long one page of a tool list may take.
    public var listTimeout: Duration = .seconds(30)
    /// How long a tool call may take when the caller gives no limit.
    public var callTimeout: Duration = .seconds(120)
    /// Pages of a tool list followed before the list is refused as endless.
    public var maxToolListPages = 100
    /// How often a tool list is asked for in one go when the server says, while the list
    /// is being read, that it changed. After the last, the list is used and left marked as
    /// stale, so that the next use asks again.
    public var toolListAttempts = 3
    /// Characters kept of an error message a server sent.
    public var maxErrorMessageCharacters = 2_000

    // MARK: Stopping

    /// How long a server has to exit once its input is closed, before it is sent `SIGTERM`.
    public var exitGrace: Duration = .seconds(2)
    /// How long it then has before its process group is sent `SIGKILL`.
    public var terminateGrace: Duration = .seconds(2)

    // MARK: Statistics

    /// Call durations kept per server for the median: the most recent ones.
    public var statisticsSampleCount = 1_000

    public init() {}
}

/// The protocol revisions the client speaks, most preferred first in each list.
public struct MCPProtocolVersions: Hashable, Sendable {
    /// Revisions without a handshake. The first is what the probe asks for.
    public var modern: [String]
    /// Revisions with the `initialize` handshake. The first is what the handshake asks for.
    public var legacy: [String]

    public init(modern: [String], legacy: [String]) {
        self.modern = modern
        self.legacy = legacy
    }

    /// 2026-07-28 for the modern era. For the legacy one, 2025-11-25 and the three
    /// revisions before it, whose tool messages are a subset of its own.
    public static let supported = MCPProtocolVersions(
        modern: ["2026-07-28"],
        legacy: ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    )
}

/// How the app names itself to a server.
public struct MCPClientInfo: Hashable, Sendable {
    public var name: String
    public var version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

/// The client's view of an injected clock: time elapsed since it was made, and a sleep.
/// Erasing the clock here keeps the client's types non-generic while tests still drive
/// every wait with a manual clock.
public struct MCPClock: Sendable {
    public let now: @Sendable () -> Duration
    public let sleep: @Sendable (Duration) async throws -> Void

    public init<C: Clock<Duration>>(_ clock: C) {
        let origin = clock.now
        now = { origin.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
    }

    /// Real time.
    public static var continuous: MCPClock { MCPClock(ContinuousClock()) }
}
