import AppCore
import Foundation

// What a Z-Image checkpoint's config files say the model is built from, and the few numbers of
// the pipeline that no file of the checkpoint states.
//
// The checkpoint is `Tongyi-MAI/Z-Image-Turbo` (Apache-2.0), in the layout it is published in:
// a folder for each part, each with a config file of its own, or a fine-tune of it in the same
// layout. Field names are the files'; defaults are those of diffusers (Apache-2.0:
// `ZImageTransformer2DModel`, `AutoencoderKL`, `ZImagePipeline`), cross-read with the MLX
// implementation in mflux (github.com/filipstrand/mflux, MIT: `ZImageTransformer`, `VAE` and
// `TextEncoder` under `src/mflux/models/z_image/`). See docs/spec/inference.md, "Z-Image".

/// Which image pipeline a folder is, by the `_class_name` of its `model_index.json`.
enum ImagePipelineKind: String, Equatable, Sendable, CaseIterable {
    /// FLUX.2 [klein], step-distilled (`Flux2KleinModel`).
    case flux2Klein = "Flux2KleinPipeline"
    /// Z-Image, Turbo or a fine-tune of it (`ZImageModel`).
    case zImage = "ZImagePipeline"

    /// The pipeline `model_index.json` names. Throws for one the app does not run, naming
    /// the file, never anything else.
    init(modelIndexJSON: Data) throws {
        struct File: Decodable {
            var className: String?

            private enum CodingKeys: String, CodingKey {
                case className = "_class_name"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: modelIndexJSON, file: "model_index.json")
        guard let kind = file.className.flatMap(Self.init(rawValue:)) else {
            throw Flux2ConfigurationError.invalid("model_index.json does not describe a pipeline the app runs")
        }
        self = kind
    }

    /// The pipeline of the folder at `directory`, or `nil` when it has no readable
    /// `model_index.json` that names one.
    static func of(_ directory: URL) -> ImagePipelineKind? {
        guard let data = try? Data(contentsOf: directory.appending(path: "model_index.json")) else { return nil }
        return try? ImagePipelineKind(modelIndexJSON: data)
    }
}

/// `transformer/config.json` of a `ZImageTransformer2DModel`.
struct ZImageTransformerConfiguration: Equatable, Sendable {
    /// Channels of a latent pixel.
    var inChannels: Int
    /// The width of every token in the transformer.
    var dimensions: Int
    /// The main blocks, which run image and caption as one sequence.
    var layers: Int
    /// Blocks of each kind that refine the image alone (with the timestep) and the caption
    /// alone (without), before the two are joined.
    var refinerLayers: Int
    var heads: Int
    /// The width of the text encoder's features.
    var captionDimensions: Int
    /// The epsilon of every root-mean-square normalization but those of queries and keys.
    var epsilon: Double
    var rotaryTheta: Double
    /// How the head's dimensions are shared between the three position axes.
    var rotaryAxes: [Int]
    /// What a time between 0 and 1 is multiplied by before it is embedded.
    var timeScale: Double

    /// Latent pixels to a side of one token. The released model has one patch size.
    static let patchSize = 2

    var headDimensions: Int { dimensions / heads }
    /// The features of a token as it is patched: four latent pixels.
    var patchChannels: Int { Self.patchSize * Self.patchSize * inChannels }
    /// The hidden width of a feed-forward layer: `int(dim / 3 * 8)` in diffusers.
    var feedForwardSize: Int { Int(Double(dimensions) / 3 * 8) }
    /// The width of the timestep's embedding, which sets the modulation of every block: the
    /// smaller of the model's width and 256 (`ADALN_EMBED_DIM`).
    var timeDimensions: Int { min(dimensions, 256) }

    init(configJSON: Data) throws {
        struct File: Decodable {
            var patchSizes: [Int]?
            var framePatchSizes: [Int]?
            var inChannels: Int?
            var dimensions: Int?
            var layers: Int?
            var refinerLayers: Int?
            var heads: Int?
            var keyValueHeads: Int?
            var epsilon: Double?
            var queryKeyNorm: Bool?
            var captionDimensions: Int?
            var rotaryTheta: Double?
            var timeScale: Double?
            var rotaryAxes: [Int]?
            var siglipDimensions: Int?

            private enum CodingKeys: String, CodingKey {
                case patchSizes = "all_patch_size"
                case framePatchSizes = "all_f_patch_size"
                case inChannels = "in_channels"
                case dimensions = "dim"
                case layers = "n_layers"
                case refinerLayers = "n_refiner_layers"
                case heads = "n_heads"
                case keyValueHeads = "n_kv_heads"
                case epsilon = "norm_eps"
                case queryKeyNorm = "qk_norm"
                case captionDimensions = "cap_feat_dim"
                case rotaryTheta = "rope_theta"
                case timeScale = "t_scale"
                case rotaryAxes = "axes_dims"
                case siglipDimensions = "siglip_feat_dim"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: configJSON, file: "transformer/config.json")
        // The defaults of diffusers' `ZImageTransformer2DModel`, where the released config
        // states nothing else.
        inChannels = file.inChannels ?? 16
        dimensions = file.dimensions ?? 3840
        layers = file.layers ?? 30
        refinerLayers = file.refinerLayers ?? 2
        heads = file.heads ?? 30
        captionDimensions = file.captionDimensions ?? 2560
        epsilon = file.epsilon ?? 1e-5
        rotaryTheta = file.rotaryTheta ?? 256
        rotaryAxes = file.rotaryAxes ?? [32, 48, 48]
        timeScale = file.timeScale ?? 1000

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid("transformer/config.json: \(message)") }
        }
        try require(
            (file.patchSizes ?? [2]) == [Self.patchSize] && (file.framePatchSizes ?? [1]) == [1],
            "the only patch sizes supported are 2 and a frame patch size of 1"
        )
        try require(
            inChannels > 0 && dimensions > 0 && heads > 0 && captionDimensions > 0 && dimensions % heads == 0,
            "sizes must be positive, and the width a multiple of the heads"
        )
        try require((file.keyValueHeads ?? heads) == heads, "n_kv_heads must equal n_heads")
        try require(file.queryKeyNorm != false, "a model without qk_norm is not supported")
        try require(file.siglipDimensions == nil, "the Omni model, with image inputs, is not supported")
        try require(layers > 0 && layers <= 256 && refinerLayers >= 0 && refinerLayers <= 64, "bad depth")
        try require(epsilon > 0 && rotaryTheta > 0 && timeScale > 0, "eps, rope_theta and t_scale must be positive")
        try require(
            rotaryAxes.count == 3 && rotaryAxes.allSatisfy { $0 > 0 && $0 % 2 == 0 }
                && rotaryAxes.reduce(0, +) == headDimensions,
            "axes_dims must be three even numbers that add up to a head's width"
        )
    }
}

/// `vae/config.json` of the `AutoencoderKL` Z-Image decodes with (FLUX.1's), as the decoder
/// that `Flux2VAEDecoder` builds. Only the decoder is built.
enum ZImageVAEConfiguration {
    /// The decoder described by the file, and the scale and shift the latents are taken back
    /// out of before it reads them.
    static func decoder(configJSON: Data) throws -> (decoder: Flux2VAEConfiguration, scale: Double, shift: Double) {
        struct File: Decodable {
            var className: String?
            var latentChannels: Int?
            var outChannels: Int?
            var blockChannels: [Int]?
            var layersPerBlock: Int?
            var groups: Int?
            var midBlockAttention: Bool?
            var postQuantConv: Bool?
            var scale: Double?
            var shift: Double?

            private enum CodingKeys: String, CodingKey {
                case className = "_class_name"
                case latentChannels = "latent_channels"
                case outChannels = "out_channels"
                case blockChannels = "block_out_channels"
                case layersPerBlock = "layers_per_block"
                case groups = "norm_num_groups"
                case midBlockAttention = "mid_block_add_attention"
                case postQuantConv = "use_post_quant_conv"
                case scale = "scaling_factor"
                case shift = "shift_factor"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: configJSON, file: "vae/config.json")
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid("vae/config.json: \(message)") }
        }
        try require((file.className ?? "AutoencoderKL") == "AutoencoderKL", "the autoencoder must be an AutoencoderKL")
        // The released file states each of these. A file that leaves one out is not the
        // released one, and guessing would hide that.
        guard let scale = file.scale, let shift = file.shift else {
            throw Flux2ConfigurationError.invalid("vae/config.json: scaling_factor and shift_factor must be given")
        }
        try require(scale > 0, "scaling_factor must be positive")
        try require(file.postQuantConv != true, "a decoder with post_quant_conv is not supported")
        try require(file.midBlockAttention != false, "a decoder without attention is not supported")
        let decoder = try Flux2VAEConfiguration(
            latentChannels: file.latentChannels ?? 16,
            outChannels: file.outChannels ?? 3,
            blockChannels: file.blockChannels ?? [128, 256, 512, 512],
            layersPerBlock: file.layersPerBlock ?? 2,
            groups: file.groups ?? 32,
            latents: .scaled
        )
        return (decoder, scale, shift)
    }
}

/// `scheduler/scheduler_config.json` of Z-Image: the flow-matching Euler scheduler with a
/// shift that does not depend on the image's size.
struct ZImageSchedulerConfiguration: Equatable, Sendable {
    /// What a sigma of 1 is as a timestep.
    var trainTimesteps: Int
    /// How far every sigma is moved towards 1: `shift * s / (1 + (shift - 1) * s)`.
    var shift: Double

    init(configJSON: Data) throws {
        struct File: Decodable {
            var trainTimesteps: Int?
            var shift: Double?
            var dynamicShifting: Bool?
            var shiftTerminal: Double?

            private enum CodingKeys: String, CodingKey {
                case trainTimesteps = "num_train_timesteps"
                case shift
                case dynamicShifting = "use_dynamic_shifting"
                case shiftTerminal = "shift_terminal"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: configJSON, file: "scheduler/scheduler_config.json")
        trainTimesteps = file.trainTimesteps ?? 1000
        shift = file.shift ?? 1

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid("scheduler/scheduler_config.json: \(message)") }
        }
        // The one schedule that is built: the released config's, a static shift.
        try require(trainTimesteps > 0, "num_train_timesteps must be positive")
        try require(shift > 0, "shift must be positive")
        try require(file.dynamicShifting != true, "dynamic shifting is not supported")
        try require(file.shiftTerminal == nil, "shift_terminal is not supported")
    }
}

/// The numbers of the Z-Image pipeline that are not in the checkpoint's files.
struct ZImageSettings: Equatable, Sendable {
    /// The most tokens of a prompt that are read. 512 in diffusers
    /// (`ZImagePipeline.__call__`, `max_sequence_length`) and mflux.
    var maximumTextTokens = 512

    /// The denoising steps the Turbo model is distilled for: eight evaluations of the
    /// transformer, its model card's "8 NFEs" (diffusers' example asks for 9 steps of an
    /// older schedule whose last step does nothing).
    var standardSteps = 8

    /// Tokens of the image and of the caption are each padded to a multiple of this.
    /// `SEQ_MULTI_OF` in diffusers.
    var sequenceMultiple = 32

    /// The epsilon of the normalization of attention's queries and keys: 1e-5 in diffusers'
    /// `ZImageTransformerBlock` and in mflux, whatever the config's `norm_eps`.
    var queryKeyNormEpsilon: Float = 1e-5

    /// Rows of an image the decoder computes at a time, to keep its memory down.
    /// 128 in mflux (`VAEBlockDecoder.STRIP_ROWS`).
    var decoderStripRows = 128

    /// Queries the decoder's attention answers at a time.
    /// 4096 in mflux (`VAEBlockDecoder.ATTENTION_CHUNK`).
    var decoderAttentionChunk = 4096

    init() {}

    /// What the published model is run with.
    static let released = ZImageSettings()

    /// The hidden state of the text encoder that is the prompt's features: the second to
    /// last (`hidden_states[-2]` in diffusers), which is the output of all its blocks but the
    /// last. Layer 0 is the embedding.
    static func hiddenLayer(of textEncoder: Flux2TextEncoderConfiguration) -> Int {
        textEncoder.layers - 1
    }

    /// Whether these settings and a checkpoint's configs describe one model.
    func validate(
        transformer: ZImageTransformerConfiguration,
        vae: Flux2VAEConfiguration,
        textEncoder: Flux2TextEncoderConfiguration
    ) throws {
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid(message) }
        }
        try require(
            maximumTextTokens > 0 && standardSteps > 0 && sequenceMultiple > 0 && queryKeyNormEpsilon > 0
                && decoderStripRows > 0 && decoderAttentionChunk > 0,
            "bad settings"
        )
        try require(textEncoder.layers >= 2, "the text encoder has no second to last hidden state")
        try require(
            textEncoder.hiddenSize == transformer.captionDimensions,
            "the text encoder's width is not the transformer's cap_feat_dim"
        )
        try require(
            transformer.inChannels == vae.latentChannels,
            "the transformer's channels are not the decoder's latent channels"
        )
    }
}
