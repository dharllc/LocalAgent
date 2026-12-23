import AppCore
import Foundation

/// The one small protocol MLX sits behind. See docs/spec/inference.md.
///
/// It exists to keep MLX types out of the rest of the app and to let tests use a scripted
/// fake engine with no weights. It is not preparation for more engines (decision 0002).
///
/// An engine does no scheduling and no measuring of its own: `InferenceService` decides what
/// runs when and which models stay in memory, times every response, splits thinking text,
/// and produces the metrics.
///
/// An engine holds any number of models at once, and answers several requests at once,
/// with one model or with several. Each conversation's prompt cache belongs to the model
/// that made it.
public protocol Engine: Sendable {
    /// Version of the engine library, stored as `generations.engine_version`.
    var engineVersion: String { get }

    /// Load weights into memory, beside the models already loaded. A model that is loaded
    /// already is loaded again in its own place. Reports progress 0...1. Throws
    /// `InferenceError`.
    func load(_ model: ModelDescriptor, progress: @escaping @Sendable (Double) -> Void) async throws

    /// Free one model, and the prompt caches of the conversations it answered.
    func unload(_ model: ModelRef) async

    /// Generate a reply with `model`, which is loaded, to the last message of `request`.
    /// Streams raw events until the response ends or the consuming task is cancelled.
    /// Other responses may be running meanwhile, with the same model or with another.
    ///
    /// The engine keeps a prompt cache per `request.conversationID`, so a follow-up turn
    /// only processes the new tokens. If the history in `request` no longer extends what the
    /// cache holds (regenerate, edit-and-resend, a model switch), the engine rebuilds it.
    ///
    /// The images of a user message (`ChatMessage.promptImages`) are shown to the model with
    /// that message. The service only passes them on for a model that takes images.
    ///
    /// `request.tools` are described to the model through its chat template, and the tool
    /// calls in the history are shown to it the same way. A tool call the model makes comes
    /// back as `.toolCall`, parsed by the engine library, and one the library refused as
    /// `.rejectedToolCall`. The engine runs nothing.
    func generate(_ request: GenerationRequest, using model: ModelRef) -> AsyncThrowingStream<EngineEvent, Error>

    /// The number of tokens in the prompt `generate` would give `model` for `request`: its
    /// chat template applied to the conversation and the request's tools, up to where the
    /// reply begins, with every image counted as the tokens the model's image processor
    /// makes of it. Counting needs the model's tokenizer, which is why it is asked of the
    /// engine; what to do with the count is decided by `ContextTrimmer`. Throws when the
    /// model is not loaded or the template cannot be applied.
    func promptTokenCount(for request: GenerationRequest, using model: ModelRef) async throws -> Int

    /// Drop the prompt cache for one conversation (the chat was closed or deleted).
    func discardConversation(_ id: UUID) async

    /// Peak memory since the last `resetPeakMemory()`, if the engine can report it. It is
    /// the process's: with several responses running, it covers all of them.
    func peakMemoryBytes() async -> Int64?

    func resetPeakMemory() async
}

/// Raw output of an engine, before the service's thinking split and timing.
public enum EngineEvent: Hashable, Sendable {
    /// How far the engine has got through the prompt before the first token: `processed`
    /// of `total` positions (tokens, and the positions an image takes). Reported as the
    /// prompt is read, by an engine that can say; the last report has `processed == total`.
    case promptProgress(processed: Int, total: Int)
    /// A piece of generated text, exactly as the model produced it (thinking tags included),
    /// and the number of tokens it represents. Either may be empty: an engine may report
    /// text and tokens separately, which is how the tokens of a tool call are counted.
    case chunk(text: String, tokens: Int)
    /// A tool call the model made, as the engine library parsed it. Its text is not in any
    /// chunk.
    case toolCall(ToolCall)
    /// A tool call the model is still writing, as far as it has got. Sent again as it
    /// grows; the call itself (or its refusal) follows. Its text is not in any chunk.
    case toolCallDraft(ToolCallDraft)
    /// Output shaped like a tool call that the engine library refused.
    case rejectedToolCall(RejectedToolCall)
    /// The engine's own final summary. May be missing when a response is cancelled, which is
    /// why the service keeps its own counts.
    case completed(EngineSummary)
}

/// The engine library's own numbers for one response. Used for prompt token counts and as
/// a cross-check; the stored speed values are measured by `InferenceService`.
public struct EngineSummary: Hashable, Sendable {
    /// Tokens in the whole prompt, cached or not.
    public var promptTokens: Int
    /// Of those, how many were reused from the prompt cache.
    public var promptTokensCached: Int
    public var outputTokens: Int
    public var promptSeconds: Double
    public var generationSeconds: Double
    public var stopReason: StopReason

    public init(
        promptTokens: Int,
        promptTokensCached: Int,
        outputTokens: Int,
        promptSeconds: Double,
        generationSeconds: Double,
        stopReason: StopReason
    ) {
        self.promptTokens = promptTokens
        self.promptTokensCached = promptTokensCached
        self.outputTokens = outputTokens
        self.promptSeconds = promptSeconds
        self.generationSeconds = generationSeconds
        self.stopReason = stopReason
    }
}
