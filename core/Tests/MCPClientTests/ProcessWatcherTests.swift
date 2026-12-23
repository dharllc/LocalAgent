import AppCore
import Foundation
import Testing

@testable import MCPClient

/// The watcher the launch script leaves beside a server, which ends the server when the
/// app's process ends without having stopped it. Real child processes, the system's `zsh`
/// and `sh` only.
extension ProcessTransportTests {
    /// The one process in the server's group that is not the server, once the shell that
    /// started it has gone and left it nobody's child.
    func watcher(of server: pid_t) async throws -> pid_t {
        @Sendable func others() -> [pid_t] { processGroupMembers(server).filter { $0 != server } }
        try await waitUntil { others().count == 1 && others().first.flatMap { parentProcess(of: $0) } == 1 }
        return try #require(others().first)
    }

    @Test("Beside a running server waits a watcher: in its group, not its child, holding the lifeline and no stream")
    func watcherBesideTheServer() async throws {
        let transport = try launch("legacy")
        let server = transport.processIdentifier
        try await waitUntil { transport.errorOutput.contains("fixture: started") }
        let watcher = try await watcher(of: server)
        // The shell that started it has gone, so it is nobody's child: the server cannot
        // be held up waiting for it, and does not see it end.
        #expect(parentProcess(of: watcher) == 1)

        // It lets go of the server's streams as its first act. Wait for that.
        let nothing = OpenFile.file("/dev/null")
        try await waitUntil { openFiles(of: watcher)[2] == nothing }
        let held = openFiles(of: watcher)
        #expect(held[0] == nothing && held[1] == nothing)
        #expect(held[3] == nil && held[4] == nil)
        let pipes = held.values.filter { if case .pipe = $0 { true } else { false } }
        #expect(pipes.count == 1)
        #expect(held[5] == pipes.first)

        // The server has its three streams where a program expects them, and neither the
        // descriptors the shell kept them on meanwhile nor the lifeline.
        let streams = openFiles(of: server)
        for descriptor in [0, 1, 2] as [Int32] {
            guard case .pipe = streams[descriptor] else {
                Issue.record("The server's descriptor \(descriptor) is \(String(describing: streams[descriptor]))")
                continue
            }
        }
        #expect(streams[3] == nil && streams[4] == nil && streams[5] == nil)
        #expect(!streams.values.contains { $0 == held[5] })

        // While the app lives, the watcher goes with the server.
        await transport.close()
        #expect(transport.ending == .exited(status: 0))
        try await waitUntil { !processExists(watcher) }
        #expect(processGroupMembers(server).isEmpty)
    }

    @Test("The watcher lets a stop go its usual way: it ignores SIGTERM and is killed with the group")
    func watcherDuringAStop() async throws {
        let transport = try launch("stubborn")
        let watcher = try await watcher(of: transport.processIdentifier)
        let closing = Task { await transport.close() }
        try await waitUntil { transport.errorOutput.contains("still here") }
        try await clock.waitForSleepers(1)
        clock.advance(by: .seconds(2))
        try await waitUntil { clock.remaining == [.seconds(2)] }
        // SIGTERM went to the whole group. The watcher is still there, as is the server.
        #expect(processExists(watcher))
        #expect(transport.ending == nil)

        clock.advance(by: .seconds(2))
        await closing.value
        #expect(transport.ending == .signalled(SIGKILL))
        try await waitUntil { !processExists(watcher) }
    }

    @Test("A profile that closes the lifeline costs the watcher, not the server")
    func profileClosesTheLifeline() async throws {
        try home.write("zsh/.zprofile", "exec 5<&-\n")
        let (manager, id) = try await running("legacy", ["unwatched"])
        #expect(try await manager.callTool(serverID: id, name: "arguments", arguments: [:]).text == "[unwatched]")
        #expect(await manager.errorOutput(of: id) == "fixture: started in legacy mode\n")
        await manager.stopAll()
    }

    @Test("A server whose app is killed is ended by the watcher: SIGTERM first, then SIGKILL for the whole group")
    func serverOutlivingItsApp() async throws {
        let root = home.root
        let fixture = Self.fixture
        // A copy of the test process stands in for the app. It starts a server that stays
        // when its input closes and when it is sent SIGTERM, leaves the server's process
        // identifier in a file, and is then killed as a crash or Force Quit ends an app:
        // with no chance to stop anything.
        await #expect(processExitsWith: .signal(SIGKILL)) { [root = root as String, fixture = fixture as String] in
            var limits = MCPLimits()
            limits.exitGrace = .milliseconds(50)
            // Long enough for the server to leave its sign that SIGTERM came.
            limits.terminateGrace = .seconds(1)
            let launcher = ProcessLauncher(
                shellExecutable: "/bin/zsh",
                inheritedEnvironment: [
                    "PATH": "/usr/bin:/bin", "HOME": root, "ZDOTDIR": root + "/zsh",
                    "FIXTURE_WITNESS": root + "/witness",
                ],
                directory: root,
                limits: limits
            )
            let server = MCPServerConfiguration(name: "Witness", command: "/bin/sh", arguments: [fixture, "witness"])
            guard let transport = try launcher.launch(server) as? ProcessTransport else { return }
            // An answer from the server says it is past its setting up and reads its input.
            transport.send(#"{"id":1,"jsonrpc":"2.0","method":"server/discover","params":{}}"#)
            for await _ in transport.events { break }
            try Data(String(transport.processIdentifier).utf8).write(to: URL(filePath: root + "/server"))
            kill(getpid(), SIGKILL)
            // The system may hand the signal to another of the process's threads, and this
            // one runs on until that thread takes it. It must not run on to a normal exit.
            while true { pause() }
        }

        let identifier = try String(contentsOf: URL(filePath: root + "/server"), encoding: .utf8)
        let server = try #require(pid_t(identifier))
        // The watcher keeps real time, there being no app left to keep any other. It is
        // waited for, not timed.
        try await waitUntil { processGroupMembers(server).isEmpty }
        try await waitUntil { !processExists(server) }
        // The server was asked before it was killed.
        #expect(exists("witness"))
    }
}
