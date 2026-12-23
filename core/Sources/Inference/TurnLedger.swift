import AppCore
import Foundation
import Synchronization

/// Counts the tokens of one response as the engine library samples them, and says when
/// each can be credited to the response. Kept free of MLX so it can be tested without a
/// model; `SampledTokenCounter` calls it from the library's generation thread.
///
/// The library streams text, not tokens, and holds the text of a tool call back until the
/// call is complete, so tokens cannot be counted from the text that arrives. They are
/// counted where they are drawn instead. Sampling runs ahead of the output: when a token
/// is drawn the one before it is still being computed, and the last token drawn is the stop
/// token, which is not output. So a token is credited when the second token after it is
/// drawn. That can only undercount while streaming, and `TurnLedger` settles the difference
/// against the library's exact count when the response completes.
final class SampledTokenTally: Sendable {
    /// How many sampled tokens are held back from the count.
    static let lag = 2

    private let sampled = Atomic<Int>(0)

    /// Notes that the sampler drew a token. Returns whether one more token is now credited.
    func noteSample() -> Bool {
        sampled.add(1, ordering: .relaxed).newValue > Self.lag
    }

    /// Tokens credited so far.
    var credited: Int {
        max(0, sampled.load(ordering: .relaxed) - Self.lag)
    }
}

/// Bookkeeping for one response from `MLXEngine`: what the response consisted of, whether
/// its token count adds up, and whether the conversation's prompt cache may be kept
/// afterwards. Kept free of MLX so it can be tested without a model.
///
/// **Token counts.** Tokens are credited one at a time as they are sampled (see
/// `SampledTokenTally`), in chunks that carry no text, so a response that is all tool call
/// is timed and counted like any other. The ledger settles what the tally left out when
/// the response completes. A completed response's chunks always add up to the library's
/// own number; a cancelled one may be short by a token or two.
///
/// **Thinking tags.** Some chat templates open the thinking tag in the prompt, so the model
/// only ever emits the closing tag. The ledger puts the opening tag back at the start of
/// such a response, which keeps the raw stream self-describing for `ThinkingSplitter`.
struct TurnLedger: Sendable {
    private let primedOpenTag: String?
    private var rawText = ""
    private var toolCalls: [ToolCall] = []
    private var sawRejectedCall = false
    private var endedNormally = false

    /// - Parameter primedOpenTag: The thinking tag the model's template opens in the prompt,
    ///   if it does.
    init(primedOpenTag: String?) {
        self.primedOpenTag = primedOpenTag
    }

    /// Records a chunk of text and returns the event to emit for it. Its tokens are
    /// credited separately.
    mutating func chunk(_ text: String) -> EngineEvent {
        let prefix = rawText.isEmpty ? (primedOpenTag ?? "") : ""
        rawText += text
        return .chunk(text: prefix + text, tokens: 0)
    }

    /// Records a tool call the library parsed and returns the event to emit for it.
    mutating func toolCall(_ call: ToolCall) -> EngineEvent {
        toolCalls.append(call)
        return .toolCall(call)
    }

    /// Records a tool call the library refused and returns the event to emit for it.
    mutating func rejectedToolCall(_ rejection: RejectedToolCall) -> EngineEvent {
        sawRejectedCall = true
        return .rejectedToolCall(rejection)
    }

    /// Records the library's final summary. Returns a text-free chunk carrying any tokens
    /// not yet credited, so the chunk counts add up to `generatedTokens`.
    ///
    /// - Parameter creditedTokens: What `SampledTokenTally` has credited.
    mutating func complete(generatedTokens: Int, creditedTokens: Int, cancelled: Bool) -> EngineEvent? {
        endedNormally = !cancelled
        let missing = generatedTokens - creditedTokens
        guard missing > 0 else { return nil }
        return .chunk(text: "", tokens: missing)
    }

    /// The assistant turn as the library's chat session records it: everything the model
    /// produced, thinking included, and the tool calls it made. This is what the session
    /// renders on the next turn, so it is what a count of that turn's prompt has to use.
    var sessionTurn: PromptTurn {
        PromptTurn(role: .assistant, content: rawText, toolCalls: toolCalls)
    }

    /// The assistant turn this response adds to the conversation, as the app will hand it
    /// back on the next request: the answer text with thinking removed, and the tool calls.
    ///
    /// `nil` when the prompt cache must not be kept: the response did not end normally, the
    /// library refused a tool call in it, or it has neither answer text nor a tool call.
    /// The library only records a turn in its own transcript when a response ends normally
    /// with content and without a refused call, so anything else would leave the cache and
    /// the app's history disagreeing about what was said.
    var recordedTurn: PromptTurn? {
        guard endedNormally, !sawRejectedCall else { return nil }
        let answer = ThinkingSplitter.split((primedOpenTag ?? "") + rawText).text
        guard !answer.allSatisfy(\.isWhitespace) || !toolCalls.isEmpty else { return nil }
        return PromptTurn(role: .assistant, content: answer, toolCalls: toolCalls)
    }
}
