import Foundation

/// Why a response ended. Raw values are the `generations.stop_reason` column values.
public enum StopReason: String, Codable, Sendable, CaseIterable {
    case end
    case maxTokens = "max_tokens"
    case cancelled
    case error
}

/// Where a response was asked for. Raw values are the `generations.origin` column values.
///
/// An enum, not text, so that the field of a metrics row that holds it cannot carry
/// anything else. It names a part of the app and says nothing about a conversation.
public enum GenerationOrigin: String, Codable, Sendable, CaseIterable {
    /// A chat window.
    case window
    /// Historical rows from the retired Quick Ask panel remain readable and exportable.
    case quickAsk = "quick_ask"
    /// A scheduled task's run: nobody asked at that moment (docs/spec/tasks.md).
    case scheduledTask = "scheduled_task"
}

/// What the app asks the inference service to do for one turn.
public struct GenerationRequest: Hashable, Sendable {
    /// Identifies the conversation, so the engine can reuse its prompt cache on follow-up turns.
    public var conversationID: UUID
    /// The whole conversation so far, oldest first. An optional leading `.system` message is
    /// the system prompt; the last message is what the model is to answer: a user turn, or,
    /// in a tool session, the `.tool` results of the calls the model just made.
    ///
    /// An assistant message's ``ChatMessage/toolCalls`` and the `.tool` messages carrying
    /// their ``ChatMessage/toolResult`` are shown to the model through its own chat
    /// template. A call with no result after it, and a result with no call before it, are
    /// left out, because templates expect them in pairs.
    ///
    /// A user message's images (``ChatMessage/promptImages``) are shown to a model that
    /// takes them (``ModelDescriptor/supportsImages``). For one that does not, the service
    /// leaves them out of earlier messages, and refuses the request when the message to be
    /// answered has any.
    public var messages: [ChatMessage]
    public var settings: GenerationSettings
    /// The tools the model may call. Empty for a plain chat. The model's chat template
    /// describes them to the model, so they are part of the prompt and count against the
    /// context window. A request that has any is refused for a model whose template has no
    /// tool support (``ModelDescriptor/supportsTools``).
    public var tools: [ToolSpec]
    /// Load the model even though the memory check says it cannot fit. Set only once the
    /// user has chosen "Load Anyway". See docs/spec/inference.md, "Memory check before loading".
    public var allowsOversizedModel: Bool
    /// Where the response is asked for. It changes nothing about the response: the service
    /// copies it into the response's metrics (``GenerationMetrics/origin``).
    public var origin: GenerationOrigin

    public init(
        conversationID: UUID,
        messages: [ChatMessage],
        settings: GenerationSettings,
        tools: [ToolSpec] = [],
        allowsOversizedModel: Bool = false,
        origin: GenerationOrigin = .window
    ) {
        self.conversationID = conversationID
        self.messages = messages
        self.settings = settings
        self.tools = tools
        self.allowsOversizedModel = allowsOversizedModel
        self.origin = origin
    }

    /// How many images the request's messages carry, counting every message. Once the
    /// service has made a request what the model is sent (``shown(to:)``, then fitted to the
    /// context window), this is the number of images in the prompt.
    public var imageCount: Int {
        messages.reduce(0) { $0 + $1.promptImages.count }
    }

    /// Whether the message to be answered, the last one from the user, carries images.
    public var asksAboutImages: Bool {
        messages.last { $0.role == .user }?.promptImages.isEmpty == false
    }

    /// The request as `model` is sent it: every message whole for a model that takes
    /// images, and without its images for one that does not
    /// (``ChatMessage/shown(toModelTakingImages:)``).
    public func shown(to model: ModelDescriptor) -> GenerationRequest {
        guard !model.supportsImages, imageCount > 0 else { return self }
        var copy = self
        copy.messages = messages.map { $0.shown(toModelTakingImages: false) }
        return copy
    }
}

/// Events the inference service streams back for one generation, in order:
/// zero or more of `queued` / `loading`, then at most one `contextTrimmed`, then `started`,
/// then zero or more `reading`, then any mix of `thinking`, `text`, `toolCall`,
/// `rejectedToolCall` and `progress`, in the order the model produced them, then exactly
/// one of `finished` or `failed`, which is always last.
public enum GenerationEvent: Hashable, Sendable {
    /// Another generation is running; this one is waiting for the model.
    case queued
    /// The model is being loaded for this request. Progress is 0...1.
    case loading(Double)
    /// The conversation no longer fits in the context window, so its oldest turns were left
    /// out of what the model is shown. `firstIncludedMessageID` is the first message, after
    /// any system prompt, that the model still sees. Nothing is deleted: the caller keeps
    /// the messages, shows a marker at this point, and leaves the earlier ones out of later
    /// requests. See docs/spec/inference.md, "Context overflow".
    case contextTrimmed(firstIncludedMessageID: UUID)
    /// The request has reached the engine. Time to first token is measured from when the
    /// service began preparing it, which includes fitting it to the context window.
    case started
    /// How much of the prompt the model has read, 0...1, before its first token. Sent as
    /// the engine reports it, which may be never for a short prompt. See
    /// docs/spec/inference.md, "Reading the prompt".
    case reading(Double)
    /// Reasoning text, already split out of the model's own thinking tags.
    case thinking(String)
    /// Answer text.
    case text(String)
    /// The model called a tool. The call is complete and was parsed by the engine library;
    /// nothing has been run. Running it, and answering it with a `.tool` message in the
    /// next request, is the caller's job (`AgentTools.ToolLoop`). The text of the call is
    /// not part of `text`; its tokens count as output tokens.
    case toolCall(ToolCall)
    /// The model is writing a tool call: what it has written of it so far. Sent again each
    /// time the call grows, and then the call itself follows as `.toolCall`, or as
    /// `.rejectedToolCall` if it cannot be made. For display only. Only an engine that sees
    /// a call before it is complete sends drafts: the MLX engine does for Inkling 2, whose
    /// replies the app reads itself, and for no model whose calls the library parses.
    case toolCallDraft(ToolCallDraft)
    /// The model wrote something shaped like a tool call that the engine library could not
    /// accept. Nothing can be run; the caller tells the model, so it can try again.
    case rejectedToolCall(RejectedToolCall)
    /// Live speed, emitted a few times a second while streaming.
    case progress(GenerationProgress)
    /// The response ended (normally, at the token limit, or cancelled) with its metrics.
    case finished(GenerationMetrics)
    /// The response failed. Metrics are present when generation had started.
    case failed(InferenceError, GenerationMetrics?)
}

/// The live number shown beside a streaming response.
public struct GenerationProgress: Hashable, Sendable {
    /// Tokens generated so far, including thinking.
    public var outputTokens: Int
    /// Generation tokens per second so far. `nil` until it can be computed.
    public var tokensPerSecond: Double?

    public init(outputTokens: Int, tokensPerSecond: Double?) {
        self.outputTokens = outputTokens
        self.tokensPerSecond = tokensPerSecond
    }
}

/// Speed and token counts for one response, as measured by the app's wrapper around the
/// engine. Definitions are in docs/spec/analytics.md. Holds no conversation content: every
/// field is a number or one of a fixed set of words. The tool and image fields are counts.
/// None names a tool, a server, a file or a folder.
public struct GenerationMetrics: Hashable, Codable, Sendable {
    public var promptTokens: Int
    /// Of `promptTokens`, how many were reused from the prompt cache.
    public var promptTokensCached: Int
    /// Tokens generated, including thinking.
    public var outputTokens: Int
    /// Model load time, if this response triggered a load.
    public var loadMs: Double?
    /// Time from the request reaching the engine to the first generated token.
    public var ttftMs: Double?
    /// Time spent processing the prompt.
    public var promptMs: Double?
    /// Time from the first token to the last.
    public var generationMs: Double
    /// Tokens actually processed (prompt minus cached) per second of prompt time.
    public var promptTPS: Double?
    /// `outputTokens ÷ generation time`. The headline number.
    public var generationTPS: Double?
    public var peakMemoryBytes: Int64?
    public var stopReason: StopReason
    /// Context size in effect.
    public var contextWindow: Int?
    /// How many tool definitions were in the prompt. 0 for a plain chat.
    public var toolsOffered: Int
    /// How many tool calls the model made in this response that the engine accepted.
    public var toolCalls: Int
    /// How many tool calls the model wrote in this response that the engine refused.
    public var toolCallsRejected: Int
    /// How many images the model was shown in this prompt.
    public var images: Int
    /// Where the response was asked for.
    public var origin: GenerationOrigin

    public init(
        promptTokens: Int = 0,
        promptTokensCached: Int = 0,
        outputTokens: Int = 0,
        loadMs: Double? = nil,
        ttftMs: Double? = nil,
        promptMs: Double? = nil,
        generationMs: Double = 0,
        promptTPS: Double? = nil,
        generationTPS: Double? = nil,
        peakMemoryBytes: Int64? = nil,
        stopReason: StopReason = .end,
        contextWindow: Int? = nil,
        toolsOffered: Int = 0,
        toolCalls: Int = 0,
        toolCallsRejected: Int = 0,
        images: Int = 0,
        origin: GenerationOrigin = .window
    ) {
        self.promptTokens = promptTokens
        self.promptTokensCached = promptTokensCached
        self.outputTokens = outputTokens
        self.loadMs = loadMs
        self.ttftMs = ttftMs
        self.promptMs = promptMs
        self.generationMs = generationMs
        self.promptTPS = promptTPS
        self.generationTPS = generationTPS
        self.peakMemoryBytes = peakMemoryBytes
        self.stopReason = stopReason
        self.contextWindow = contextWindow
        self.toolsOffered = toolsOffered
        self.toolCalls = toolCalls
        self.toolCallsRejected = toolCallsRejected
        self.images = images
        self.origin = origin
    }

    /// Responses with fewer output tokens than this are stored but left out of averages,
    /// because their rates are noise.
    public static let minimumTokensForAverages = 8

    public var countsTowardAverages: Bool { outputTokens >= Self.minimumTokensForAverages }

    /// Whether the response counts toward the averages of prompt speed and of time to first
    /// token. A response to a prompt with images does not: processing an image is slow and
    /// is not text, so it would skew both. Generation speed is not affected by images and
    /// goes by `countsTowardAverages` alone.
    public var countsTowardPromptAverages: Bool { countsTowardAverages && images == 0 }
}

/// One row of the `generations` table. This is the only thing an anonymous chat may write
/// to disk, so it has no field that holds, or is derived from, conversation text, and no
/// reference to a chat. Do not add one.
public struct GenerationRecord: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var createdAt: Date
    /// `ModelRef.analyticsKey`: repository and revision.
    public var modelRef: String
    /// Version of the MLX library in use.
    public var engineVersion: String
    /// For example `8bit`.
    public var quantization: String?
    public var anonymous: Bool
    public var metrics: GenerationMetrics
    public var appVersion: String

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        modelRef: String,
        engineVersion: String,
        quantization: String?,
        anonymous: Bool,
        metrics: GenerationMetrics,
        appVersion: String
    ) {
        self.id = id
        self.createdAt = createdAt
        self.modelRef = modelRef
        self.engineVersion = engineVersion
        self.quantization = quantization
        self.anonymous = anonymous
        self.metrics = metrics
        self.appVersion = appVersion
    }
}
