import Foundation
import Testing

@testable import Inference

@Suite struct Qwen4ExpConfigurationTests {
    /// The language model's settings as Qwen3.8-Flash-Next states them, with `overrides`
    /// applied to `text_config` (a `nil` value removes a key).
    static func configJSON(_ overrides: [String: Any?] = [:]) -> Data {
        var text: [String: Any] = [
            "model_type": "qwen4_exp_text",
            "hidden_size": 2560,
            "num_hidden_layers": 48,
            "num_attention_heads": 24,
            "num_key_value_heads": 2,
            "head_dim": 256,
            "linear_num_value_heads": 48,
            "linear_num_key_heads": 16,
            "linear_key_head_dim": 128,
            "linear_value_head_dim": 128,
            "linear_conv_kernel_dim": 4,
            "num_experts": 512,
            "num_experts_per_tok": 10,
            "moe_intermediate_size": 640,
            "shared_expert_intermediate_size": 640,
            "rms_norm_eps": 1e-06,
            "vocab_size": 248320,
            "max_position_embeddings": 262144,
            "hc_count": 4,
            "hc_lowrank": 320,
            "layer_types": (0..<48).map { ($0 + 1) % 4 == 0 ? "full_attention" : "linear_attention" },
            "full_attention_interval": 4,
            "ple_layer_ids": [2],
            "ple_embed_dim": 2560,
            "ple_conv_kernel_size": 4,
            "ngram_size": 3,
            "heads_per_ngram": 8,
            "ngram_vocab_size_base": 20_000_000,
            "make_ngram_vocab_size_divisible_by": 128,
            "split_ngram_parts": 128,
            "indexer_n_heads": 4,
            "indexer_head_dim": 128,
            "indexer_budget": 2048,
            "indexer_compress_ratio": 4,
            "output_gate_type": "sigmoid",
            "eos_token_id": 248044,
            "tie_word_embeddings": false,
            "attention_bias": false,
            "rope_parameters": [
                "mrope_section": [11, 11, 10], "partial_rotary_factor": 0.25, "rope_theta": 10_000_000,
                "type": "default",
            ],
        ]
        for (key, value) in overrides {
            text[key] = value
        }
        return try! JSONSerialization.data(withJSONObject: [
            "model_type": "qwen4_exp", "text_config": text, "eos_token_id": [248046, 248044],
        ])
    }

    @Test func readsTheReleasedModelsSettings() throws {
        let config = try Qwen4ExpConfiguration(configJSON: Self.configJSON())

        #expect(config.hiddenSize == 2560)
        #expect(config.layerCount == 48)
        #expect(config.vocabularySize == 248320)
        #expect(config.attentionHeads == 24)
        #expect(config.kvHeads == 2)
        #expect(config.headDim == 256)
        #expect(config.ropeTheta == 10_000_000)
        #expect(config.partialRotaryFactor == 0.25)
        #expect(config.linearValueHeads == 48)
        #expect(config.linearKeyHeads == 16)
        #expect(config.outputGateType == "sigmoid")
        #expect(config.expertCount == 512)
        #expect(config.expertsPerToken == 10)
        #expect(config.normalizesTopExperts)
        #expect(config.streamCount == 4)
        #expect(config.streamMixRank == 320)
        #expect(config.isLinearLayer.count == 48)
        #expect(config.isLinearLayer.prefix(4) == [true, true, true, false])
        #expect(config.pleLayerIDs == [2])
        #expect(config.pleEmbeddingSize == 2560)
        #expect(config.ngramShardCount == 128)
        #expect(config.seed == 1234)
        #expect(config.eosToken == 248044)
        #expect(config.indexerBudget == 2048)
        #expect(config.indexerCompressRatio == 4)
        #expect(!config.tieWordEmbeddings)
        #expect(!config.attentionBias)
    }

    @Test func fillsInWhatAConfigLeavesOut() throws {
        let optional = [
            "hc_count", "hc_lowrank", "head_dim", "layer_types", "full_attention_interval", "ple_layer_ids",
            "ple_embed_dim", "ple_conv_kernel_size", "ngram_size", "heads_per_ngram", "ngram_vocab_size_base",
            "make_ngram_vocab_size_divisible_by", "split_ngram_parts", "indexer_n_heads", "indexer_head_dim",
            "indexer_budget", "indexer_compress_ratio", "output_gate_type", "eos_token_id", "tie_word_embeddings",
            "attention_bias", "rope_parameters",
        ]
        let config = try Qwen4ExpConfiguration(
            configJSON: Self.configJSON(Dictionary(uniqueKeysWithValues: optional.map { ($0, nil) }))
        )

        var expected = try Qwen4ExpConfiguration(configJSON: Self.configJSON())
        // Without a list of layer types every fourth layer is full attention, as listed.
        expected.headDim = 2560 / 24
        expected.pleLayerIDs = []
        expected.eosToken = nil
        #expect(config == expected)
    }

    @Test func takesTheFirstOfSeveralEndTokensAndSortsPLELayers() throws {
        let config = try Qwen4ExpConfiguration(
            configJSON: Self.configJSON(["eos_token_id": [7, 8], "ple_layer_ids": [3, 2, 3]])
        )
        #expect(config.eosToken == 7)
        #expect(config.pleLayerIDs == [2, 3])
    }

    @Test func refusesWhatIsNotAConfig() {
        #expect(throws: Qwen4ExpConfigurationError.unreadable) {
            try Qwen4ExpConfiguration(configJSON: Data(#"{"model_type": "qwen4_exp"}"#.utf8))
        }
        #expect(throws: Qwen4ExpConfigurationError.unreadable) {
            try Qwen4ExpConfiguration(configJSON: Self.configJSON(["eos_token_id": "end"]))
        }
    }

    @Test(
        arguments: [
            (["layer_types": ["linear_attention"]], "layer_types must have one entry per layer"),
            (["hc_count": 1], "hc_count must be more than 1"),
            (["num_attention_heads": 0], "sizes must be positive"),
            (["linear_num_key_heads": 5], "linear heads do not divide"),
            (["linear_num_key_heads": 0], "linear heads do not divide"),
            (["output_gate_type": "tanh"], "output_gate_type must be sigmoid or silu"),
            (["indexer_budget": 2047], "indexer_budget must be a multiple of indexer_compress_ratio"),
            (["indexer_compress_ratio": 0], "indexer_budget must be a multiple of indexer_compress_ratio"),
            (["ple_embed_dim": 2561], "ple_embed_dim does not divide by n-gram heads"),
            (["ngram_size": 1], "ple_embed_dim does not divide by n-gram heads"),
            (["ple_layer_ids": [4]], "PLE layers must be linear-attention layers"),
            (["ple_layer_ids": [49]], "PLE layers must be linear-attention layers"),
            (["ple_layer_ids": [0]], "PLE layers must be linear-attention layers"),
        ] as [([String: any Sendable], String)]
    )
    func refusesValuesTheModelCannotBeBuiltWith(override: [String: any Sendable], message: String) {
        #expect(throws: Qwen4ExpConfigurationError.invalid(message)) {
            try Qwen4ExpConfiguration(configJSON: Self.configJSON(override.mapValues { $0 as Any? }))
        }
    }

    @Test func requiresAnEndTokenForPLELayers() {
        #expect(throws: Qwen4ExpConfigurationError.invalid("eos_token_id is required with PLE layers")) {
            try Qwen4ExpConfiguration(configJSON: Self.configJSON(["eos_token_id": nil]))
        }
    }
}
