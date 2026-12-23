import AppCore
import Foundation
import Synchronization
import Testing

@testable import Inference

/// A message whose text is `words` words long. The scripted engine, and the counters in
/// these tests, count one token per word, so this is a message of `words` tokens.
func message(_ role: MessageRole, words: Int, _ word: String = "w") -> ChatMessage {
    ChatMessage(role: role, content: Array(repeating: word, count: words).joined(separator: " "))
}

func wordCount(_ messages: [ChatMessage]) -> Int {
    messages.reduce(0) { $0 + $1.content.split(separator: " ").count }
}

@Suite struct ContextBudgetTests {
    func budget(maxTokens: Int? = nil, window: Int? = nil, model: Int? = nil) -> ContextBudget? {
        ContextBudget(
            settings: GenerationSettings(maxTokens: maxTokens, contextWindow: window),
            modelContextLength: model
        )
    }

    @Test func theWindowIsTheModelsMaximumUnlessTheSettingIsLower() {
        #expect(budget(model: 4096)?.window == 4096)
        #expect(budget(window: 2048, model: 4096)?.window == 2048)
        // The setting can lower the window, not raise it past what the model states.
        #expect(budget(window: 8192, model: 4096)?.window == 4096)
        #expect(budget(window: 2048)?.window == 2048)
        // Values that state nothing are ignored.
        #expect(budget(window: 0, model: 4096)?.window == 4096)
        #expect(budget(window: 2048, model: -1)?.window == 2048)
    }

    @Test func withNoStatedWindowThereIsNoBudget() {
        #expect(budget() == nil)
        #expect(budget(window: 0, model: 0) == nil)
        #expect(budget(maxTokens: 512) == nil)
    }

    @Test func theReserveIsAThousandTokensOrAQuarterOfASmallWindow() {
        #expect(budget(model: 65_536)?.responseReserve == 1024)
        #expect(budget(model: 4096)?.responseReserve == 1024)
        #expect(budget(model: 2048)?.responseReserve == 512)
        #expect(budget(model: 512)?.responseReserve == 128)
        // Never nothing, however small the window.
        #expect(budget(model: 3)?.responseReserve == 1)
    }

    @Test func aResponseLimitInTheSettingsIsTheReserveUpToAQuarterOfTheWindow() {
        #expect(budget(maxTokens: 256, model: 8192)?.responseReserve == 256)
        #expect(budget(maxTokens: 2048, model: 8192)?.responseReserve == 2048)
        #expect(budget(maxTokens: 100_000, model: 8192)?.responseReserve == 2048)
        // Zero or less means no limit, as it does everywhere else.
        #expect(budget(maxTokens: 0, model: 8192)?.responseReserve == 1024)
        #expect(budget(maxTokens: -5, model: 8192)?.responseReserve == 1024)
    }

    @Test func thePromptGetsTheRestAndATrimAimsForHalfOfIt() throws {
        let budget = try #require(budget(model: 4096))
        #expect(budget.promptLimit == 3072)
        #expect(budget.trimTarget == 1536)

        let small = try #require(self.budget(maxTokens: 40, window: 768, model: 65_536))
        #expect(small.promptLimit == 728)
        #expect(small.trimTarget == 364)
    }

    @Test func aResponseIsBoundedByWhatTheWindowHasLeft() throws {
        // No limit in the settings: the response may run to the end of the window.
        let unlimited = try #require(budget(model: 4096))
        #expect(unlimited.responseLimit(afterPromptTokens: 100) == 3996)
        #expect(unlimited.responseLimit(afterPromptTokens: 3072) == 1024)

        // A limit in the settings holds while there is room for it.
        let limited = try #require(budget(maxTokens: 500, model: 4096))
        #expect(limited.responseLimit(afterPromptTokens: 100) == 500)
        #expect(limited.responseLimit(afterPromptTokens: 3596) == 500)
        #expect(limited.responseLimit(afterPromptTokens: 3800) == 296)

        // Never zero or less, which the engine would read as "no limit".
        #expect(unlimited.responseLimit(afterPromptTokens: 4096) == 1)
        #expect(unlimited.responseLimit(afterPromptTokens: 9000) == 1)
    }
}

@Suite struct ContextTrimmerTests {
    /// Counts one token per word, and remembers what it was asked to count.
    final class Counter: Sendable {
        private let asked = Mutex<[[ChatMessage]]>([])

        var calls: [[ChatMessage]] { asked.withLock { $0 } }

        func count(_ messages: [ChatMessage]) -> Int {
            asked.withLock { $0.append(messages) }
            return wordCount(messages)
        }
    }

    /// A window of 400: 100 kept for the response, 300 for the prompt, 150 after a trim.
    let budget = ContextBudget(settings: GenerationSettings(contextWindow: 400), modelContextLength: nil)!

    /// A system prompt of 10 tokens and `count` exchanges of `size` tokens each, half in
    /// the question and half in the answer, ending with a question still to be answered.
    func conversation(exchanges count: Int, size: Int = 40, last: Int = 20) -> [ChatMessage] {
        var messages = [message(.system, words: 10)]
        for _ in 0..<count {
            messages.append(message(.user, words: size / 2))
            messages.append(message(.assistant, words: size / 2))
        }
        messages.append(message(.user, words: last))
        return messages
    }

    func fit(_ messages: [ChatMessage], counter: Counter = Counter()) async throws -> ContextTrimmer.Fitted {
        try await ContextTrimmer.fit(messages, within: budget) { counter.count($0) }
    }

    @Test func aConversationThatFitsIsSentWholeAfterOneCount() async throws {
        // 10 + 6 × 40 + 20 = 270 tokens, against room for 300.
        let messages = conversation(exchanges: 6)
        let counter = Counter()

        let fitted = try await fit(messages, counter: counter)

        #expect(fitted == ContextTrimmer.Fitted(messages: messages, promptTokens: 270, firstIncludedMessageID: nil))
        #expect(counter.calls == [messages])
    }

    @Test func exactlyAtTheLimitStillFits() async throws {
        let messages = conversation(exchanges: 6, last: 50)
        #expect(wordCount(messages) == 300)

        let fitted = try await fit(messages)

        #expect(fitted.firstIncludedMessageID == nil)
        #expect(fitted.messages == messages)
    }

    @Test func anOverflowDropsTheOldestExchangesDownToHalfTheRoom() async throws {
        // 10 + 8 × 40 + 20 = 350 tokens: over 300. Keeping the system prompt, the last
        // three exchanges and the question is 10 + 120 + 20 = 150, the target exactly.
        let messages = conversation(exchanges: 8)

        let fitted = try await fit(messages)

        #expect(fitted.promptTokens == 150)
        #expect(fitted.messages == [messages[0]] + messages[11...])
        // The first message still sent is a question, with its answer right behind it.
        #expect(fitted.firstIncludedMessageID == messages[11].id)
        #expect(
            fitted.messages.map(\.role) == [.system, .user, .assistant, .user, .assistant, .user, .assistant, .user]
        )
    }

    @Test func theSystemPromptAndTheLatestQuestionAreAlwaysKept() async throws {
        let messages = conversation(exchanges: 30)

        let fitted = try await fit(messages)

        #expect(fitted.messages.first == messages.first)
        #expect(fitted.messages.last == messages.last)
        #expect(fitted.promptTokens <= budget.trimTarget)
        #expect(fitted.promptTokens == wordCount(fitted.messages))
        // One more exchange would have gone over the target: nothing extra was dropped.
        #expect(fitted.promptTokens + 40 > budget.trimTarget)
    }

    @Test func aQuestionAndItsAnswerAreNeverSeparated() async throws {
        // Exchanges with tool results in them, and of uneven sizes.
        var messages: [ChatMessage] = []
        for index in 0..<12 {
            messages.append(message(.user, words: 5 + index))
            messages.append(message(.assistant, words: 3))
            messages.append(message(.tool, words: 9))
            messages.append(message(.assistant, words: 10))
        }
        messages.append(message(.user, words: 6))

        let fitted = try await fit(messages)

        let first = try #require(fitted.messages.first)
        #expect(first.role == .user)
        #expect(fitted.firstIncludedMessageID == first.id)
        // What is kept is a suffix of the conversation, cut at a question.
        #expect(Array(messages.suffix(fitted.messages.count)) == fitted.messages)
        #expect(fitted.promptTokens <= budget.trimTarget)
    }

    @Test func whenTheTargetIsOutOfReachAsMuchAsFitsIsKept() async throws {
        // The question alone is 200 tokens: more than the target of 150, less than the room
        // of 300. Two earlier exchanges still fit beside it (10 + 80 + 200 = 290).
        let messages = conversation(exchanges: 8, last: 200)

        let fitted = try await fit(messages)

        #expect(fitted.promptTokens == 290)
        #expect(fitted.messages == [messages[0]] + messages[13...])
        #expect(fitted.firstIncludedMessageID == messages[13].id)
    }

    @Test func whenNothingElseFitsOnlyTheLatestQuestionIsKept() async throws {
        let messages = conversation(exchanges: 8, last: 280)

        let fitted = try await fit(messages)

        #expect(fitted.messages == [messages[0], messages[17]])
        #expect(fitted.promptTokens == 290)
        #expect(fitted.firstIncludedMessageID == messages[17].id)
    }

    @Test func aQuestionTooLongOnItsOwnFailsInsteadOfBeingSent() async {
        let messages = conversation(exchanges: 8, last: 400)

        // The error gives the least that could be sent, and the room there is for it.
        await #expect(throws: InferenceError.promptTooLong(promptTokens: 410, limit: 300)) {
            _ = try await fit(messages)
        }
    }

    @Test func aFirstMessageTooLongOnItsOwnFailsToo() async {
        let counter = Counter()
        let messages = [message(.system, words: 10), message(.user, words: 500)]

        await #expect(throws: InferenceError.promptTooLong(promptTokens: 510, limit: 300)) {
            _ = try await fit(messages, counter: counter)
        }
        // There was nothing to try dropping.
        #expect(counter.calls.count == 1)
    }

    @Test func aLongConversationIsFittedInAHandfulOfCounts() async throws {
        let messages = conversation(exchanges: 500)
        let counter = Counter()

        let fitted = try await fit(messages, counter: counter)

        #expect(fitted.promptTokens == 150)
        // The whole conversation, the least that could be sent, then a binary search.
        #expect(counter.calls.count <= 2 + 9)
        #expect(counter.calls.first == messages)
    }

    @Test func aCountingFailureIsPassedOn() async {
        await #expect(throws: Boom.self) {
            _ = try await ContextTrimmer.fit(conversation(exchanges: 2), within: budget) { _ in throw Boom() }
        }
    }

    @Test func exchangesStartAtEachUserMessage() {
        let system = message(.system, words: 1)
        let greeting = message(.assistant, words: 1)
        let first = message(.user, words: 1)
        let call = message(.assistant, words: 1)
        let result = message(.tool, words: 1)
        let answer = message(.assistant, words: 1)
        let second = message(.user, words: 1)
        let third = message(.user, words: 1)

        let exchanges = ContextTrimmer.exchanges(in: [system, greeting, first, call, result, answer, second, third])

        // A message before the first question is an exchange of its own; system prompts
        // belong to none.
        #expect(exchanges == [[greeting], [first, call, result, answer], [second], [third]])
        #expect(ContextTrimmer.exchanges(in: [system]).isEmpty)
        #expect(ContextTrimmer.exchanges(in: []).isEmpty)
    }

    /// A turn of a tool session: a question, a response that calls a tool, the result, and
    /// the answer. 40 tokens, like the exchanges above.
    func toolTurn(_ number: Int) -> [ChatMessage] {
        let call = ToolCall(id: "call-\(number)", name: "read_file", arguments: ["path": "a.txt"])
        var calling = message(.assistant, words: 10)
        calling.toolCalls = [call]
        var result = message(.tool, words: 10)
        result.toolResult = ToolResult(callID: call.id, toolName: call.name, content: result.content)
        return [message(.user, words: 10), calling, result, message(.assistant, words: 10)]
    }

    @Test func aToolCallAndItsResultAreNeverSeparated() async throws {
        // Every length of conversation from one that fits to one far too long.
        for turns in 1...30 {
            let messages =
                [message(.system, words: 10)] + (1...turns).flatMap(toolTurn) + [message(.user, words: 20)]

            let fitted = try await fit(messages)

            // What is sent begins at a question, and holds whole turns only: every call is
            // followed by its result, and every result follows its call.
            let kept = Array(fitted.messages.dropFirst())
            #expect(kept.first?.role == .user)
            #expect(kept.count % 4 == 1)
            for (index, message) in kept.enumerated() {
                for call in message.toolCalls {
                    #expect(kept[index + 1].toolResult?.callID == call.id)
                }
                if let result = message.toolResult {
                    #expect(kept[index - 1].toolCalls.map(\.id) == [result.callID])
                }
            }
            #expect(fitted.promptTokens <= budget.promptLimit)
            #expect(fitted.messages.last == messages.last)
        }
    }
}

@Suite struct ContextFootprintTests {
    let model = Fixture.model().ref
    let allowance = ContextFootprint.templateAllowance

    let question = ChatMessage(role: .user, content: "What is MLX?")
    let reply = "An array framework."

    var footprint: ContextFootprint {
        ContextFootprint(model: model, messages: [question], reply: reply, promptTokens: 40, outputTokens: 10)
    }

    @Test func theNextPromptIsAtMostTheLastOnePlusTheNewMessagesBytes() {
        let followUp = ChatMessage(role: .user, content: "Who makes it? 🙂")
        let messages = [question, ChatMessage(role: .assistant, content: reply), followUp]

        let bound = footprint.upperBound(for: messages, model: model)

        // 50 tokens were in the context; the reply is among them. The new message can add
        // no more tokens than it has bytes, plus what the template wraps around it.
        #expect(followUp.content.utf8.count == 18)
        #expect(bound == 50 + allowance + 18 + allowance)
    }

    @Test func regeneratingNeedsNoMoreThanWhatWasThere() {
        #expect(footprint.upperBound(for: [question], model: model) == 50 + allowance)
    }

    @Test func aReplyThatIsNotTheOneStreamedIsCountedByItsBytes() {
        let edited = ChatMessage(role: .assistant, content: "Something else entirely.")
        let followUp = ChatMessage(role: .user, content: "Go on")

        let bound = footprint.upperBound(for: [question, edited, followUp], model: model)

        #expect(bound == 50 + allowance + edited.content.utf8.count + allowance + 5 + allowance)
    }

    @Test func severalNewMessagesAllCount() {
        let messages = [
            question,
            ChatMessage(role: .assistant, content: reply),
            ChatMessage(role: .user, content: "abc"),
            ChatMessage(role: .assistant, content: ""),
            ChatMessage(role: .user, content: "defgh"),
        ]

        #expect(footprint.upperBound(for: messages, model: model) == 50 + allowance + 3 + 0 + 5 + 3 * allowance)
    }

    @Test func nothingCanBeSaidAboutADifferentConversationOrModel() {
        let other = Fixture.model("org/other").ref
        let followUp = ChatMessage(role: .user, content: "More")
        let continued = [question, ChatMessage(role: .assistant, content: reply), followUp]

        // Another model counts tokens differently.
        #expect(footprint.upperBound(for: continued, model: other) == nil)
        // The question was edited.
        let edited = [ChatMessage(role: .user, content: "What is MLX exactly?")] + continued.dropFirst()
        #expect(footprint.upperBound(for: edited, model: model) == nil)
        // Same text, different speaker.
        #expect(
            footprint.upperBound(for: [ChatMessage(role: .assistant, content: question.content)], model: model) == nil
        )
        // Fewer messages than were answered.
        #expect(footprint.upperBound(for: [], model: model) == nil)
        // A system prompt was added in front.
        #expect(
            footprint.upperBound(for: [ChatMessage(role: .system, content: "Be brief.")] + continued, model: model)
                == nil
        )
    }

    /// Messages are compared by what they say, not by their ids.
    @Test func theSameTextUnderNewIDsStillMatches() {
        let copy = ChatMessage(role: .user, content: question.content)
        #expect(footprint.upperBound(for: [copy], model: model) == 50 + allowance)
    }

    // MARK: Tools

    static let tools = [
        ToolSpec(name: "read_file", description: "Read a file.", parameters: ["type": "object"]),
        ToolSpec(name: "list_files", description: "List a folder.", parameters: ["type": "object"]),
    ]
    static let read = ToolCall(id: "call-1", name: "read_file", arguments: ["path": "a.txt"])

    /// A step of a tool session: the question was answered with a call to `read_file`.
    var toolFootprint: ContextFootprint {
        ContextFootprint(
            model: model,
            tools: Self.tools,
            messages: [question],
            reply: "",
            replyToolCalls: [Self.read],
            promptTokens: 300,
            outputTokens: 20
        )
    }

    func result(of call: ToolCall, _ content: String) -> ChatMessage {
        ChatMessage(
            role: .tool,
            content: "shown",
            toolResult: ToolResult(callID: call.id, toolName: call.name, content: content)
        )
    }

    @Test func aToolResultAddsItsBytesAndTheCallThatAskedForItIsAlreadyCounted() {
        let calling = ChatMessage(role: .assistant, content: "", toolCalls: [Self.read])
        let messages = [question, calling, result(of: Self.read, "1\thello")]

        // The tools' own tokens are in the 300 the engine reported for the last prompt. The
        // result is counted by the text the model is given, not the text the row shows.
        #expect(
            toolFootprint.upperBound(for: messages, tools: Self.tools, model: model) == 320 + allowance + 7 + allowance
        )
    }

    @Test func aCallThatIsNotTheOneTheModelMadeIsCountedInFull() {
        var other = Self.read
        other.arguments = ["path": "é.txt"]
        let calling = ChatMessage(role: .assistant, content: "Hm", toolCalls: [other])

        // {"path":"é.txt"} is fifteen ASCII characters and one that is not. The template
        // may write the arguments out wider than that, so each character counts for more.
        let arguments = 15 * ContextFootprint.argumentAllowance.ascii + ContextFootprint.argumentAllowance.other
        #expect(ContextFootprint.tokenBound(of: calling) == 2 + allowance + 9 + arguments + allowance)
        #expect(
            toolFootprint.upperBound(for: [question, calling], tools: Self.tools, model: model)
                == 320 + allowance + ContextFootprint.tokenBound(of: calling)
        )
    }

    @Test func otherToolsMeanAnotherPromptSoNothingCanBeSaid() {
        let messages = [question, ChatMessage(role: .assistant, content: "", toolCalls: [Self.read])]

        #expect(toolFootprint.upperBound(for: messages, tools: Self.tools, model: model) != nil)
        // One tool fewer, none at all, or the same tool described differently.
        #expect(toolFootprint.upperBound(for: messages, tools: [Self.tools[0]], model: model) == nil)
        #expect(toolFootprint.upperBound(for: messages, model: model) == nil)
        var reworded = Self.tools
        reworded[0].description = "Read a text file."
        #expect(toolFootprint.upperBound(for: messages, tools: reworded, model: model) == nil)
        // And a footprint taken without tools says nothing about a request with them.
        #expect(footprint.upperBound(for: [question], tools: Self.tools, model: model) == nil)
    }

    @Test func aMessageIsTheSameOnlyWithTheSameCallsAndResult() {
        let calling = ChatMessage(role: .assistant, content: "", toolCalls: [Self.read])
        let answered = result(of: Self.read, "1\thello")
        let step = ContextFootprint(
            model: model,
            tools: Self.tools,
            messages: [question, calling, answered],
            reply: "It says hello.",
            promptTokens: 400,
            outputTokens: 5
        )

        #expect(
            step.upperBound(for: [question, calling, answered], tools: Self.tools, model: model) == 405 + allowance
        )
        // The call's arguments changed, or the result did.
        var other = calling
        other.toolCalls[0].arguments = ["path": "b.txt"]
        #expect(step.upperBound(for: [question, other, answered], tools: Self.tools, model: model) == nil)
        #expect(
            step.upperBound(for: [question, calling, result(of: Self.read, "1\tbye")], tools: Self.tools, model: model)
                == nil
        )
    }
}

/// The MLX-free pieces the engine's token count is built from.
@Suite struct PromptCountPlumbingTests {
    func turn(_ role: MessageRole, _ content: String) -> PromptTurn {
        PromptTurn(role: role, content: content)
    }

    @Test func aContinuedConversationIsRenderedFromTheSessionsOwnTranscript() {
        let held = [turn(.user, "Hi"), turn(.assistant, "Hello")]
        let transcript = [turn(.user, "Hi"), turn(.assistant, "<think>greet back</think>\n\nHello")]
        let incoming = held + [turn(.user, "More")]

        // The earlier reply is rendered as the model produced it, thinking included.
        #expect(
            PromptHistory.renderedTurns(held: held, transcript: transcript, incoming: incoming)
                == transcript + [turn(.user, "More")]
        )
    }

    @Test func anythingElseIsRenderedFromTheRequest() {
        let held = [turn(.user, "Hi"), turn(.assistant, "Hello")]
        let transcript = [turn(.user, "Hi"), turn(.assistant, "<think>greet back</think>\n\nHello")]
        // The history was trimmed, edited, or regenerated: the session starts over.
        let trimmed = [turn(.user, "More")]
        #expect(PromptHistory.renderedTurns(held: held, transcript: transcript, incoming: trimmed) == trimmed)
        #expect(PromptHistory.renderedTurns(held: held, transcript: transcript, incoming: held) == held)
        // No session yet.
        #expect(PromptHistory.renderedTurns(held: [], transcript: [], incoming: trimmed) == trimmed)
    }

    @Test func theLedgerKeepsTheReplyAsTheSessionRecordsIt() {
        var ledger = TurnLedger(primedOpenTag: "<think>")
        _ = ledger.chunk("reasoning")
        _ = ledger.chunk("</think>\n\nAnswer")
        _ = ledger.complete(generatedTokens: 2, creditedTokens: 2, cancelled: false)

        // Everything the model produced, and nothing it did not: the tag its template
        // opened in the prompt is not part of the reply.
        #expect(ledger.sessionTurn == PromptTurn(role: .assistant, content: "reasoning</think>\n\nAnswer"))
        #expect(ledger.recordedTurn == PromptTurn(role: .assistant, content: "Answer"))
    }

    @Test func theMeterHandsOnTheEnginesTokenCounts() {
        var meter = GenerationMeter(startedAt: .zero, loadMs: nil, contextWindow: nil)
        #expect(meter.engineTokens == nil)

        meter.recordSummary(
            EngineSummary(
                promptTokens: 120,
                promptTokensCached: 100,
                outputTokens: 30,
                promptSeconds: 0.1,
                generationSeconds: 1,
                stopReason: .end
            )
        )
        #expect(meter.engineTokens?.prompt == 120)
        #expect(meter.engineTokens?.output == 30)
    }
}
