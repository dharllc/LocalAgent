import AppCore
import Foundation

/// One image of a turn: the stored bytes of an image attachment, and the attachment's
/// identifier, which is what tells one image from another.
struct PromptImage: Hashable, Sendable {
    var id: UUID
    var data: Data
}

/// One message as the model is shown it: a role, its text, its images, and what ties it to
/// a tool call.
struct PromptTurn: Hashable, Sendable {
    var role: MessageRole
    var content: String
    /// User turns: the images shown with the turn, in order. They are handed to the model
    /// beside the text, on the message they belong to.
    var images: [PromptImage] = []
    /// Assistant turns: the tool calls the model made in this turn.
    var toolCalls: [ToolCall] = []
    /// Tool turns: the call this result answers, and the tool it came from.
    var toolCallID: String?
    var toolName: String?
}

/// Turns the app's message list into what a chat template is given, and decides whether a
/// request continues what a conversation's prompt cache already holds.
///
/// This is the logic behind prompt cache reuse in `MLXEngine`, kept free of MLX so it can be
/// tested without a model.
enum PromptHistory {
    /// The system prompt and the turns of a request, ready for a chat template.
    ///
    /// - System messages are lifted out and joined; the engine passes them separately.
    /// - A user message's text is its `promptText`: its attachments, each as a named block,
    ///   and then what the user typed (docs/spec/attachments.md). That is the same text
    ///   every time for the same message, so a turn with attachments is recognised when it
    ///   comes back in a later request, and the cache is extended instead of rebuilt.
    /// - A user message's images are its `promptImages`, in order. The service has already
    ///   taken them off every message of a request for a model that does not take images
    ///   (`GenerationRequest.shown(to:)`), so what is here is what the model is shown.
    /// - An assistant message with no answer text and no tool calls is left out. That is
    ///   what a response cancelled or interrupted before its answer began looks like, and an
    ///   empty assistant turn is not something templates expect. Thinking text is never sent
    ///   back to a model.
    /// - Tool calls and their results are sent in pairs, each call's result right after the
    ///   assistant turn that made it, in the order the calls were made. A call with no
    ///   result among the `.tool` messages that follow it is left out, and so is a result
    ///   that answers no call: templates expect the two together, and a history that was
    ///   cut short (the app quit while a tool was running) must not break the next request.
    /// - Neighbouring messages from the same side are joined, because many templates reject
    ///   anything but alternating user and assistant turns. This happens when the message
    ///   between two user messages was left out by the rules above.
    static func normalize(_ messages: [ChatMessage]) -> (system: String?, turns: [PromptTurn]) {
        var system: [String] = []
        var turns: [PromptTurn] = []
        var index = messages.startIndex
        while index < messages.endIndex {
            let message = messages[index]
            index += 1
            let isBlank = message.content.allSatisfy(\.isWhitespace)
            switch message.role {
            case .system:
                if !isBlank { system.append(message.content) }
            case .tool:
                // A result no call asked for. Answered calls take theirs below.
                continue
            case .user:
                // A user message is shown with its attachments: the textual ones in its
                // text, the images beside it.
                let images = message.promptImages.compactMap { image in
                    image.data.map { PromptImage(id: image.id, data: $0) }
                }
                if let last = turns.last, last.role == .user {
                    turns[turns.count - 1].content += "\n\n" + message.promptText
                    turns[turns.count - 1].images += images
                } else {
                    turns.append(PromptTurn(role: .user, content: message.promptText, images: images))
                }
            case .assistant:
                var results: [ToolResult] = []
                while !message.toolCalls.isEmpty, index < messages.endIndex, messages[index].role == .tool {
                    if let result = messages[index].toolResult { results.append(result) }
                    index += 1
                }
                let answered = message.toolCalls.compactMap { call in
                    results.first { $0.callID == call.id }.map { (call: call, result: $0) }
                }
                if isBlank, answered.isEmpty { continue }
                if let last = turns.last, last.role == .assistant {
                    // The turn before made no calls, or its results would lie between.
                    if !isBlank { turns[turns.count - 1].content += "\n\n" + message.content }
                    turns[turns.count - 1].toolCalls = answered.map(\.call)
                } else {
                    turns.append(
                        PromptTurn(role: .assistant, content: message.content, toolCalls: answered.map(\.call))
                    )
                }
                for (call, result) in answered {
                    turns.append(
                        PromptTurn(role: .tool, content: result.content, toolCallID: call.id, toolName: call.name)
                    )
                }
            }
        }
        return (system.isEmpty ? nil : system.joined(separator: "\n\n"), turns)
    }

    /// What to do with a conversation's prompt cache for a new request.
    enum Plan: Hashable, Sendable {
        /// The request continues the cached conversation. Only `pending` is new.
        case extend(pending: [PromptTurn])
        /// The request does not continue it (first turn, regenerate, edit-and-resend, or a
        /// model switch that emptied the cache). Start over from the whole history.
        case rebuild(all: [PromptTurn])
    }

    /// Compares what the cache holds with the turns of a new request.
    ///
    /// The cache can be extended only if every turn it holds is still there, unchanged and
    /// in order, with at least one new turn after them. In a tool session the new turns are
    /// the results of the calls the cached reply made.
    ///
    /// A turn's images are part of it. The same words with another image, with one image
    /// more or fewer, or with the images in another order are another turn, and the cache
    /// is rebuilt. So is a conversation whose earlier images are no longer shown, which is
    /// what a switch to a model that does not take images makes of it. A new turn may carry
    /// images of its own and still extend the cache: they are handed over with it.
    ///
    /// - Parameters:
    ///   - held: The turns the cache represents, ending with the assistant's last reply.
    ///   - incoming: The turns of the new request, from `normalize(_:)`.
    static func plan(held: [PromptTurn], incoming: [PromptTurn]) -> Plan {
        guard !held.isEmpty, incoming.count > held.count,
            zip(held, incoming).allSatisfy({ isSameTurn($0, $1) })
        else { return .rebuild(all: incoming) }
        return .extend(pending: Array(incoming[held.count...]))
    }

    /// The turns the model will actually be shown for a request, which is what a count of
    /// its prompt tokens has to render.
    ///
    /// When the request continues a cached conversation, that is the library session's own
    /// transcript followed by the new turns. The session's transcript is not the app's
    /// history: it holds each earlier reply as the model produced it, thinking included,
    /// and what becomes of the thinking is up to the model's chat template. When the
    /// request does not continue the conversation, it is simply the request's turns.
    ///
    /// - Parameters:
    ///   - held: The turns the cache represents, as the app hands them back.
    ///   - transcript: The same turns as the library's session holds them.
    ///   - incoming: The turns of the new request, from `normalize(_:)`.
    static func renderedTurns(
        held: [PromptTurn],
        transcript: [PromptTurn],
        incoming: [PromptTurn]
    ) -> [PromptTurn] {
        guard case .extend(let pending) = plan(held: held, incoming: incoming) else { return incoming }
        return transcript + pending
    }

    /// Assistant turns are compared ignoring surrounding whitespace: the engine knows a
    /// reply as raw model output, and the app hands it back as the text it was shown, which
    /// can differ at the edges. Tool calls are compared by identifier, name and the JSON
    /// text of their arguments, so a number that came back from storage as `2` instead of
    /// `2.0` is still the same call. Images are compared by identifier: an attachment's
    /// bytes never change once it has been made.
    private static func isSameTurn(_ held: PromptTurn, _ incoming: PromptTurn) -> Bool {
        guard held.role == incoming.role, held.toolCallID == incoming.toolCallID,
            held.toolName == incoming.toolName, held.images.map(\.id) == incoming.images.map(\.id),
            held.toolCalls.map(signature) == incoming.toolCalls.map(signature)
        else { return false }
        guard held.role == .assistant else { return held.content == incoming.content }
        return trimmed(held.content) == trimmed(incoming.content)
    }

    private static func signature(_ call: ToolCall) -> [String] {
        [call.id, call.name, JSONValue.object(call.arguments).jsonString()]
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
