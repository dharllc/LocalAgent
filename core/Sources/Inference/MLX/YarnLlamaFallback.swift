import Foundation
import MLXLLM
import MLXLMCommon

/// Loads `llama` models that use YaRN position scaling, which `mlx-swift-lm` 3.32.3 turns
/// away.
///
/// The library's `LlamaConfiguration` decoder rejects any `rope_scaling.type` other than
/// `linear`, `dynamic` or `llama3`, so a config such as
/// `mlx-community/DeepSeek-Prover-V2-7B-8bit` (`"model_type": "llama"`,
/// `"rope_scaling": {"type": "yarn", ...}`) fails with "Invalid data at 'rope_scaling'".
/// The check is out of date rather than a real limit: the model itself builds its
/// position encoding with the library's shared `initializeRope`, which implements YaRN and
/// is what the library's other YaRN models use.
///
/// So when the library's own factory refuses such a config, the engine retries with this
/// one. It reads the same fields from `config.json`, skips only that check, and hands the
/// result to the library's unmodified `LlamaModel`. The library's shared registry is not
/// touched.
///
/// Remove this when the library accepts these configs; the opt-in model tests will show it.
enum YarnLlamaFallback {
    /// Whether the model in `directory` is one this fallback exists for.
    static func applies(to directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: directory.appending(path: "config.json")),
            let config = try? decoder.decode(Config.self, from: data)
        else { return false }
        let ropeType = config.ropeScaling?["type"] ?? config.ropeScaling?["rope_type"]
        return config.modelType == "llama" && ropeType == .string("yarn")
    }

    /// A factory that knows one model type: `llama`, decoded without the stale check.
    static let factory = LLMModelFactory(
        typeRegistry: ModelTypeRegistry(creators: ["llama": makeModel]),
        modelRegistry: LLMRegistry.shared
    )

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        return decoder
    }

    private static func makeModel(_ data: Data) throws -> any LanguageModel {
        let config = try decoder.decode(Config.self, from: data)
        return LlamaModel(
            LlamaConfiguration(
                hiddenSize: config.hiddenSize,
                hiddenLayers: config.hiddenLayers,
                intermediateSize: config.intermediateSize,
                attentionHeads: config.attentionHeads,
                headDimensions: config.headDimensions,
                rmsNormEps: config.rmsNormEps,
                vocabularySize: config.vocabularySize,
                kvHeads: config.kvHeads ?? config.attentionHeads,
                maxPositionEmbeddings: config.maxPositionEmbeddings,
                ropeTheta: config.ropeTheta ?? 10_000,
                ropeTraditional: config.ropeTraditional ?? false,
                ropeScaling: config.ropeScaling,
                tieWordEmbeddings: config.tieWordEmbeddings ?? true,
                attentionBias: config.attentionBias ?? false,
                mlpBias: config.mlpBias ?? false,
                modelType: config.modelType
            )
        )
    }

    /// The fields of `LlamaConfiguration`, with the same keys and the same defaults.
    private struct Config: Decodable {
        var hiddenSize: Int
        var hiddenLayers: Int
        var intermediateSize: Int
        var attentionHeads: Int
        var headDimensions: Int?
        var rmsNormEps: Float
        var vocabularySize: Int
        var kvHeads: Int?
        var maxPositionEmbeddings: Int?
        var ropeTheta: Float?
        var ropeTraditional: Bool?
        var ropeScaling: [String: StringOrNumber]?
        var tieWordEmbeddings: Bool?
        var attentionBias: Bool?
        var mlpBias: Bool?
        var modelType: String?

        enum CodingKeys: String, CodingKey {
            case hiddenSize = "hidden_size"
            case hiddenLayers = "num_hidden_layers"
            case intermediateSize = "intermediate_size"
            case attentionHeads = "num_attention_heads"
            case headDimensions = "head_dim"
            case rmsNormEps = "rms_norm_eps"
            case vocabularySize = "vocab_size"
            case kvHeads = "num_key_value_heads"
            case maxPositionEmbeddings = "max_position_embeddings"
            case ropeTheta = "rope_theta"
            case ropeTraditional = "rope_traditional"
            case ropeScaling = "rope_scaling"
            case tieWordEmbeddings = "tie_word_embeddings"
            case attentionBias = "attention_bias"
            case mlpBias = "mlp_bias"
            case modelType = "model_type"
        }
    }
}
