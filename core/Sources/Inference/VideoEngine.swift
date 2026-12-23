import AppCore
import Foundation

/// The small protocol the video model sits behind, as `ImageEngine` is for image models. See
/// docs/spec/video-generation.md.
///
/// It keeps MLX types out of the rest of the app and lets tests use a scripted engine with
/// no weights. A video engine does no scheduling of its own: `InferenceService` serializes
/// calls, decides when the weights are loaded and freed, and checks memory first.
public protocol VideoEngine: Sendable {
    /// Reads the video model into memory, replacing any already loaded.
    ///
    /// - Parameters:
    ///   - directory: The video model's snapshot folder, in the layout it is published in:
    ///     the LTX-2.3 checkpoint in
    ///     `split/diffusion_models/` and the ×2 latent upscaler in
    ///     `split/latent_upscale_models/` (`LTXVideoCheckpoint`).
    ///   - textEncoder: The snapshot folder of the text encoder the video model reads prompts
    ///     with (`ModelDescriptor.textEncoderDirectory`), an MLX conversion of Gemma 3 12B.
    ///   - progress: Told how much is loaded, 0...1.
    ///
    /// Throws `InferenceError`.
    func load(_ directory: URL, textEncoder: URL, progress: @escaping @Sendable (Double) -> Void) async throws

    /// Frees the weights.
    func unload() async

    /// Makes one video. Throws `InferenceError` when no model is loaded or generation fails,
    /// and `CancellationError` when the calling task is cancelled, which is checked at least
    /// once per denoising step.
    func generate(
        _ request: VideoGenerationRequest,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> GeneratedVideo

    /// Peak memory since the last `resetPeakMemory()`, if the engine can report it.
    func peakMemoryBytes() async -> Int64?

    func resetPeakMemory() async
}
