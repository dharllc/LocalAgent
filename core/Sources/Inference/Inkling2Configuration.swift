import Foundation

/// The parts of an Inkling 2 model's `config.json` that the model is built from.
///
/// Inkling 2 Mini has `model_type` `inkling2_loop`: a looped model, whose middle layers run
/// several times for every token. The file describes a vision-language model: the language
/// model's settings are under `text_config`, the vision tower's under `vision_config`
/// (`Inkling2VisionConfiguration`), and how each weight is packed is under `quantization`.
/// Field names and defaults follow the reference implementation in oMLX (`TextArgs` and
/// `ModelArgs` in `omlx/patches/inkling2/model.py`), the only published one for MLX. See
/// `Inkling2Model` for the architecture.
struct Inkling2Configuration: Equatable, Sendable {
    static let modelType = "inkling2_loop"

    var hiddenSize: Int
    var layerCount: Int
    var vocabularySize: Int
    /// The tokens that exist. The output head is wider; the rest can never be produced.
    var unpaddedVocabularySize: Int
    var rmsNormEps: Float
    /// Output scores are squashed smoothly into plus or minus this.
    var finalLogitSoftcap: Float

    /// Attention of the layers that see the whole context.
    var global: Attention
    /// Attention of the layers that see only the last `slidingWindowSize` tokens.
    var sliding: Attention
    var slidingWindowSize: Int
    /// Whether each layer has sliding-window attention.
    var isSlidingLayer: [Bool]
    /// The width of the vector a query's position bias is computed from.
    var relativeDim: Int
    /// How many tokens back a global layer's position bias reaches. A sliding layer's
    /// reaches across its window.
    var relativeExtent: Int
    /// Past this position a global layer's queries are scaled up, by the logarithm of how
    /// far past: `1 + logScalingAlpha * log(position / logScalingFloor)`.
    var logScalingFloor: Int
    var logScalingAlpha: Float
    /// The longest a query or key may be; longer ones are scaled down to it.
    var queryKeyClip: Float
    /// The same for the vector the position bias is computed from.
    var relativeClip: Float
    /// The taps of the short causal convolutions.
    var convKernelSize: Int
    /// Layers per block of the attention residual: a block's sum starts afresh every this
    /// many layers.
    var layersPerBlock: Int

    // Mixture of experts.
    var expertCount: Int
    var expertsPerToken: Int
    var expertIntermediateSize: Int
    var gateSoftcap: Float
    var upSoftcap: Float
    /// What a token's expert weights add up to.
    var routeScale: Float
    /// How each layer's expert weights are packed.
    var expertFormats: [ExpertFormats]

    var loop: Loop

    /// The vision tower, for a checkpoint that has one. Without it the model is text only.
    var vision: Inkling2VisionConfiguration?
    /// The token whose place an image's features take in the prompt, one for every block
    /// of the image.
    var imageTokenID = 200_054

    struct Attention: Equatable, Sendable {
        var heads: Int
        var kvHeads: Int
        var headDim: Int
    }

    /// The loop: layers `coreStart..<coreEnd` run `passes` times for each token.
    struct Loop: Equatable, Sendable {
        var coreStart: Int
        var coreEnd: Int
        var passes: Int
        /// The rank of the gates that mix one pass's results into the next.
        var gateRank: Int
    }

    /// How a stack of expert weights is packed. The names are MLX's.
    struct Packing: Equatable, Sendable {
        enum Mode: String, Sendable {
            case affine, mxfp8, nvfp4
        }

        var mode: Mode
        var groupSize: Int
        var bits: Int

        /// The number of 32-bit words `inputs` packed weights take.
        func packedWidth(inputs: Int) -> Int {
            inputs * bits / 32
        }
    }

    /// The packing of one layer's two expert projections: in, and out.
    struct ExpertFormats: Equatable, Sendable {
        var w13: Packing
        var w2: Packing
    }

    /// One run of a layer. A looped layer is visited once per pass.
    struct Visit: Equatable, Sendable {
        var layer: Int
        var pass: Int
    }

    /// Every layer visit in the order it runs: the layers before the loop, the looped
    /// layers once per pass, the layers after. Each visit has its own cache entry.
    var schedule: [Visit] {
        let core = loop.coreStart..<loop.coreEnd
        return (0..<loop.coreStart).map { Visit(layer: $0, pass: 0) }
            + (0..<loop.passes).flatMap { pass in core.map { Visit(layer: $0, pass: pass) } }
            + (loop.coreEnd..<layerCount).map { Visit(layer: $0, pass: 0) }
    }

    func attention(layer: Int) -> Attention {
        isSlidingLayer[layer] ? sliding : global
    }

    func isLooped(layer: Int) -> Bool {
        layer >= loop.coreStart && layer < loop.coreEnd
    }

    /// Whether `layer` starts a block of the attention residual.
    func startsBlock(layer: Int) -> Bool {
        layer % layersPerBlock == 0
    }
}

extension Inkling2Configuration {
    /// Decodes a `config.json` and checks what the model's construction relies on.
    ///
    /// - Parameter hasVisionTowerTensors: Whether the checkpoint's weight files hold the
    ///   vision tower's tensors (`Inkling2Checkpoint.holdsVisionTowerTensors`). The model
    ///   has a tower when the file describes one (`Inkling2VisionConfiguration.described`)
    ///   and the weights are there to fill it. Without either it is a language model,
    ///   as before the tower was ported, and nothing about a tower is checked. The default
    ///   is for callers that have only the file, and takes the file's word.
    init(configJSON: Data, hasVisionTowerTensors: Bool = true) throws {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let file: File
        do {
            file = try decoder.decode(File.self, from: configJSON)
        } catch {
            throw Inkling2ConfigurationError.unreadable
        }
        guard let quantization = file.quantization else {
            // The original release packs its experts in its own layout. Only conversions
            // to MLX's layout, which say how each layer is packed, are read.
            throw Inkling2ConfigurationError.invalid("quantization is missing: not an MLX conversion")
        }
        self = try file.textConfig.configuration(quantization: quantization)
        vision = hasVisionTowerTensors ? Inkling2VisionConfiguration.described(in: configJSON) : nil
        imageTokenID = file.imageTokenID ?? imageTokenID
        try validate()
        try vision?.validate()
    }

    private func validate() throws {
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Inkling2ConfigurationError.invalid(message) }
        }
        try require(hiddenSize > 0 && layerCount > 0 && vocabularySize > 0, "sizes must be positive")
        try require(isSlidingLayer.count == layerCount, "layer_types must have one entry per layer")
        for attention in [global, sliding] {
            try require(
                attention.heads > 0 && attention.kvHeads > 0 && attention.headDim > 0
                    && attention.heads % attention.kvHeads == 0,
                "attention heads must be a multiple of key-value heads"
            )
        }
        try require(slidingWindowSize > 0 && relativeExtent > 0 && relativeDim > 0, "attention reach must be positive")
        try require(convKernelSize > 1, "sconv_kernel_size must be more than 1")
        try require(logScalingFloor > 0, "log_scaling_n_floor must be positive")
        try require(
            expertCount > 0 && expertsPerToken > 0 && expertsPerToken <= expertCount && expertIntermediateSize > 0,
            "expert counts must be positive"
        )
        try require(unpaddedVocabularySize > 0 && unpaddedVocabularySize <= vocabularySize, "unpadded_vocab_size")
        try require(
            vision == nil || (0..<vocabularySize).contains(imageTokenID),
            "image_token_id is not in the vocabulary"
        )
        // The results one pass hands to the next are the blocks it completed, so the loop
        // has to start and end where blocks do.
        try require(
            layersPerBlock > 0 && loop.coreStart > 0 && loop.coreStart < loop.coreEnd && loop.coreEnd <= layerCount
                && loop.coreStart % layersPerBlock == 0 && loop.coreEnd % layersPerBlock == 0
                && loop.passes >= 2 && loop.gateRank > 0,
            "loop_config is not one this app implements"
        )
        for formats in expertFormats {
            for (packing, inputs) in [(formats.w13, hiddenSize), (formats.w2, expertIntermediateSize)] {
                try require(
                    packing.bits > 0 && packing.groupSize > 0 && inputs % packing.groupSize == 0
                        && inputs * packing.bits % 32 == 0,
                    "expert weights do not divide into groups of \(packing.groupSize)"
                )
            }
        }
    }

    // MARK: - Decoding

    /// `vision_config` is not among these: whether it describes a tower is asked in one
    /// place, `Inkling2VisionConfiguration.described(in:)`, and one that does not is no
    /// reason to refuse the language model.
    private struct File: Decodable {
        var textConfig: TextConfig
        var imageTokenID: Int?
        var quantization: Quantization?

        private enum CodingKeys: String, CodingKey {
            case textConfig = "text_config"
            case imageTokenID = "image_token_id"
            case quantization
        }
    }

    /// One packing as the config writes it. Every field is optional there.
    private struct PackingEntry: Decodable {
        var mode: String?
        var groupSize: Int?
        var bits: Int?

        private enum CodingKeys: String, CodingKey {
            case mode
            case groupSize = "group_size"
            case bits
        }

        /// The floating-point formats have one group size and width each, whatever the
        /// config says, as in the reference. Affine packing takes the config's, or MLX's
        /// defaults.
        func packing() throws -> Packing {
            switch mode ?? "affine" {
            case "nvfp4": Packing(mode: .nvfp4, groupSize: 16, bits: 4)
            case "mxfp8": Packing(mode: .mxfp8, groupSize: 32, bits: 8)
            case "affine": Packing(mode: .affine, groupSize: groupSize ?? 64, bits: bits ?? 4)
            case let other: throw Inkling2ConfigurationError.invalid("unknown quantization mode \(other)")
            }
        }
    }

    /// `quantization`: the default packing, with the packing of single weights mixed in
    /// under their names. Only the experts' entries are used here; the library reads the
    /// rest when it loads the weights.
    private struct Quantization: Decodable {
        var fallback: PackingEntry
        var named: [String: PackingEntry]

        init(from decoder: any Decoder) throws {
            fallback = try PackingEntry(from: decoder)
            named = try decoder.singleValueContainer().decode([String: Named].self).compactMapValues(\.entry)
        }

        /// A value of the dictionary: a packing, or one of the default's own fields (a
        /// number or a word), which is no entry.
        private struct Named: Decodable {
            var entry: PackingEntry?

            init(from decoder: any Decoder) throws {
                entry = try? PackingEntry(from: decoder)
            }
        }

        func formats(layer: Int) throws -> ExpertFormats {
            func packing(_ name: String) throws -> Packing {
                try (named["model.layers.\(layer).mlp.experts.\(name)"] ?? fallback).packing()
            }
            return ExpertFormats(w13: try packing("w13"), w2: try packing("w2"))
        }
    }

    private struct LoopConfig: Decodable {
        var coreStart: Int
        var coreEnd: Int
        var passes: Int
        var gateRank: Int

        private enum CodingKeys: String, CodingKey {
            case coreStart = "core_start"
            case coreEnd = "core_end"
            case passes = "num_passes"
            case gateRank = "gate_rank"
        }
    }

    private struct TextConfig: Decodable {
        var hiddenSize: Int
        var layerCount: Int
        var vocabularySize: Int
        var unpaddedVocabularySize: Int?
        var attentionHeads: Int
        var kvHeads: Int
        var headDim: Int
        var slidingAttentionHeads: Int?
        var slidingKVHeads: Int?
        var slidingHeadDim: Int?
        var slidingWindowSize: Int?
        var relativeDim: Int?
        var relativeExtent: Int?
        var logScalingFloor: Int?
        var logScalingAlpha: Float?
        var rmsNormEps: Float?
        var queryKeyClip: Float?
        var relativeClip: Float?
        var localLayerIDs: [Int]?
        var layerTypes: [String]?
        var convKernelSize: Int?
        var alternateConvKernelSize: Int?
        var layersPerBlock: Int?
        var expertCount: Int
        var expertsPerToken: Int?
        var expertIntermediateSize: Int?
        var alternateExpertIntermediateSize: Int?
        var gateSoftcap: Float?
        var upSoftcap: Float?
        var routeScale: Float?
        var finalLogitSoftcap: Float?
        var loop: LoopConfig?

        private enum CodingKeys: String, CodingKey {
            case hiddenSize = "hidden_size"
            case layerCount = "num_hidden_layers"
            case vocabularySize = "vocab_size"
            case unpaddedVocabularySize = "unpadded_vocab_size"
            case attentionHeads = "num_attention_heads"
            case kvHeads = "num_key_value_heads"
            case headDim = "head_dim"
            case slidingAttentionHeads = "swa_num_attention_heads"
            case slidingKVHeads = "swa_num_key_value_heads"
            case slidingHeadDim = "swa_head_dim"
            case slidingWindowSize = "sliding_window_size"
            case relativeDim = "d_rel"
            case relativeExtent = "rel_extent"
            case logScalingFloor = "log_scaling_n_floor"
            case logScalingAlpha = "log_scaling_alpha"
            case rmsNormEps = "rms_norm_eps"
            case queryKeyClip = "qk_l2_clip_threshold"
            case relativeClip = "rel_l2_clip_threshold"
            case localLayerIDs = "local_layer_ids"
            case layerTypes = "layer_types"
            case convKernelSize = "sconv_kernel_size"
            case alternateConvKernelSize = "conv_kernel_size"
            case layersPerBlock = "n_layers_per_attn_res_block"
            case expertCount = "n_routed_experts"
            case expertsPerToken = "num_experts_per_tok"
            case expertIntermediateSize = "intermediate_size"
            case alternateExpertIntermediateSize = "moe_intermediate_size"
            case gateSoftcap = "mlp_gate_softcap"
            case upSoftcap = "mlp_up_softcap"
            case routeScale = "route_scale"
            case finalLogitSoftcap = "final_logit_softcapping"
            case loop = "loop_config"
        }

        func configuration(quantization: Quantization) throws -> Inkling2Configuration {
            guard let loop else {
                throw Inkling2ConfigurationError.invalid("loop_config is missing")
            }
            guard layerCount > 0, layerCount <= 4096 else {
                throw Inkling2ConfigurationError.invalid("num_hidden_layers is out of range")
            }
            // Which layers slide: named one by one, or listed, or all but every sixth.
            let isSlidingLayer: [Bool]
            if let layerTypes {
                isSlidingLayer = layerTypes.map { $0 == "hybrid_sliding" }
            } else if let localLayerIDs {
                isSlidingLayer = (0..<layerCount).map(Set(localLayerIDs).contains)
            } else {
                isSlidingLayer = (0..<layerCount).map { ($0 + 1) % 6 != 0 }
            }
            return Inkling2Configuration(
                hiddenSize: hiddenSize,
                layerCount: layerCount,
                vocabularySize: vocabularySize,
                unpaddedVocabularySize: unpaddedVocabularySize ?? vocabularySize,
                rmsNormEps: rmsNormEps ?? 1e-6,
                finalLogitSoftcap: finalLogitSoftcap ?? 30,
                global: Attention(heads: attentionHeads, kvHeads: kvHeads, headDim: headDim),
                sliding: Attention(
                    heads: slidingAttentionHeads ?? attentionHeads,
                    kvHeads: slidingKVHeads ?? kvHeads,
                    headDim: slidingHeadDim ?? headDim
                ),
                slidingWindowSize: slidingWindowSize ?? 1024,
                isSlidingLayer: isSlidingLayer,
                relativeDim: relativeDim ?? 16,
                relativeExtent: relativeExtent ?? 1024,
                logScalingFloor: logScalingFloor ?? 128_000,
                logScalingAlpha: logScalingAlpha ?? 0.1,
                queryKeyClip: queryKeyClip ?? 22.627416997969522,
                relativeClip: relativeClip ?? 8,
                convKernelSize: alternateConvKernelSize ?? convKernelSize ?? 4,
                layersPerBlock: layersPerBlock ?? 6,
                expertCount: expertCount,
                expertsPerToken: expertsPerToken ?? 8,
                expertIntermediateSize: alternateExpertIntermediateSize ?? expertIntermediateSize ?? 2304,
                gateSoftcap: gateSoftcap ?? 4,
                upSoftcap: upSoftcap ?? 25,
                routeScale: routeScale ?? 8,
                expertFormats: try (0..<layerCount).map(quantization.formats(layer:)),
                loop: Loop(
                    coreStart: loop.coreStart,
                    coreEnd: loop.coreEnd,
                    passes: loop.passes,
                    gateRank: loop.gateRank
                )
            )
        }
    }
}

enum Inkling2ConfigurationError: Error, Equatable {
    /// `config.json` is not an Inkling 2 configuration.
    case unreadable
    /// A value the model cannot be built with. The message names a field.
    case invalid(String)
}
