import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// How long things took, as the transcript says it: a tool row's duration and the line that
/// sums up a tool turn. docs/spec/agent-tools.md, "In the chat".
@Suite("Tool timing in the transcript", .hangBackstop)
struct ToolTimingDisplayTests {
    private let locale = Locale(identifier: "en_US")

    private func response(generating milliseconds: Double?, calls: Int = 0) -> ChatMessage {
        ChatMessage(
            role: .assistant,
            content: "",
            metrics: milliseconds.map { GenerationMetrics(outputTokens: 40, generationMs: $0) },
            toolCalls: (0..<calls).map { ToolCall(id: "call-\($0)", name: "read_file") }
        )
    }

    private func result(_ milliseconds: Double?, denied: Bool = false) -> ChatMessage {
        ChatMessage(
            role: .tool,
            content: "",
            toolResult: ToolResult(
                callID: "call",
                toolName: "read_file",
                content: "x",
                isError: denied,
                wasDenied: denied,
                durationMs: milliseconds
            )
        )
    }

    // MARK: A span of time

    @Test("A span is compact and in at most two units")
    func span() {
        let formatter = StatsFormatter(locale: locale)
        let cases: [(Double, String)] = [
            (0, "0 ms"), (45, "45 ms"), (400, "0.4 s"), (9_949, "9.9 s"), (9_950, "10 s"), (12_000, "12 s"),
            (59_499, "59 s"), (59_500, "1 min"), (65_000, "1 min 5 s"), (3_599_000, "59 min 59 s"),
            (3_600_000, "1 h"), (8_040_000, "2 h 14 min"), (4_000_000_000, "1,111 h 6 min"),
        ]
        for (milliseconds, text) in cases {
            #expect(formatter.span(milliseconds: milliseconds) == text, "\(milliseconds)")
        }
        #expect(formatter.span(milliseconds: .nan) == "—")
        #expect(formatter.span(milliseconds: .infinity) == "—")
        #expect(formatter.span(milliseconds: -1) == "—")
        #expect(StatsFormatter(locale: Locale(identifier: "de_DE")).span(milliseconds: 400) == "0,4 s")
    }

    // MARK: The summary of a turn

    @Test("A tool turn is summed up: steps, tool calls, time generating, time in tools")
    func summary() throws {
        let turn = [
            response(generating: 20_000, calls: 2), result(4_000), result(2_500),
            response(generating: 10_000, calls: 3), result(5_000), result(nil, denied: true), result(500),
            response(generating: 6_000, calls: 1), result(nil),
            response(generating: 2_000),
        ]
        let summary = try #require(TurnSummary(turn: turn))
        #expect(summary.steps == 4)
        #expect(summary.toolCalls == 6)
        #expect(summary.generationMs == 38_000)
        #expect(summary.toolMs == 12_000)
        #expect(summary.line(locale: locale) == "4 steps · 6 tool calls · 38 s generating · 12 s in tools")
        // The user's message and a system prompt change nothing.
        let withOthers = [ChatMessage(role: .system, content: "Be brief."), ChatMessage(role: .user, content: "Go")]
        #expect(TurnSummary(turn: withOthers + turn) == summary)
    }

    @Test("One of each is written in the singular")
    func singular() throws {
        let summary = try #require(TurnSummary(turn: [response(generating: 400, calls: 1), result(45)]))
        #expect(summary.line(locale: locale) == "1 step · 1 tool call · 0.4 s generating · 45 ms in tools")
    }

    @Test("A turn with no tool call has no summary: its stats line is all there is to say")
    func noToolCalls() {
        #expect(TurnSummary(turn: [response(generating: 5_000)]) == nil)
        #expect(TurnSummary(turn: [ChatMessage]()) == nil)
        #expect(TurnSummary(turn: [ChatMessage(role: .user, content: "Hello")]) == nil)
    }

    @Test("When no call has a duration, the time in tools is left out, not shown as nothing")
    func noDurations() throws {
        // Every call was denied, or the turn was saved before calls were timed.
        let denied = try #require(TurnSummary(turn: [response(generating: 5_000, calls: 2), result(nil), result(nil)]))
        #expect(denied.toolMs == nil)
        #expect(denied.line(locale: locale) == "1 step · 2 tool calls · 5.0 s generating")
        // A response that was not measured adds a step and no time.
        let unmeasured = try #require(TurnSummary(turn: [response(generating: nil, calls: 1), result(0)]))
        #expect(unmeasured.line(locale: locale) == "1 step · 1 tool call · 0 ms generating · 0 ms in tools")
    }
}

/// The same, through a chat: the real tool loop and tool session, with the model scripted.
@MainActor
@Suite("Tool timing in a chat", .hangBackstop)
struct ToolTimingChatTests {
    private let locale = Locale(identifier: "en_US")

    private func lastResponse(_ chat: ChatViewModel) throws -> MessageViewModel {
        try #require(chat.messages.last { $0.role == .assistant })
    }

    @Test("A finished call's row says how long it took, the turn is summed up, and the call is recorded")
    func aTurnIsTimedAndRecorded() async throws {
        let fixture = try await ToolChat(
            [.calling(.write("notes.txt", "hello\n"), .read("notes.txt"), saying: "Writing."), .reply("Done.")],
            allowed: true
        )
        let chat = fixture.chat
        await fixture.run("Write a note")

        // Each row has its duration, which is the saved result's.
        #expect(fixture.rows.map(\.state) == [.finished(.succeeded), .finished(.succeeded)])
        let results = fixture.store.storedMessages.compactMap(\.toolResult)
        #expect(results.count == 2)
        for (row, result) in zip(fixture.rows, results) {
            let duration = try #require(result.durationMs)
            #expect(duration >= 0)
            #expect(row.durationText(locale: locale) == StatsFormatter(locale: locale).span(milliseconds: duration))
        }

        // The summary is under the turn's last response, and nowhere else.
        let last = try lastResponse(chat)
        let summary = try #require(chat.turnSummary(for: last))
        #expect(summary.hasPrefix("2 steps · 2 tool calls · "))
        #expect(summary.hasSuffix(" in tools"))
        #expect(summary.contains(" generating · "))
        #expect(chat.turnSummary(for: chat.messages[0]) == nil, "the user's message")
        #expect(chat.turnSummary(for: chat.messages[1]) == nil, "an earlier response of the turn")
        #expect(chat.turnSummary(for: chat.messages[2]) == nil, "a tool message has no row")

        // One row per call for the dashboard: the kind, how it ended, how long it ran.
        let runs = fixture.harness.recorder.toolRuns
        #expect(runs.map(\.run.kind) == [.writeFile, .readFile])
        #expect(runs.map(\.run.outcome) == [.done, .done])
        #expect(runs.map(\.run.durationMs) == results.map(\.durationMs))
        #expect(runs.allSatisfy { !$0.anonymous && $0.appVersion == "0.1-test" && $0.createdAt == Harness.now })
        #expect(Set(runs.map(\.id)).count == 2)
        #expect(chat.storageError == nil)

        // It honours the "show the stats line" setting, as the stats line does.
        fixture.harness.preferences.showStatsLine = false
        #expect(chat.turnSummary(for: last) == nil)
        #expect(chat.statsLine(for: last) == nil)
        fixture.harness.preferences.showStatsLine = true

        // A second turn has a summary of its own; the first keeps its own.
        await fixture.engine.enqueue(.calling(.list()))
        await fixture.engine.enqueue(.reply("One file."))
        await fixture.run("And what is there?")
        #expect(chat.turnSummary(for: last) == summary)
        let second = try #require(chat.turnSummary(for: try lastResponse(chat)))
        #expect(second.hasPrefix("2 steps · 1 tool call · "))
        #expect(fixture.harness.recorder.toolRuns.map(\.run.kind) == [.writeFile, .readFile, .listFiles])
    }

    @Test("While a turn is running it has no summary; a denied call adds no time in tools")
    func whileRunningAndAfterADenial() async throws {
        let fixture = try await ToolChat([.calling(.write("notes.txt", "hello\n")), .reply("Then I will not.")])
        let chat = fixture.chat
        await fixture.runUntilAsked()

        let asking = try lastResponse(chat)
        #expect(chat.turnSummary(for: asking) == nil)
        #expect(fixture.rows.first?.durationText() == nil)

        chat.answerPermission(.deny)
        await chat.generationTask?.value
        #expect(fixture.rows.first?.state == .finished(.denied))
        #expect(fixture.rows.first?.durationText() == nil, "nothing ran")
        #expect(chat.turnSummary(for: asking) == nil, "no longer the turn's last response")
        let summary = try #require(chat.turnSummary(for: try lastResponse(chat)))
        #expect(summary.hasPrefix("2 steps · 1 tool call · "))
        #expect(summary.hasSuffix(" generating"))
        #expect(fixture.harness.recorder.toolRuns.map(\.run) == [ToolRun(kind: .writeFile, outcome: .denied)])
    }

    @Test(
        "A turn that stopped, or reached the step limit, is summed up for what it did; Continue makes it one longer turn"
    )
    func stoppedAndContinued() async throws {
        let fixture = try await ToolChat(
            [
                .calling(.list(id: "list-1"), saying: "Looking."),
                .calling(.list(id: "list-2"), saying: "Looking again."),
                .reply("All done."),
            ]
        )
        fixture.harness.preferences.setStepLimit(1, for: .agent)
        let chat = fixture.chat
        await fixture.run("Look around")

        // The turn ended at the limit, on a tool result: the line is under its response.
        #expect(chat.turnNotice == .stepLimit(1))
        let first = try lastResponse(chat)
        #expect(try #require(chat.turnSummary(for: first)).hasPrefix("1 step · 1 tool call · "))

        chat.continueTurn()
        await chat.generationTask?.value
        let second = try lastResponse(chat)
        #expect(chat.turnSummary(for: first) == nil)
        #expect(try #require(chat.turnSummary(for: second)).hasPrefix("2 steps · 2 tool calls · "))

        // Stopped while a prompt waits: the calls have their rows, with no time.
        let stopped = try await ToolChat([.calling(.write("notes.txt", "hello\n"), .run("touch ran.txt"))])
        await stopped.runUntilAsked()
        stopped.chat.stop()
        await stopped.chat.generationTask?.value
        let line = try #require(stopped.chat.turnSummary(for: try lastResponse(stopped.chat)))
        #expect(line.hasPrefix("1 step · 2 tool calls · "))
        #expect(stopped.harness.recorder.toolRuns.map(\.run.outcome) == [.stopped, .stopped])
        #expect(stopped.harness.recorder.toolRuns.map(\.run.kind) == [.writeFile, .runCommand])
        #expect(stopped.harness.recorder.toolRuns.last?.run.durationMs == nil)
    }

    @Test("A malformed call and a call to a tool there is not are recorded as such, without what the model wrote")
    func malformedCalls() async throws {
        let bad = ToolCall(id: "bad", name: "read_file", arguments: ["file": "SECRET-ARGUMENT.txt"])
        let invented = ToolCall(id: "invented", name: "SECRET_TOOL_NAME")
        let fixture = try await ToolChat([.calling(bad, invented), .reply("Sorry.")])
        await fixture.run()

        let runs = fixture.harness.recorder.toolRuns
        #expect(
            runs.map(\.run) == [
                ToolRun(kind: .readFile, outcome: .malformed), ToolRun(kind: .unknown, outcome: .malformed),
            ]
        )
        let recorded = String(decoding: try JSONEncoder().encode(runs), as: UTF8.self)
        #expect(!recorded.contains("SECRET"))
        #expect(fixture.rows.map(\.statusLabel) == ["Error", "Error"])
        #expect(fixture.rows.allSatisfy { $0.durationText() == nil })
    }

    @Test("An anonymous tool chat records the same rows, flagged anonymous, and nothing else of its calls")
    func anonymous() async throws {
        let fixture = try await ToolChat(
            [.calling(.write("SECRET-FILE.txt", "SECRET-CONTENT\n")), .reply("SECRET-ANSWER")],
            mode: .anonymous,
            allowed: false
        )
        await fixture.runUntilAsked("SECRET-QUESTION")
        fixture.chat.answerPermission(.allowOnce)
        await fixture.chat.generationTask?.value

        let runs = fixture.harness.recorder.toolRuns
        #expect(runs.map(\.run.kind) == [.writeFile])
        #expect(runs.map(\.anonymous) == [true])
        #expect(runs.first?.run.durationMs != nil)
        // What the recorder was handed, all of it, as text: no name, no content, no folder.
        let recorder = fixture.harness.recorder
        let handed =
            String(decoding: try JSONEncoder().encode(runs), as: UTF8.self)
            + String(decoding: try JSONEncoder().encode(recorder.records), as: UTF8.self)
        for secret in ["SECRET", fixture.folder.path, fixture.chat.chat.id.uuidString] {
            #expect(!handed.contains(secret), "\(secret)")
        }
        #expect(recorder.records.allSatisfy { $0.anonymous && $0.metrics.toolsOffered > 0 })
        #expect(recorder.records.map(\.metrics.toolCalls) == [1, 0])
    }

    @Test("If a tool call's row cannot be saved the chat says so and the turn carries on")
    func recordingFails() async throws {
        let fixture = try await ToolChat([.calling(.list()), .reply("Done.")])
        fixture.harness.recorder.setFailingToolRuns(true)
        await fixture.run()

        #expect(fixture.chat.storageError == ChatViewModel.toolMetricsFailure)
        #expect(fixture.chat.messages.last?.content == "Done.")
        #expect(fixture.harness.recorder.toolRuns.isEmpty)
        #expect(fixture.harness.recorder.records.count == 2, "The responses' rows were saved")
        #expect(fixture.rows.first?.durationText() != nil, "The transcript has the duration all the same")
    }

    @Test("A saved chat that is reopened shows the same durations and the same summary")
    func reopened() async throws {
        let harness = Harness(models: [.tools, .primary])
        let call = ToolCall(id: "call-1", name: "run_command", arguments: ["command": "make test"])
        let old = ToolCall(id: "call-0", name: "read_file", arguments: ["path": "a.txt"])
        let messages = [
            // A turn saved before calls were timed: its result has no duration.
            ChatMessage(role: .user, content: "Read it"),
            ChatMessage(
                role: .assistant,
                content: "",
                metrics: GenerationMetrics(outputTokens: 20, generationMs: 3_000),
                toolCalls: [old]
            ),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "call-0", toolName: "read_file", content: "x")
            ),
            ChatMessage(
                role: .assistant,
                content: "Read.",
                metrics: GenerationMetrics(outputTokens: 9, generationMs: 500)
            ),
            // And one saved since.
            ChatMessage(role: .user, content: "Run the tests"),
            ChatMessage(
                role: .assistant,
                content: "Running.",
                metrics: GenerationMetrics(outputTokens: 30, generationMs: 30_000),
                toolCalls: [call]
            ),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "call-1", toolName: "run_command", content: "ok", durationMs: 65_000)
            ),
            ChatMessage(
                role: .assistant,
                content: "They pass.",
                metrics: GenerationMetrics(outputTokens: 12, generationMs: 8_000)
            ),
        ]
        let store = FakeChatStore(
            mode: .persisted,
            chat: Chat(sessionType: .agent, modelRef: ModelDescriptor.tools.ref),
            messages: messages,
            log: harness.log
        )
        let (chat, _) = await harness.makeChat(store: store, selecting: .tools)

        let rows = chat.messages.flatMap(\.toolCalls)
        #expect(rows.map(\.state) == [.finished(.succeeded), .finished(.succeeded)])
        #expect(rows.map { $0.durationText(locale: locale) } == [nil, "1 min 5 s"])
        #expect(chat.turnSummary(for: chat.messages[3]) == "2 steps · 1 tool call · 3.5 s generating")
        #expect(
            chat.turnSummary(for: chat.messages[7])
                == "2 steps · 1 tool call · 38 s generating · 1 min 5 s in tools"
        )
        // Nothing is recorded for a chat that is only read.
        #expect(harness.recorder.toolRuns.isEmpty)

        // A transcript that begins with a response, with no message of the user's before
        // it, is one turn from its start.
        let headless = FakeChatStore(
            mode: .persisted,
            chat: Chat(sessionType: .agent, modelRef: ModelDescriptor.tools.ref),
            messages: Array(messages[5...]),
            log: harness.log
        )
        let (later, _) = await harness.makeChat(store: headless, selecting: .tools)
        #expect(
            later.turnSummary(for: later.messages[2])
                == "2 steps · 1 tool call · 38 s generating · 1 min 5 s in tools"
        )
    }

    @Test("A plain chat has no summary line")
    func plainChat() async throws {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .text("Hi."))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        let reply = try #require(chat.messages.last)
        #expect(chat.statsLine(for: reply) != nil)
        #expect(chat.turnSummary(for: reply) == nil)
        #expect(harness.recorder.toolRuns.isEmpty)
    }
}
