import Foundation

/// How a model folder was classified. See docs/spec/models.md, "Classifying a model".
public enum ModelFormat: String, Codable, Sendable, CaseIterable {
    /// `config.json`, tokenizer files and `*.safetensors`, converted for MLX.
    case mlx
    /// Plain safetensors that were never converted for MLX. Attempted if the architecture is supported.
    case safetensors
    /// GGUF files. Never supported (decision 0002).
    case gguf
    /// A text-to-image model the app runs for the `generate_image` tool, whole on disk
    /// (docs/spec/image-generation.md). Not a chat model: it is never selectable in the picker.
    case imageGeneration = "image_generation"
    /// A text-to-video model the app runs for the `generate_video` tool, whole on disk and
    /// with its text encoder installed beside it (docs/spec/video-generation.md). Not a chat
    /// model: it is never selectable in the picker.
    case videoGeneration = "video_generation"
    /// No snapshot, or files still downloading.
    case incomplete
    /// Anything else.
    case unsupported
}

/// Whether a model can be selected in the picker.
public enum ModelAvailability: Hashable, Codable, Sendable {
    case available
    /// Not selectable. `reason` is shown to the user verbatim.
    case unavailable(reason: String)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// A compatible text encoder and the memory needed by the video model with this encoder.
/// See docs/spec/models.md, "Video models".
public struct VideoEncoder: Hashable, Codable, Sendable {
    public let ref: ModelRef
    public let directory: URL
    public var pairMemoryBytes: Int64?

    public init(ref: ModelRef, directory: URL, pairMemoryBytes: Int64? = nil) {
        self.ref = ref
        self.directory = directory
        self.pairMemoryBytes = pairMemoryBytes
    }
}

/// Everything the app knows about one model on disk. Produced by `ModelCatalog`, consumed by
/// the picker (`AppUI`) and the engine (`Inference`).
public struct ModelDescriptor: Identifiable, Hashable, Codable, Sendable {
    public var ref: ModelRef
    /// The snapshot directory holding the model's files. `nil` when there is no snapshot.
    public var directory: URL?
    public var format: ModelFormat
    public var availability: ModelAvailability
    /// `quantization.bits` from `config.json`, when present.
    public var quantizationBits: Int?
    /// Real size of the snapshot's files in bytes, links followed.
    public var sizeOnDisk: Int64
    /// The bytes of weights that loading the model reads into memory, when the engine knows
    /// that to be less than the size on disk: a model that keeps part of itself on disk.
    /// `nil` for every other model, whose size on disk stands in for its memory.
    public var memoryBytes: Int64?
    /// False for base models with no chat template: listed as "completion only".
    public var hasChatTemplate: Bool
    /// Whether the model's chat template can describe tools to the model, which an agent
    /// chat needs. See docs/spec/models.md, "Tool support".
    public var supportsTools: Bool
    /// Whether the engine can show the model images: its files describe a vision model of a
    /// kind the engine implements. See docs/spec/models.md, "Image support".
    public var supportsImages: Bool
    /// `max_position_embeddings` from `config.json`, when present.
    public var contextLength: Int?
    /// `model_type` from `config.json`, when present. For an image model, the pipeline it
    /// is (`_class_name` in `model_index.json`): `Flux2KleinPipeline` or `ZImagePipeline`.
    /// For a video model, `LTX-2.3`.
    public var modelType: String?
    /// All compatible encoders in the catalog, narrowed to one for a video request.
    public var videoEncoders: [VideoEncoder]
    public var textEncoderDirectory: URL? { videoEncoders.first?.directory }
    /// The model's own generation defaults, read from `generation_config.json` when present.
    public var generationDefaults: GenerationSettingsOverrides

    public init(
        ref: ModelRef,
        directory: URL?,
        format: ModelFormat,
        availability: ModelAvailability,
        quantizationBits: Int? = nil,
        sizeOnDisk: Int64 = 0,
        memoryBytes: Int64? = nil,
        hasChatTemplate: Bool = false,
        supportsTools: Bool = false,
        supportsImages: Bool = false,
        contextLength: Int? = nil,
        modelType: String? = nil,
        videoEncoders: [VideoEncoder] = [],
        generationDefaults: GenerationSettingsOverrides = .init()
    ) {
        self.ref = ref
        self.directory = directory
        self.format = format
        self.availability = availability
        self.quantizationBits = quantizationBits
        self.sizeOnDisk = sizeOnDisk
        self.memoryBytes = memoryBytes
        self.hasChatTemplate = hasChatTemplate
        self.supportsTools = supportsTools
        self.supportsImages = supportsImages
        self.contextLength = contextLength
        self.modelType = modelType
        self.videoEncoders = videoEncoders
        self.generationDefaults = generationDefaults
    }

    public var id: ModelRef { ref }

    /// Qwen4-35B-A3B uses the Qwen4-Exp backbone with a new chat encoding.
    public static let qwen4MoEType = "qwen4_moe"

    /// The name shown in the picker.
    public var displayName: String { ref.repoID }

    /// Whether this is an image model the `generate_image` tool can use: one the app runs,
    /// with every file there.
    public var isImageModel: Bool { format == .imageGeneration }

    /// Whether this is a video model the `generate_video` tool can use: one the app runs,
    /// with every file there, its text encoder's included.
    public var isVideoModel: Bool { format == .videoGeneration && textEncoderDirectory != nil }

    /// The image models that can start from a picture and change it, by pipeline. FLUX.2
    /// klein can (it reads reference pictures); Z-Image Turbo makes images from a prompt
    /// alone. See docs/spec/image-generation.md, "Changing a picture".
    public static let editingImagePipelines: Set<String> = ["Flux2KleinPipeline"]

    /// Whether this is an image model that can change a picture it is given
    /// (`ImageGenerationRequest.references`).
    public var editsImages: Bool {
        isImageModel && modelType.map(Self.editingImagePipelines.contains) == true
    }

    /// For example `8bit`. This is what `generations.quantization` stores.
    public var quantizationLabel: String? { quantizationBits.map { "\($0)bit" } }
}
