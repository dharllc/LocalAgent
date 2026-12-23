import AppCore
import Foundation
import Testing

@testable import Inference

/// The MLX-free logic behind `MLXEngine`: what a request means for the prompt cache, how
/// settings map to the library's parameters, and how tokens are accounted for.
@Suite struct PromptHistoryTests {
    func turn(_ role: MessageRole, _ content: String) -> PromptTurn {
        PromptTurn(role: role, content: content)
    }

    @Test func liftsTheSystemPromptOutOfTheTurns() {
        let (system, turns) = PromptHistory.normalize([
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "Hi"),
            ChatMessage(role: .assistant, content: "Hello", thinking: "a greeting"),
            ChatMessage(role: .system, content: "  "),
            ChatMessage(role: .system, content: "Be kind."),
        ])

        #expect(system == "Be brief.\n\nBe kind.")
        // Thinking is never sent back to the model.
        #expect(turns == [turn(.user, "Hi"), turn(.assistant, "Hello")])
    }

    // MARK: Tool calls

    static let read = ToolCall(id: "call-1", name: "read_file", arguments: ["path": "a.txt"])
    static let list = ToolCall(id: "call-2", name: "list_files")

    func result(of call: ToolCall, _ content: String) -> ChatMessage {
        ChatMessage(
            role: .tool,
            content: content,
            toolResult: ToolResult(callID: call.id, toolName: call.name, content: content)
        )
    }

    func answer(to call: ToolCall, _ content: String) -> PromptTurn {
        PromptTurn(role: .tool, content: content, toolCallID: call.id, toolName: call.name)
    }

    @Test func toolCallsAndTheirResultsAreSentInPairs() {
        let (_, turns) = PromptHistory.normalize([
            ChatMessage(role: .user, content: "What is in a.txt?"),
            // No text at all: the response was only the calls.
            ChatMessage(role: .assistant, content: "", toolCalls: [Self.read, Self.list]),
            // Results in the other order: they are sent in the order of the calls.
            result(of: Self.list, "a.txt"),
            result(of: Self.read, "1\thello"),
            ChatMessage(role: .assistant, content: "It says hello."),
        ])

        #expect(
            turns == [
                turn(.user, "What is in a.txt?"),
                PromptTurn(role: .assistant, content: "", toolCalls: [Self.read, Self.list]),
                answer(to: Self.read, "1\thello"),
                answer(to: Self.list, "a.txt"),
                turn(.assistant, "It says hello."),
            ]
        )
    }

    @Test func aResultIsTakenFromTheToolResultNotTheMessageText() {
        var message = result(of: Self.read, "1\thello")
        message.content = "shown in the transcript"
        let (_, turns) = PromptHistory.normalize([
            ChatMessage(role: .user, content: "Read it"),
            ChatMessage(role: .assistant, content: "Reading.", toolCalls: [Self.read]),
            message,
        ])

        #expect(turns.last == answer(to: Self.read, "1\thello"))
    }

    @Test func aCallWithNoResultAndAResultWithNoCallAreLeftOut() {
        // The app quit while the second call was running; a stray result follows a reply.
        let (_, turns) = PromptHistory.normalize([
            ChatMessage(role: .user, content: "Look around"),
            ChatMessage(role: .assistant, content: "Looking.", toolCalls: [Self.read, Self.list]),
            result(of: Self.read, "1\thello"),
            // Says it is a tool message but carries no result.
            ChatMessage(role: .tool, content: "orphan"),
            ChatMessage(role: .user, content: "And?"),
            ChatMessage(role: .assistant, content: "Nothing more."),
            result(of: Self.list, "a.txt"),
        ])

        #expect(
            turns == [
                turn(.user, "Look around"),
                PromptTurn(role: .assistant, content: "Looking.", toolCalls: [Self.read]),
                answer(to: Self.read, "1\thello"),
                turn(.user, "And?"),
                turn(.assistant, "Nothing more."),
            ]
        )
    }

    @Test func anAssistantMessageLeftWithNothingIsDroppedAndItsNeighboursJoined() {
        let (_, turns) = PromptHistory.normalize([
            ChatMessage(role: .user, content: "First"),
            // Only calls, and none was answered: nothing is left of it.
            ChatMessage(role: .assistant, content: " ", toolCalls: [Self.read]),
            ChatMessage(role: .user, content: "Second"),
            // Text with an unanswered call, then calls with no text of their own.
            ChatMessage(role: .assistant, content: "Let me see.", toolCalls: [Self.list]),
            ChatMessage(role: .assistant, content: "", toolCalls: [Self.read]),
            result(of: Self.read, "1\thello"),
        ])

        #expect(
            turns == [
                turn(.user, "First\n\nSecond"),
                PromptTurn(role: .assistant, content: "Let me see.", toolCalls: [Self.read]),
                answer(to: Self.read, "1\thello"),
            ]
        )
    }

    @Test func toolResultsExtendWhatTheCacheHolds() {
        let held = [turn(.user, "Read it"), PromptTurn(role: .assistant, content: "", toolCalls: [Self.read])]
        let results = [answer(to: Self.read, "1\thello")]

        #expect(PromptHistory.plan(held: held, incoming: held + results) == .extend(pending: results))
        // The session's own transcript is what gets counted, with the results after it.
        let transcript = [
            turn(.user, "Read it"),
            PromptTurn(role: .assistant, content: "<think>read</think>", toolCalls: [Self.read]),
        ]
        #expect(
            PromptHistory.renderedTurns(held: held, transcript: transcript, incoming: held + results)
                == transcript + results
        )
    }

    @Test func aCallIsTheSameCallHoweverItsNumbersWereStored() {
        let asked = ToolCall(id: "c", name: "read_file", arguments: ["path": "a.txt", "start_line": .double(2)])
        let stored = ToolCall(id: "c", name: "read_file", arguments: ["path": "a.txt", "start_line": .int(2)])
        let held = [turn(.user, "Read it"), PromptTurn(role: .assistant, content: "", toolCalls: [asked])]
        let incoming = [
            turn(.user, "Read it"),
            PromptTurn(role: .assistant, content: "", toolCalls: [stored]),
            answer(to: stored, "2\tworld"),
        ]

        #expect(PromptHistory.plan(held: held, incoming: incoming) == .extend(pending: [incoming[2]]))
    }

    @Test func aChangedCallOrResultRebuilds() {
        let held = [
            turn(.user, "Read it"),
            PromptTurn(role: .assistant, content: "", toolCalls: [Self.read]),
            answer(to: Self.read, "1\thello"),
            turn(.assistant, "It says hello."),
        ]
        let next = turn(.user, "More")
        func replacing(_ index: Int, with turn: PromptTurn) -> [PromptTurn] {
            var turns = held + [next]
            turns[index] = turn
            return turns
        }
        var otherArguments = Self.read
        otherArguments.arguments = ["path": "b.txt"]
        var otherID = Self.read
        otherID.id = "call-9"
        let cases: [[PromptTurn]] = [
            // The reply no longer has its call, has another, or has the same one renamed.
            replacing(1, with: turn(.assistant, "")),
            replacing(1, with: PromptTurn(role: .assistant, content: "", toolCalls: [otherArguments])),
            replacing(1, with: PromptTurn(role: .assistant, content: "", toolCalls: [otherID])),
            replacing(1, with: PromptTurn(role: .assistant, content: "", toolCalls: [Self.read, Self.list])),
            // The result changed, answers another call, or came from another tool.
            replacing(2, with: answer(to: Self.read, "1\tgoodbye")),
            replacing(2, with: answer(to: otherID, "1\thello")),
            replacing(2, with: PromptTurn(role: .tool, content: "1\thello", toolCallID: "call-1", toolName: "search")),
        ]
        for incoming in cases {
            #expect(PromptHistory.plan(held: held, incoming: incoming) == .rebuild(all: incoming))
        }
        #expect(PromptHistory.plan(held: held, incoming: held + [next]) == .extend(pending: [next]))
    }

    @Test func aConversationWithNoSystemPromptHasNone() {
        let (system, turns) = PromptHistory.normalize([ChatMessage(role: .user, content: "Hi")])
        #expect(system == nil)
        #expect(turns == [turn(.user, "Hi")])
    }

    @Test func dropsEmptyAssistantMessagesAndJoinsWhatIsLeftAdjacent() {
        // A response cancelled before its answer began, then a second question.
        let (_, turns) = PromptHistory.normalize([
            ChatMessage(role: .user, content: "First"),
            ChatMessage(role: .assistant, content: " \n", thinking: "half a thought", status: .cancelled),
            ChatMessage(role: .user, content: "Second"),
            ChatMessage(role: .assistant, content: "Partial", status: .interrupted),
            ChatMessage(role: .assistant, content: "Again"),
        ])

        #expect(turns == [turn(.user, "First\n\nSecond"), turn(.assistant, "Partial\n\nAgain")])
    }

    @Test func aFollowUpExtendsWhatTheCacheHolds() {
        let held = [turn(.user, "Hi"), turn(.assistant, "Hello")]
        let incoming = [turn(.user, "Hi"), turn(.assistant, "\nHello "), turn(.user, "More")]

        // The app hands a reply back as the text it was shown; edge whitespace may differ.
        #expect(PromptHistory.plan(held: held, incoming: incoming) == .extend(pending: [turn(.user, "More")]))
    }

    @Test func anythingElseRebuildsFromTheWholeHistory() {
        let held = [turn(.user, "Hi"), turn(.assistant, "Hello")]
        let cases: [[PromptTurn]] = [
            // Regenerate: the history ends before the reply the cache holds.
            [turn(.user, "Hi")],
            // Nothing new to answer.
            held,
            // Edit and resend.
            [turn(.user, "Hi!"), turn(.assistant, "Hello"), turn(.user, "More")],
            // The reply is not the one the cache holds (another model wrote it).
            [turn(.user, "Hi"), turn(.assistant, "Howdy"), turn(.user, "More")],
            // Same text, different speaker.
            [turn(.user, "Hi"), turn(.user, "Hello"), turn(.user, "More")],
        ]
        for incoming in cases {
            #expect(PromptHistory.plan(held: held, incoming: incoming) == .rebuild(all: incoming))
        }
        // User text is compared exactly: whitespace there is the user's.
        let spaced = [turn(.user, "Hi "), turn(.assistant, "Hello"), turn(.user, "More")]
        #expect(PromptHistory.plan(held: held, incoming: spaced) == .rebuild(all: spaced))
        // An empty cache has nothing to extend.
        #expect(PromptHistory.plan(held: [], incoming: held) == .rebuild(all: held))
    }
}

@Suite struct SamplingPlanTests {
    @Test func theAppDefaultsLeaveEverythingOptionalOff() {
        let plan = SamplingPlan(settings: .appDefaults, modelContextLength: 4096)

        #expect(plan.temperature == 0.7)
        #expect(plan.topP == 0.95)
        #expect(plan.topK == 0)
        #expect(plan.repetitionPenalty == nil)
        #expect(plan.maxTokens == nil)
        #expect(plan.maxKVSize == nil)
        #expect(plan.seed == nil)
    }

    @Test func settingsAreCarriedAcross() {
        let settings = GenerationSettings(
            temperature: 0,
            topP: 0.5,
            topK: 40,
            repetitionPenalty: 1.1,
            maxTokens: 256,
            contextWindow: 2048,
            seed: 7
        )
        let plan = SamplingPlan(settings: settings, modelContextLength: 4096)

        #expect(plan.temperature == 0)
        #expect(plan.topP == 0.5)
        #expect(plan.topK == 40)
        #expect(plan.repetitionPenalty == 1.1)
        #expect(plan.maxTokens == 256)
        #expect(plan.maxKVSize == 2048)
        #expect(plan.seed == 7)
    }

    @Test func valuesThatMeanOffAreNormalized() {
        let settings = GenerationSettings(temperature: -1, topP: 1, topK: -5, repetitionPenalty: 1, maxTokens: 0)
        let plan = SamplingPlan(settings: settings, modelContextLength: nil)

        #expect(plan.temperature == 0)
        #expect(plan.topP == 1)
        #expect(plan.topK == 0)
        #expect(plan.repetitionPenalty == nil)
        #expect(plan.maxTokens == nil)
        #expect(SamplingPlan(settings: GenerationSettings(topP: 0), modelContextLength: nil).topP == 1)
        #expect(
            SamplingPlan(settings: GenerationSettings(repetitionPenalty: 0), modelContextLength: nil).repetitionPenalty
                == nil
        )
    }

    @Test func theContextWindowOnlyLimitsTheCacheWhenItWasLowered() {
        func limit(_ window: Int?, model: Int?) -> Int? {
            SamplingPlan(settings: GenerationSettings(contextWindow: window), modelContextLength: model).maxKVSize
        }
        #expect(limit(2048, model: 4096) == 2048)
        // Restating, or exceeding, the model's own maximum is not a limit.
        #expect(limit(4096, model: 4096) == nil)
        #expect(limit(8192, model: 4096) == nil)
        #expect(limit(0, model: 4096) == nil)
        // With no stated maximum, any explicit window is a limit.
        #expect(limit(2048, model: nil) == 2048)
    }

    @Test func theSummaryAddsCachedAndProcessedPromptTokens() {
        func summary(hitTokenLimit: Bool, cancelled: Bool) -> EngineSummary {
            EngineSummary(
                processedPromptTokens: 12,
                cachedPromptTokens: 30,
                generatedTokens: 5,
                promptSeconds: 0.25,
                generationSeconds: 0.5,
                hitTokenLimit: hitTokenLimit,
                cancelled: cancelled
            )
        }
        let ended = summary(hitTokenLimit: false, cancelled: false)
        #expect(ended.promptTokens == 42)
        #expect(ended.promptTokensCached == 30)
        #expect(ended.outputTokens == 5)
        #expect(ended.promptSeconds == 0.25)
        #expect(ended.generationSeconds == 0.5)
        #expect(ended.stopReason == .end)
        #expect(summary(hitTokenLimit: true, cancelled: false).stopReason == .maxTokens)
        #expect(summary(hitTokenLimit: false, cancelled: true).stopReason == .cancelled)
    }
}

@Suite struct GenerationMeterTests {
    @Test func ratesAreNilRatherThanInfiniteWhenNoTimeHasPassed() {
        #expect(GenerationMeter.rate(10, per: 0) == nil)
        #expect(GenerationMeter.rate(10, per: -1) == nil)
        #expect(GenerationMeter.rate(10, per: 2) == 5)
        #expect(GenerationMeter.rate(0, per: 2) == 0)
    }

    @Test func aSingleChunkHasNoGenerationRate() {
        var meter = GenerationMeter(startedAt: .seconds(1), loadMs: nil, contextWindow: nil)
        _ = meter.recordChunk(tokens: 5, at: .seconds(3))
        let metrics = meter.metrics(stopReason: .end, peakMemoryBytes: nil)

        #expect(metrics.outputTokens == 5)
        #expect(isClose(metrics.ttftMs, 2_000))
        #expect(metrics.generationMs == 0)
        #expect(metrics.generationTPS == nil)
    }

    @Test func malformedCountsCannotCorruptTheMetrics() {
        var meter = GenerationMeter(startedAt: .zero, loadMs: nil, contextWindow: nil)
        _ = meter.recordChunk(tokens: 3, at: .seconds(1))
        _ = meter.recordChunk(tokens: -7, at: .seconds(2))
        // More cached than total, and no prompt time.
        meter.recordSummary(
            EngineSummary(
                promptTokens: 5,
                promptTokensCached: 9,
                outputTokens: 3,
                promptSeconds: 0,
                generationSeconds: 0,
                stopReason: .end
            )
        )
        let metrics = meter.metrics(stopReason: .end, peakMemoryBytes: nil)

        #expect(metrics.outputTokens == 3)
        #expect(metrics.promptTPS == nil)
        #expect(isClose(metrics.promptMs, 0))
        #expect(meter.engineStopReason == .end)
    }

    @Test func aFullyCachedPromptHasARateOfZero() {
        var meter = GenerationMeter(startedAt: .zero, loadMs: nil, contextWindow: nil)
        meter.recordSummary(
            EngineSummary(
                promptTokens: 9,
                promptTokensCached: 9,
                outputTokens: 0,
                promptSeconds: 0.5,
                generationSeconds: 0,
                stopReason: .end
            )
        )
        #expect(meter.metrics(stopReason: .end, peakMemoryBytes: nil).promptTPS == 0)
    }
}

@Suite struct EngineVersionTests {
    /// The version string stored with every response must be the version actually resolved.
    @Test func matchesTheResolvedPackageVersion() throws {
        struct Resolved: Decodable {
            struct Pin: Decodable {
                struct State: Decodable { var version: String? }
                var identity: String
                var state: State
            }
            var pins: [Pin]
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "Package.resolved"))
        let resolved = try JSONDecoder().decode(Resolved.self, from: data)
        let pin = try #require(resolved.pins.first { $0.identity == "mlx-swift-lm" })
        let version = try #require(pin.state.version)

        #expect(MLXSupport.engineVersion == "mlx-swift-lm \(version)")
        #expect(MLXEngine().engineVersion == MLXSupport.engineVersion)
    }

    /// Asks the library's own registry. Needs no model and no GPU.
    @Test func knowsWhichArchitecturesTheLibraryImplements() async {
        #expect(await MLXSupport.isArchitectureSupported("llama"))
        #expect(await MLXSupport.isArchitectureSupported("qwen3"))
        #expect(await MLXSupport.isArchitectureSupported("not-a-real-architecture") == false)
        #expect(await MLXSupport.isArchitectureSupported("") == false)
    }
}
