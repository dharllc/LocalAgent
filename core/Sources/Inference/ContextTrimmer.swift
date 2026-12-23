import AppCore
import Foundation

/// Decides what a request leaves out when its conversation no longer fits in the context
/// window. See docs/spec/inference.md, "Context overflow".
///
/// This is the whole policy, kept free of MLX so it can be tested without a model. The
/// engine's only part is counting the tokens of a candidate prompt.
///
/// - **What is kept.** The system prompt, always, and the latest exchange: the last user
///   message and anything after it.
/// - **What is dropped.** Whole exchanges, oldest first. An exchange is a user message
///   with everything up to the next user message, so a question and its answer go together.
///   In a tool session that is a whole turn: the model's tool calls and their results are
///   never separated, because no cut is ever made between them.
/// - **How much.** As few exchanges as bring the prompt down to `ContextBudget.trimTarget`.
///   If keeping only the latest exchange does not get that low, as few as make the prompt
///   fit at all.
/// - **When nothing helps.** If the latest exchange alone does not fit, the request fails
///   with `InferenceError.promptTooLong`. Nothing is sent to the model.
enum ContextTrimmer {
    /// A request's messages, cut down to fit.
    struct Fitted: Hashable, Sendable {
        /// The messages to send: all of them, or the system prompt and the newest exchanges.
        var messages: [ChatMessage]
        /// How many tokens the prompt for `messages` has.
        var promptTokens: Int
        /// The first message still sent, after any system prompt. `nil` when nothing was
        /// dropped.
        var firstIncludedMessageID: UUID?
    }

    /// Fits `messages` to `budget`, dropping the oldest exchanges if it has to.
    ///
    /// - Parameter countTokens: The number of tokens in the prompt for a list of messages.
    ///   Called once when the conversation fits, and about `log2` of the number of
    ///   exchanges more times when it does not. A shorter list must never count higher.
    static func fit(
        _ messages: [ChatMessage],
        within budget: ContextBudget,
        countTokens: @Sendable ([ChatMessage]) async throws -> Int
    ) async throws -> Fitted {
        let whole = try await countTokens(messages)
        if whole <= budget.promptLimit {
            return Fitted(messages: messages, promptTokens: whole, firstIncludedMessageID: nil)
        }

        let system = messages.filter { $0.role == .system }
        let exchanges = exchanges(in: messages)
        func keeping(from first: Int) -> [ChatMessage] {
            system + exchanges[first...].joined()
        }

        // The least that can be sent: the system prompt and the latest exchange.
        let last = exchanges.count - 1
        guard last > 0 else {
            throw InferenceError.promptTooLong(promptTokens: whole, limit: budget.promptLimit)
        }
        let least = try await countTokens(keeping(from: last))
        guard least <= budget.promptLimit else {
            throw InferenceError.promptTooLong(promptTokens: least, limit: budget.promptLimit)
        }

        // The earliest exchange to start from that still meets the bound. Starting from the
        // last one is known to meet it, so the search only looks at the ones before it.
        let bound = least <= budget.trimTarget ? budget.trimTarget : budget.promptLimit
        var best = (first: last, tokens: least)
        var low = 1
        var high = last - 1
        while low <= high {
            let middle = (low + high) / 2
            let tokens = try await countTokens(keeping(from: middle))
            if tokens <= bound {
                best = (middle, tokens)
                high = middle - 1
            } else {
                low = middle + 1
            }
        }
        return Fitted(
            messages: keeping(from: best.first),
            promptTokens: best.tokens,
            firstIncludedMessageID: exchanges[best.first].first?.id
        )
    }

    /// The messages that are not system prompts, grouped into exchanges: each starts at a
    /// user message and runs up to the next one. Anything before the first user message
    /// forms an exchange of its own.
    static func exchanges(in messages: [ChatMessage]) -> [[ChatMessage]] {
        var exchanges: [[ChatMessage]] = []
        for message in messages where message.role != .system {
            if message.role == .user || exchanges.isEmpty {
                exchanges.append([message])
            } else {
                exchanges[exchanges.count - 1].append(message)
            }
        }
        return exchanges
    }
}
