import AppCore
import Foundation
import Testing

@testable import Inference

/// How the tokens of a response are counted without a model: `SampledTokenTally` credits
/// them as they are sampled, and `TurnLedger` settles the count and decides what the turn
/// leaves behind.
@Suite struct SampledTokenTallyTests {
    @Test func creditsATokenOnceTheSecondOneAfterItIsDrawn() {
        let tally = SampledTokenTally()

        // The sampler is one token ahead of the output, and its last draw is the stop token.
        #expect(tally.noteSample() == false)
        #expect(tally.noteSample() == false)
        #expect(tally.credited == 0)
        #expect(tally.noteSample())
        #expect(tally.noteSample())
        #expect(tally.credited == 2)
    }

    @Test func nothingIsCreditedBeforeAnythingIsSampled() {
        #expect(SampledTokenTally().credited == 0)
    }
}

@Suite struct TurnLedgerTests {
    static let call = ToolCall(id: "call-1", name: "read_file", arguments: ["path": "a.txt"])

    @Test func textCarriesNoTokensAndTheCountIsSettledAtTheEnd() {
        var ledger = TurnLedger(primedOpenTag: nil)

        #expect(ledger.chunk("Hel") == .chunk(text: "Hel", tokens: 0))
        #expect(ledger.chunk("lo") == .chunk(text: "lo", tokens: 0))
        // The tally credited three of the five tokens while the response streamed.
        #expect(
            ledger.complete(generatedTokens: 5, creditedTokens: 3, cancelled: false) == .chunk(text: "", tokens: 2)
        )
        #expect(ledger.recordedTurn == PromptTurn(role: .assistant, content: "Hello"))
        #expect(ledger.sessionTurn == PromptTurn(role: .assistant, content: "Hello"))
    }

    @Test func nothingIsOwedWhenTheCountsAlreadyAgree() {
        var ledger = TurnLedger(primedOpenTag: nil)
        _ = ledger.chunk("Hi")

        #expect(ledger.complete(generatedTokens: 1, creditedTokens: 1, cancelled: false) == nil)
        // The count never goes backwards.
        #expect(ledger.complete(generatedTokens: 1, creditedTokens: 3, cancelled: false) == nil)
    }

    @Test func restoresAThinkingTagTheTemplateOpened() {
        var ledger = TurnLedger(primedOpenTag: "<think>")

        // Only the first chunk gets the tag back.
        #expect(ledger.chunk("reasoning") == .chunk(text: "<think>reasoning", tokens: 0))
        #expect(ledger.chunk("</think>\n\nAnswer") == .chunk(text: "</think>\n\nAnswer", tokens: 0))
        _ = ledger.complete(generatedTokens: 2, creditedTokens: 2, cancelled: false)

        // The recorded turn is the answer as the app will hand it back, thinking removed.
        #expect(ledger.recordedTurn == PromptTurn(role: .assistant, content: "Answer"))
    }

    @Test func aToolCallIsPartOfTheTurn() {
        var ledger = TurnLedger(primedOpenTag: nil)

        _ = ledger.chunk("<think>look</think>Let me read it.")
        #expect(ledger.toolCall(Self.call) == .toolCall(Self.call))
        _ = ledger.complete(generatedTokens: 20, creditedTokens: 18, cancelled: false)

        // The app hands the calls back with the answer; the session keeps the thinking too.
        #expect(
            ledger.recordedTurn == PromptTurn(role: .assistant, content: "Let me read it.", toolCalls: [Self.call])
        )
        #expect(
            ledger.sessionTurn
                == PromptTurn(role: .assistant, content: "<think>look</think>Let me read it.", toolCalls: [Self.call])
        )
    }

    @Test func aResponseThatIsOnlyAToolCallIsRecorded() {
        var ledger = TurnLedger(primedOpenTag: nil)
        _ = ledger.toolCall(Self.call)
        _ = ledger.complete(generatedTokens: 12, creditedTokens: 10, cancelled: false)

        #expect(ledger.recordedTurn == PromptTurn(role: .assistant, content: "", toolCalls: [Self.call]))
    }

    @Test func aTurnIsOnlyRecordedWhenTheCacheCanBeContinuedFrom() {
        // Still streaming, or ended without a summary.
        var unfinished = TurnLedger(primedOpenTag: nil)
        _ = unfinished.chunk("Hi")
        #expect(unfinished.recordedTurn == nil)

        var cancelled = TurnLedger(primedOpenTag: nil)
        _ = cancelled.chunk("Hi")
        _ = cancelled.complete(generatedTokens: 1, creditedTokens: 1, cancelled: true)
        #expect(cancelled.recordedTurn == nil)

        // The library drops a turn in which it refused a tool call, so the engine does too.
        var refused = TurnLedger(primedOpenTag: nil)
        _ = refused.chunk("Hi")
        let rejection = RejectedToolCall(id: "r", reason: .malformed, toolName: "read_file")
        #expect(refused.rejectedToolCall(rejection) == .rejectedToolCall(rejection))
        _ = refused.complete(generatedTokens: 9, creditedTokens: 9, cancelled: false)
        #expect(refused.recordedTurn == nil)

        // Ran out of tokens while still thinking: there is no answer to hand back.
        var thinkingOnly = TurnLedger(primedOpenTag: nil)
        _ = thinkingOnly.chunk("<think>still going")
        _ = thinkingOnly.complete(generatedTokens: 4, creditedTokens: 4, cancelled: false)
        #expect(thinkingOnly.recordedTurn == nil)
    }
}
