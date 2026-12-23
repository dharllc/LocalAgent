import AppCore
import Foundation

/// The parts of a Qwen4-Exp model's `config.json` that the language model is built from.
///
/// Both Qwen3.8-Flash-Next and Qwen4-35B-A3B store the language model's settings under
/// `text_config`. Field names and defaults follow the reference implementation in oMLX
/// (`TextConfig`). See `Qwen4ExpModel` for the architecture.
struct Qwen4ExpConfiguration: Equatable, Sendable {
    static let modelType = "qwen4_exp"
    // oMLX registers both types to the same implementation. The draft head differs,
    // but the app uses only the main model.
    static let modelTypes: Set<String> = [modelType, ModelDescriptor.qwen4MoEType]

    var hiddenSize: Int
    var layerCount: Int
    var vocabularySize: Int
    var rmsNormEps: Float
    var tieWordEmbeddings: Bool

    // Full-attention layers.
    var attentionHeads: Int
    var kvHeads: Int
    var headDim: Int
    var attentionBias: Bool
    var ropeTheta: Float
    var partialRotaryFactor: Float
    /// How many rotary frequencies belong to each of the three planes a position has:
    /// time, height and width (`mrope_section`). Only images tell the planes apart.
    var mropeSection: [Int] = [11, 11, 10]

    // Linear-attention (Gated DeltaNet) layers.
    var linearValueHeads: Int
    var linearKeyHeads: Int
    var linearKeyHeadDim: Int
    var linearValueHeadDim: Int
    var linearConvKernel: Int
    /// `sigmoid` or `silu`: how a linear-attention layer gates its output.
    var outputGateType: String

    // Mixture of experts.
    var expertCount: Int
    var expertsPerToken: Int
    var expertIntermediateSize: Int
    var sharedExpertIntermediateSize: Int
    var normalizesTopExperts: Bool

    /// The number of parallel residual streams ("hyper-connections").
    var streamCount: Int
    var streamMixRank: Int

    /// Whether each layer is linear attention (`true`) or full attention (`false`).
    var isLinearLayer: [Bool]

    // The n-gram embedding ("PLE") layers. See `Qwen4ExpNGramHasher`.
    /// The layers that have one, counted from 1 as the config does.
    var pleLayerIDs: [Int]
    var pleEmbeddingSize: Int
    var pleConvKernel: Int
    var ngramSize: Int
    var headsPerNGram: Int
    var ngramVocabularySizeBase: Int
    var ngramVocabularyDivisor: Int
    var ngramShardCount: Int
    var seed: Int
    /// The token that ends a document, which n-grams do not reach across.
    var eosToken: Int?

    // The sparse-attention indexer of the full-attention layers.
    var indexerHeads: Int
    var indexerHeadDim: Int
    /// How many earlier tokens a query attends to once there are more than this.
    var indexerBudget: Int
    /// Tokens per block; whole blocks are selected.
    var indexerCompressRatio: Int

    /// The vision tower, when the config describes one. See `Qwen4ExpVisionConfiguration`.
    var vision: Qwen4ExpVisionConfiguration?

    /// How many values of a query or key the rotary encoding turns.
    var rotaryDimensions: Int { Int(Float(headDim) * partialRotaryFactor) }
}

extension Qwen4ExpConfiguration {
    /// Decodes a `config.json` and checks what the model's construction relies on.
    init(configJSON: Data) throws {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let file: File
        do {
            file = try decoder.decode(File.self, from: configJSON)
        } catch {
            throw Qwen4ExpConfigurationError.unreadable
        }
        self = file.textConfig.configuration
        vision = try Qwen4ExpVisionConfiguration(configJSON: configJSON)
        try validate()
    }

    private func validate() throws {
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Qwen4ExpConfigurationError.invalid(message) }
        }
        try require(isLinearLayer.count == layerCount, "layer_types must have one entry per layer")
        try require(streamCount > 1, "hc_count must be more than 1")
        try require(attentionHeads > 0 && hiddenSize > 0 && layerCount > 0, "sizes must be positive")
        try require(linearKeyHeads > 0 && linearValueHeads % linearKeyHeads == 0, "linear heads do not divide")
        try require(["sigmoid", "silu"].contains(outputGateType), "output_gate_type must be sigmoid or silu")
        try require(
            indexerCompressRatio > 0 && indexerBudget % indexerCompressRatio == 0,
            "indexer_budget must be a multiple of indexer_compress_ratio"
        )
        let ngramHeads = (ngramSize - 1) * headsPerNGram
        try require(
            ngramHeads > 0 && pleEmbeddingSize % ngramHeads == 0,
            "ple_embed_dim does not divide by n-gram heads"
        )
        for id in pleLayerIDs {
            try require(
                id >= 1 && id <= layerCount && isLinearLayer[id - 1],
                "PLE layers must be linear-attention layers"
            )
        }
        try require(pleLayerIDs.isEmpty || eosToken != nil, "eos_token_id is required with PLE layers")
        try require(mropeSection.count == 3, "mrope_section must have three entries")
        try require(
            vision.map { $0.outputSize == hiddenSize } ?? true,
            "the vision tower's out_hidden_size is not the language model's hidden_size"
        )
    }

    // MARK: - Decoding

    private struct File: Decodable {
        var textConfig: TextConfig

        private enum CodingKeys: String, CodingKey {
            case textConfig = "text_config"
        }
    }

    /// `eos_token_id` is a number or a list of them, of which the first is used.
    private enum TokenID: Decodable {
        case one(Int)
        case several([Int])

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(Int.self) {
                self = .one(value)
            } else {
                self = .several(try container.decode([Int].self))
            }
        }

        var first: Int? {
            switch self {
            case .one(let value): value
            case .several(let values): values.first
            }
        }
    }

    private struct RopeParameters: Decodable {
        var ropeTheta: Float?
        var partialRotaryFactor: Float?
        var mropeSection: [Int]?

        private enum CodingKeys: String, CodingKey {
            case ropeTheta = "rope_theta"
            case partialRotaryFactor = "partial_rotary_factor"
            case mropeSection = "mrope_section"
        }
    }

    private struct TextConfig: Decodable {
        var hiddenSize: Int
        var layerCount: Int
        var attentionHeads: Int
        var linearValueHeads: Int
        var linearKeyHeads: Int
        var linearKeyHeadDim: Int
        var linearValueHeadDim: Int
        var linearConvKernel: Int
        var expertCount: Int
        var expertsPerToken: Int
        var sharedExpertIntermediateSize: Int
        var expertIntermediateSize: Int
        var rmsNormEps: Float
        var vocabularySize: Int
        var kvHeads: Int
        var streamCount: Int?
        var streamMixRank: Int?
        var headDim: Int?
        var layerTypes: [String]?
        var fullAttentionInterval: Int?
        var pleLayerIDs: [Int]?
        var pleEmbeddingSize: Int?
        var pleConvKernel: Int?
        var ngramSize: Int?
        var headsPerNGram: Int?
        var ngramVocabularySizeBase: Int?
        var ngramVocabularyDivisor: Int?
        var ngramShardCount: Int?
        var seed: Int?
        var indexerHeads: Int?
        var indexerHeadDim: Int?
        var indexerBudget: Int?
        var indexerCompressRatio: Int?
        var outputGateType: String?
        var normalizesTopExperts: Bool?
        var eosToken: TokenID?
        var tieWordEmbeddings: Bool?
        var attentionBias: Bool?
        var ropeParameters: RopeParameters?

        private enum CodingKeys: String, CodingKey {
            case hiddenSize = "hidden_size"
            case layerCount = "num_hidden_layers"
            case attentionHeads = "num_attention_heads"
            case linearValueHeads = "linear_num_value_heads"
            case linearKeyHeads = "linear_num_key_heads"
            case linearKeyHeadDim = "linear_key_head_dim"
            case linearValueHeadDim = "linear_value_head_dim"
            case linearConvKernel = "linear_conv_kernel_dim"
            case expertCount = "num_experts"
            case expertsPerToken = "num_experts_per_tok"
            case sharedExpertIntermediateSize = "shared_expert_intermediate_size"
            case expertIntermediateSize = "moe_intermediate_size"
            case rmsNormEps = "rms_norm_eps"
            case vocabularySize = "vocab_size"
            case kvHeads = "num_key_value_heads"
            case streamCount = "hc_count"
            case streamMixRank = "hc_lowrank"
            case headDim = "head_dim"
            case layerTypes = "layer_types"
            case fullAttentionInterval = "full_attention_interval"
            case pleLayerIDs = "ple_layer_ids"
            case pleEmbeddingSize = "ple_embed_dim"
            case pleConvKernel = "ple_conv_kernel_size"
            case ngramSize = "ngram_size"
            case headsPerNGram = "heads_per_ngram"
            case ngramVocabularySizeBase = "ngram_vocab_size_base"
            case ngramVocabularyDivisor = "make_ngram_vocab_size_divisible_by"
            case ngramShardCount = "split_ngram_parts"
            case seed
            case indexerHeads = "indexer_n_heads"
            case indexerHeadDim = "indexer_head_dim"
            case indexerBudget = "indexer_budget"
            case indexerCompressRatio = "indexer_compress_ratio"
            case outputGateType = "output_gate_type"
            case normalizesTopExperts = "norm_topk_prob"
            case eosToken = "eos_token_id"
            case tieWordEmbeddings = "tie_word_embeddings"
            case attentionBias = "attention_bias"
            case ropeParameters = "rope_parameters"
        }

        var configuration: Qwen4ExpConfiguration {
            let interval = max(1, fullAttentionInterval ?? 4)
            // Every layer is linear attention except each `interval`-th, unless listed.
            let isLinearLayer =
                layerTypes.map { $0.map { $0 == "linear_attention" } }
                ?? (0..<layerCount).map { ($0 + 1) % interval != 0 }
            return Qwen4ExpConfiguration(
                hiddenSize: hiddenSize,
                layerCount: layerCount,
                vocabularySize: vocabularySize,
                rmsNormEps: rmsNormEps,
                tieWordEmbeddings: tieWordEmbeddings ?? false,
                attentionHeads: attentionHeads,
                kvHeads: kvHeads,
                headDim: headDim ?? hiddenSize / max(1, attentionHeads),
                attentionBias: attentionBias ?? false,
                ropeTheta: ropeParameters?.ropeTheta ?? 10_000_000,
                partialRotaryFactor: ropeParameters?.partialRotaryFactor ?? 0.25,
                mropeSection: ropeParameters?.mropeSection ?? [11, 11, 10],
                linearValueHeads: linearValueHeads,
                linearKeyHeads: linearKeyHeads,
                linearKeyHeadDim: linearKeyHeadDim,
                linearValueHeadDim: linearValueHeadDim,
                linearConvKernel: linearConvKernel,
                outputGateType: outputGateType ?? "sigmoid",
                expertCount: expertCount,
                expertsPerToken: expertsPerToken,
                expertIntermediateSize: expertIntermediateSize,
                sharedExpertIntermediateSize: sharedExpertIntermediateSize,
                normalizesTopExperts: normalizesTopExperts ?? true,
                streamCount: streamCount ?? 4,
                streamMixRank: streamMixRank ?? 320,
                isLinearLayer: isLinearLayer,
                pleLayerIDs: Set(pleLayerIDs ?? []).sorted(),
                pleEmbeddingSize: pleEmbeddingSize ?? hiddenSize,
                pleConvKernel: pleConvKernel ?? 4,
                ngramSize: ngramSize ?? 3,
                headsPerNGram: headsPerNGram ?? 8,
                ngramVocabularySizeBase: ngramVocabularySizeBase ?? 20_000_000,
                ngramVocabularyDivisor: ngramVocabularyDivisor ?? 128,
                ngramShardCount: ngramShardCount ?? 128,
                seed: seed ?? 1234,
                eosToken: eosToken?.first,
                indexerHeads: indexerHeads ?? 4,
                indexerHeadDim: indexerHeadDim ?? 128,
                indexerBudget: indexerBudget ?? 2048,
                indexerCompressRatio: indexerCompressRatio ?? 4
            )
        }
    }
}

enum Qwen4ExpConfigurationError: Error, Equatable {
    /// `config.json` is not a Qwen4-Exp configuration.
    case unreadable
    /// A value the model cannot be built with. The message names a field.
    case invalid(String)
}
