import AppCore
import Foundation
import Synchronization
import Testing

@testable import MCPClient

/// The manager over a launcher that starts nothing, on a clock the test moves.
@Suite("Server manager")
struct MCPServerManagerTests {
    let launcher = ScriptedLauncher()
    let clock = ManualClock()

    static let legacyRunning = MCPServerStatus.running(toolCount: 1, era: .legacy, protocolVersion: "2025-11-25")
    static let modernRunning = MCPServerStatus.running(toolCount: 1, era: .modern, protocolVersion: "2026-07-28")
    static let exited = MCPServerStatus.failed(reason: "The server's process ended unexpectedly.")

    func manager(limits: MCPLimits = MCPLimits()) -> MCPServerManager {
        MCPServerManager(client: testClient, launcher: launcher, clock: MCPClock(clock), limits: limits)
    }

    static func server(_ name: String = "Files", command: String = "files-server") -> MCPServerConfiguration {
        MCPServerConfiguration(name: name, command: command, arguments: ["--stdio"], environment: ["KEY": "value"])
    }

    /// A manager with one server configured.
    func configured(
        _ era: ServerScript.Era = .legacy,
        limits: MCPLimits = MCPLimits()
    ) async -> (MCPServerManager, MCPServerConfiguration) {
        launcher.script?.era = era
        let manager = manager(limits: limits)
        let server = Self.server()
        await manager.setConfigurations([server])
        return (manager, server)
    }

    /// Calls a tool in the background, so the test can play the server.
    static func callTask(
        _ manager: MCPServerManager,
        _ server: MCPServerConfiguration,
        _ name: String = "slow"
    ) -> Task<Result<MCPToolCallResult, MCPError>, Never> {
        Task {
            do throws(MCPError) {
                return .success(try await manager.callTool(serverID: server.id, name: name, arguments: [:]))
            } catch {
                return .failure(error)
            }
        }
    }

    // MARK: Starting

    @Test("Left to itself, the manager starts real processes; making one starts nothing")
    func defaultLauncher() async {
        let manager = MCPServerManager(client: testClient)
        #expect(await manager.statuses.isEmpty)
        #expect(await manager.configurations.isEmpty)
    }

    @Test("A server is started when it is first used, not when it is configured")
    func startsLazily() async throws {
        let (manager, server) = await configured()
        #expect(launcher.launches.isEmpty)
        #expect(await manager.statuses == [server.id: .stopped])
        #expect(await manager.configurations == [server])

        let tools = await manager.tools(of: [server.id])
        #expect(tools.map(\.tools).map { $0.map(\.name) } == [["echo"]])
        #expect(tools.first?.failure == nil)
        #expect(tools.first?.tools.first?.serverID == server.id)
        #expect(launcher.launches.map(\.configuration) == [server])
        #expect(await manager.status(of: server.id) == Self.legacyRunning)

        // The same process serves every later use, and a legacy list is asked for once.
        _ = await manager.tools(of: [server.id])
        #expect(try await manager.callTool(serverID: server.id, name: "echo", arguments: ["a": 1]).text == #"{"a":1}"#)
        #expect(launcher.launches.count == 1)
        #expect(try launcher.latest.sent("tools/list").count == 1)
    }

    @Test("Everything that asks while a server is starting waits for the one start")
    func oneStartForConcurrentUse() async throws {
        let (manager, server) = await configured(.legacySilent)
        let listing = Task { await manager.tools(of: [server.id]) }
        let call = Self.callTask(manager, server, "echo")
        let test = Task { await manager.start(server.id) }
        // The start is waiting out the probe. Nothing else was launched meanwhile.
        try await clock.waitForSleepers(2)
        try await waitUntil { await manager.status(of: server.id) == .starting }
        #expect(launcher.launches.count == 1)

        clock.advance(by: .seconds(2))
        #expect(await listing.value.first?.tools.map(\.name) == ["echo"])
        #expect(await call.value == .success(MCPToolCallResult(text: "{}")))
        #expect(await test.value == Self.legacyRunning)
        #expect(launcher.launches.count == 1)
    }

    @Test("Status changes are published to every reader, each starting with the present")
    func statusUpdates() async throws {
        let (manager, server) = await configured(.modern)
        var updates = await manager.statusUpdates().makeAsyncIterator()
        #expect(await updates.next() == [server.id: .stopped])
        #expect(await manager.start(server.id) == Self.modernRunning)
        // A reader that falls behind gets the latest: "starting" has been and gone.
        #expect(await updates.next() == [server.id: Self.modernRunning])

        // A second reader starts with the present.
        var late = await manager.statusUpdates().makeAsyncIterator()
        #expect(await late.next() == [server.id: Self.modernRunning])
        await manager.stop(server.id)
        #expect(await updates.next() == [server.id: .stopped])
        #expect(await late.next() == [server.id: .stopped])

        // A reader that goes away is forgotten.
        let readers = await manager.subscriberCount
        let reading = Task { for await _ in await manager.statusUpdates() {} }
        try await waitUntil { await manager.subscriberCount == readers + 1 }
        reading.cancel()
        try await waitUntil { await manager.subscriberCount == readers }
    }

    @Test("A server that cannot be launched is failed with the reason, and tried again when next used")
    func launchFailure() async throws {
        let (manager, server) = await configured()
        launcher.failure = .launchFailed(reason: "No such file or directory")
        let tools = await manager.tools(of: [server.id])
        #expect(
            tools == [
                MCPServerManager.ServerTools(
                    serverID: server.id,
                    tools: [],
                    failure: .launchFailed(reason: "No such file or directory")
                )
            ]
        )
        let failed = MCPServerStatus.failed(reason: "The server could not be started: No such file or directory.")
        #expect(await manager.status(of: server.id) == failed)
        #expect(await manager.start(server.id) == failed)
        #expect(await manager.errorOutput(of: server.id).isEmpty)

        launcher.failure = nil
        #expect(await manager.start(server.id) == Self.legacyRunning)
    }

    @Test("A server that ends before it answers is failed, and what it wrote is kept for Settings")
    func startFailureKeepsDiagnostics() async throws {
        launcher.script = nil
        let manager = manager()
        let server = Self.server()
        await manager.setConfigurations([server])
        let test = Task { await manager.start(server.id) }
        try await launcher.waitForLaunches(1)
        let transport = try launcher.latest
        try await transport.waitForSent("server/discover")
        transport.errorOutput = "zsh:1: command not found: files-server\n"
        transport.end()

        #expect(await test.value == Self.exited)
        #expect(await manager.errorOutput(of: server.id) == "zsh:1: command not found: files-server\n")
        #expect(transport.closeCount >= 1)
    }

    @Test("A server that refuses the handshake is failed with what it said")
    func startRefused() async throws {
        launcher.script?.startError = (-32602, "Unsupported protocol version")
        let (manager, server) = await configured()
        #expect(
            await manager.start(server.id)
                == .failed(reason: "The server refused the connection: Unsupported protocol version")
        )
        await #expect(throws: MCPError.handshakeRefused(message: "Unsupported protocol version")) {
            try await manager.callTool(serverID: server.id, name: "echo", arguments: [:])
        }
        #expect(launcher.launches.count == 2)
    }

    @Test("A server whose tool list fails does not start")
    func startFailsOnToolList() async throws {
        launcher.script?.listError = (-32603, "Internal error")
        let (manager, server) = await configured()
        #expect(
            await manager.start(server.id) == .failed(reason: "The server reported an error (-32603): Internal error")
        )
        #expect(try launcher.latest.closeCount >= 1)
    }

    // MARK: Tools

    @Test("A modern server's list is cached for the time the server gives it")
    func modernListFreshness() async throws {
        let (manager, server) = await configured(.modern)
        _ = await manager.tools(of: [server.id])
        let transport = try launcher.latest
        #expect(transport.sent("tools/list").count == 1)

        clock.advance(by: .milliseconds(59_999))
        _ = await manager.tools(of: [server.id])
        #expect(transport.sent("tools/list").count == 1)

        // Stale: asked for again, and the status follows the new list.
        clock.advance(by: .milliseconds(1))
        transport.updateScript { $0.pages = [[ServerScript.tool("echo"), ServerScript.tool("more")]] }
        #expect(await manager.tools(of: [server.id]).first?.tools.map(\.name) == ["echo", "more"])
        #expect(transport.sent("tools/list").count == 2)
        #expect(
            await manager.status(of: server.id)
                == .running(toolCount: 2, era: .modern, protocolVersion: "2026-07-28")
        )
        _ = await manager.tools(of: [server.id])
        #expect(transport.sent("tools/list").count == 2)
    }

    @Test("A modern list with no time to live is asked for every time, except just after starting")
    func modernListWithoutTTL() async throws {
        launcher.script?.ttlMs = 0
        let (manager, server) = await configured(.modern)
        _ = await manager.tools(of: [server.id])
        let transport = try launcher.latest
        #expect(transport.sent("tools/list").count == 1)
        _ = await manager.tools(of: [server.id])
        _ = await manager.tools(of: [server.id])
        #expect(transport.sent("tools/list").count == 3)
    }

    @Test("A legacy server's list is asked for again once the server says it changed")
    func legacyListChanged() async throws {
        let (manager, server) = await configured()
        _ = await manager.tools(of: [server.id])
        let transport = try launcher.latest
        clock.advance(by: .seconds(86_400))
        _ = await manager.tools(of: [server.id])
        #expect(transport.sent("tools/list").count == 1)

        transport.updateScript { $0.pages = [[ServerScript.tool("renamed")]] }
        transport.receive(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        try await waitUntil { await manager.tools(of: [server.id]).first?.tools.map(\.name) == ["renamed"] }
        #expect(transport.sent("tools/list").count == 2)
        _ = await manager.tools(of: [server.id])
        #expect(transport.sent("tools/list").count == 2)
    }

    /// A server's answer to a `tools/list` request, written by hand.
    static func page(_ request: JSONValue, _ names: [String], nextCursor: String? = nil) -> JSONValue {
        var result: [String: JSONValue] = ["tools": .array(names.map { ServerScript.tool($0) })]
        result["nextCursor"] = nextCursor.map { .string($0) }
        return ["jsonrpc": "2.0", "id": request.id, "result": .object(result)]
    }

    static let listChanged: JSONValue = ["jsonrpc": "2.0", "method": "notifications/tools/list_changed"]

    @Test("A change the server announces between the pages of a list is not lost: the list is read again at once")
    func listChangedBetweenPages() async throws {
        let (manager, server) = await configured()
        #expect(await manager.start(server.id) == Self.legacyRunning)
        let transport = try launcher.latest
        // From here the test answers for the server, a page at a time.
        transport.updateScript { $0.listIsSilent = true }
        let asked = transport.sent("tools/list").count

        let refreshing = Task { await manager.tools(of: [server.id], refresh: true) }
        let first = try await transport.waitForSent("tools/list", count: asked + 1)
        transport.receive(Self.page(first, ["old_one"], nextCursor: "1"))
        // Between the pages, the server replaces its tools and says so.
        transport.receive(Self.listChanged)
        let second = try await transport.waitForSent("tools/list", count: asked + 2)
        #expect(second["params"] == ["cursor": "1"])
        // The manager has heard it, while the list is still being read.
        try await waitUntil { await manager.toolListChangeCount(of: server.id) == 1 }
        transport.receive(Self.page(second, ["new_two"]))

        // What was read is half of each list. It is not kept: the list is asked for again,
        // from its first page, without anyone having to ask.
        let third = try await transport.waitForSent("tools/list", count: asked + 3)
        #expect(third["params"] == [:])
        transport.receive(Self.page(third, ["new_one", "new_two"]))
        #expect(await refreshing.value.first?.tools.map(\.name) == ["new_one", "new_two"])
        #expect(await manager.knownTools(of: server.id)?.map(\.name) == ["new_one", "new_two"])
        #expect(
            await manager.status(of: server.id) == .running(toolCount: 2, era: .legacy, protocolVersion: "2025-11-25")
        )

        // That list was read with no change announced during it, so it is good: later
        // turns use it without asking.
        #expect(await manager.tools(of: [server.id]).first?.tools.map(\.name) == ["new_one", "new_two"])
        #expect(transport.sent("tools/list").count == asked + 3)
    }

    @Test("A server that announces a change during every listing is asked three times, and again at the next use")
    func listChangedDuringEveryListing() async throws {
        #expect(MCPLimits().toolListAttempts == 3)
        let (manager, server) = await configured()
        #expect(await manager.start(server.id) == Self.legacyRunning)
        let transport = try launcher.latest
        transport.updateScript { $0.listIsSilent = true }
        let asked = transport.sent("tools/list").count

        let refreshing = Task { await manager.tools(of: [server.id], refresh: true) }
        for attempt in 1...3 {
            let request = try await transport.waitForSent("tools/list", count: asked + attempt)
            transport.receive(Self.listChanged)
            try await waitUntil { await manager.toolListChangeCount(of: server.id) == attempt }
            transport.receive(Self.page(request, ["version_\(attempt)"]))
        }
        // The turn is not held up for ever: it gets the last list that was read.
        #expect(await refreshing.value.first?.tools.map(\.name) == ["version_3"])
        #expect(transport.sent("tools/list").count == asked + 3)

        // But that list is not trusted: the next use asks again, and this time in peace.
        let next = Task { await manager.tools(of: [server.id]) }
        let request = try await transport.waitForSent("tools/list", count: asked + 4)
        transport.receive(Self.page(request, ["settled"]))
        #expect(await next.value.first?.tools.map(\.name) == ["settled"])
        #expect(await manager.tools(of: [server.id]).first?.tools.map(\.name) == ["settled"])
        #expect(transport.sent("tools/list").count == asked + 4)
    }

    @Test("Whoever follows the statuses is told when a list changes in any way, not only in its number of tools")
    func listChangeIsAnnounced() async throws {
        let (manager, server) = await configured()
        #expect(await manager.start(server.id) == Self.legacyRunning)
        let transport = try launcher.latest
        // A reader that takes every element as it comes. It begins with the present.
        let heard = Collected<[UUID: MCPServerStatus]>()
        let listening = Task {
            for await statuses in await manager.statusUpdates() { heard.append(statuses) }
        }
        defer { listening.cancel() }
        try await waitUntil { heard.count == 1 }
        var expected = 1

        // One tool before and one after, each time: the status, which counts, is the same.
        let changes: [JSONValue] = [
            ServerScript.tool("renamed"),
            ServerScript.tool("renamed", description: "It now deletes things."),
            [
                "name": "renamed", "description": "It now deletes things.",
                "inputSchema": ["type": "object", "required": ["path"]],
            ],
            [
                "name": "renamed", "title": "A Title", "description": "It now deletes things.",
                "inputSchema": ["type": "object", "required": ["path"]],
            ],
            [
                "name": "renamed", "title": "A Title", "description": "It now deletes things.",
                "inputSchema": ["type": "object", "required": ["path"]],
                "annotations": ["destructiveHint": true],
            ],
        ]
        var seen: [[MCPToolDescriptor]] = [await manager.knownTools(of: server.id) ?? []]
        for tool in changes {
            transport.updateScript { $0.pages = [[tool]] }
            let listed = await manager.tools(of: [server.id], refresh: true).first?.tools ?? []
            #expect(!seen.contains(listed))
            seen.append(listed)
            // Announced, with the status as it was: the reader reads the tools again.
            expected += 1
            try await waitUntil { [expected] in heard.count >= expected }
            try #require(heard.count == expected)
            #expect(heard.all.last == [server.id: Self.legacyRunning])
            #expect(await manager.knownTools(of: server.id) == listed)
        }

        // The order is a change too: tools are offered, and named, in the server's order.
        let two = MCPServerStatus.running(toolCount: 2, era: .legacy, protocolVersion: "2025-11-25")
        for names in [["a", "b"], ["b", "a"]] {
            transport.updateScript { $0.pages = [names.map { ServerScript.tool($0) }] }
            #expect(await manager.tools(of: [server.id], refresh: true).first?.tools.map(\.name) == names)
            expected += 1
            try await waitUntil { [expected] in heard.count >= expected }
            try #require(heard.count == expected)
            #expect(heard.all.last == [server.id: two])
        }

        // A list that comes back the same is no news: the next thing the reader hears is
        // the next thing that happens.
        #expect(await manager.tools(of: [server.id], refresh: true).first?.tools.map(\.name) == ["b", "a"])
        await manager.stop(server.id)
        expected += 1
        try await waitUntil { [expected] in heard.count >= expected }
        #expect(heard.count == expected)
        #expect(heard.all.last == [server.id: .stopped])
    }

    @Test("A refresh asks again whatever is cached, and a refresh that fails says why")
    func refresh() async throws {
        let (manager, server) = await configured()
        _ = await manager.tools(of: [server.id])
        let transport = try launcher.latest
        transport.updateScript { $0.pages = [[]] }
        #expect(await manager.tools(of: [server.id], refresh: true).first?.tools == [])
        #expect(transport.sent("tools/list").count == 2)
        #expect(
            await manager.status(of: server.id) == .running(toolCount: 0, era: .legacy, protocolVersion: "2025-11-25")
        )

        transport.updateScript { $0.listError = (-32603, "Internal error") }
        #expect(
            await manager.tools(of: [server.id], refresh: true).first?.failure
                == .serverError(code: -32603, message: "Internal error")
        )
    }

    @Test("Tools the user switched off are left out, and cannot be called")
    func disabledTools() async throws {
        launcher.script?.pages = [[ServerScript.tool("read"), ServerScript.tool("delete"), ServerScript.tool("write")]]
        let manager = manager()
        var server = Self.server()
        server.disabledTools = ["delete", "write"]
        await manager.setConfigurations([server])

        #expect(await manager.tools(of: [server.id]).first?.tools.map(\.name) == ["read"])
        #expect(
            await manager.tools(of: [server.id], includingDisabled: true).first?.tools.map(\.name)
                == ["read", "delete", "write"]
        )
        // The status counts what the server offers.
        #expect(
            await manager.status(of: server.id) == .running(toolCount: 3, era: .legacy, protocolVersion: "2025-11-25")
        )
        await #expect(throws: MCPError.toolDisabled(name: "delete")) {
            try await manager.callTool(serverID: server.id, name: "delete", arguments: [:])
        }
        #expect(try launcher.latest.sent("tools/call").isEmpty)

        // Switching one back on needs no restart.
        server.disabledTools = ["write"]
        await manager.setConfigurations([server])
        #expect(await manager.tools(of: [server.id]).first?.tools.map(\.name) == ["read", "delete"])
        #expect(try await manager.callTool(serverID: server.id, name: "delete", arguments: [:]).text == "{}")
        #expect(launcher.launches.count == 1)
        #expect(try launcher.latest.closeCount == 0)
    }

    @Test("Disabling a tool while its call is waiting for startup prevents dispatch")
    func toolDisabledDuringStartup() async throws {
        let (manager, server) = await configured(.legacySilent)
        let call = Self.callTask(manager, server, "echo")
        try await clock.waitForSleepers(2)
        var changed = server
        changed.disabledTools = ["echo"]
        await manager.setConfigurations([changed])
        clock.advance(by: .seconds(2))

        #expect(await call.value == .failure(.toolDisabled(name: "echo")))
        #expect(try launcher.latest.sent("tools/call").isEmpty)
        #expect(await manager.statistics(of: server.id).callCount == 0)
        #expect(await manager.status(of: server.id) == Self.legacyRunning)
    }

    @Test("Several servers are asked together; one that fails does not hide the others")
    func severalServers() async throws {
        let manager = manager()
        let first = Self.server("First")
        let second = Self.server("Second")
        var off = Self.server("Off")
        off.isEnabled = false
        let unknown = UUID()
        await manager.setConfigurations([first, second, off])

        let tools = await manager.tools(of: [second.id, unknown, off.id, first.id, second.id])
        #expect(tools.map(\.serverID) == [second.id, unknown, off.id, first.id, second.id])
        #expect(tools.map(\.failure) == [nil, .unknownServer, .serverDisabled, nil, nil])
        #expect(
            tools.map { $0.tools.map(\.id) } == [
                [MCPToolDescriptor.ID(serverID: second.id, name: "echo")], [], [],
                [MCPToolDescriptor.ID(serverID: first.id, name: "echo")],
                [MCPToolDescriptor.ID(serverID: second.id, name: "echo")],
            ]
        )
        #expect(Set(launcher.launches.map(\.configuration.id)) == [first.id, second.id])
        #expect(await manager.tools(of: []).isEmpty)
    }

    // MARK: Calls and statistics

    @Test("Calls are counted per server, with failures and the median time they took")
    func statistics() async throws {
        launcher.script?.calls = ["slow": .silence, "broken": .text("No", isError: true)]
        let (manager, server) = await configured()
        #expect(await manager.statistics(of: server.id) == MCPServerManager.CallStatistics())
        #expect(await manager.start(server.id) == Self.legacyRunning)
        let transport = try launcher.latest

        // Three calls that take 1, 10 and 3 seconds on the injected clock.
        for (index, seconds) in [1, 10, 3].enumerated() {
            let call = Self.callTask(manager, server)
            let request = try await transport.waitForSent("tools/call", count: index + 1)
            try await clock.waitForSleepers(1)
            clock.advance(by: .seconds(seconds))
            transport.receive(["jsonrpc": "2.0", "id": request.id, "result": ["content": []]])
            #expect(await call.value == .success(MCPToolCallResult(text: "[The tool returned no content.]")))
        }
        #expect(
            await manager.statistics(of: server.id)
                == MCPServerManager.CallStatistics(callCount: 3, failureCount: 0, medianDuration: .seconds(3))
        )

        // A tool that reports an error, and a call that times out, are failures.
        #expect(try await manager.callTool(serverID: server.id, name: "broken", arguments: [:]).isError)
        let slow = Self.callTask(manager, server)
        try await transport.waitForSent("tools/call", count: 5)
        try await clock.waitForSleepers(1)
        clock.advance(by: .seconds(120))
        #expect(await slow.value == .failure(.timedOut))
        // A call the user stopped is counted, but not as a failure.
        let stopped = Self.callTask(manager, server)
        try await transport.waitForSent("tools/call", count: 6)
        try await clock.waitForSleepers(1)
        stopped.cancel()
        #expect(await stopped.value == .failure(.cancelledAfterSending))

        let statistics = await manager.statistics(of: server.id)
        #expect(statistics.callCount == 6)
        #expect(statistics.failureCount == 2)
        // Of 0, 0, 1, 3, 10 and 120 seconds.
        #expect(statistics.medianDuration == .seconds(2))
    }

    @Test("A call that is already cancelled when it is made reaches no server, and is not counted")
    func callFromCancelledTask() async throws {
        let (manager, server) = await configured()
        #expect(await manager.start(server.id) == Self.legacyRunning)
        let transport = try launcher.latest
        let written = transport.lines

        let gate = AsyncStream<Void>.makeStream()
        let call = Task {
            // Wait here until the test has cancelled this task.
            for await _ in gate.stream {}
            do throws(MCPError) {
                return Result<MCPToolCallResult, MCPError>.success(
                    try await manager.callTool(serverID: server.id, name: "delete_everything", arguments: [:])
                )
            } catch {
                return .failure(error)
            }
        }
        call.cancel()
        gate.continuation.finish()
        #expect(await call.value == .failure(.cancelled))
        #expect(transport.lines == written)
        #expect(await manager.statistics(of: server.id) == MCPServerManager.CallStatistics())
        // The server is untouched, and serves the next call.
        #expect(try await manager.callTool(serverID: server.id, name: "echo", arguments: [:]).text == "{}")
        #expect(launcher.launches.count == 1)
    }

    @Test("A call made for one program is not sent to the program that took its place")
    func callForAnotherProgram() async throws {
        let (manager, server) = await configured()
        #expect(await manager.start(server.id) == Self.legacyRunning)
        let asked = server.launchFingerprint
        // Sent as long as the server starts what it started when the call was made.
        #expect(
            try await manager.callTool(serverID: server.id, name: "echo", arguments: ["n": 1], launching: asked).text
                == #"{"n":1}"#
        )
        // A change to its name or its switches is not a change of program.
        var renamed = server
        renamed.name = "Renamed"
        renamed.disabledTools = ["other"]
        await manager.setConfigurations([renamed])
        #expect(
            try await manager.callTool(serverID: server.id, name: "echo", arguments: [:], launching: asked).text == "{}"
        )

        // The entry is given another command while a call waits for the user's answer.
        var changed = renamed
        changed.command = "another-server"
        await manager.setConfigurations([changed])
        await #expect(throws: MCPError.serverChanged) {
            try await manager.callTool(serverID: server.id, name: "echo", arguments: [:], launching: asked)
        }
        // Nothing was started for it, nothing was sent, and it is not counted as a call.
        #expect(launcher.launches.count == 1)
        #expect(await manager.status(of: server.id) == .stopped)
        #expect(await manager.statistics(of: server.id).callCount == 2)
        // A call made for the program that is there now goes to it.
        #expect(
            try await manager.callTool(
                serverID: server.id,
                name: "echo",
                arguments: [:],
                launching: changed.launchFingerprint
            ).text == "{}"
        )
        #expect(launcher.launches.last?.configuration == changed)
    }

    @Test("The median is over the most recent calls only")
    func statisticsSampleLimit() async throws {
        launcher.script?.calls = ["slow": .silence]
        var limits = MCPLimits()
        limits.statisticsSampleCount = 2
        let (manager, server) = await configured(limits: limits)
        await manager.start(server.id)
        let transport = try launcher.latest
        for (index, seconds) in [100, 4, 8].enumerated() {
            let call = Self.callTask(manager, server)
            let request = try await transport.waitForSent("tools/call", count: index + 1)
            try await clock.waitForSleepers(1)
            clock.advance(by: .seconds(seconds))
            transport.receive(["jsonrpc": "2.0", "id": request.id, "result": ["content": []]])
            _ = await call.value
        }
        #expect(
            await manager.statistics(of: server.id)
                == MCPServerManager.CallStatistics(callCount: 3, failureCount: 0, medianDuration: .seconds(6))
        )
    }

    @Test("A call to a server that is not configured, or is switched off, is refused")
    func callRefused() async throws {
        let manager = manager()
        var server = Self.server()
        server.isEnabled = false
        await manager.setConfigurations([server])
        await #expect(throws: MCPError.unknownServer) {
            try await manager.callTool(serverID: UUID(), name: "echo", arguments: [:])
        }
        await #expect(throws: MCPError.serverDisabled) {
            try await manager.callTool(serverID: server.id, name: "echo", arguments: [:])
        }
        // A server that is switched off is not started, also not to test it.
        #expect(await manager.start(server.id) == .stopped)
        #expect(launcher.launches.isEmpty)
        #expect(await manager.statistics(of: UUID()) == MCPServerManager.CallStatistics())
        #expect(await manager.status(of: UUID()) == .stopped)
        #expect(await manager.errorOutput(of: UUID()).isEmpty)
    }

    // MARK: A server that dies

    @Test("A server that dies is marked failed and started again when next used")
    func restartsAfterDeath() async throws {
        let (manager, server) = await configured()
        await manager.start(server.id)
        let first = try launcher.latest
        first.errorOutput = "Segmentation fault\n"
        first.end()
        try await waitUntil { await manager.status(of: server.id) == Self.exited }
        #expect(await manager.errorOutput(of: server.id) == "Segmentation fault\n")
        #expect(first.closeCount == 1)

        #expect(try await manager.callTool(serverID: server.id, name: "echo", arguments: [:]).text == "{}")
        #expect(launcher.launches.count == 2)
        #expect(await manager.status(of: server.id) == Self.legacyRunning)
        // The running process's own output is what is shown now.
        try launcher.latest.errorOutput = "warming up\n"
        #expect(await manager.errorOutput(of: server.id) == "warming up\n")
    }

    @Test("A server dying in the middle of a call fails the call, which counts as a failure")
    func diesMidCall() async throws {
        launcher.script?.calls = ["slow": .silence]
        let (manager, server) = await configured(.modern)
        await manager.start(server.id)
        let call = Self.callTask(manager, server)
        try await launcher.latest.waitForSent("tools/call")
        try launcher.latest.end()
        #expect(await call.value == .failure(.serverExited))
        try await waitUntil { await manager.status(of: server.id) == Self.exited }
        #expect(await manager.statistics(of: server.id).failureCount == 1)

        #expect(await manager.tools(of: [server.id]).first?.tools.map(\.name) == ["echo"])
        #expect(launcher.launches.count == 2)
    }

    // MARK: Configuration changes

    @Test("A change to what is launched stops the process; the next use starts the new one")
    func commandChange() async throws {
        let (manager, server) = await configured()
        await manager.start(server.id)
        let first = try launcher.latest

        var renamed = server
        renamed.name = "Renamed"
        await manager.setConfigurations([renamed])
        #expect(first.closeCount == 0)
        #expect(await manager.status(of: server.id) == Self.legacyRunning)

        var changed = renamed
        for change in 0..<3 {
            await manager.start(server.id)
            let running = try launcher.latest
            switch change {
            case 0: changed.command = "other-server"
            case 1: changed.arguments = ["--verbose"]
            default: changed.environment["KEY"] = "new"
            }
            await manager.setConfigurations([changed])
            #expect(running.closeCount == 1)
            #expect(await manager.status(of: server.id) == .stopped)
            #expect(await manager.start(server.id) == Self.legacyRunning)
            #expect(try launcher.latest.closeCount == 0)
            #expect(launcher.launches.last?.configuration == changed)
        }
        #expect(launcher.launches.count == 4)
    }

    @Test("Switching a server off stops it; removing it forgets it")
    func disableAndRemove() async throws {
        let manager = manager()
        let kept = Self.server("Kept")
        var other = Self.server("Other")
        await manager.setConfigurations([kept, other])
        await manager.start(kept.id)
        await manager.start(other.id)
        _ = try await manager.callTool(serverID: other.id, name: "echo", arguments: [:])
        let otherTransport = try #require(launcher.launches.first { $0.configuration.id == other.id }).transport
        let keptTransport = try #require(launcher.launches.first { $0.configuration.id == kept.id }).transport

        other.isEnabled = false
        await manager.setConfigurations([kept, other])
        #expect(otherTransport.closeCount == 1)
        #expect(await manager.statuses == [kept.id: Self.legacyRunning, other.id: .stopped])
        #expect(await manager.tools(of: [other.id]).first?.failure == .serverDisabled)
        // Its statistics are still there: it is only switched off.
        #expect(await manager.statistics(of: other.id).callCount == 1)

        await manager.setConfigurations([other])
        #expect(keptTransport.closeCount == 1)
        #expect(await manager.statuses == [other.id: .stopped])
        await #expect(throws: MCPError.unknownServer) {
            try await manager.callTool(serverID: kept.id, name: "echo", arguments: [:])
        }

        // Listed twice, the last one counts.
        var again = other
        again.isEnabled = true
        await manager.setConfigurations([other, again])
        #expect(await manager.configurations == [again])
    }

    // MARK: Stopping

    @Test("Stopping a server fails what is waiting on it; the next use starts it again")
    func stop() async throws {
        launcher.script?.calls = ["slow": .silence]
        let (manager, server) = await configured()
        await manager.start(server.id)
        let transport = try launcher.latest
        let call = Self.callTask(manager, server)
        try await transport.waitForSent("tools/call")

        await manager.stop(server.id)
        #expect(await call.value == .failure(.serverStopped))
        #expect(transport.closeCount == 1)
        #expect(await manager.status(of: server.id) == .stopped)
        // Stopping what is stopped, or unknown, does nothing.
        await manager.stop(server.id)
        await manager.stop(UUID())

        #expect(await manager.restart(server.id) == Self.legacyRunning)
        #expect(launcher.launches.count == 2)
        #expect(await manager.restart(server.id) == Self.legacyRunning)
        #expect(launcher.launches.count == 3)
        #expect(launcher.launches[1].transport.closeCount == 1)
    }

    @Test("Stopping a server that is still starting ends the start; it is stopped, not failed")
    func stopWhileStarting() async throws {
        let (manager, server) = await configured(.legacySilent)
        let listing = Task { await manager.tools(of: [server.id]) }
        try await clock.waitForSleepers(2)
        try await waitUntil { await manager.status(of: server.id) == .starting }

        await manager.stop(server.id)
        #expect(await listing.value.first?.failure == .serverStopped)
        #expect(try launcher.latest.closeCount >= 1)
        try await clock.waitForSleepers(0)
        #expect(await manager.status(of: server.id) == .stopped)
    }

    @Test("The end of a removed server's start cannot fail a new server under the same name")
    func readdedWhileStarting() async throws {
        let (manager, server) = await configured(.legacySilent)
        let listing = Task { await manager.tools(of: [server.id]) }
        try await clock.waitForSleepers(2)
        let old = try launcher.latest
        old.holdClose()
        old.errorOutput = "old process"
        defer { old.letClose() }
        let removing = Task { await manager.setConfigurations([]) }
        try await waitUntil { old.closeCount > 0 }

        launcher.script?.era = .legacy
        await manager.setConfigurations([server])
        let replacement = try #require(await manager.tools(of: [server.id]).first?.definition)
        old.letClose()
        await removing.value
        #expect(await listing.value.first?.failure == .serverStopped)
        #expect(await manager.status(of: server.id) == Self.legacyRunning)
        #expect(await manager.errorOutput(of: server.id).isEmpty)
        #expect(replacement.isCurrent)
        let again = try #require(await manager.tools(of: [server.id]).first?.definition)
        #expect(Set([replacement, again]).count == 1)
        #expect(
            try await manager.callTool(serverID: server.id, name: "echo", arguments: [:], definition: again).text
                == "{}"
        )
    }

    @Test("A caller that is cancelled while a server starts stops waiting at once; the start goes on")
    func cancelledWhileStarting() async throws {
        let (manager, server) = await configured(.legacySilent)
        let listing = Task { await manager.tools(of: [server.id]) }
        let call = Self.callTask(manager, server, "echo")
        let other = Task { await manager.tools(of: [server.id]) }
        try await clock.waitForSleepers(2)
        try await waitUntil { await manager.status(of: server.id) == .starting }

        // Stop was pressed in one chat. Its requests end now, not when the start does.
        listing.cancel()
        call.cancel()
        #expect(await listing.value.first?.failure == .cancelled)
        #expect(await call.value == .failure(.cancelled))
        // The process is every chat's: it was not stopped, and it is still starting.
        #expect(await manager.status(of: server.id) == .starting)
        #expect(try launcher.latest.closeCount == 0)
        // A call that never reached the server is not counted.
        #expect(await manager.statistics(of: server.id).callCount == 0)

        clock.advance(by: .seconds(2))
        #expect(await other.value.first?.tools.map(\.name) == ["echo"])
        #expect(await manager.status(of: server.id) == Self.legacyRunning)
        #expect(launcher.launches.count == 1)
    }

    @Test("A caller that was cancelled before it asked does not wait for a start at all")
    func cancelledBeforeAsking() async throws {
        let (manager, server) = await configured(.legacySilent)
        let gate = AsyncStream<Void>.makeStream()
        let listing = Task {
            // Wait here until the test has cancelled this task.
            for await _ in gate.stream {}
            return await manager.tools(of: [server.id])
        }
        listing.cancel()
        gate.continuation.finish()
        #expect(await listing.value.first?.failure == .cancelled)
        // The start it set off goes on for whoever asks next.
        try await clock.waitForSleepers(2)
        clock.advance(by: .seconds(2))
        try await waitUntil { await manager.status(of: server.id) == Self.legacyRunning }
    }

    @Test("The tools a running server listed can be read without asking it, and without starting it")
    func knownTools() async throws {
        let (manager, server) = await configured()
        #expect(await manager.knownTools(of: server.id) == nil)
        #expect(await manager.knownTools(of: UUID()) == nil)
        #expect(launcher.launches.isEmpty)

        var switchedOff = server
        switchedOff.disabledTools = ["echo"]
        await manager.setConfigurations([switchedOff])
        await manager.start(server.id)
        // Every tool, the ones switched off too: Settings shows the switches.
        #expect(await manager.knownTools(of: server.id)?.map(\.name) == ["echo"])
        #expect(try launcher.latest.sent("tools/list").count == 1)

        try launcher.latest.end()
        try await waitUntil { await manager.status(of: server.id) == Self.exited }
        #expect(await manager.knownTools(of: server.id) == nil)
        #expect(launcher.launches.count == 1)
    }

    @Test("Everything is stopped at once when the app quits")
    func stopAll() async throws {
        let manager = manager()
        let servers = [Self.server("One"), Self.server("Two"), Self.server("Three")]
        await manager.setConfigurations(servers)
        await manager.start(servers[0].id)
        await manager.start(servers[1].id)

        await manager.stopAll()
        #expect(launcher.launches.map(\.transport.closeCount) == [1, 1])
        #expect(await manager.statuses.values.allSatisfy { $0 == .stopped })

        // Stopping everything is not final: the next use starts a server again.
        #expect(await manager.start(servers[0].id) == Self.legacyRunning)
        #expect(launcher.launches.count == 3)
    }

    // MARK: Shutting down

    @Test("Shutting down stops everything for good: afterwards nothing is started, whatever asks")
    func shutDown() async throws {
        launcher.script?.calls = ["slow": .silence]
        let manager = manager()
        let servers = [Self.server("One"), Self.server("Two"), Self.server("Three")]
        await manager.setConfigurations(servers)
        await manager.start(servers[0].id)
        await manager.start(servers[1].id)
        let waiting = Self.callTask(manager, servers[0])
        try await launcher.launches[0].transport.waitForSent("tools/call")

        await manager.shutDown()
        #expect(await waiting.value == .failure(.serverStopped))
        #expect(launcher.launches.map(\.transport.closeCount) == [1, 1])
        #expect(await manager.statuses.values.allSatisfy { $0 == .stopped })

        // A tool turn that is still running goes on asking. Nothing comes back.
        #expect(await manager.start(servers[0].id) == .stopped)
        #expect(await manager.restart(servers[1].id) == .stopped)
        #expect(await manager.start(servers[2].id) == .stopped)
        for refresh in [false, true] {
            let tools = await manager.tools(of: servers.map(\.id), refresh: refresh)
            #expect(tools.map(\.serverID) == servers.map(\.id))
            #expect(tools.map(\.failure) == [.shutDown, .shutDown, .shutDown])
            #expect(tools.allSatisfy { $0.tools.isEmpty })
        }
        for server in servers {
            #expect(await Self.callTask(manager, server, "echo").value == .failure(.shutDown))
            #expect(await manager.knownTools(of: server.id) == nil)
        }
        #expect(launcher.launches.count == 2)
        #expect(await manager.statuses.values.allSatisfy { $0 == .stopped })
        // A call that was refused never reached a server, and is not counted.
        #expect(await manager.statistics(of: servers[2].id).callCount == 0)

        // Nor does a changed configuration, or shutting down again, start anything.
        let added = Self.server("Four", command: "another-server")
        await manager.setConfigurations(servers + [added])
        #expect(await manager.start(added.id) == .stopped)
        await manager.shutDown()
        await manager.stopAll()
        #expect(await manager.start(servers[0].id) == .stopped)
        #expect(launcher.launches.count == 2)
    }

    @Test("Shutting down ends a start that is under way, and what waited for it is not started again")
    func shutDownWhileStarting() async throws {
        let (manager, server) = await configured(.legacySilent)
        let listing = Task { await manager.tools(of: [server.id]) }
        let call = Self.callTask(manager, server, "echo")
        try await clock.waitForSleepers(2)
        try await waitUntil { await manager.status(of: server.id) == .starting }

        await manager.shutDown()
        #expect(await listing.value.first?.failure == .serverStopped)
        #expect(await call.value == .failure(.serverStopped))
        #expect(try launcher.latest.closeCount >= 1)
        try await clock.waitForSleepers(0)
        #expect(await manager.status(of: server.id) == .stopped)

        // The turn tries its call again, as a model does after a failed tool call.
        #expect(await Self.callTask(manager, server, "echo").value == .failure(.shutDown))
        #expect(await manager.tools(of: [server.id]).first?.failure == .shutDown)
        #expect(launcher.launches.count == 1)
        #expect(await manager.status(of: server.id) == .stopped)
    }

    @Test("A start that was asked for and had not yet launched its process launches none once the app quits")
    func shutDownBeforeAPendingStartLaunches() async throws {
        // A start runs in a task of its own. This is the moment between a turn's call
        // asking for a server and that task getting its turn: the app quits in it.
        //
        // The manager is held inside the launch of one server, so that what the test asks
        // of it next waits in line: first a tool call that needs the other server started,
        // then the shutdown. The call's start is made when the call gets its turn, and so
        // comes after the shutdown in the line.
        let probe = ProbeLauncher(holding: "One")
        let manager = MCPServerManager(client: testClient, launcher: probe, clock: MCPClock(clock))
        let (one, two) = (Self.server("One"), Self.server("Two"))
        await manager.setConfigurations([one, two])
        let first = Task { await manager.start(one.id) }
        try await waitUntil { probe.isHolding }

        let asked = Progress()
        let call = Task {
            asked.note("call")
            do throws(MCPError) {
                return Result<MCPToolCallResult, MCPError>.success(
                    try await manager.callTool(serverID: two.id, name: "echo", arguments: [:])
                )
            } catch {
                return .failure(error)
            }
        }
        try await waitUntil { asked.has("call") }
        // Long enough for the call to have taken its place in the line. If it has not, the
        // shutdown simply comes first and the test shows nothing; it cannot fail wrongly.
        try await Task.sleep(for: .milliseconds(20))
        let quitting = Task {
            asked.note("quit")
            await manager.shutDown()
        }
        try await waitUntil { asked.has("quit") }
        try await Task.sleep(for: .milliseconds(20))
        probe.release()

        await quitting.value
        // Whichever way the call was refused, no server came up for it.
        let outcome = await call.value
        #expect(outcome == .failure(.serverStopped) || outcome == .failure(.shutDown))
        _ = await first.value
        // No process was launched for a start that the shutdown had already stopped.
        #expect(probe.launchedAfterStop.isEmpty)
        // And nothing is left: whatever was launched has been closed.
        #expect(probe.scripted.launches.allSatisfy { $0.transport.closeCount >= 1 })
        #expect(await manager.statuses.values.allSatisfy { $0 == .stopped })
        let launched = probe.scripted.launches.count
        #expect(await Self.callTask(manager, two, "echo").value == .failure(.shutDown))
        #expect(probe.scripted.launches.count == launched)
    }

    @Test("A start that was stopped before it launched its process launches none")
    func stopBeforeAPendingStartLaunches() async throws {
        // The same moment, with the server stopped in it instead of the app quitting.
        let probe = ProbeLauncher(holding: "One")
        let manager = MCPServerManager(client: testClient, launcher: probe, clock: MCPClock(clock))
        let (one, two) = (Self.server("One"), Self.server("Two"))
        await manager.setConfigurations([one, two])
        let first = Task { await manager.start(one.id) }
        try await waitUntil { probe.isHolding }

        let asked = Progress()
        let starting = Task {
            asked.note("start")
            return await manager.start(two.id)
        }
        try await waitUntil { asked.has("start") }
        try await Task.sleep(for: .milliseconds(20))
        let stopping = Task {
            asked.note("stop")
            await manager.stop(two.id)
        }
        try await waitUntil { asked.has("stop") }
        try await Task.sleep(for: .milliseconds(20))
        probe.release()

        await stopping.value
        _ = await starting.value
        #expect(await first.value == Self.legacyRunning)
        #expect(probe.launchedAfterStop.isEmpty)
        // Stopping is not final: the next use starts it.
        #expect(await manager.start(two.id) == Self.legacyRunning)
    }

    @Test("A tool list being asked for again when the app quits fails, and brings nothing back")
    func shutDownDuringARefresh() async throws {
        let (manager, server) = await configured()
        #expect(await manager.start(server.id) == Self.legacyRunning)
        let transport = try launcher.latest
        transport.updateScript { $0.listIsSilent = true }
        // A turn is preparing its tools: it is waiting inside the manager for the list.
        let preparing = Task { await manager.tools(of: [server.id], refresh: true) }
        try await transport.waitForSent("tools/list", count: 2)

        await manager.shutDown()
        #expect(await preparing.value.first?.failure == .serverStopped)
        #expect(transport.closeCount == 1)
        // The turn goes on: it asks again, and calls a tool. Nothing is started for it.
        #expect(await manager.tools(of: [server.id]).first?.failure == .shutDown)
        #expect(await Self.callTask(manager, server, "echo").value == .failure(.shutDown))
        #expect(launcher.launches.count == 1)
        #expect(await manager.status(of: server.id) == .stopped)
    }

    @Test("A restart that is under way when the app quits starts nothing, and quitting waits for its process")
    func shutDownDuringARestart() async throws {
        let (manager, server) = await configured()
        #expect(await manager.start(server.id) == Self.legacyRunning)
        let transport = try launcher.latest
        // The process takes its time to end, so the restart waits inside the manager,
        // between its stop and its start.
        transport.holdClose()
        let restarting = Task { await manager.restart(server.id) }
        try await waitUntil { transport.closeCount == 1 }

        let finished = Progress()
        let quitting = Task {
            await manager.shutDown()
            finished.note("quit")
        }
        // The shutdown has begun once the manager refuses to start anything.
        try await waitUntil { await manager.tools(of: [server.id]).first?.failure == .shutDown }
        // It has not returned: the old process has not gone yet.
        #expect(!finished.has("quit"))

        transport.letClose()
        await quitting.value
        // The restart's second half found nothing it may start.
        #expect(await restarting.value == .stopped)
        #expect(launcher.launches.count == 1)
        #expect(await manager.statuses.values.allSatisfy { $0 == .stopped })
    }
}

/// What the tasks of a test have got to, for the test to wait on.
final class Progress: Sendable {
    private let reached = Mutex<Set<String>>([])

    func note(_ point: String) {
        reached.withLock { _ = $0.insert(point) }
    }

    func has(_ point: String) -> Bool {
        reached.withLock { $0.contains(point) }
    }
}

/// Everything a reader of a stream has been given so far, for a test to wait on.
final class Collected<Element: Sendable>: Sendable {
    private let elements = Mutex<[Element]>([])

    func append(_ element: Element) {
        elements.withLock { $0.append(element) }
    }

    var all: [Element] { elements.withLock { $0 } }
    var count: Int { elements.withLock { $0.count } }
}
