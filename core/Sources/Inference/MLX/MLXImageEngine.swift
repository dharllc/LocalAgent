import AppCore
import Foundation
import MLX

/// The image engine: FLUX.2 [klein] or Z-Image on MLX, in the app's own process.
///
/// It makes one image from a text prompt with the model in a snapshot folder in the layout
/// the model is published in, `black-forest-labs/FLUX.2-klein-4B` or `Tongyi-MAI/Z-Image-Turbo`
/// (or a fine-tune of it), whichever the folder's `model_index.json` names. Each is the app's
/// own port (`Flux2KleinModel`, `ZImageModel`; docs/spec/inference.md, "FLUX.2 klein" and
/// "Z-Image"): `mlx-swift-lm` has no image models. FLUX.2 klein can also start from pictures
/// (`ImageGenerationRequest.references`); Z-Image refuses a request that has any.
///
/// As `ImageEngine` says, it does no scheduling: it is an actor, so calls run one at a
/// time, but when to load and unload, and whether the weights fit, is `ImageService`'s to
/// decide. A step of denoising runs to its end once begun; cancellation is noticed between
/// steps.
///
/// **No network**, and nothing written to disk. **The prompt and the pictures are never
/// logged**, and are in no error this throws: errors name files, fields and sizes.
public actor MLXImageEngine: ImageEngine {
    private let settings: Flux2KleinSettings
    private let zImageSettings: ZImageSettings
    private let precision: DType
    private var model: (any LoadedImageModel)?

    /// An engine for the released models. Nothing is read until `load`.
    public init() {
        self.init(settings: .released, precision: .bfloat16)
    }

    /// - Parameters:
    ///   - settings: The FLUX.2 pipeline's numbers that are not in the checkpoint.
    ///   - zImageSettings: The Z-Image pipeline's.
    ///   - precision: What the weights are rounded to and the model computes in: bfloat16,
    ///     as the released weights are stored and the reference runs them. The tests also
    ///     run the small fixture models in 32-bit floats.
    init(settings: Flux2KleinSettings, zImageSettings: ZImageSettings = .released, precision: DType) {
        self.settings = settings
        self.zImageSettings = zImageSettings
        self.precision = precision
    }

    public func load(_ directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        // The old weights go first, so that the two models are never in memory together.
        unload()
        let kind = ImagePipelineKind.of(directory)
        let missing =
            kind == .zImage
            ? ZImageCheckpoint.missingFiles(in: directory) : Flux2KleinCheckpoint.missingFiles(in: directory)
        guard missing.isEmpty else {
            throw InferenceError.modelFilesMissing(detail: missing.joined(separator: ", "))
        }
        progress(0)
        do {
            if kind == .zImage {
                model = try await ZImageModel.load(
                    from: directory,
                    settings: zImageSettings,
                    precision: precision,
                    progress: progress
                )
            } else {
                model = try await Flux2KleinModel.load(
                    from: directory,
                    settings: settings,
                    precision: precision,
                    progress: progress
                )
            }
        } catch {
            MLX.Memory.clearCache()
            throw Flux2ConfigurationError.loadFailure(error)
        }
        progress(1)
    }

    /// Frees the weights, and with them the buffers MLX kept from the last generation for
    /// the next one to use. (A generation does not empty that cache itself: as with the
    /// chat engine, it is emptied when the model goes.)
    public func unload() {
        guard model != nil else { return }
        model = nil
        MLX.Memory.clearCache()
    }

    public func generate(
        _ request: ImageGenerationRequest,
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws -> GeneratedPixels {
        guard let model else {
            throw InferenceError.generationFailed(detail: "no image model is loaded")
        }
        guard request.references.isEmpty || model.startsFromPictures else {
            throw InferenceError.generationFailed(detail: "this image model cannot start from a picture")
        }
        let geometry = try Flux2Geometry(of: request)
        let steps = request.steps ?? model.standardSteps
        do {
            return try withError {
                try model.image(for: request, steps: steps, geometry: geometry, progress: progress)
            }
        } catch let error as CancellationError {
            throw error
        } catch let error as InferenceError {
            // A picture that cannot be read: the error names its size at most.
            throw error
        } catch {
            // An error of MLX's own: it describes arrays and shapes, never the prompt.
            throw InferenceError.generationFailed(detail: String(describing: error))
        }
    }

    public func peakMemoryBytes() -> Int64? {
        Int64(MLX.Memory.peakMemory)
    }

    public func resetPeakMemory() {
        MLX.GPU.resetPeakMemory()
    }
}
