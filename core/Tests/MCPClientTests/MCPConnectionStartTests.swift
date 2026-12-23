import AppCore
import Foundation
import Testing

@testable import MCPClient

/// A connection over a scripted transport, on a clock the test moves.
struct Harness: Sendable {
    static let serverID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    let transport: ScriptedTransport
    let clock = ManualClock()
    let connection: MCPConnection

    /// - Parameter script: `nil` for a server the test answers for by hand.
    init(script: ServerScript? = nil, limits: MCPLimits = MCPLimits(), versions: MCPProtocolVersions = .supported) {
        transport = ScriptedTransport(script: script)
        connection = MCPConnection(
            serverID: Self.serverID,
            transport: transport,
            client: testClient,
            clock: MCPClock(clock),
            limits: limits,
            versions: versions
        )
    }

    /// A connection that has started against a server of this era.
    static func started(_ era: ServerScript.Era, limits: MCPLimits = MCPLimits()) async throws -> Harness {
        var script = ServerScript()
        script.era = era
        let harness = Harness(script: script, limits: limits)
        _ = try await harness.connection.start()
        return harness
    }

    /// A connection to a modern server that has started, with the test answering for the
    /// server from here on.
    static func startedByHand() async throws -> Harness {
        let harness = Harness()
        let start = harness.startTask()
        harness.answer(try await harness.transport.waitForSent("server/discover"), result: discoverResult)
        _ = try await start.value.get()
        return harness
    }

    /// Starts in the background, so the test can play the server.
    func startTask() -> Task<Result<MCPConnection.Negotiation, MCPError>, Never> {
        Task {
            do throws(MCPError) {
                return .success(try await connection.start())
            } catch {
                return .failure(error)
            }
        }
    }

    func answer(_ request: JSONValue, result: JSONValue) {
        transport.receive(["jsonrpc": "2.0", "id": request.id, "result": result])
    }

    func answer(_ request: JSONValue, error code: Int, _ message: String = "No", data: JSONValue? = nil) {
        var error: [String: JSONValue] = ["code": .int(code), "message": .string(message)]
        error["data"] = data
        transport.receive(["jsonrpc": "2.0", "id": request.id, "error": .object(error)])
    }

    static let discoverResult: JSONValue = [
        "resultType": "complete", "supportedVersions": ["2026-07-28"], "capabilities": ["tools": [:]],
        "ttlMs": 3_600_000, "cacheScope": "public",
    ]

    static let initializeResult: JSONValue = [
        "protocolVersion": "2025-11-25", "capabilities": ["tools": ["listChanged": true]],
        "serverInfo": ["name": "old", "version": "1"],
    ]
}

/// How the client tells the two eras apart. The server here is played by hand, so each
/// test says exactly what arrived and when.
@Suite("Starting a connection")
struct MCPConnectionStartTests {
    static let modern = MCPConnection.Negotiation(era: .modern, protocolVersion: "2026-07-28")
    static let legacy = MCPConnection.Negotiation(era: .legacy, protocolVersion: "2025-11-25")

    // MARK: The probe

    @Test("The probe is server/discover in the modern form, with no client capabilities")
    func probeIsModernDiscover() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        #expect(
            probe == [
                "jsonrpc": "2.0", "id": 1, "method": "server/discover",
                "params": [
                    "_meta": [
                        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                        "io.modelcontextprotocol/clientCapabilities": [:],
                        "io.modelcontextprotocol/clientInfo": ["name": "LocalAgent Tests", "version": "1.2.3"],
                    ]
                ],
            ]
        )
        harness.answer(probe, result: Harness.discoverResult)
        #expect(await start.value == .success(Self.modern))
        // Nothing of the handshake was written, and the waits were given up.
        #expect(harness.transport.methods == ["server/discover"])
        try await harness.clock.waitForSleepers(0)
    }

    @Test("A discover result means a modern server")
    func discoverResultIsModern() async throws {
        let harness = try await Harness.started(.modern)
        #expect(harness.transport.methods == ["server/discover"])
        // Every later request says its version; there is no handshake to remember it.
        _ = try await harness.connection.listTools()
        let list = try #require(harness.transport.sent("tools/list").first)
        #expect(
            list["params"]["_meta"]
                == OutgoingMessage.requestMetadata(version: "2026-07-28", client: testClient)
        )
    }

    @Test("An unsupported-version error means a modern server: a version from its list is used")
    func unsupportedVersionErrorIsModern() async throws {
        let harness = Harness(
            versions: MCPProtocolVersions(modern: ["2099-01-01", "2026-07-28"], legacy: ["2025-11-25"])
        )
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        #expect(probe["params"]["_meta"]["io.modelcontextprotocol/protocolVersion"] == "2099-01-01")
        harness.answer(
            probe,
            error: -32022,
            "Unsupported protocol version",
            data: ["supported": ["2026-07-28", "2025-11-25"], "requested": "2099-01-01"]
        )
        #expect(await start.value == .success(Self.modern))
        // No falling back to the handshake, although the server listed a legacy version too.
        #expect(harness.transport.methods == ["server/discover"])

        harness.transport.updateScript { $0.era = .modern }
        _ = try await harness.connection.listTools()
        let list = try #require(harness.transport.sent("tools/list").first)
        #expect(list["params"]["_meta"]["io.modelcontextprotocol/protocolVersion"] == "2026-07-28")
    }

    @Test("A modern server with no version in common is an error, not a legacy server")
    func noVersionInCommon() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        harness.answer(probe, error: -32022, data: ["supported": ["2027-03-01"], "requested": "2026-07-28"])
        #expect(await start.value == .failure(.unsupportedProtocolVersion(serverSupports: ["2027-03-01"])))
        #expect(harness.transport.methods == ["server/discover"])
        #expect(harness.transport.closeCount >= 1)
    }

    @Test("An unsupported-version error that lists nothing is an error too")
    func unsupportedVersionWithoutAList() async throws {
        let harness = Harness()
        let start = harness.startTask()
        harness.answer(try await harness.transport.waitForSent("server/discover"), error: -32022)
        #expect(await start.value == .failure(.unsupportedProtocolVersion(serverSupports: [])))
    }

    @Test("A discover result that offers only other versions is an error")
    func discoverOffersOnlyOtherVersions() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        harness.answer(probe, result: ["supportedVersions": ["2027-03-01", "2027-09-01"]])
        #expect(
            await start.value == .failure(.unsupportedProtocolVersion(serverSupports: ["2027-03-01", "2027-09-01"]))
        )
    }

    @Test("A modern server that demands a client capability cannot be used")
    func probeNeedsACapability() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        harness.answer(probe, error: -32021, data: ["requiredCapabilities": ["elicitation": [:]]])
        #expect(await start.value == .failure(.missingClientCapability))
        #expect(harness.transport.methods == ["server/discover"])
    }

    // MARK: Falling back

    @Test(
        "Any other error means a legacy server, whatever its code: the handshake follows at once",
        arguments: [-32601, -32602, -32600, -32603, -32000, -1, 0, 12345]
    )
    func otherErrorIsLegacy(code: Int) async throws {
        let harness = Harness()
        let start = harness.startTask()
        harness.answer(try await harness.transport.waitForSent("server/discover"), error: code)
        let initialize = try await harness.transport.waitForSent("initialize")
        #expect(
            initialize == [
                "jsonrpc": "2.0", "id": 2, "method": "initialize",
                "params": [
                    "protocolVersion": "2025-11-25", "capabilities": [:],
                    "clientInfo": ["name": "LocalAgent Tests", "version": "1.2.3"],
                ],
            ]
        )
        harness.answer(initialize, result: Harness.initializeResult)
        #expect(await start.value == .success(Self.legacy))
        #expect(harness.transport.methods == ["server/discover", "initialize", "notifications/initialized"])
        #expect(harness.transport.sent.last == ["jsonrpc": "2.0", "method": "notifications/initialized"])
        try await harness.clock.waitForSleepers(0)
    }

    @Test("An answer to the probe that is no discover result means a legacy server")
    func oddProbeAnswerIsLegacy() async throws {
        for answer: JSONValue in [["result": ["ok": true]], ["result": "pong"], [:]] {
            let harness = Harness()
            let start = harness.startTask()
            let probe = try await harness.transport.waitForSent("server/discover")
            var message = answer.objectValue ?? [:]
            message["jsonrpc"] = "2.0"
            message["id"] = probe.id
            harness.transport.receive(.object(message))
            harness.answer(try await harness.transport.waitForSent("initialize"), result: Harness.initializeResult)
            #expect(await start.value == .success(Self.legacy))
        }
    }

    @Test("A legacy server may answer with an older revision the client knows")
    func olderLegacyRevision() async throws {
        let harness = Harness()
        let start = harness.startTask()
        harness.answer(try await harness.transport.waitForSent("server/discover"), error: -32601)
        harness.answer(try await harness.transport.waitForSent("initialize"), result: ["protocolVersion": "2024-11-05"])
        #expect(
            await start.value
                == .success(MCPConnection.Negotiation(era: .legacy, protocolVersion: "2024-11-05", offersTools: false))
        )
        // It declared no tools, so it is not asked for any.
        #expect(try await harness.connection.listTools() == MCPConnection.ToolListing(tools: [], freshFor: nil))
        #expect(harness.transport.sent("tools/list").isEmpty)
    }

    @Test("A modern server that declares no tools is not asked for any")
    func modernServerWithoutTools() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        harness.answer(probe, result: ["supportedVersions": ["2026-07-28"], "capabilities": ["resources": [:]]])
        #expect(
            await start.value
                == .success(MCPConnection.Negotiation(era: .modern, protocolVersion: "2026-07-28", offersTools: false))
        )
        #expect(try await harness.connection.listTools().tools.isEmpty)
        #expect(harness.transport.methods == ["server/discover"])
    }

    @Test("A server that says nothing to the probe is sent the handshake after a short wait")
    func silenceThenHandshake() async throws {
        let harness = Harness()
        let start = harness.startTask()
        try await harness.transport.waitForSent("server/discover")
        // Two waits: the short one for the probe, and the limit on the whole start.
        try await harness.clock.waitForSleepers(2)
        #expect(harness.clock.remaining == [.seconds(2), .seconds(60)])

        harness.clock.advance(by: .milliseconds(1_999))
        #expect(harness.transport.methods == ["server/discover"])
        harness.clock.advance(by: .milliseconds(1))
        let initialize = try await harness.transport.waitForSent("initialize")
        harness.answer(initialize, result: Harness.initializeResult)
        #expect(await start.value == .success(Self.legacy))
        #expect(harness.transport.methods == ["server/discover", "initialize", "notifications/initialized"])
    }

    @Test("A slow modern server answers the probe after the handshake was sent: it is modern")
    func slowModernServer() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        try await harness.clock.waitForSleepers(2)
        harness.clock.advance(by: .seconds(2))
        let initialize = try await harness.transport.waitForSent("initialize")

        harness.answer(probe, result: Harness.discoverResult)
        #expect(await start.value == .success(Self.modern))
        // Its refusal of the handshake comes late and is ignored.
        harness.answer(initialize, error: -32601, "Method not found")
        harness.transport.updateScript { $0.era = .modern }
        #expect(try await harness.connection.listTools().tools.map(\.name) == ["echo"])
        #expect(harness.transport.sent("notifications/initialized").isEmpty)
    }

    @Test("A slow legacy server refuses the probe after the handshake was sent: the handshake still decides")
    func slowLegacyServer() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        try await harness.clock.waitForSleepers(2)
        harness.clock.advance(by: .seconds(2))
        let initialize = try await harness.transport.waitForSent("initialize")

        harness.answer(probe, error: -32601, "Method not found")
        harness.answer(initialize, result: Harness.initializeResult)
        #expect(await start.value == .success(Self.legacy))
        // The handshake was sent once.
        #expect(harness.transport.sent("initialize").count == 1)
    }

    @Test("The short wait ending changes nothing once the handshake is under way")
    func probeWaitAfterFallback() async throws {
        let harness = Harness()
        let start = harness.startTask()
        harness.answer(try await harness.transport.waitForSent("server/discover"), error: -32601)
        let initialize = try await harness.transport.waitForSent("initialize")
        try await harness.clock.waitForSleepers(2)
        harness.clock.advance(by: .seconds(30))
        try await harness.clock.waitForSleepers(1)
        #expect(harness.transport.sent("initialize").count == 1)
        harness.answer(initialize, result: Harness.initializeResult)
        #expect(await start.value == .success(Self.legacy))
    }

    // MARK: The handshake failing

    @Test("A legacy server that refuses the handshake cannot be used; its own words are kept")
    func handshakeRefused() async throws {
        let harness = Harness()
        let start = harness.startTask()
        harness.answer(try await harness.transport.waitForSent("server/discover"), error: -32601)
        harness.answer(
            try await harness.transport.waitForSent("initialize"),
            error: -32602,
            "Unsupported protocol version"
        )
        #expect(await start.value == .failure(.handshakeRefused(message: "Unsupported protocol version")))
        #expect(harness.transport.closeCount >= 1)
        #expect(harness.transport.sent("notifications/initialized").isEmpty)
    }

    @Test("A handshake answered with a revision the client does not know ends the connection")
    func handshakeWithUnknownRevision() async throws {
        let harness = Harness()
        let start = harness.startTask()
        harness.answer(try await harness.transport.waitForSent("server/discover"), error: -32601)
        harness.answer(try await harness.transport.waitForSent("initialize"), result: ["protocolVersion": "2023-01-01"])
        #expect(await start.value == .failure(.unsupportedProtocolVersion(serverSupports: ["2023-01-01"])))
        #expect(harness.transport.sent("notifications/initialized").isEmpty)
    }

    @Test("A handshake answer that is not one is refused")
    func handshakeAnswerInvalid() async throws {
        let harness = Harness()
        let start = harness.startTask()
        harness.answer(try await harness.transport.waitForSent("server/discover"), error: -32601)
        harness.answer(try await harness.transport.waitForSent("initialize"), result: ["capabilities": [:]])
        #expect(await start.value == .failure(.invalidResponse(detail: "the handshake named no protocol version")))

        let other = Harness()
        let otherStart = other.startTask()
        other.answer(try await other.transport.waitForSent("server/discover"), error: -32601)
        let initialize = try await other.transport.waitForSent("initialize")
        other.transport.receive(["jsonrpc": "2.0", "id": initialize.id, "result": [1, 2]])
        #expect(
            await otherStart.value
                == .failure(.invalidResponse(detail: "the handshake's answer was neither a result nor an error"))
        )
    }

    @Test("The handshake refused while the probe is unanswered: the probe is given a little longer, and can still win")
    func refusalThenProbeAnswer() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        try await harness.clock.waitForSleepers(2)
        harness.clock.advance(by: .seconds(2))
        harness.answer(try await harness.transport.waitForSent("initialize"), error: -32601, "Method not found")
        // The limit on the whole start, and the extra time for the probe.
        try await harness.clock.waitForSleepers(2)
        #expect(harness.clock.remaining == [.seconds(2), .seconds(58)])
        harness.answer(probe, result: Harness.discoverResult)
        #expect(await start.value == .success(Self.modern))
    }

    @Test("The handshake refused and the probe never answered: the refusal is the reason")
    func refusalThenSilence() async throws {
        let harness = Harness()
        let start = harness.startTask()
        try await harness.transport.waitForSent("server/discover")
        try await harness.clock.waitForSleepers(2)
        harness.clock.advance(by: .seconds(2))
        harness.answer(try await harness.transport.waitForSent("initialize"), error: -32600, "Not now")
        try await harness.clock.waitForSleepers(2)
        harness.clock.advance(by: .seconds(2))
        #expect(await start.value == .failure(.handshakeRefused(message: "Not now")))
    }

    @Test("The handshake refused, then the probe refused: the handshake's refusal is the reason")
    func refusalThenProbeRefusal() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        try await harness.clock.waitForSleepers(2)
        harness.clock.advance(by: .seconds(2))
        harness.answer(try await harness.transport.waitForSent("initialize"), error: -32600, "Not now")
        try await harness.clock.waitForSleepers(2)
        harness.answer(probe, error: -32601, "Method not found")
        #expect(await start.value == .failure(.handshakeRefused(message: "Not now")))
        #expect(harness.transport.sent("initialize").count == 1)
    }

    // MARK: No answer, and other endings

    @Test("A server that answers nothing is given up on at the startup limit")
    func startupLimit() async throws {
        let harness = Harness()
        let start = harness.startTask()
        try await harness.transport.waitForSent("server/discover")
        try await harness.clock.waitForSleepers(2)
        harness.clock.advance(by: .seconds(2))
        try await harness.transport.waitForSent("initialize")
        try await harness.clock.waitForSleepers(1)
        harness.clock.advance(by: .seconds(57))
        #expect(harness.clock.sleeperCount == 1)
        harness.clock.advance(by: .seconds(1))
        #expect(await start.value == .failure(.startupTimedOut))
        #expect(harness.transport.closeCount >= 1)
        // Neither the probe nor the handshake is cancelled: the handshake must not be,
        // and the server is being shut down anyway.
        #expect(harness.transport.sent("notifications/cancelled").isEmpty)
    }

    @Test("A server whose process ends before it answers")
    func endsWhileStarting() async throws {
        let harness = Harness()
        let start = harness.startTask()
        try await harness.transport.waitForSent("server/discover")
        harness.transport.end()
        #expect(await start.value == .failure(.serverExited))
        var notifications = harness.connection.notifications.makeAsyncIterator()
        #expect(await notifications.next() == .closed)
        #expect(await notifications.next() == nil)
        try await harness.clock.waitForSleepers(0)
    }

    @Test("A line too long to read while starting ends the start")
    func oversizedLineWhileStarting() async throws {
        let harness = Harness()
        let start = harness.startTask()
        try await harness.transport.waitForSent("server/discover")
        harness.transport.receiveOversizedLine()
        #expect(await start.value == .failure(.responseTooLarge(limitBytes: 8_388_608)))
    }

    @Test("Cancelling the start ends it and closes the connection")
    func cancelledWhileStarting() async throws {
        let harness = Harness()
        let start = harness.startTask()
        try await harness.transport.waitForSent("server/discover")
        start.cancel()
        #expect(await start.value == .failure(.cancelled))
        #expect(harness.transport.closeCount >= 1)
        try await harness.clock.waitForSleepers(0)
    }

    @Test("A connection starts once, and does nothing before it has started")
    func startsOnce() async throws {
        let idle = Harness()
        await #expect(throws: MCPError.notRunning) { try await idle.connection.listTools() }
        await #expect(throws: MCPError.notRunning) { try await idle.connection.callTool(name: "echo", arguments: [:]) }

        let harness = try await Harness.started(.legacy)
        await #expect(throws: MCPError.notRunning) { try await harness.connection.start() }
    }

    @Test("A legacy server's ping during the handshake is answered")
    func pingWhileStarting() async throws {
        let harness = Harness()
        let start = harness.startTask()
        let probe = try await harness.transport.waitForSent("server/discover")
        harness.transport.receive(["jsonrpc": "2.0", "id": "early", "method": "ping"])
        try await waitUntil { harness.transport.methods.contains("(response)") }
        #expect(harness.transport.sent.last == ["jsonrpc": "2.0", "id": "early", "result": [:]])
        harness.answer(probe, error: -32601)
        harness.answer(try await harness.transport.waitForSent("initialize"), result: Harness.initializeResult)
        #expect(await start.value == .success(Self.legacy))
    }
}
