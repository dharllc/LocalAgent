import AppCore
import Foundation
import MCPClient
import MCPTestSupport
import Testing

@testable import AgentTools

/// What a session reports about a server that is running and does not give its tool list,
/// beside one that cannot be started. See docs/spec/mcp.md, "A turn".
@Suite("A server that does not give its tool list", .timeLimit(.minutes(1)))
struct ServerListFailureTests {
    static let listChanged: JSONValue = ["jsonrpc": "2.0", "method": "notifications/tools/list_changed"]

    @Test("A running server whose list fails is reported as running; one that cannot start is not")
    func runningOrNot() async throws {
        let sandbox = try Sandbox()
        let fixture = await ServerFixture()
        fixture.launcher.setFailure(.launchFailed(reason: "No such file or directory"), for: "files")
        let session = try ToolSession.make(in: sandbox, servers: fixture.access, serverIDs: fixture.serverIDs)

        // Notes starts and gives its list. Files cannot be started.
        let first = await session.prepareTools()
        #expect(first.unavailable.map(\.serverName) == ["Files"])
        #expect(first.unavailable.map(\.isRunning) == [false])
        #expect(session.serverTools.map(\.offeredName) == ["Notes__search", "Notes__add", "Notes__peek"])

        // Notes says its list changed, and then does not answer when asked for it.
        let transport = try fixture.notesTransport
        transport.updateScript { $0.isSilent = true }
        transport.receive(Self.listChanged)
        // Until the manager has heard, preparing uses the list it has. Once it has,
        // preparing asks the server and waits for the answer, on the fixture's clock.
        let failed = Flag()
        let preparing = Task { () -> ToolSession.Preparation in
            defer { failed.set() }
            while true {
                let preparation = await session.prepareTools()
                if preparation.unavailable.count == 2 { return preparation }
                await Task.yield()
            }
        }
        try await waitUntil {
            fixture.clock.advance(by: .seconds(31))
            return failed.isSet
        }
        let second = await preparing.value

        #expect(
            second.unavailable == [
                ServerProblem(
                    serverID: fixture.notes.id,
                    serverName: "Notes",
                    reason: "The server did not answer within the time limit.",
                    isRunning: true
                ),
                ServerProblem(
                    serverID: fixture.files.id,
                    serverName: "Files",
                    reason: "The server could not be started: No such file or directory."
                ),
            ]
        )
        #expect(await fixture.manager.status(of: fixture.notes.id).isRunning)
        // The turn goes ahead without the server's tools.
        #expect(session.serverTools.isEmpty)
    }
}
