import AppCore
import Foundation

/// What the UI talks to. Implemented by the `InferenceService` actor, which owns the models
/// in memory and decides what runs when. View-model tests use a fake.
///
/// Model lifecycle rules are in docs/spec/inference.md: several responses at once, up to a
/// limit, each chat model staying in memory while there is room for it, load on first use,
/// stay loaded until idle.
public protocol InferenceServing: Sendable {
    /// Version of the engine library, stored as `generations.engine_version`.
    var engineVersion: String { get }

    /// Generate a reply. Events arrive in the order documented on `GenerationEvent`; the
    /// stream always ends with `.finished` or `.failed`.
    ///
    /// Responses run several at once, up to the limit `setResponsesAtOnce(_:)` sets, in the
    /// order they were asked for. One that cannot start yet, because the limit is reached,
    /// its model has to wait for room in memory, or an image or video is being made, waits
    /// its turn and emits `.queued`. If `model` is not in memory it is loaded first,
    /// emitting `.loading`. If the conversation does not fit in the context window its
    /// oldest turns are left out, and `.contextTrimmed` says where what the model sees now
    /// begins.
    ///
    /// A request that offers tools (`request.tools`) may be answered with `.toolCall`
    /// events. Nothing is run here: the caller runs the calls and asks again with their
    /// results, which is what `AgentTools.ToolLoop` does. A model whose chat template has
    /// no tool support fails such a request with `.toolsNotSupported` before it is loaded.
    ///
    /// A user message's images are shown to a model that takes images
    /// (`ModelDescriptor.supportsImages`). One that does not is sent the conversation
    /// without the images of earlier messages, and fails a request whose message to be
    /// answered has any with `.imagesNotSupported`, before it is loaded.
    ///
    /// The call itself only puts the request in line and returns: it never waits.
    ///
    /// Ending iteration early (the consuming task is cancelled or the stream is dropped)
    /// cancels the generation, the same as `cancelGeneration`.
    func generate(_ request: GenerationRequest, using model: ModelDescriptor) -> AsyncStream<GenerationEvent>

    /// How `model` compares with this Mac's memory. `generate` refuses a model that is too
    /// large unless the request sets `allowsOversizedModel`; a tight one is loaded, and
    /// warning the user first is the caller's job. Rules are in docs/spec/inference.md,
    /// "Memory check before loading".
    func memoryAssessment(for model: ModelDescriptor) -> MemoryAssessment

    /// Makes one image with an image model (`ModelDescriptor.isImageModel`), for the
    /// `generate_image` tool. See docs/spec/image-generation.md.
    ///
    /// It waits its turn behind the responses and images asked for before it, and runs
    /// alone: once every response asked for before it has ended, with nothing beside it.
    /// The image model is loaded first when it is not in memory, which `progress` reports;
    /// the chat models are freed first only when they do not fit in this Mac's memory
    /// beside it.
    ///
    /// Throws `InferenceError`, or `CancellationError` when the calling task is cancelled:
    /// while it waits, between two denoising steps, or before the pixels are made.
    func generateImage(
        _ request: ImageGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws -> GeneratedPixels

    /// Makes one video with a video model (`ModelDescriptor.isVideoModel`), for the
    /// `generate_video` tool. See docs/spec/video-generation.md.
    ///
    /// It waits its turn behind the responses, images and videos asked for before it, and
    /// runs alone, as an image does. The video model is loaded first when it is not in
    /// memory, which `progress` reports; the models already in memory are freed first only
    /// when they do not fit in this Mac's memory beside it.
    ///
    /// Throws `InferenceError`, or `CancellationError` when the calling task is cancelled:
    /// while it waits, between two denoising steps, or before the frames are made.
    func generateVideo(
        _ request: VideoGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> GeneratedVideo

    /// Stop the generation for this conversation, whether running or queued. A running
    /// generation stops within one token and still emits `.finished` with the metrics for
    /// what was produced, with stop reason `.cancelled`.
    func cancelGeneration(conversationID: UUID) async

    /// Forget a conversation: cancel its generation and clear its prompt cache. Called when
    /// a chat window closes, and always for anonymous chats.
    func discardConversation(_ id: UUID) async

    /// The number of tokens in the prompt `request` would be given if it were sent to
    /// `model` now: the model's own chat template applied to the system prompt, the tools
    /// and every message, images included, and counted by its tokenizer. It is the count
    /// `generate` makes of a prompt that may not fit (docs/spec/inference.md, "Context
    /// overflow"). The context meter asks for it once typing pauses (docs/spec/ui.md,
    /// "Context meter").
    ///
    /// It is answered only when that costs no one anything: `model` is in memory, and no
    /// response, image or video is running or waiting. Otherwise, and when the count fails,
    /// the answer is `nil`. It never loads a model and never waits in line. A response asked
    /// for while it counts starts as soon as it is done. Nothing of the request is kept or
    /// logged.
    func countPromptTokens(for request: GenerationRequest, using model: ModelDescriptor) async -> Int?

    /// Free every chat model now, and the image model and the video model with them.
    func unloadModel() async

    /// How long the models stay loaded after the last response. `nil` means never unload.
    func setIdleUnloadInterval(_ interval: Duration?) async

    /// How many responses may run at once, at least one. Images and videos run alone
    /// whatever it is.
    func setResponsesAtOnce(_ count: Int) async
}

extension InferenceServing {

    /// What a service that was given no image engine answers: no image can be made.
    public static var noImageEngineReason: String { "This copy of the app cannot make images." }

    /// What a service that was given no video engine answers: no video can be made.
    public static var noVideoEngineReason: String { "This copy of the app cannot make videos." }

    /// A service that cannot count without a cost counts nothing, and the context meter
    /// keeps its estimate.
    public func countPromptTokens(for request: GenerationRequest, using model: ModelDescriptor) async -> Int? {
        nil
    }

    /// A service without a video engine makes no video.
    public func generateVideo(
        _ request: VideoGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> GeneratedVideo {
        throw InferenceError.modelUnavailable(reason: Self.noVideoEngineReason)
    }

    /// A service without an image engine makes no image.
    public func generateImage(
        _ request: ImageGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws -> GeneratedPixels {
        throw InferenceError.modelUnavailable(reason: Self.noImageEngineReason)
    }
}
