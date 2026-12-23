import AppCore
import Foundation
import Inference
import Testing

@testable import AgentTools

/// What the window is told beyond the events of a turn: how each call turned out, and the
/// step limit the user chose for a turn.
@Suite("Tool outcomes and the step limit of a turn")
struct ToolOutcomeTests {
    // MARK: Outcomes

    @Test("A result is read as succeeded, failed, denied or stopped")
    func outcomes() {
        func result(_ content: String, isError: Bool = false, wasDenied: Bool = false) -> ToolResult {
            ToolResult(callID: "c", toolName: "t", content: content, isError: isError, wasDenied: wasDenied)
        }
        #expect(result("1\thello").outcome == .succeeded)
        #expect(result("Exit status: 2\nboom", isError: true).outcome == .failed)
        #expect(result("No such file: a.txt", isError: true).outcome == .failed)
        #expect(result("The user denied permission for this.", isError: true, wasDenied: true).outcome == .denied)
        #expect(result(ToolFailure.stopped.message, isError: true).outcome == .stopped)
        #expect(result(ToolLoop.stoppedResult, isError: true).outcome == .stopped)
        // Text that only looks like a stop, in a call that succeeded, is a success: a
        // command may print anything.
        #expect(result("Exit status: 0\nStopped by the user before it finished.").outcome == .succeeded)
        #expect(result(ToolFailure.stopped.message).outcome == .succeeded)
        #expect(ToolOutcome.allCases.count == 4)
    }

    @Test("The results a session and a loop really produce are read the same way")
    func outcomesOfRealResults() async throws {
        let sandbox = try Sandbox()
        // Denied by the user.
        let denying = try ToolSession.make(in: sandbox, prompter: Prompter(.deny))
        #expect(await denying.run("write_file", ["path": "a.txt", "content": "x"]).outcome == .denied)
        // Refused before asking.
        #expect(await denying.run("read_file", ["path": "missing.txt"]).outcome == .failed)
        // Carried out.
        let allowing = try ToolSession.make(in: sandbox, prompter: Prompter(.allowOnce, .allowOnce, .allowOnce))
        #expect(await allowing.run("write_file", ["path": "a.txt", "content": "x"]).outcome == .succeeded)
        #expect(await allowing.run("run_command", ["command": "exit 3"]).outcome == .failed)

        // A command stopped while it runs.
        let running = Task { await allowing.run("run_command", ["command": "touch started; sleep 60"]) }
        try await waitUntil { sandbox.exists("started") }
        allowing.cancel()
        let stopped = await running.value
        #expect(stopped.outcome == .stopped)
        #expect(stopped.content.hasPrefix("Stopped by the user before it finished. Its output up to then:"))

        // A call stopped while it waits for permission, and one never reached.
        let harness = try await LoopHarness([
            .calling(.write("b.txt", "y"), .write("c.txt", "z", id: "write-2"))
        ])
        let turn = await harness.turn { event in
            if case .permissionRequested = event { harness.loop.stop() }
        }
        #expect(turn.ending == .stopped)
        #expect(turn.results.map(\.outcome) == [.stopped, .stopped])
        #expect(!sandbox.exists("b.txt", in: harness.sandbox.work))
    }

    // MARK: The step limit of a turn

    @Test("A turn takes the step limit it is given instead of the session type's")
    func aTurnTakesItsOwnStepLimit() async throws {
        let calls = (1...5).map { ToolCall.list(id: "list-\($0)") }
        let harness = try await LoopHarness(calls.map { .calling($0) } + [.reply("Done.")])

        let short = await record(harness.loop.run(harness.request(), using: harness.model, stepLimit: 2))
        #expect(short.ending == .stepLimitReached(steps: 2))
        #expect(harness.inference.requests.count == 2)

        // Continuing with a higher limit carries on to the answer.
        let rest = await record(
            harness.loop.run(harness.request([harness.question] + short.messages), using: harness.model, stepLimit: 50)
        )
        #expect(rest.ending == .answered)
        #expect(harness.inference.requests.count == 6)
    }

    @Test("A step limit outside the allowed range is brought inside it")
    func stepLimitIsKeptInRange() async throws {
        #expect(ToolSessionProfile.stepLimitRange == 1...10_000)
        #expect(ToolSessionProfile.stepLimitRange.contains(ToolSessionProfile(.agent).stepLimit))

        // Zero, or less, still lets the model answer once.
        let low = try await LoopHarness([.calling(.list()), .reply("Done.")])
        let first = await record(low.loop.run(low.request(), using: low.model, stepLimit: 0))
        #expect(first.ending == .stepLimitReached(steps: 1))
        let negative = await record(low.loop.run(low.request(), using: low.model, stepLimit: -5))
        #expect(negative.ending == .answered)
        #expect(low.inference.requests.count == 2)
    }

    @Test("A default turn continues past both the old default and the old maximum without a prompt")
    func longTurn() async throws {
        let calls = (1...201).map { ToolCall.list(id: "list-\($0)") }
        let harness = try await LoopHarness(calls.map { .calling($0) } + [.reply("Done.")])
        let turn = await harness.turn()
        #expect(turn.ending == .answered)
        #expect(turn.started == calls)
        #expect(harness.inference.requests.count == 202)
    }
}
