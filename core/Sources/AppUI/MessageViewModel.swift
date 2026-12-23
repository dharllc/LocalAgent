import AppCore
import Foundation
import Observation

/// One message in the transcript, observable on its own.
///
/// While a response streams, only this object changes, so only its row re-renders; the
/// transcript's message list is untouched. That is what keeps a 1,000-message chat smooth.
@MainActor
@Observable
final class MessageViewModel: Identifiable {
    nonisolated let id: UUID
    let role: MessageRole
    let createdAt: Date
    /// The visible text. For assistant messages, the answer without the thinking.
    var content: String
    var thinking: String
    var status: MessageStatus
    /// A plain explanation when `status` is `.interrupted`.
    var errorDescription: String?
    var generationID: UUID?
    var metrics: GenerationMetrics?
    /// True while this response is still arriving.
    var isStreaming: Bool
    /// The live number shown beside a streaming response.
    var liveTokensPerSecond: Double?
    /// While this response streams: how many tokens the engine has generated for it so far,
    /// thinking and tool calls included, as it last said (`GenerationProgress`). The context
    /// meter counts the response by it.
    var liveOutputTokens: Int?
    /// Whether the user opened or closed this response's thinking themselves. `nil` until
    /// they do, and then their choice stands. In memory only: it is not part of the message.
    var thinkingDisclosure: Bool?
    /// Assistant messages: the tool calls the response made, one row each, in order.
    private(set) var toolCalls: [ToolCallViewModel]
    /// `.tool` messages: the result this message carries. A `.tool` message has no row of
    /// its own; its result is shown in the row of the call it answers.
    private(set) var toolResult: ToolResult?
    /// User messages: the files attached to the message. Fixed once the message is sent.
    let attachments: [Attachment]

    /// - Parameter isLive: Whether the message belongs to the turn in progress, in which
    ///   case its tool calls are still to be run.
    init(_ message: ChatMessage, isStreaming: Bool = false, isLive: Bool = false) {
        id = message.id
        role = message.role
        createdAt = message.createdAt
        content = message.content
        thinking = message.thinking
        status = message.status
        errorDescription = message.errorDescription
        generationID = message.generationID
        metrics = message.metrics
        self.isStreaming = isStreaming
        toolCalls = message.toolCalls.map { ToolCallViewModel($0, isLive: isLive) }
        toolResult = message.toolResult
        attachments = message.attachments
    }

    /// The message as a value, for the store and for the next request.
    var snapshot: ChatMessage {
        ChatMessage(
            id: id,
            role: role,
            content: content,
            thinking: thinking,
            createdAt: createdAt,
            status: status,
            errorDescription: errorDescription,
            generationID: generationID,
            metrics: metrics,
            toolCalls: toolCalls.map(\.call),
            toolResult: toolResult,
            attachments: attachments
        )
    }

    /// The message as it is saved. A tool message's output is saved once, in its result,
    /// and its own text is left empty (docs/spec/privacy-and-storage.md, "Tool calls and
    /// results").
    var storedSnapshot: ChatMessage {
        var message = snapshot
        if role == .tool { message.content = "" }
        return message
    }

    /// Whether the model produced any text, answer or thinking.
    var hasOutput: Bool { !content.isEmpty || !thinking.isEmpty }

    /// Whether the thinking is open.
    ///
    /// The user's own choice comes first. Otherwise the thinking is on show only when it is
    /// wanted (`displayThinking`, the setting) and is all there is to see: once the answer
    /// has begun, or the response turned out to be tool calls, it folds away behind its
    /// toggle and the output takes its place.
    func showsThinking(displayThinking: Bool) -> Bool {
        if let thinkingDisclosure { return thinkingDisclosure }
        return displayThinking && toolCalls.isEmpty && content.allSatisfy(\.isWhitespace)
    }

    /// A streamed response is over: takes what the tool loop finished it as. The text is
    /// the loop's, which is the whole response whether or not every frame was shown.
    ///
    /// The rows of calls shown while the response streamed become the rows of its calls,
    /// in order, so that a row the user opened stays open.
    func complete(as message: ChatMessage) {
        content = message.content
        thinking = message.thinking
        status = message.status
        errorDescription = message.errorDescription
        metrics = message.metrics
        toolCalls = message.toolCalls.enumerated().map { index, call in
            guard index < toolCalls.count else { return ToolCallViewModel(call, isLive: true) }
            toolCalls[index].settle(as: call)
            return toolCalls[index]
        }
        isStreaming = false
        liveTokensPerSecond = nil
        liveOutputTokens = nil
    }

    /// A tool call of this response, while it streams: the `index`-th, as far as the model
    /// has written it (`ToolLoopEvent.toolCallDraft`). A row is added for a call not shown
    /// before.
    func showCall(_ call: ToolCall, at index: Int, isComplete: Bool) {
        guard isStreaming else { return }
        if index < toolCalls.count {
            toolCalls[index].show(call, isComplete: isComplete)
        } else {
            toolCalls.append(ToolCallViewModel(streaming: call, isComplete: isComplete))
        }
    }

    /// The row of the call `result` answers: the first one with that identifier that has
    /// no result yet.
    func toolCall(awaiting callID: String) -> ToolCallViewModel? {
        toolCalls.first { $0.call.id == callID && $0.result == nil }
    }

    /// Whether this tool message's result holds the picture, or the video, with this
    /// identifier.
    func holdsImage(_ id: UUID) -> Bool {
        toolResult?.attachments.contains { $0.id == id } ?? false
    }

    /// Hides a picture or a video this tool message's result holds, or shows it again.
    /// Whether that changed anything: `false` when it holds no such thing, or it is already so.
    func setImage(_ id: UUID, hidden: Bool) -> Bool {
        guard let index = toolResult?.attachments.firstIndex(where: { $0.id == id }),
            toolResult?.attachments[index].isHidden != hidden
        else { return false }
        toolResult?.attachments[index].isHidden = hidden
        return true
    }
}
