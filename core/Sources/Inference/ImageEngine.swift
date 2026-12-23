import AppCore
import Foundation

/// The small protocol the image model sits behind, as `Engine` is for chat models. See
/// docs/spec/image-generation.md.
///
/// It keeps MLX types out of the rest of the app and lets tests use a scripted engine with
/// no weights. An image engine does no scheduling of its own: `ImageService` serializes
/// calls, decides when the weights are loaded and freed, and checks memory first.
public protocol ImageEngine: Sendable {
    /// Reads the image model in `directory` into memory, replacing any already loaded.
    /// `directory` is a snapshot folder in the layout the model is published in
    /// (`model_index.json`, `transformer/`, `text_encoder/`, `tokenizer/`, `vae/`,
    /// `scheduler/`). Reports progress 0...1. Throws `InferenceError`.
    func load(_ directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws

    /// Frees the weights.
    func unload() async

    /// Makes one image. Throws `InferenceError` when no model is loaded or generation
    /// fails, and `CancellationError` when the calling task is cancelled, which is checked
    /// at least once per denoising step.
    func generate(
        _ request: ImageGenerationRequest,
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws -> GeneratedPixels

    /// Peak memory since the last `resetPeakMemory()`, if the engine can report it.
    func peakMemoryBytes() async -> Int64?

    func resetPeakMemory() async
}
