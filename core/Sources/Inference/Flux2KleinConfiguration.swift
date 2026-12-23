import AppCore
import Foundation

// What a FLUX.2 [klein] checkpoint's config files say the model is built from, and the few
// numbers of the pipeline that no file of the checkpoint states.
//
// The checkpoint is `black-forest-labs/FLUX.2-klein-4B` (Apache-2.0), in the layout it is
// published in: a folder for each part, each with a config file of its own. Field names are
// the files'; defaults are those of the reference implementation, mflux
// (github.com/filipstrand/mflux, MIT: `Flux2Transformer`, `Flux2Decoder` and
// `Qwen3TextEncoder` under `src/mflux/models/flux2/`), cross-read with diffusers
// (Apache-2.0: `Flux2Transformer2DModel`, `AutoencoderKLFlux2`, `Flux2KleinPipeline`).
// See docs/spec/inference.md, "FLUX.2 klein".

/// Why a FLUX.2 checkpoint's config files cannot be used. The messages name files and
/// fields, never a prompt.
enum Flux2ConfigurationError: Error, Equatable {
    /// A config file is not the JSON it should be. Names the file.
    case unreadable(String)
    /// A config file describes something this port does not build.
    case invalid(String)

    /// A load's failure as the error the app shows. A config error names its file or
    /// field; anything else is described as it describes itself, which for a file that
    /// cannot be read is the file.
    static func loadFailure(_ error: any Error) -> InferenceError {
        switch error {
        case let error as InferenceError: error
        case Flux2ConfigurationError.unreadable(let file): .loadFailed(detail: "\(file) could not be read")
        case Flux2ConfigurationError.invalid(let detail): .loadFailed(detail: detail)
        default: .loadFailed(detail: String(describing: error))
        }
    }
}

/// `model_index.json`: which pipeline the folder is.
struct Flux2ModelIndex: Equatable, Sendable {
    static let pipelineClass = "Flux2KleinPipeline"

    init(json: Data) throws {
        struct File: Decodable {
            var className: String?
            var isDistilled: Bool?

            private enum CodingKeys: String, CodingKey {
                case className = "_class_name"
                case isDistilled = "is_distilled"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: json, file: "model_index.json")
        guard file.className == Self.pipelineClass else {
            throw Flux2ConfigurationError.invalid("model_index.json does not describe a \(Self.pipelineClass)")
        }
        // The base models share the pipeline class and need classifier-free guidance (two
        // passes a step, some fifty steps), which is not built.
        guard file.isDistilled == true else {
            throw Flux2ConfigurationError.invalid("model_index.json does not describe a distilled model")
        }
    }
}

/// `transformer/config.json`.
struct Flux2TransformerConfiguration: Equatable, Sendable {
    /// Channels of one packed latent token: four latent pixels of 32 channels.
    var inChannels: Int
    var outChannels: Int
    /// Blocks that keep text and image in two streams, joined only in attention.
    var doubleBlocks: Int
    /// Blocks that run text and image as one sequence.
    var singleBlocks: Int
    var heads: Int
    var headDimensions: Int
    /// The width of the text encoder's features: three hidden layers side by side.
    var textDimensions: Int
    /// The width of the sinusoidal embedding of the timestep.
    var timestepChannels: Int
    var mlpRatio: Double
    /// How the head's dimensions are shared between the four position axes.
    var rotaryAxes: [Int]
    var rotaryTheta: Double
    /// The epsilon of every normalization in the transformer.
    var epsilon: Double

    var hiddenSize: Int { heads * headDimensions }
    var feedForwardSize: Int { Int(Double(hiddenSize) * mlpRatio) }

    init(configJSON: Data) throws {
        struct File: Decodable {
            var patchSize: Int?
            var inChannels: Int?
            var outChannels: Int?
            var layers: Int?
            var singleLayers: Int?
            var headDimensions: Int?
            var heads: Int?
            var textDimensions: Int?
            var timestepChannels: Int?
            var mlpRatio: Double?
            var rotaryAxes: [Int]?
            var rotaryTheta: Double?
            var guidanceEmbeds: Bool?
            var epsilon: Double?

            private enum CodingKeys: String, CodingKey {
                case patchSize = "patch_size"
                case inChannels = "in_channels"
                case outChannels = "out_channels"
                case layers = "num_layers"
                case singleLayers = "num_single_layers"
                case headDimensions = "attention_head_dim"
                case heads = "num_attention_heads"
                case textDimensions = "joint_attention_dim"
                case timestepChannels = "timestep_guidance_channels"
                case mlpRatio = "mlp_ratio"
                case rotaryAxes = "axes_dims_rope"
                case rotaryTheta = "rope_theta"
                case guidanceEmbeds = "guidance_embeds"
                case epsilon = "eps"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: configJSON, file: "transformer/config.json")
        // The defaults of mflux's `Flux2Transformer`, which are diffusers'.
        inChannels = file.inChannels ?? 128
        outChannels = file.outChannels ?? inChannels
        doubleBlocks = file.layers ?? 5
        singleBlocks = file.singleLayers ?? 20
        headDimensions = file.headDimensions ?? 128
        heads = file.heads ?? 24
        textDimensions = file.textDimensions ?? 7680
        timestepChannels = file.timestepChannels ?? 256
        mlpRatio = file.mlpRatio ?? 3
        rotaryAxes = file.rotaryAxes ?? [32, 32, 32, 32]
        rotaryTheta = file.rotaryTheta ?? 2000
        epsilon = file.epsilon ?? 1e-6

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid("transformer/config.json: \(message)") }
        }
        try require((file.patchSize ?? 1) == 1, "patch_size must be 1")
        // The distilled model has no guidance embedding; one that has is another model.
        try require(file.guidanceEmbeds != true, "guidance_embeds is not supported")
        try require(
            inChannels > 0 && outChannels > 0 && heads > 0 && headDimensions > 0 && textDimensions > 0,
            "sizes must be positive"
        )
        try require(doubleBlocks >= 0 && singleBlocks >= 0 && doubleBlocks <= 256 && singleBlocks <= 256, "bad depth")
        try require(timestepChannels > 0 && timestepChannels % 2 == 0, "timestep_guidance_channels must be even")
        try require(mlpRatio > 0 && rotaryTheta > 0 && epsilon > 0, "ratios must be positive")
        try require(
            rotaryAxes.count == 4 && rotaryAxes.allSatisfy { $0 > 0 && $0 % 2 == 0 }
                && rotaryAxes.reduce(0, +) == headDimensions,
            "axes_dims_rope must be four even numbers that add up to attention_head_dim"
        )
    }
}

/// `vae/config.json`.
///
/// The decoder is diffusers' `Decoder`, which FLUX.2's autoencoder and FLUX.1's (Z-Image's)
/// share. They differ in what comes before it (`Latents`). FLUX.2's encoder, for the pictures
/// a new image starts from, is built from the same numbers (`Flux2VAEEncoder`); Z-Image's is
/// not built.
struct Flux2VAEConfiguration: Equatable, Sendable {
    /// How the latents the transformer works on are made into what the decoder reads.
    enum Latents: Equatable, Sendable {
        /// FLUX.2's: four latent pixels in each token's channels, normalized by statistics the
        /// checkpoint keeps (`bn`, with this epsilon), and a 1 by 1 convolution
        /// (`post_quant_conv`) before the decoder.
        case packed(batchNormEpsilon: Double)
        /// FLUX.1's autoencoder, which Z-Image decodes with: a latent image, scaled and
        /// shifted by numbers of the config (`ZImageVAEConfiguration`), read by the decoder as
        /// it is.
        case scaled
    }

    var latentChannels: Int
    var outChannels: Int
    /// Channels of the encoder's levels and the decoder's, from the finest (the image's) to
    /// the coarsest.
    var blockChannels: [Int]
    /// Residual blocks in each level of the encoder; the decoder has one more.
    var layersPerBlock: Int
    var groups: Int
    var latents: Latents

    /// The epsilon of the decoder's group normalization. Not in the file: 1e-6 in mflux's
    /// `Flux2Decoder` and in diffusers' `Decoder`.
    static let groupNormEpsilon: Float = 1e-6

    /// Image pixels to a side of one latent pixel: every level but the last doubles.
    var scale: Int { 1 << (blockChannels.count - 1) }

    /// The epsilon of the statistics FLUX.2's latents were normalized with, and `nil` for
    /// latents that were not.
    var batchNormEpsilon: Double? {
        if case .packed(let epsilon) = latents { return epsilon }
        return nil
    }

    /// A decoder of these sizes. Throws for sizes the decoder cannot be built with, naming
    /// the file.
    init(
        latentChannels: Int,
        outChannels: Int,
        blockChannels: [Int],
        layersPerBlock: Int,
        groups: Int,
        latents: Latents
    ) throws {
        self.latentChannels = latentChannels
        self.outChannels = outChannels
        self.blockChannels = blockChannels
        self.layersPerBlock = layersPerBlock
        self.groups = groups
        self.latents = latents

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid("vae/config.json: \(message)") }
        }
        try require(latentChannels > 0 && outChannels == 3, "the decoder must make three channels")
        try require(layersPerBlock > 0 && layersPerBlock <= 16 && groups > 0, "sizes must be positive")
        // Four levels make a latent pixel 8 image pixels wide, which the pipelines'
        // arithmetic (16 pixels to a token) is written for.
        try require(blockChannels.count == 4, "block_out_channels must have four levels")
        try require(blockChannels.allSatisfy { $0 > 0 && $0 % groups == 0 }, "channels must divide into the groups")
        if case .packed(let epsilon) = latents {
            try require(epsilon > 0, "batch_norm_eps must be positive")
        }
    }

    init(configJSON: Data) throws {
        struct File: Decodable {
            var inChannels: Int?
            var latentChannels: Int?
            var outChannels: Int?
            var blockChannels: [Int]?
            var layersPerBlock: Int?
            var groups: Int?
            var batchNormEpsilon: Double?
            var patchSize: [Int]?
            var midBlockAttention: Bool?
            var quantConv: Bool?
            var postQuantConv: Bool?

            private enum CodingKeys: String, CodingKey {
                case inChannels = "in_channels"
                case latentChannels = "latent_channels"
                case outChannels = "out_channels"
                case blockChannels = "block_out_channels"
                case layersPerBlock = "layers_per_block"
                case groups = "norm_num_groups"
                case batchNormEpsilon = "batch_norm_eps"
                case patchSize = "patch_size"
                case midBlockAttention = "mid_block_add_attention"
                case quantConv = "use_quant_conv"
                case postQuantConv = "use_post_quant_conv"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: configJSON, file: "vae/config.json")
        // The defaults of mflux's `Flux2VAE` and `Flux2Decoder`.
        try self.init(
            latentChannels: file.latentChannels ?? 32,
            outChannels: file.outChannels ?? 3,
            blockChannels: file.blockChannels ?? [128, 256, 512, 512],
            layersPerBlock: file.layersPerBlock ?? 2,
            groups: file.groups ?? 32,
            latents: .packed(batchNormEpsilon: file.batchNormEpsilon ?? 1e-4)
        )

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid("vae/config.json: \(message)") }
        }
        try require((file.patchSize ?? [2, 2]) == [2, 2], "patch_size must be 2 by 2")
        try require(file.midBlockAttention != false, "a decoder without attention is not supported")
        try require(file.postQuantConv != false, "a decoder without post_quant_conv is not supported")
        try require((file.inChannels ?? 3) == 3, "the encoder must read three channels")
        try require(file.quantConv != false, "an encoder without quant_conv is not supported")
    }
}

/// `text_encoder/config.json`: a Qwen3 language model, used as an encoder.
struct Flux2TextEncoderConfiguration: Equatable, Sendable {
    var vocabularySize: Int
    var hiddenSize: Int
    var layers: Int
    var heads: Int
    var keyValueHeads: Int
    var headDimensions: Int
    var intermediateSize: Int
    var rotaryTheta: Double
    var rmsNormEpsilon: Double

    init(configJSON: Data) throws {
        struct File: Decodable {
            var vocabularySize: Int?
            var hiddenSize: Int?
            var layers: Int?
            var heads: Int?
            var keyValueHeads: Int?
            var headDimensions: Int?
            var intermediateSize: Int?
            var rotaryTheta: Double?
            var rmsNormEpsilon: Double?
            var attentionBias: Bool?

            private enum CodingKeys: String, CodingKey {
                case vocabularySize = "vocab_size"
                case hiddenSize = "hidden_size"
                case layers = "num_hidden_layers"
                case heads = "num_attention_heads"
                case keyValueHeads = "num_key_value_heads"
                case headDimensions = "head_dim"
                case intermediateSize = "intermediate_size"
                case rotaryTheta = "rope_theta"
                case rmsNormEpsilon = "rms_norm_eps"
                case attentionBias = "attention_bias"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: configJSON, file: "text_encoder/config.json")
        // The defaults of mflux's `Qwen3TextEncoder`: Qwen3-4B.
        vocabularySize = file.vocabularySize ?? 151_936
        hiddenSize = file.hiddenSize ?? 2560
        layers = file.layers ?? 36
        heads = file.heads ?? 32
        keyValueHeads = file.keyValueHeads ?? 8
        headDimensions = file.headDimensions ?? 128
        intermediateSize = file.intermediateSize ?? 9728
        rotaryTheta = file.rotaryTheta ?? 1_000_000
        rmsNormEpsilon = file.rmsNormEpsilon ?? 1e-6

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid("text_encoder/config.json: \(message)") }
        }
        try require(
            vocabularySize > 0 && hiddenSize > 0 && intermediateSize > 0 && layers > 0 && layers <= 1024,
            "sizes must be positive"
        )
        try require(
            heads > 0 && keyValueHeads > 0 && heads % keyValueHeads == 0,
            "attention heads must be a multiple of key-value heads"
        )
        try require(headDimensions > 0 && headDimensions % 2 == 0, "head_dim must be even")
        try require(rotaryTheta > 0 && rmsNormEpsilon > 0, "rope_theta and rms_norm_eps must be positive")
        try require(file.attentionBias != true, "attention_bias is not supported")
    }
}

/// `scheduler/scheduler_config.json`: the flow-matching Euler scheduler.
struct Flux2SchedulerConfiguration: Equatable, Sendable {
    /// What a sigma of 1 is as a timestep.
    var trainTimesteps: Int

    init(configJSON: Data) throws {
        struct File: Decodable {
            var trainTimesteps: Int?
            var dynamicShifting: Bool?
            var timeShiftType: String?
            var shiftTerminal: Double?

            private enum CodingKeys: String, CodingKey {
                case trainTimesteps = "num_train_timesteps"
                case dynamicShifting = "use_dynamic_shifting"
                case timeShiftType = "time_shift_type"
                case shiftTerminal = "shift_terminal"
            }
        }
        let file = try Flux2JSON.decode(File.self, from: configJSON, file: "scheduler/scheduler_config.json")
        trainTimesteps = file.trainTimesteps ?? 1000

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid("scheduler/scheduler_config.json: \(message)") }
        }
        // The one schedule that is built: sigmas shifted exponentially by an amount that
        // depends on the image's size (`Flux2Schedule`).
        try require(trainTimesteps > 0, "num_train_timesteps must be positive")
        try require(file.dynamicShifting != false, "only dynamic shifting is supported")
        try require((file.timeShiftType ?? "exponential") == "exponential", "only an exponential shift is supported")
        try require(file.shiftTerminal == nil, "shift_terminal is not supported")
    }
}

/// The numbers of the pipeline that are not in the checkpoint's files.
///
/// `released` is what the published model is run with. Tests give the small fixture model
/// other numbers where its answers were made with others.
struct Flux2KleinSettings: Equatable, Sendable {
    /// The most tokens of a prompt that are read; a shorter prompt is padded to this many.
    /// 512 in mflux (`Flux2Klein._encode_prompt_pair`) and in diffusers
    /// (`Flux2KleinPipeline.__call__`, `max_sequence_length`).
    var maximumTextTokens = 512

    /// The text encoder's hidden layers whose outputs, side by side, are the prompt's
    /// features. Layer 0 is the embedding, layer `n` the output of the `n`th block. 9, 18
    /// and 27 in mflux (`text_encoder_out_layers`) and diffusers.
    var hiddenLayers = [9, 18, 27]

    /// The epsilon of the normalization of attention's queries and keys, when it is not
    /// the transformer config's `eps`. `nil` for the released model: Black Forest Labs'
    /// own code and diffusers use the config's 1e-6 there. mflux writes 1e-5, and the
    /// comparison with mflux's numbers is made with this set to that.
    var queryKeyNormEpsilon: Float?

    /// Rows of an image the decoder computes at a time, to keep its memory down.
    /// 128 in mflux (`VAEBlockDecoder.STRIP_ROWS`).
    var decoderStripRows = 128

    /// Queries the decoder's attention answers at a time.
    /// 4096 in mflux (`VAEBlockDecoder.ATTENTION_CHUNK`).
    var decoderAttentionChunk = 4096

    init() {}

    /// What the published model is run with.
    static let released = Flux2KleinSettings()

    /// The last block of the text encoder that has to run.
    var textEncoderDepth: Int { hiddenLayers.max() ?? 0 }

    /// Whether these settings and a checkpoint's configs describe one model.
    func validate(
        transformer: Flux2TransformerConfiguration,
        vae: Flux2VAEConfiguration,
        textEncoder: Flux2TextEncoderConfiguration
    ) throws {
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Flux2ConfigurationError.invalid(message) }
        }
        try require(maximumTextTokens > 0 && decoderStripRows > 0 && decoderAttentionChunk > 0, "bad settings")
        try require(
            !hiddenLayers.isEmpty && hiddenLayers.allSatisfy { $0 >= 0 && $0 <= textEncoder.layers },
            "the text encoder has no hidden layer of that number"
        )
        try require(
            hiddenLayers.count * textEncoder.hiddenSize == transformer.textDimensions,
            "the text encoder's hidden layers do not make up the transformer's joint_attention_dim"
        )
        try require(
            transformer.inChannels == 4 * vae.latentChannels && transformer.outChannels == transformer.inChannels,
            "the transformer's channels are not four of the decoder's latent pixels"
        )
    }
}

enum Flux2JSON {
    /// Decodes a config file, naming the file when it cannot be read.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data, file: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw Flux2ConfigurationError.unreadable(file)
        }
    }
}
