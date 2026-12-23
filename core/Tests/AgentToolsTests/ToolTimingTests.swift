import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Synchronization
import Testing

@testable import AgentTools

/// A clock for timing tests: every reading moves it on by a fixed step, so a call that
/// reads it twice took one step, and a test can move it further to stand for time that
/// passes while something waits. No sleep on it ever ends by itself.
final class TimingClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (left: Instant, right: Instant) -> Bool { left.offset < right.offset }
    }

    private let elapsed = Mutex(Duration.zero)
    private let step: Duration

    init(step: Duration = .milliseconds(10)) {
        self.step = step
    }

    var now: Instant {
        elapsed.withLock { elapsed in
            elapsed += step
            return Instant(offset: elapsed)
        }
    }

    var minimumResolution: Duration { .zero }

    /// Time passes without the clock being read: the user thinks about a prompt.
    func advance(by duration: Duration) {
        elapsed.withLock { $0 += duration }
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try await Task.sleep(for: .seconds(86_400))
    }
}

/// How long a tool call took, as the session measures it on its injected clock, and what
/// the loop reports of each call for analytics. docs/spec/agent-tools.md, "Timing".
@Suite("Tool timing")
struct ToolTimingTests {
    let sandbox: Sandbox
    let clock = TimingClock()

    init() throws {
        sandbox = try Sandbox()
    }

    // MARK: - The session

    @Test("A call is timed from when it begins to run to its result")
    func aCallIsTimed() async throws {
        try sandbox.write("a.txt", "hi\n")
        let session = try ToolSession.make(in: sandbox, clock: clock)

        let read = await session.run("read_file", ["path": "a.txt"])
        #expect(read.content == "1\thi")
        // The clock was read when the call began and when it had its result: one step.
        #expect(read.durationMs == 10)

        // A call that fails took the time until it failed.
        let missing = await session.run("read_file", ["path": "nothing.txt"])
        #expect(missing.isError)
        #expect(missing.durationMs == 10)
        // So does one that was not valid, when it is executed all the same. Checking a
        // call without running it measures nothing.
        let bad = ToolCall(id: "bad", name: "read_file", arguments: ["file": "a.txt"])
        #expect(await session.execute(bad).durationMs == 10)
        #expect(session.validate(bad)?.durationMs == nil)
    }

    @Test("The time the user takes to answer a permission prompt is not the tool's")
    func theWaitForPermissionIsNotCounted() async throws {
        let clock = clock
        // The user looks at the prompt for half a minute before allowing.
        let prompter = Prompter(.allowOnce, .alwaysAllow) { _ in clock.advance(by: .seconds(30)) }
        let session = try ToolSession.make(in: sandbox, clock: clock, prompter: prompter)

        let written = await session.run("write_file", ["path": "a.txt", "content": "one\n"])
        #expect(written.outcome == .succeeded)
        #expect(sandbox.read("a.txt") == "one\n")
        // Four readings, the middle two around the question: two steps of work, and none
        // of the thirty seconds.
        #expect(written.durationMs == 20)

        // Under "always allow" nobody is asked, and the call takes what it takes.
        let again = await session.run("write_file", ["path": "b.txt", "content": "two\n"], id: "call-2")
        #expect(again.durationMs == 20)
        let third = await session.run("write_file", ["path": "c.txt", "content": "three\n"], id: "call-3")
        #expect(prompter.requests.count == 2)
        #expect(third.durationMs == 20)
    }

    @Test("A denied call has no duration: nothing ran")
    func aDeniedCallHasNoDuration() async throws {
        let clock = clock
        let prompter = Prompter(.deny) { _ in clock.advance(by: .seconds(5)) }
        let session = try ToolSession.make(in: sandbox, clock: clock, prompter: prompter)

        let denied = await session.run("run_command", ["command": "echo never"])
        #expect(denied.wasDenied)
        #expect(denied.outcome == .denied)
        #expect(denied.durationMs == nil)
    }

    @Test("A call stopped while the user was being asked has the time it worked, not the time it waited")
    func aStoppedCallHasItsTime() async throws {
        let clock = clock
        let stopping = Mutex<ToolSession?>(nil)
        let stopper = Prompter(.allowOnce) { _ in
            clock.advance(by: .seconds(60))
            stopping.withLock { $0 }?.cancel()
        }
        let stopped = try ToolSession.make(in: sandbox, clock: clock, prompter: stopper)
        stopping.withLock { $0 = stopped }
        let result = await stopped.run("write_file", ["path": "b.txt", "content": "two\n"])
        #expect(result.outcome == .stopped)
        #expect(!sandbox.exists("b.txt"))
        // Less than the minute the question was open.
        let duration = try #require(result.durationMs)
        #expect(duration >= 0 && duration < 1_000)
    }

    @Test("A call that waits behind another is not charged for the wait")
    func waitingBehindAnotherCallIsNotCounted() async throws {
        try sandbox.write("a.txt", "hi\n")
        let clock = clock
        let second = Mutex<Task<ToolResult, Never>?>(nil)
        let later = Mutex<ToolSession?>(nil)
        // While the first call's question is open, a second call is made and a minute passes.
        let prompter = Prompter(.allowOnce) { _ in
            guard let session = later.withLock({ $0 }) else { return }
            second.withLock { task in
                task = Task { await session.run("read_file", ["path": "a.txt"], id: "call-2") }
            }
            try? await waitUntil { session.callsInFlight == 2 }
            clock.advance(by: .seconds(60))
        }
        let session = try ToolSession.make(in: sandbox, clock: clock, prompter: prompter)
        later.withLock { $0 = session }

        let first = await session.run("write_file", ["path": "b.txt", "content": "two\n"])
        let waiting = try #require(second.withLock { $0 })
        let read = await waiting.value

        #expect(first.durationMs == 20)
        #expect(read.content == "1\thi")
        #expect(read.durationMs == 10)
    }

    @Test("A server's tool is timed like any other, without the wait for permission")
    func aServerToolIsTimed() async throws {
        let clock = clock
        let fixture = await ServerFixture(notes: ["add": .text("Added."), "search": .text("nothing", isError: true)])
        let prompter = Prompter(.allowOnce, .allowOnce) { _ in clock.advance(by: .seconds(45)) }
        let session = try ToolSession.make(
            in: sandbox,
            type: .agent,
            clock: clock,
            prompter: prompter,
            servers: fixture.access,
            serverIDs: fixture.serverIDs
        )
        #expect(await session.prepareTools().unavailable.isEmpty)

        let added = await session.run("Notes__add", ["text": "milk"])
        #expect(added.untimed == ToolResult(callID: "call-1", toolName: "Notes__add", content: "Added."))
        #expect(added.durationMs == 20)
        // A tool that reports a failure ran, and has its time.
        let failed = await session.run("Notes__search", ["query": "x"], id: "call-2")
        #expect(failed.outcome == .failed)
        #expect(failed.durationMs == 20)
    }

    @Test("A span of the clock as milliseconds")
    func milliseconds() {
        #expect(ToolSession.milliseconds(.zero) == 0)
        #expect(ToolSession.milliseconds(.milliseconds(1_500)) == 1_500)
        #expect(ToolSession.milliseconds(.microseconds(500)) == 0.5)
        #expect(ToolSession.milliseconds(.seconds(3_600)) == 3_600_000)
        // A clock that went backwards measures nothing, not less than nothing.
        #expect(ToolSession.milliseconds(.milliseconds(-40)) == 0)
    }

    // MARK: - What the loop reports

    @Test("Every call of a turn is reported with its kind, how it ended and how long it ran")
    func theLoopReportsEachRun() async throws {
        let bad = ToolCall(id: "bad", name: "read_file", arguments: ["file": "a.txt"])
        let invented = ToolCall(id: "invented", name: "open_the_SECRET_door", arguments: ["key": "SECRET-ARGUMENT"])
        let command = ToolCall(id: "run-1", name: "run_command", arguments: ["command": "exit 3"])
        let harness = try await LoopHarness(
            [
                .calling(.read("a.txt"), bad, .write("b.txt", "two\n"), invented, command),
                .reply("Done."),
            ],
            clock: TimingClock()
        )
        try harness.sandbox.write("a.txt", "hi\n")
        let answers = Mutex<[PermissionDecision]>([.deny, .allowOnce])

        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event {
                harness.loop.answer(answers.withLock { $0.removeFirst() }, to: request)
            }
        }

        #expect(turn.ending == .answered)
        #expect(turn.runs.count == 5)
        #expect(turn.runs[0] == ToolRun(kind: .readFile, outcome: .done, durationMs: 10))
        // Not valid, so not run: `malformed`, where its row in the transcript says "Error".
        #expect(turn.runs[1] == ToolRun(kind: .readFile, outcome: .malformed))
        #expect(turn.results[1].outcome == .failed)
        #expect(turn.runs[2] == ToolRun(kind: .writeFile, outcome: .denied))
        // A tool there is not: the name the model made up is not what the run is known by.
        #expect(turn.runs[3] == ToolRun(kind: .unknown, outcome: .malformed))
        // A command that exits with an error ran, and failed.
        #expect(turn.runs[4].kind == .runCommand)
        #expect(turn.runs[4].outcome == .error)
        #expect(turn.runs[4].durationMs != nil)

        // The durations are the results' own, and a call that did not run has none.
        #expect(turn.runs.map(\.durationMs) == turn.results.map(\.durationMs))
        #expect(turn.results.map { $0.durationMs != nil } == [true, false, false, false, true])
        // Nothing of a call is in what is reported of it.
        let reported = String(describing: turn.runs)
        for secret in ["SECRET", "a.txt", "b.txt", "exit 3", "open_the", "bad", "invented"] {
            #expect(!reported.contains(secret), "\(secret)")
        }
    }

    @Test("A call the engine refused is reported as malformed, under the tool it was for when that is known")
    func refusedCallsAreMalformed() async throws {
        let chunks: [ScriptedEngine.Chunk] = [
            .rejectedToolCall(RejectedToolCall(id: "r1", reason: .malformed, toolName: "write_file")),
            .rejectedToolCall(RejectedToolCall(id: "r2", reason: .missingName)),
        ]
        let harness = try await LoopHarness([.complete(chunks), .reply("Sorry.")], clock: TimingClock())

        let turn = await harness.turn()

        #expect(
            turn.runs == [
                ToolRun(kind: .writeFile, outcome: .malformed), ToolRun(kind: .unknown, outcome: .malformed),
            ]
        )
        #expect(turn.started.isEmpty)
    }

    @Test("Calls that were not run because the turn ended are reported without a duration")
    func callsThatWereNotRun() async throws {
        // Stopped: the call that was waiting for an answer, and the ones never begun.
        let stopped = try await LoopHarness(
            [.calling(.write("a.txt", "one\n", id: "w1"), .list())],
            clock: TimingClock()
        )
        let turn = await stopped.turn { event in
            if case .permissionRequested = event { stopped.loop.stop() }
        }
        #expect(turn.ending == .stopped)
        #expect(turn.runs.map(\.kind) == [.writeFile, .listFiles])
        #expect(turn.runs.map(\.outcome) == [.stopped, .stopped])
        #expect(turn.runs[1].durationMs == nil)

        // Given up after three malformed calls: the call left over is an error with no time.
        let bad = (1...3).map { ToolCall(id: "bad\($0)", name: "nothing_\($0)") }
        let gaveUp = try await LoopHarness([.calling(bad[0], bad[1], bad[2], .list())], clock: TimingClock())
        let abandoned = await gaveUp.turn()
        #expect(abandoned.ending == .malformedCallLimitReached(calls: 3))
        #expect(abandoned.runs.map(\.outcome) == [.malformed, .malformed, .malformed, .error])
        #expect(abandoned.runs.map(\.kind) == [.unknown, .unknown, .unknown, .listFiles])
        #expect(abandoned.runs.allSatisfy { $0.durationMs == nil })

        // The response failed before it was complete: its call is an error with no time.
        struct Failure: Error {}
        let failing = ScriptedEngine.Response(chunks: [.init("Half an"), .toolCall(.list())], failure: Failure())
        let failed = try await LoopHarness([failing], clock: TimingClock())
        let interrupted = await failed.turn()
        #expect(interrupted.runs == [ToolRun(kind: .listFiles, outcome: .error)])
    }

    @Test("A server's tool is reported as `mcp`, whichever server and whichever tool")
    func serverToolsAreOneKind() async throws {
        let fixture = await ServerFixture(notes: ["search": .text("milk"), "add": .text("Added.")])
        let search = ToolCall(id: "s1", name: "Notes__search", arguments: ["query": "SECRET-QUERY"])
        let add = ToolCall(id: "a1", name: "Notes__add", arguments: ["text": "bread"])
        let missing = ToolCall(id: "m1", name: "Notes__search", arguments: [:])
        let refused = RejectedToolCall(id: "r1", reason: .invalidArguments, toolName: "Notes__add")
        let harness = try await LoopHarness(
            [
                .complete([.toolCall(search), .toolCall(add), .toolCall(missing), .rejectedToolCall(refused)]),
                .reply("Done."),
            ],
            type: .agent,
            servers: fixture.access,
            serverIDs: fixture.serverIDs,
            clock: TimingClock()
        )
        let answers = Mutex<[PermissionDecision]>([.allowOnce, .deny])

        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event {
                harness.loop.answer(answers.withLock { $0.removeFirst() }, to: request)
            }
        }

        #expect(turn.runs.map(\.kind) == [.mcp, .mcp, .mcp, .mcp])
        #expect(turn.runs.map(\.outcome) == [.done, .denied, .malformed, .malformed])
        #expect(turn.runs[0].durationMs == 20)
        #expect(turn.runs.dropFirst().allSatisfy { $0.durationMs == nil })
        // Neither the server's name, the tool's, nor an argument.
        let reported = String(describing: turn.runs)
        for secret in ["Notes", "search", "add", "SECRET-QUERY", "bread"] {
            #expect(!reported.contains(secret), "\(secret)")
        }
    }

    // MARK: - The fixed words

    @Test(
        "The kinds are the built-in tools, the skill tools, the image tool and the video tool by their own names, and two more"
    )
    func kinds() {
        let media = [ImageTool.name, VideoTool.name]
        #expect(
            ToolRunKind.allCases.map(\.rawValue)
                == ToolKind.allCases.map(\.rawValue) + SkillTool.allCases.map(\.rawValue) + media + ["mcp", "unknown"]
        )
        for name in ToolKind.allCases.map(\.rawValue) + SkillTool.allCases.map(\.rawValue) + media {
            #expect(ToolRunKind(ToolCall(name: name)).rawValue == name)
        }
    }

    @Test("A result's outcome as the word a row has for it")
    func outcomes() {
        #expect(ToolOutcome.allCases.map { ToolRunOutcome($0) } == [.done, .error, .denied, .stopped])
        #expect(ToolRunOutcome.allCases.map(\.rawValue) == ["done", "error", "denied", "stopped", "malformed"])
    }
}
