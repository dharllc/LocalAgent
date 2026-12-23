import AppCore
import Foundation

/// What a ``ToolLoop`` reports while it works through one turn, in order.
///
/// One turn is a number of steps. A step is one model response and the tool calls it makes:
///
/// ```
/// startingServers?  serversUnavailable?     once, before the first step, in a chat with servers
/// (queued | loading | contextTrimmed)*      waiting for the model
/// responseStarted                           the model has begun to answer
/// reading*                                  how much of the prompt it has read
/// (thinking | text | progress | toolCallDraft)*   the answer, as it streams
/// responseFinished                          the assistant message, complete, and its metrics
/// then, for each tool call of that message, in the order the model made them:
///     toolStarted                           only if the call is run
///     permissionRequested                   only if the user has to be asked
///     toolProgress*                         only while generate_image makes its image
///     toolVideoProgress*                    only while generate_video makes its video
///     toolFinished                          the tool message with the call's result, and its run
/// ```
///
/// and then the next step, until the turn is over. The last event is always ``ended(_:)``.
///
/// **Keeping the conversation.** The loop hands over every message it adds to the
/// conversation, finished and in the order it belongs in: the `message` of
/// ``responseFinished(message:metrics:)`` and of ``toolFinished(_:)``. Append each to the
/// chat as it arrives and the history is right. Nothing else has to be put together from
/// the streaming events, which are for display only. Every tool call in an assistant
/// message is answered by exactly one tool message before the next response or the end,
/// whatever happens: a call that was not run (stopped, or abandoned) is answered with a
/// result that says so.
public enum ToolLoopEvent: Hashable, Sendable {
    /// The turn is waiting for these MCP servers to start, by name, before it asks the
    /// model anything: their tools are part of the prompt. Stop ends the wait.
    case startingServers([String])
    /// These servers, switched on in the chat, could not be started or did not give their
    /// tools. The turn goes ahead with the tools there are.
    case serversUnavailable([ServerProblem])
    /// Another generation is running; this step is waiting for the model.
    case queued
    /// The model is being loaded. Progress is 0...1.
    case loading(Double)
    /// The conversation no longer fits in the context window. `firstIncludedMessageID` is
    /// the first message the model is still shown: mark it, and leave the earlier ones out
    /// of later turns, exactly as for a plain chat (`GenerationEvent.contextTrimmed`).
    case contextTrimmed(firstIncludedMessageID: UUID)
    /// A model response has begun. `step` counts the responses of this turn from 1.
    /// `messageID` is the identifier the assistant message will have when it is finished,
    /// so a row shown while it streams can become that message.
    case responseStarted(step: Int, messageID: UUID)
    /// How much of the prompt the model has read, 0...1, before the response's first
    /// token (`GenerationEvent.reading`). A later step reads the tool results.
    case reading(Double)
    /// Reasoning text of the response that is streaming.
    case thinking(String)
    /// Answer text of the response that is streaming.
    case text(String)
    /// Live speed of the response that is streaming. It keeps arriving while the model
    /// writes a tool call, during which there is no text.
    case progress(GenerationProgress)
    /// A tool call of the response that is streaming, to be shown before the response is
    /// over. `call` is the response's `index`-th call, counting from 0.
    ///
    /// Until `isComplete`, the model is still writing it: its arguments end where the model
    /// has got to, a string perhaps cut off part-way, and its identifier is empty, because
    /// the call has not been made yet. This is sent again each time the call grows, but only
    /// for an engine that sees a call before it is complete (`GenerationEvent.toolCallDraft`).
    /// For every engine it is sent once more when the model has finished writing the call,
    /// complete and with its identifier: as the call it is, or, when it cannot be made, as
    /// the call that stands in for it in ``responseFinished(message:metrics:)``.
    ///
    /// For display only. Nothing is run before the response is over; the calls it lists are
    /// the ones dealt with.
    case toolCallDraft(ToolCall, index: Int, isComplete: Bool)
    /// The response is over.
    ///
    /// - `metrics` is one `generations` row: record it. `nil` only when a response failed
    ///   without the service having measured anything.
    /// - `message` is the assistant message to keep, with its text, thinking, tool calls,
    ///   status and metrics filled in; give it the identifier of the row you recorded as
    ///   its `generationID`. It is `nil` when there is nothing to keep: the response was
    ///   stopped, or failed, before the model produced anything.
    ///
    /// The message's tool calls are about to be dealt with, in order. A call the engine
    /// could not read appears among them under the tool's name, or as
    /// ``ToolLoop/unreadableToolName`` when even that is unknown, with no arguments; its
    /// result explains what was wrong.
    case responseFinished(message: ChatMessage?, metrics: GenerationMetrics?)
    /// A well-formed tool call is being run. Not sent for a call that is not run: one that
    /// is malformed, or one the loop no longer gets to.
    case toolStarted(ToolCall)
    /// The call being run modifies something and the working folder is set to ask. Show
    /// the request and pass the user's choice to ``ToolLoop/answer(_:to:)``. The loop waits
    /// for as long as it takes. The request is over when the call's ``toolFinished(_:)``
    /// arrives, which after a stop is without an answer.
    case permissionRequested(PermissionRequest)
    /// Where the image of a `generate_image` call has got to: the image model loading, the
    /// prompt being read, each denoising step, the decode. For display only, and sent for
    /// no other tool.
    case toolProgress(callID: String, ImageGenerationProgress)
    /// Where the video of a `generate_video` call has got to: the video model loading, the
    /// prompt being read, each denoising step, the decode. For display only, and sent for
    /// no other tool.
    case toolVideoProgress(callID: String, VideoGenerationProgress)
    /// A tool call has its result. `message` is the `.tool` message to keep: its
    /// `toolResult` says which call it answers, whether it failed or was denied, and how
    /// long the tool ran. `run` is what analytics may know of the call, to be recorded as
    /// one `tool_runs` row: the kind of tool, how it ended and how long it ran, and nothing
    /// of the call itself.
    case toolFinished(ChatMessage, ToolRun)
    /// The turn is over. Always the last event.
    case ended(ToolLoopEnding)
}

/// How a turn of a ``ToolLoop`` ended.
public enum ToolLoopEnding: Hashable, Sendable {
    /// The model answered without calling a tool: the turn is done.
    case answered
    /// The model was still calling tools after this many steps, the limit for the session
    /// type. Ask the user; to go on, call ``ToolLoop/run(_:using:)`` again with the
    /// conversation as it is now and no new user message.
    case stepLimitReached(steps: Int)
    /// The user stopped the turn, or the event stream was dropped.
    case stopped
    /// The model made this many malformed tool calls in a row, the limit for the session
    /// type, and the loop gave up. Each was returned to the model as an error first.
    case malformedCallLimitReached(calls: Int)
    /// A response failed. What the model had produced by then was kept.
    case failed(InferenceError)
}
