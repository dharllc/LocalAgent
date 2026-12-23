import AppCore
import Foundation
import MLXLLM
import MLXVLM

/// Facts about the MLX library that the rest of the app needs, with no MLX types attached.
public enum MLXSupport {
    /// The engine library and its version, stored with every response's metrics.
    ///
    /// This must match the version of `mlx-swift-lm` in `Package.resolved`; a test compares
    /// the two, so an upgrade cannot leave it stale.
    public static let engineVersion = "mlx-swift-lm 3.32.3"

    /// Whether the library implements this `model_type` (the value in a model's
    /// `config.json`), so the model can be loaded as a language model.
    ///
    /// This asks the library's own registry of language model types rather than a copied
    /// list, and adds the architectures the app implements itself (`Qwen4ExpModel`,
    /// `Inkling2Model`). It is `async` because that registry is an actor. It reads no files
    /// and loads nothing.
    public static func isArchitectureSupported(_ modelType: String) async -> Bool {
        if ImageSupport.inAppArchitectures.contains(modelType) { return true }
        return await LLMTypeRegistry.shared.contains(modelType)
    }

    /// Whether the engine can show `model` images: its files describe a vision model that
    /// the library's vision factory implements, or it is an architecture of the app's own
    /// that takes images. The rule is `ImageSupport`'s; this only says what the library
    /// implements. Reads `config.json` and looks for a processor configuration; loads
    /// nothing.
    public static func takesImages(_ model: ModelDescriptor) async -> Bool {
        await ImageSupport.takesImages(model, library: visionLibrary)
    }

    /// Why the engine does not load `model` as the vision model its files describe, when
    /// the reason is its input processor: one that builds its prompt from the last message
    /// alone, or one the library does not have. A sentence for the picker, for a model the
    /// engine cannot run as a language model either. `nil` for every other model. The rule
    /// is `ImageSupport`'s, and what is known of each processor is
    /// `LibraryVisionProcessors`. Reads the same small files as `takesImages`.
    public static func unsupportedReason(for model: ModelDescriptor) async -> String? {
        await ImageSupport.refusal(of: model, library: visionLibrary)
    }

    /// What `ImageSupport` asks of the library, answered by the library itself: its
    /// registry of vision model types, and the one resolver it has (in the pinned version)
    /// that makes up a processor configuration for a checkpoint that ships none, which is
    /// what Qwen3.5 checkpoints do.
    static let visionLibrary = ImageSupport.Library(
        implementsVisionModel: { await VLMTypeRegistry.shared.contains($0) },
        reconstructedProcessor: { modelType, configJSON in
            let context = VLMProcessorLoadingContext(modelId: "", modelType: modelType, configurationData: configJSON)
            return (try? Qwen35ProcessorLoadingResolver().fallbackProcessorConfiguration(for: context))?.processorType
        }
    )

    /// The bytes of weights that `model` keeps in memory once loaded, when that is less
    /// than its size on disk: for a model that keeps part of itself on disk, as Qwen4-Exp
    /// does with its n-gram table, that has parts the app does not use, as Inkling 2 does
    /// with its draft head, or that is loaded at a lower precision than it is stored in, as
    /// Z-Image's released transformer is, or a video model, which leaves its checkpoint's
    /// encoders unread and reads its text encoder from a second folder. `nil` for every other
    /// model. Reads only the weight files' tables of contents.
    public static func memoryBytes(of model: ModelDescriptor) -> Int64? {
        Qwen4ExpCheckpoint.bytesInMemory(of: model) ?? Inkling2Checkpoint.bytesInMemory(of: model)
            ?? ZImageCheckpoint.bytesInMemory(of: model) ?? LTXVideoCheckpoint.bytesInMemory(of: model)
    }
}
