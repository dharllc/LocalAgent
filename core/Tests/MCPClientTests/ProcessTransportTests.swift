import AppCore
import Foundation
import Synchronization
import Testing

@testable import MCPClient

/// A fresh temporary folder for one test, removed when released. It stands in for the
/// user's home folder, so that no test reads the real one's shell profile.
final class TemporaryHome: Sendable {
    /// With symbolic links resolved (`/var` is a link on macOS), so that paths compare equal.
    let root: String

    /// Where zsh looks for the profile, in place of the home folder.
    var profileFolder: String { root + "/zsh" }
    var binFolder: String { root + "/bin" }

    init() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "MCPClientTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let resolved = try #require(realpath(url.path(percentEncoded: false), nil))
        defer { free(resolved) }
        root = String(cString: resolved)
        try FileManager.default.createDirectory(atPath: root + "/zsh", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/bin", withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: root)
    }

    func write(_ path: String, _ content: String, executable: Bool = false) throws {
        try Data(content.utf8).write(to: URL(filePath: root + "/" + path))
        if executable { chmod(root + "/" + path, 0o755) }
    }
}

/// Whether a process with this identifier still exists.
func processExists(_ identifier: pid_t) -> Bool {
    kill(identifier, 0) == 0 || errno == EPERM
}

/// The real transport against real child processes: the fixture server in
/// `Fixtures/fixture-server.sh`, run by the system's `sh` through the system's `zsh`.
/// Nothing here uses the network or anything outside the repository and a temporary folder.
///
/// Time limits are on a clock the tests move, so a shutdown escalates exactly when a test
/// says. Where a test needs a process to have reached some point, it waits for a sign from
/// the process, not for a length of time.
@Suite("Process transport", .timeLimit(.minutes(2)))
struct ProcessTransportTests {
    let home: TemporaryHome
    let clock = ManualClock()

    static let fixture = Bundle.module.resourceURL!.appending(path: "Fixtures/fixture-server.sh").path(
        percentEncoded: false
    )
    static let exited = MCPServerStatus.failed(reason: "The server's process ended unexpectedly.")

    init() throws {
        home = try TemporaryHome()
    }

    func launcher(limits: MCPLimits = MCPLimits(), shell: String = "/bin/zsh") -> ProcessLauncher {
        ProcessLauncher(
            shellExecutable: shell,
            inheritedEnvironment: [
                "PATH": "/usr/bin:/bin", "HOME": home.root, "ZDOTDIR": home.profileFolder,
                "INHERITED": "from the app", "OVERRIDDEN": "by the app",
            ],
            directory: home.root,
            limits: limits,
            clock: MCPClock(clock)
        )
    }

    func manager(limits: MCPLimits = MCPLimits()) -> MCPServerManager {
        MCPServerManager(client: testClient, launcher: launcher(limits: limits), clock: MCPClock(clock), limits: limits)
    }

    func server(
        _ mode: String,
        _ arguments: [String] = [],
        environment: [String: String] = [:]
    ) -> MCPServerConfiguration {
        MCPServerConfiguration(
            name: "Fixture",
            command: "/bin/sh",
            arguments: [Self.fixture, mode] + arguments,
            environment: environment
        )
    }

    /// Starts the fixture and returns its transport, with nothing said to it yet.
    func launch(_ mode: String, limits: MCPLimits = MCPLimits()) throws -> ProcessTransport {
        try #require(try launcher(limits: limits).launch(server(mode)) as? ProcessTransport)
    }

    /// A manager with the fixture configured and running.
    func running(
        _ mode: String,
        _ arguments: [String] = [],
        environment: [String: String] = [:],
        limits: MCPLimits = MCPLimits()
    ) async throws -> (MCPServerManager, UUID) {
        let manager = manager(limits: limits)
        let server = server(mode, arguments, environment: environment)
        await manager.setConfigurations([server])
        let status = await manager.start(server.id)
        let diagnostics = await manager.errorOutput(of: server.id)
        #expect(status.isRunning, "\(status) \(diagnostics)")
        return (manager, server.id)
    }

    // MARK: Both eras, end to end

    @Test("A legacy server is started, found to be legacy, lists its tools and answers a call")
    func legacyEndToEnd() async throws {
        let (manager, id) = try await running("legacy", ["one"])
        #expect(await manager.status(of: id) == .running(toolCount: 2, era: .legacy, protocolVersion: "2025-11-25"))
        let tools = try #require(await manager.tools(of: [id]).first?.tools)
        #expect(tools.map(\.name) == ["arguments", "environment"])
        #expect(tools.map(\.title) == [nil, "Environment"])
        #expect(tools.map(\.readOnlyHint) == [nil, true])
        #expect(tools[1].inputSchema == ["type": "object", "properties": [:]])
        #expect(
            try await manager.callTool(serverID: id, name: "arguments", arguments: [:])
                == MCPToolCallResult(text: "[one]")
        )
        await #expect(throws: MCPError.serverError(code: -32602, message: "Unknown tool")) {
            try await manager.callTool(serverID: id, name: "missing", arguments: [:])
        }
        await manager.stopAll()
        #expect(await manager.status(of: id) == .stopped)
    }

    @Test("A modern server is found to be modern, lists its tools and answers a call")
    func modernEndToEnd() async throws {
        let (manager, id) = try await running("modern", ["one"])
        #expect(await manager.status(of: id) == .running(toolCount: 2, era: .modern, protocolVersion: "2026-07-28"))
        #expect(await manager.tools(of: [id]).first?.tools.map(\.name) == ["arguments", "environment"])
        #expect(try await manager.callTool(serverID: id, name: "arguments", arguments: [:]).text == "[one]")
        await manager.stopAll()
    }

    // MARK: How the server is started

    @Test("Each argument reaches the server exactly as configured, whatever is in it")
    func argumentsArriveIntact() async throws {
        let arguments = ["two words", #"it's "quoted""#, "$HOME", #"a\b"#, "*", "; echo injected", "`id`", "", "-x"]
        let (manager, id) = try await running("legacy", arguments)
        let result = try await manager.callTool(serverID: id, name: "arguments", arguments: [:])
        #expect(result.text == #"[two words][it's "quoted"][$HOME][a\b][*][; echo injected][`id`][][-x]"#)
        await manager.stopAll()
    }

    @Test("The server gets the app's environment with the configuration's set over it, and starts in the home folder")
    func environmentAndDirectory() async throws {
        let (manager, id) = try await running(
            "legacy",
            environment: ["FIXTURE_VALUE": "configured value", "OVERRIDDEN": "by the server"]
        )
        let result = try await manager.callTool(serverID: id, name: "environment", arguments: [:])
        #expect(
            result.text
                == "FIXTURE_VALUE=configured value INHERITED=from the app OVERRIDDEN=by the server "
                + "PWD=\(home.root) pwd=\(home.root)"
        )
        await manager.stopAll()
    }

    @Test("The server is found on the PATH the user's login profile sets, and the profile cannot disturb the protocol")
    func loginShellProfile() async throws {
        try installFixture()
        // A profile that also writes to its output and reads its input, as some do.
        try home.write(
            "zsh/.zprofile",
            "export PATH=\"\(home.binFolder):$PATH\"\necho 'profile noise'\nread -r swallowed\n"
        )
        let manager = manager()
        let server = MCPServerConfiguration(
            name: "On the path",
            command: Self.fixtureProgram,
            arguments: ["legacy", "found"]
        )
        await manager.setConfigurations([server])
        #expect(await manager.start(server.id).isRunning)
        #expect(try await manager.callTool(serverID: server.id, name: "arguments", arguments: [:]).text == "[found]")
        let diagnostics = await manager.errorOutput(of: server.id)
        #expect(diagnostics.contains("profile noise\n"))
        #expect(diagnostics.contains("fixture: started in legacy mode\n"))
        await manager.stopAll()
    }

    @Test("A command that does not exist fails the start, and the shell's complaint is kept")
    func commandNotFound() async throws {
        try pathIsEmpty()
        let manager = manager()
        let server = MCPServerConfiguration(name: "Missing", command: Self.noSuchProgram, arguments: ["--stdio"])
        await manager.setConfigurations([server])
        #expect(await manager.start(server.id) == Self.exited)
        #expect(await manager.errorOutput(of: server.id) == "zsh:3: command not found: \(Self.noSuchProgram)\n")

        let transport = try #require(try launcher().launch(server) as? ProcessTransport)
        for await _ in transport.events {}
        await transport.close()
        #expect(transport.ending == .exited(status: 127))
    }

    @Test("A shell that cannot be started is a launch failure")
    func shellMissing() async throws {
        let launcher = launcher(shell: "/nonexistent/zsh")
        #expect(throws: MCPError.launchFailed(reason: "No such file or directory")) {
            _ = try launcher.launch(server("legacy"))
        }
        let manager = MCPServerManager(client: testClient, launcher: launcher, clock: MCPClock(clock))
        let server = server("legacy")
        await manager.setConfigurations([server])
        #expect(
            await manager.start(server.id)
                == .failed(reason: "The server could not be started: No such file or directory.")
        )
    }

    @Test("The launcher's defaults are zsh, the app's environment and the home folder")
    func launcherDefaults() {
        let launcher = ProcessLauncher()
        #expect(launcher.shellExecutable == "/bin/zsh")
        #expect(launcher.inheritedEnvironment == ProcessInfo.processInfo.environment)
        #expect(launcher.directory == NSHomeDirectory())
        #expect(launcher.limits == MCPLimits())
        #expect(
            ProcessLauncher.script(limits: MCPLimits())
                == """
                emulate -R zsh
                [[ -p /dev/fd/5 ]] && ( { trap '' TERM; exec 3>&- 4<&- >/dev/null 2>&1; read -r -u 5 _; \
                /bin/sleep 2.000; kill -TERM 0; /bin/sleep 2.000; kill -KILL 0 } &! )
                exec command -- "$@" <&4 4<&- >&3 3>&- 5<&-
                """
        )
        #expect(ProcessLauncher.seconds(.milliseconds(250)) == "0.250")
        #expect(ProcessLauncher.seconds(.seconds(90)) == "90.000")
        #expect(ProcessLauncher.seconds(.seconds(-1)) == "0.000")
    }

    // MARK: Reading and writing

    @Test("Lines arrive as events, and the stream ends when the server does")
    func events() async throws {
        let transport = try launch("legacy")
        transport.send(#"{"id":1,"jsonrpc":"2.0","method":"server/discover","params":{}}"#)
        var events = transport.events.makeAsyncIterator()
        #expect(
            await events.next()
                == .line(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}"#)
        )
        #expect(processExists(transport.processIdentifier))
        #expect(transport.ending == nil)
        await transport.close()
        #expect(await events.next() == nil)
    }

    @Test("Only the end of what the server writes to its error stream is kept")
    func errorStreamTail() async throws {
        var limits = MCPLimits()
        limits.errorOutputTailBytes = 40
        let (manager, id) = try await running("legacy", limits: limits)
        #expect(try await manager.callTool(serverID: id, name: "complain", arguments: [:]).text == "complained")
        try await waitUntil { await manager.errorOutput(of: id).hasSuffix("the end of the complaint\n") }
        #expect(await manager.errorOutput(of: id) == "789 0123456789 the end of the complaint\n")
        await manager.stopAll()
    }

    @Test("A line longer than the limit fails the call, and the server stays usable")
    func oversizedLine() async throws {
        var limits = MCPLimits()
        limits.maxLineBytes = 2_000
        let (manager, id) = try await running("legacy", ["after"], limits: limits)
        await #expect(throws: MCPError.responseTooLarge(limitBytes: 2_000)) {
            try await manager.callTool(serverID: id, name: "big", arguments: [:])
        }
        #expect(try await manager.callTool(serverID: id, name: "arguments", arguments: [:]).text == "[after]")
        await manager.stopAll()
    }

    @Test("A request far larger than a pipe holds is written whole")
    func largeRequest() async throws {
        let (manager, id) = try await running("legacy")
        let result = try await manager.callTool(
            serverID: id,
            name: "length",
            arguments: ["padding": .string(String(repeating: "x", count: 300_000))]
        )
        let expected = OutgoingMessage.request(
            id: 4,
            method: "tools/call",
            params: ["name": "length", "arguments": ["padding": .string(String(repeating: "x", count: 300_000))]]
        )
        #expect(result.text == String(expected.utf8.count))
        await manager.stopAll()
    }

    @Test("A full pipe leaves a request withdrawable until its first successful write")
    func withdrawsAfterAnUnsuccessfulWrite() {
        let delivery = MCPRequestDelivery()
        #expect(delivery.write { -Int(EAGAIN) } == -Int(EAGAIN))
        #expect(delivery.withdraw())
        #expect(
            delivery.write {
                Issue.record("The withdrawn request tried to write again")
                return 1
            } == 0
        )
    }

    @Test("Stop and timeout withdraw queued calls, and only a partially written call is cancelled on the wire")
    func withdrawsRequestsFromAFullPipe() async throws {
        let gatePath = home.root + "/gate"
        try #require(mkfifo(gatePath, 0o600) == 0)
        let descriptor = open(gatePath, O_RDWR | O_CLOEXEC)
        try #require(descriptor >= 0)
        let gate = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let fixture = server("modern", environment: ["FIXTURE_GATE": gatePath])
        let transport = try #require(try launcher().launch(fixture) as? ProcessTransport)
        let connection = MCPConnection(
            serverID: UUID(),
            transport: transport,
            client: testClient,
            clock: MCPClock(clock)
        )
        _ = try await connection.start()

        func call(_ name: String, arguments: [String: JSONValue] = [:], timeout: Duration? = nil)
            -> Task<MCPToolCallResult, any Error>
        {
            Task { try await connection.callTool(name: name, arguments: arguments, timeout: timeout) }
        }

        // The fixture acknowledges the first byte of the large request and waits at the
        // gate. This frame cannot fit in the pipe, so no frame behind it can start.
        transport.send(#"{"method":"fixture/pauseAfterByte"}"#)
        let arguments: [String: JSONValue] = ["padding": .string(String(repeating: "x", count: 300_000))]
        let partial = call("length", arguments: arguments)
        try await waitUntil { transport.errorOutput.contains("fixture: read first byte") }
        let partialBytes = transport.unsentBytes
        let cancelled = call("crash")
        try await waitUntil { transport.unsentBytes > partialBytes }
        cancelled.cancel()
        await #expect(throws: MCPError.cancelled) { try await cancelled.value }
        let previousBytes = transport.unsentBytes
        let timedOut = call("crash", timeout: .seconds(1))
        try await waitUntil { transport.unsentBytes > previousBytes && clock.remaining.contains(.seconds(1)) }
        clock.advance(by: .seconds(1))
        await #expect(throws: MCPError.timedOut) { try await timedOut.value }

        partial.cancel()
        await #expect(throws: MCPError.cancelledAfterSending) { try await partial.value }
        try gate.write(contentsOf: Data("\n".utf8))
        // This reply proves both "crash" calls were withdrawn, the partial line finished
        // intact, and exactly its own cancellation reached the server.
        let frame = OutgoingMessage.request(
            id: 2,
            method: "tools/call",
            params: [
                "name": "length", "arguments": .object(arguments),
                "_meta": OutgoingMessage.requestMetadata(version: "2026-07-28", client: testClient),
            ]
        )
        #expect(try await connection.callTool(name: "received", arguments: [:]).text == "\(frame.utf8.count) [2]")
        await connection.close()
    }

    // MARK: A server that floods, or does not read

    @Test("A server that writes faster than it is read is held back, loses nothing, and can still be stopped")
    func flood() async throws {
        var limits = MCPLimits()
        limits.maxBacklogLines = 8
        let transport = try launch("flood", limits: limits)
        // The backlog fills, and the thread that reads the server waits. Nothing more is
        // read, so the server, which writes without end, is itself made to wait.
        try await waitUntil { transport.isHoldingBack }
        #expect(transport.backlogCount == 8)

        // As lines are taken, more are read: every one, in order.
        var events = transport.events.makeAsyncIterator()
        for number in 1...500 {
            let line = #"{"jsonrpc":"2.0","method":"notifications/flood","params":{"number":\#(number)}}"#
            #expect(await events.next() == .line(line))
        }
        try await waitUntil { transport.isHoldingBack }
        #expect(transport.backlogCount == 8)

        // Closing drops what waits and lets the reading thread go; the server, still
        // writing, is stopped like any other that does not exit when its input closes.
        let closing = Task { await transport.close() }
        try await clock.waitForSleepers(1)
        #expect(transport.backlogCount == 0)
        clock.advance(by: .seconds(2))
        await closing.value
        #expect(transport.ending == .signalled(SIGTERM))
        #expect(await events.next() == nil)
    }

    @Test("A running server that floods valid notifications is read at the client's pace, through every layer")
    func floodThroughTheClient() async throws {
        // The whole client, with its own limits: a real process, the transport, the
        // connection and the manager. The server answers the handshake and lists its tools
        // like any other. Then, in the middle of a call, it writes half a million short,
        // valid notifications as fast as its output takes them (30 MB of lines, far faster
        // than they can be handled), and only then the call's answer.
        let lines = 500_000
        let launcher = CapturingLauncher(launcher())
        let manager = MCPServerManager(client: testClient, launcher: launcher, clock: MCPClock(clock))
        let server = server("legacy", environment: ["FIXTURE_FLOOD": String(lines)])
        await manager.setConfigurations([server])
        #expect(await manager.start(server.id).isRunning)
        let transport = try #require(launcher.transports.first)

        // Watched while it happens: the app's memory, and what waits between the thread
        // that reads the server and the client.
        let watched = Watched(footprint: Self.footprint())
        let watching = Task {
            while !Task.isCancelled {
                watched.note(
                    footprint: Self.footprint(),
                    backlog: transport.backlogCount,
                    isHoldingBack: transport.isHoldingBack
                )
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        let result = try await manager.callTool(serverID: server.id, name: "flood", arguments: [:])
        watching.cancel()

        // Lines are handled in order, so the answer came after every notification: none
        // was dropped to make room, and the call was not lost among them.
        #expect(result.text == "flooded")
        // The server was held back: the reading stopped while the backlog was full, and
        // the backlog never held more than its limit.
        #expect(watched.wasHeldBack)
        #expect(watched.largestBacklog <= MCPLimits().maxBacklogLines)
        // Memory did not follow what the server wrote. Measured on 2026-11-21: as the
        // client is, this run grew by less than 1 MB with 1,024 lines waiting at most;
        // with the backlog's two limits lifted, 459,753 lines waited and it grew by 61 MB.
        let growth = watched.largestFootprint - watched.firstFootprint
        #expect(growth < 16 * 1_048_576, "the app's memory grew by \(growth / 1_048_576) MB")

        // The layers above kept one report, not half a million. The manager heard that the
        // list changed, and the next use asks for it again; the server is as usable as before.
        #expect((await manager.toolListChangeCount(of: server.id) ?? 0) >= 1)
        #expect(await manager.tools(of: [server.id]).first?.tools.isEmpty == false)
        #expect(await manager.status(of: server.id).isRunning)
        await manager.stopAll()
    }

    /// The memory the test process is charged with, in bytes: what Activity Monitor shows.
    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    @Test("Lines for a server that does not read its input are dropped once enough are waiting")
    func unreadInput() async throws {
        var limits = MCPLimits()
        limits.maxUnsentBytes = 100_000
        let transport = try launch("unreading", limits: limits)
        try await waitUntil { transport.errorOutput.contains("fixture: unreading") }
        // Nothing was waiting, so this is taken whole, though it is over the limit by
        // itself. A pipe holds a small part of it; the rest waits for the server to read.
        transport.send(String(repeating: "x", count: 999_999))
        #expect(transport.unsentBytes == 1_000_000)
        // With that much waiting, more is not taken.
        transport.send("{}")
        transport.send(String(repeating: "y", count: 50_000))
        #expect(transport.unsentBytes == 1_000_000)

        let closing = Task { await transport.close() }
        try await clock.waitForSleepers(1)
        clock.advance(by: .seconds(2))
        await closing.value
        #expect(transport.ending == .signalled(SIGTERM))
        // The write the server never read has been given up.
        try await waitUntil { transport.unsentBytes == 0 }
    }

    // MARK: Shutting down

    @Test("Closing its input is enough for a well-behaved server: it exits, and is not signalled")
    func politeShutdown() async throws {
        let transport = try launch("legacy")
        let identifier = transport.processIdentifier
        await transport.close()
        #expect(transport.ending == .exited(status: 0))
        #expect(!processExists(identifier))
        #expect(transport.errorOutput == "fixture: started in legacy mode\n")
        // The waits before signalling were given up.
        try await clock.waitForSleepers(0)

        // Closing again, and writing to a server that has gone, do nothing.
        await transport.close()
        transport.send("{}")
        await transport.close()
    }

    @Test("A server that stays after its input is closed is sent SIGTERM when its time is up")
    func terminatesALingeringServer() async throws {
        let transport = try launch("lingering")
        let closing = Task { await transport.close() }
        try await waitUntil { transport.errorOutput.contains("still here") }
        try await clock.waitForSleepers(1)
        #expect(clock.remaining == [.seconds(2)])
        #expect(processExists(transport.processIdentifier))

        clock.advance(by: .seconds(2))
        await closing.value
        #expect(transport.ending == .signalled(SIGTERM))
    }

    @Test("A server that ignores SIGTERM has its process group killed")
    func killsAStubbornServer() async throws {
        let transport = try launch("stubborn")
        let closing = Task { await transport.close() }
        try await waitUntil { transport.errorOutput.contains("still here") }
        try await clock.waitForSleepers(1)
        clock.advance(by: .seconds(2))
        // SIGTERM was sent and ignored. The second wait is running.
        try await waitUntil { clock.remaining == [.seconds(2)] }
        #expect(transport.ending == nil)

        clock.advance(by: .seconds(2))
        await closing.value
        #expect(transport.ending == .signalled(SIGKILL))
    }

    @Test("What a server leaves running in its process group is killed when the server ends")
    func killsWhatTheServerLeftBehind() async throws {
        let transport = try launch("litter")
        try await waitUntil { transport.errorOutput.contains("fixture: child ") }
        let line = try #require(transport.errorOutput.split(separator: "\n").last { $0.hasPrefix("fixture: child ") })
        let child = try #require(pid_t(line.dropFirst("fixture: child ".count)))
        #expect(processExists(child))

        // The child holds the server's output open; the transport does not wait for it.
        await transport.close()
        #expect(transport.ending == .exited(status: 0))
        try await waitUntil { !processExists(child) }
    }

    @Test("Process group cleanup repeats for late members and ends after a bounded number of signals")
    func groupCleanupIsRepeatedAndBounded() {
        var signals = 0
        var waits = 0
        ProcessTransport.killRemaining(inGroup: 42) { group, signal in
            #expect(group == -42 && signal == SIGKILL)
            signals += 1
            // The first signal catches the parent, the second its late child.
            return signals <= 2 ? 0 : -1
        } pause: {
            waits += 1
        }
        #expect(signals == 3 && waits == 2)

        signals = 0
        ProcessTransport.killRemaining(inGroup: 42) { _, _ in
            signals += 1
            return 0
        } pause: {
        }
        #expect(signals == 2_000)
    }

    @Test("Writing to a server that closed its input fails quietly instead of raising SIGPIPE")
    func writingToAClosedInput() async throws {
        let transport = try launch("deaf")
        try await waitUntil { transport.errorOutput.contains("fixture: deaf") }
        transport.send(String(repeating: "x", count: 200_000))
        transport.send("{}")

        let closing = Task { await transport.close() }
        try await clock.waitForSleepers(1)
        clock.advance(by: .seconds(2))
        await closing.value
        #expect(transport.ending == .signalled(SIGTERM))
    }

    // MARK: A server that dies

    @Test("A server that exits in the middle of a call fails the call and is started again when next used")
    func crashMidCall() async throws {
        let (manager, id) = try await running("legacy", ["again"])
        await #expect(throws: MCPError.serverExited) {
            try await manager.callTool(serverID: id, name: "crash", arguments: [:])
        }
        try await waitUntil { await manager.status(of: id) == Self.exited }
        #expect(await manager.errorOutput(of: id).hasSuffix("fixture: crashing\n"))

        #expect(try await manager.callTool(serverID: id, name: "arguments", arguments: [:]).text == "[again]")
        #expect(await manager.status(of: id).isRunning)
        #expect(
            await manager.statistics(of: id)
                == MCPServerManager.CallStatistics(callCount: 2, failureCount: 1, medianDuration: .zero)
        )
        await manager.stopAll()
    }
}

/// A launcher that keeps the transports of what it launched, for a test to look at.
final class CapturingLauncher: MCPServerLaunching {
    private let inner: ProcessLauncher
    private let launched = Mutex<[ProcessTransport]>([])

    init(_ inner: ProcessLauncher) {
        self.inner = inner
    }

    func launch(_ configuration: MCPServerConfiguration) throws(MCPError) -> any MCPTransport {
        let transport = try inner.launch(configuration)
        if let process = transport as? ProcessTransport { launched.withLock { $0.append(process) } }
        return transport
    }

    var transports: [ProcessTransport] { launched.withLock { $0 } }
}

/// What a test saw of the app's memory and of a transport's backlog while something ran.
final class Watched: Sendable {
    private struct State {
        var firstFootprint: Int
        var largestFootprint: Int
        var largestBacklog = 0
        var wasHeldBack = false
    }

    private let state: Mutex<State>

    init(footprint: Int) {
        state = Mutex(State(firstFootprint: footprint, largestFootprint: footprint))
    }

    func note(footprint: Int, backlog: Int, isHoldingBack: Bool) {
        state.withLock { state in
            state.largestFootprint = max(state.largestFootprint, footprint)
            state.largestBacklog = max(state.largestBacklog, backlog)
            state.wasHeldBack = state.wasHeldBack || isHoldingBack
        }
    }

    var firstFootprint: Int { state.withLock { $0.firstFootprint } }
    var largestFootprint: Int { state.withLock { $0.largestFootprint } }
    var largestBacklog: Int { state.withLock { $0.largestBacklog } }
    var wasHeldBack: Bool { state.withLock { $0.wasHeldBack } }
}
