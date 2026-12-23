import AppCore
import Foundation
import MLX

/// The video engine: LTX-2.3, a transformer that makes a video and its sound together, on MLX
/// in the app's own process. See docs/spec/video-generation.md.
///
/// It makes one video with sound from a text prompt with the checkpoint and latent upscaler
/// in one folder, reading the prompt with Gemma 3 12B from a second folder. The model is the
/// app's own port (`LTXVideoModel`; docs/spec/inference.md, "LTX-2.3 (video)"):
/// `mlx-swift-lm` has no video models.
///
/// As `VideoEngine` says, it does no scheduling: it is an actor, so calls run one at a time,
/// but when to load and unload, and whether the weights fit, is `InferenceService`'s to
/// decide. A step of denoising runs to its end once begun; cancellation is noticed between
/// steps.
///
/// **No network**, and nothing written to disk. **The prompt is never logged**, and is in no
/// error this throws: errors name files, fields and sizes.
public actor MLXVideoEngine: VideoEngine {
    private let settings: LTXVideoSettings
    private var model: LTXVideoModel?

    /// An engine for the released model. Nothing is read until `load`.
    public init() {
        self.init(settings: .released)
    }

    init(settings: LTXVideoSettings) {
        self.settings = settings
    }

    public func load(_ directory: URL, textEncoder: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        // The old weights go first, so that two models are never in memory together.
        unload()
        let missing = LTXVideoCheckpoint.missingFiles(in: directory, textEncoder: textEncoder)
        guard missing.isEmpty else {
            throw InferenceError.modelFilesMissing(detail: missing.joined(separator: ", "))
        }
        progress(0)
        do {
            let tokenizer = try await LTXGemma.tokenizer(in: textEncoder)
            model = try withError {
                try LTXVideoModel.load(
                    from: directory,
                    textEncoder: textEncoder,
                    tokenizer: tokenizer,
                    settings: settings,
                    progress: progress
                )
            }
        } catch {
            MLX.Memory.clearCache()
            throw Self.loadFailure(error)
        }
        progress(1)
    }

    /// Frees the weights, and with them the buffers MLX kept from the last generation.
    public func unload() {
        guard model != nil else { return }
        model = nil
        MLX.Memory.clearCache()
    }

    public func generate(
        _ request: VideoGenerationRequest,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> GeneratedVideo {
        guard let model else {
            throw InferenceError.generationFailed(detail: "no video model is loaded")
        }
        let geometry = try LTXVideoGeometry(of: request)
        do {
            return try withError {
                try model.video(for: request, geometry: geometry, progress: progress)
            }
        } catch let error as CancellationError {
            MLX.Memory.clearCache()
            throw error
        } catch let error as InferenceError {
            MLX.Memory.clearCache()
            throw error
        } catch {
            MLX.Memory.clearCache()
            // An error of MLX's own, or of a file: it describes arrays, shapes and files,
            // never the prompt.
            throw InferenceError.generationFailed(detail: String(describing: error))
        }
    }

    public func peakMemoryBytes() -> Int64? {
        Int64(MLX.Memory.peakMemory)
    }

    public func resetPeakMemory() {
        MLX.GPU.resetPeakMemory()
    }

    /// A load's failure as the error the app shows: a weight's names it.
    static func loadFailure(_ error: any Error) -> InferenceError {
        if let error = error as? LTXVideoLoadError { return .loadFailed(detail: error.description) }
        return Flux2ConfigurationError.loadFailure(error)
    }
}
