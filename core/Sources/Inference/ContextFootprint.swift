import AppCore
import Foundation

/// What a conversation's context held when its last response ended. `InferenceService`
/// keeps one per conversation so that the next turn can usually be shown to fit without
/// counting its tokens.
///
/// Counting means rendering and tokenizing the whole conversation, which the engine
/// library also does on every turn; measured on the development machine that is about
/// 0.4 s for 28,000 tokens in a debug build. The footprint avoids doing it twice. The
/// engine reports how many tokens the last prompt and response were, so the next prompt is
/// at most that plus the new messages, and a message never has more tokens than it has
/// bytes of UTF-8, give or take what the chat template wraps around it. Only when that
/// bound does not clear the limit, close to a full window, are the tokens counted.
///
/// The bound rests on the messages being the only thing in a prompt that changes between
/// turns. The other thing a prompt is rendered from is the request's tool definitions, so
/// they are compared too: a request that offers different tools gets no bound and is
/// counted. With the same tools, their tokens are already in the last prompt's count.
///
/// An image has no such bound. How many tokens it takes is decided by the model's own image
/// processor, from the image's size, and nothing about its bytes says. So a request that
/// adds a message with images gets no bound and is counted. Images that were already in the
/// last prompt are in its count, like everything else in it.
struct ContextFootprint: Hashable, Sendable {
    /// Tokens allowed for what a chat template adds around one message, or one tool call.
    static let templateAllowance = 32
    /// Tokens allowed per character of a tool call's arguments. A template writes them out
    /// as JSON in its own way: with spaces after separators, and possibly with every
    /// character outside ASCII as an escape of six characters, or twelve for a pair.
    static let argumentAllowance = (ascii: 2, other: 12)

    private let model: ModelRef
    /// Tells the tools that were offered from another set.
    private let toolsFingerprint: Int
    /// One value per message of the request that was answered, in order.
    private let fingerprints: [Int]
    /// The same value for the reply that was streamed back.
    private let replyFingerprint: Int
    /// Tokens in that request's prompt and in the response to it.
    private let tokens: Int

    /// - Parameters:
    ///   - tools: The tools the request offered.
    ///   - messages: The messages that were sent to the model.
    ///   - reply: The answer text that was streamed back, without thinking.
    ///   - replyToolCalls: The tool calls the reply made.
    ///   - promptTokens: Tokens in the prompt, as the engine reported them.
    ///   - outputTokens: Tokens in the response, as the engine reported them.
    init(
        model: ModelRef,
        tools: [ToolSpec] = [],
        messages: [ChatMessage],
        reply: String,
        replyToolCalls: [ToolCall] = [],
        promptTokens: Int,
        outputTokens: Int
    ) {
        self.model = model
        toolsFingerprint = tools.hashValue
        fingerprints = messages.map(Self.fingerprint)
        replyFingerprint = Self.fingerprint(.assistant, reply, replyToolCalls, nil)
        tokens = promptTokens + outputTokens
    }

    /// The most tokens the prompt for `messages` can have, or `nil` when that cannot be
    /// told from this footprint: another model's tokens were counted, other tools were
    /// offered, the messages do not start with the ones that were answered, or a new
    /// message carries images.
    func upperBound(for messages: [ChatMessage], tools: [ToolSpec] = [], model: ModelRef) -> Int? {
        guard model == self.model, tools.hashValue == toolsFingerprint, messages.count >= fingerprints.count,
            zip(fingerprints, messages).allSatisfy({ $0 == Self.fingerprint($1) })
        else { return nil }
        var added = messages[fingerprints.count...]
        guard added.allSatisfy(\.promptImages.isEmpty) else { return nil }
        // The reply is already counted, as the response's tokens, when it is handed back
        // as it was streamed.
        if let reply = added.first, Self.fingerprint(reply) == replyFingerprint {
            added = added.dropFirst()
        }
        return added.reduce(tokens + Self.templateAllowance) { $0 + Self.tokenBound(of: $1) }
    }

    /// The most tokens one message can add to a prompt: its text with its textual
    /// attachments, the tool calls it made, and what the template wraps around each. Not
    /// its images, which have no bound: `upperBound` gives none for a message with any.
    static func tokenBound(of message: ChatMessage) -> Int {
        let text = message.toolResult?.content ?? message.promptText
        return message.toolCalls.reduce(text.utf8.count + templateAllowance) { bound, call in
            let arguments = JSONValue.object(call.arguments).jsonString().unicodeScalars.reduce(0) {
                $0 + ($1.isASCII ? argumentAllowance.ascii : argumentAllowance.other)
            }
            return bound + call.name.utf8.count + arguments + templateAllowance
        }
    }

    /// A message is told apart by what the model is shown for it, so its attachments
    /// count: the same words with another file or another image attached are another
    /// message.
    private static func fingerprint(_ message: ChatMessage) -> Int {
        fingerprint(
            message.role,
            message.promptText,
            message.toolCalls,
            message.toolResult,
            images: message.promptImages.map(\.id)
        )
    }

    /// Tells one message's role, text, images and tool calls from another's. Only compared
    /// within one run of the app.
    private static func fingerprint(
        _ role: MessageRole,
        _ content: String,
        _ toolCalls: [ToolCall],
        _ toolResult: ToolResult?,
        images: [UUID] = []
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(role)
        hasher.combine(content)
        hasher.combine(toolCalls)
        hasher.combine(toolResult)
        hasher.combine(images)
        return hasher.finalize()
    }
}
