import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Synchronization
import Testing

@testable import AgentTools

/// Something that happened, for a test to wait for.
final class Flag: Sendable {
    private let raised = Mutex(false)

    var isSet: Bool { raised.withLock { $0 } }

    func set() {
        raised.withLock { $0 = true }
    }
}

/// Keeps a tool session busy, so that whatever needs the session next waits for it, until
/// `release()`. It asks the session to prepare its tools and does not come back from the
/// question the session asks while doing so.
final class SessionHold: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let held = Flag()
    private let work = Mutex<Task<Void, Never>?>(nil)

    /// Returns once the session is held. The session must have a server switched on: it
    /// only asks while it has one.
    init(_ session: ToolSession) async throws {
        let task = Task.detached { [self] in
            _ = await session.prepareTools(isStopped: {
                self.held.set()
                self.gate.wait()
                return false
            })
        }
        work.withLock { $0 = task }
        try await waitUntil { self.held.isSet }
    }

    func release() async {
        gate.signal()
        await work.withLock { $0 }?.value
    }
}

/// What a turn that has been stopped may still do: nothing. See docs/spec/agent-tools.md,
/// "Stop" and "Stopping a turn".
@Suite("A stopped turn does nothing more", .timeLimit(.minutes(1)))
struct StoppedTurnTests {
    @Test("Stop while a call is on its way to the session: it asks nothing, and nothing is run")
    func stopWhileACallIsOnItsWay() async throws {
        let fixture = await ServerFixture()
        let harness = try await ServerToolLoopTests.harness(
            [
                .calling(.write("a.txt", "one\n"), ServerToolLoopTests.add("milk")),
                .calling(.write("b.txt", "two\n", id: "write-2")),
            ],
            fixture: fixture
        )
        // The response waits before it ends, so that the session can be held before the
        // loop gets to the calls.
        let response = ScriptedEngine.Gate()
        let responding = Flag()
        await harness.engine.setChunkHook { _ in
            responding.set()
            await response.wait()
        }
        let onItsWay = Flag()
        let turn = Task {
            await harness.turn { event in
                if case .toolStarted = event { onItsWay.set() }
                // A question that must not come. Answered, it would let the call run.
                if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
            }
        }
        try await waitUntil { responding.isSet }
        let hold = try await SessionHold(harness.loop.session)
        response.open()
        // The loop has found the turn not stopped, said that the call starts, and gone to
        // the session with it, which is busy. A stop now has no call to cancel yet.
        try await waitUntil { onItsWay.isSet }
        harness.loop.stop()
        await hold.release()
        let record = await turn.value

        #expect(record.ending == .stopped)
        #expect(record.permissionRequests.isEmpty, "Nothing is asked after Stop")
        #expect(!FileManager.default.fileExists(atPath: harness.sandbox.work + "/a.txt"))
        #expect(fixture.launcher.calls.isEmpty)
        // Both calls are answered as stopped: the one on its way and the one behind it.
        #expect(record.results.map(\.outcome) == [.stopped, .stopped])
        expectCallsAndResultsPaired(record.messages)
        #expect(harness.inference.requests.count == 1)
        #expect(harness.loop.pendingPermissionRequests.isEmpty)

        // The stop is over with the turn it stopped: the next turn's calls run as usual.
        await harness.engine.setChunkHook(nil)
        let next = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }
        #expect(next.permissionRequests.count == 1)
        #expect(FileManager.default.fileExists(atPath: harness.sandbox.work + "/b.txt"))
    }

    @Test("A session's call that was stopped before the session took it is answered as stopped")
    func aCallStoppedBeforeItWasTaken() async throws {
        let sandbox = try Sandbox()
        // Asked, the user would allow it.
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let result = await session.execute(.write("a.txt", "one\n")) { true }

        #expect(result.outcome == .stopped)
        #expect(prompter.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sandbox.work + "/a.txt"))
        // A call that is not stopped is taken as before.
        let read = await session.execute(.list()) { false }
        #expect(read.outcome == .succeeded)
    }

    @Test("A turn stopped while it waited behind another does not look for its servers' tools")
    func aTurnStoppedWhileWaitingStartsNoServer() async throws {
        let fixture = await ServerFixture()
        // No server is switched on for the first turn, so nothing has started one.
        let harness = try await LoopHarness(
            [.calling(.write("a.txt", "one\n")), .reply("never asked for")],
            servers: fixture.access
        )
        let waiting = Mutex<Task<TurnRecord, Never>?>(nil)

        let first = await harness.turn { event in
            guard case .permissionRequested = event else { return }
            // The servers are switched on, and a second turn waits behind the first.
            await harness.loop.session.setServers(fixture.serverIDs)
            let next = harness.loop.run(harness.request(), using: harness.model)
            waiting.withLock { $0 = Task { await record(next) } }
            harness.loop.stop()
        }
        let second = await (try #require(waiting.withLock { $0 })).value

        #expect(first.ending == .stopped)
        #expect(second.events == [.ended(.stopped)])
        #expect(fixture.launcher.launches.isEmpty, "A stopped turn starts no server")
        #expect(harness.inference.requests.count == 1)
    }
}
