import Foundation
import Testing

@testable import Inference

@Suite struct Inkling2ConfigurationTests {
    typealias Packing = Inkling2Configuration.Packing

    static let nvfp4: [String: any Sendable] = ["bits": 4, "group_size": 16, "mode": "nvfp4"]
    static let mxfp8: [String: any Sendable] = ["bits": 8, "group_size": 32, "mode": "mxfp8"]
    static let affine8: [String: any Sendable] = ["bits": 8, "group_size": 64, "mode": "affine"]

    /// The language model's settings as Inkling 2 Mini states them, with `overrides` applied
    /// to `text_config` (a `nil` value removes a key), and the packing of the oQ4e
    /// conversion: NVFP4 experts in layers 0 to 19, the default (affine 4-bit) in the rest.
    static func configJSON(_ overrides: [String: Any?] = [:], quantization: [String: Any]?? = nil) -> Data {
        var text: [String: Any] = [
            "model_type": "inkling2_loop_text",
            "model_max_length": 1_048_576,
            "hidden_size": 2304,
            "num_hidden_layers": 24,
            "vocab_size": 201024,
            "num_attention_heads": 24,
            "num_key_value_heads": 8,
            "head_dim": 128,
            "d_rel": 16,
            "rel_extent": 1024,
            "log_scaling_n_floor": 8192,
            "log_scaling_alpha": 0.1,
            "rms_norm_eps": 1e-06,
            "qk_l2_clip_threshold": 22.627416997969522,
            "rel_l2_clip_threshold": 8.0,
            "local_layer_ids": (0..<24).filter { ($0 + 1) % 6 != 0 },
            "sconv_kernel_size": 4,
            "unpadded_vocab_size": 200058,
            "final_logit_softcapping": 30.0,
            "swa_head_dim": 128,
            "swa_num_attention_heads": 24,
            "swa_num_key_value_heads": 8,
            "sliding_window_size": 1024,
            "n_layers_per_attn_res_block": 6,
            "n_routed_experts": 128,
            "num_experts_per_tok": 8,
            "intermediate_size": 1152,
            "mlp_gate_softcap": 4.0,
            "mlp_up_softcap": 25.0,
            "route_scale": 8.0,
            "loop_config": ["core_start": 6, "core_end": 18, "num_passes": 3, "gate_rank": 64, "is_varloop": false],
        ]
        for (key, value) in overrides {
            text[key] = value
        }
        var packing: [String: Any] = ["group_size": 64, "bits": 4, "mode": "affine", "lm_head": affine8]
        for layer in 0..<20 {
            packing["model.layers.\(layer).mlp.experts.w13"] = nvfp4
            packing["model.layers.\(layer).mlp.experts.w2"] = nvfp4
        }
        var file: [String: Any] = ["model_type": "inkling2_loop", "text_config": text, "eos_token_id": 200006]
        if let quantization = quantization ?? packing {
            file["quantization"] = quantization
        }
        return try! JSONSerialization.data(withJSONObject: file)
    }

    @Test func readsTheReleasedModelsSettings() throws {
        let config = try Inkling2Configuration(configJSON: Self.configJSON())

        #expect(config.hiddenSize == 2304)
        #expect(config.layerCount == 24)
        #expect(config.vocabularySize == 201024)
        #expect(config.unpaddedVocabularySize == 200058)
        #expect(config.rmsNormEps == 1e-6)
        #expect(config.finalLogitSoftcap == 30)
        #expect(config.global == .init(heads: 24, kvHeads: 8, headDim: 128))
        #expect(config.sliding == .init(heads: 24, kvHeads: 8, headDim: 128))
        #expect(config.slidingWindowSize == 1024)
        #expect(config.relativeDim == 16)
        #expect(config.relativeExtent == 1024)
        #expect(config.logScalingFloor == 8192)
        #expect(config.logScalingAlpha == 0.1)
        #expect(abs(config.queryKeyClip - 22.627417) < 1e-5)
        #expect(config.relativeClip == 8)
        #expect(config.convKernelSize == 4)
        #expect(config.layersPerBlock == 6)
        #expect(config.expertCount == 128)
        #expect(config.expertsPerToken == 8)
        #expect(config.expertIntermediateSize == 1152)
        #expect(config.gateSoftcap == 4)
        #expect(config.upSoftcap == 25)
        #expect(config.routeScale == 8)
        #expect(config.loop == .init(coreStart: 6, coreEnd: 18, passes: 3, gateRank: 64))

        // Every sixth layer attends to everything; the rest slide.
        #expect(config.isSlidingLayer.enumerated().filter { !$0.element }.map(\.offset) == [5, 11, 17, 23])
        #expect(config.attention(layer: 0) == config.sliding)
        #expect(config.attention(layer: 5) == config.global)
        #expect(config.startsBlock(layer: 0) && config.startsBlock(layer: 18) && !config.startsBlock(layer: 5))
        #expect(!config.isLooped(layer: 5) && config.isLooped(layer: 6) && config.isLooped(layer: 17))
        #expect(!config.isLooped(layer: 18))
    }

    /// The loop's layers are visited once per pass, and every visit has a cache of its own.
    @Test func schedulesTheLoopedLayersOncePerPass() throws {
        let schedule = try Inkling2Configuration(configJSON: Self.configJSON()).schedule

        #expect(schedule.count == 6 + 3 * 12 + 6)
        #expect(schedule.prefix(7).map(\.layer) == [0, 1, 2, 3, 4, 5, 6])
        #expect(schedule.prefix(6).allSatisfy { $0.pass == 0 })
        #expect(Array(schedule[6..<18]) == (6..<18).map { .init(layer: $0, pass: 0) })
        #expect(Array(schedule[18..<30]) == (6..<18).map { .init(layer: $0, pass: 1) })
        #expect(Array(schedule[30..<42]) == (6..<18).map { .init(layer: $0, pass: 2) })
        #expect(Array(schedule[42...]) == (18..<24).map { .init(layer: $0, pass: 0) })
    }

    /// Each layer's experts are packed as the config says for them by name, or else as its
    /// default says. The floating-point formats have one group size and width each.
    @Test func readsHowEachLayersExpertsArePacked() throws {
        let config = try Inkling2Configuration(configJSON: Self.configJSON())
        let nvfp4 = Packing(mode: .nvfp4, groupSize: 16, bits: 4)
        let affine = Packing(mode: .affine, groupSize: 64, bits: 4)
        #expect(config.expertFormats.count == 24)
        #expect(config.expertFormats[0] == .init(w13: nvfp4, w2: nvfp4))
        #expect(config.expertFormats[19] == .init(w13: nvfp4, w2: nvfp4))
        #expect(config.expertFormats[20] == .init(w13: affine, w2: affine))
        #expect(nvfp4.packedWidth(inputs: 2304) == 288)
        #expect(Packing(mode: .mxfp8, groupSize: 32, bits: 8).packedWidth(inputs: 1152) == 288)

        // The oQ8 conversion: an 8-bit default, and MXFP8 experts in the last four layers.
        // A format's own sizes win over what an entry says.
        var packing: [String: Any] = ["group_size": 64, "bits": 8, "mode": "affine", "quant_method": "oq"]
        packing["model.layers.20.mlp.experts.w13"] = Self.mxfp8
        packing["model.layers.20.mlp.experts.w2"] = ["mode": "mxfp8", "bits": 4, "group_size": 64]
        packing["model.layers.21.mlp.experts.w13"] = ["mode": "nvfp4", "bits": 8, "group_size": 64]
        packing["model.layers.22.mlp.experts.w13"] = ["bits": 8]
        packing["model.layers.22.mlp.experts.w2"] = false
        let other = try Inkling2Configuration(configJSON: Self.configJSON(quantization: packing))
        let mxfp8 = Packing(mode: .mxfp8, groupSize: 32, bits: 8)
        let affine8 = Packing(mode: .affine, groupSize: 64, bits: 8)
        #expect(other.expertFormats[20] == .init(w13: mxfp8, w2: mxfp8))
        #expect(other.expertFormats[21] == .init(w13: nvfp4, w2: affine8))
        #expect(other.expertFormats[22] == .init(w13: affine8, w2: affine8))

        // A default that says nothing means MLX's own: affine, 4 bits, groups of 64.
        let bare = try Inkling2Configuration(configJSON: Self.configJSON(quantization: [:]))
        #expect(bare.expertFormats[0] == .init(w13: affine, w2: affine))
    }

    @Test func fillsInWhatTheConfigLeavesOut() throws {
        let optional = [
            "unpadded_vocab_size", "swa_head_dim", "swa_num_attention_heads", "swa_num_key_value_heads",
            "sliding_window_size", "d_rel", "rel_extent", "log_scaling_n_floor", "log_scaling_alpha", "rms_norm_eps",
            "qk_l2_clip_threshold", "rel_l2_clip_threshold", "local_layer_ids", "sconv_kernel_size",
            "final_logit_softcapping", "n_layers_per_attn_res_block", "num_experts_per_tok", "intermediate_size",
            "mlp_gate_softcap", "mlp_up_softcap", "route_scale",
        ]
        let overrides: [String: Any?] = Dictionary(uniqueKeysWithValues: optional.map { ($0, nil) })
        let config = try Inkling2Configuration(configJSON: Self.configJSON(overrides))

        // The defaults are the reference's, which are this model's values except where the
        // larger Inkling 2 differs: no padding, a later start for query scaling, and wider
        // experts.
        let expected = try Inkling2Configuration(
            configJSON: Self.configJSON([
                "unpadded_vocab_size": 201024, "log_scaling_n_floor": 128_000, "intermediate_size": 2304,
            ])
        )
        #expect(config == expected)
    }

    /// Which layers slide can be named layer by layer, and the convolution's and the
    /// experts' sizes have a second name each, which wins.
    @Test func readsTheAlternativeNames() throws {
        var types = Array(repeating: "hybrid_sliding", count: 24)
        types[3] = "hybrid_full"
        let config = try Inkling2Configuration(
            configJSON: Self.configJSON([
                "layer_types": types, "conv_kernel_size": 3, "moe_intermediate_size": 576,
                "swa_num_attention_heads": 16, "swa_num_key_value_heads": 4, "swa_head_dim": 64,
            ])
        )
        #expect(config.isSlidingLayer.enumerated().filter { !$0.element }.map(\.offset) == [3])
        #expect(config.convKernelSize == 3)
        #expect(config.expertIntermediateSize == 576)
        #expect(config.sliding == .init(heads: 16, kvHeads: 4, headDim: 64))
        #expect(config.global == .init(heads: 24, kvHeads: 8, headDim: 128))
    }

    @Test func refusesWhatIsNotAnInklingConfig() {
        #expect(throws: Inkling2ConfigurationError.unreadable) {
            try Inkling2Configuration(configJSON: Data("{".utf8))
        }
        #expect(throws: Inkling2ConfigurationError.unreadable) {
            try Inkling2Configuration(configJSON: Data(#"{"model_type": "llama", "hidden_size": 8}"#.utf8))
        }
        #expect(throws: Inkling2ConfigurationError.unreadable) {
            try Inkling2Configuration(configJSON: Self.configJSON(["hidden_size": nil]))
        }
    }

    /// The original release packs its experts in a layout of its own and has no
    /// `quantization`; only MLX conversions are read.
    @Test func refusesACheckpointThatIsNotAnMLXConversion() {
        #expect(throws: Inkling2ConfigurationError.invalid("quantization is missing: not an MLX conversion")) {
            try Inkling2Configuration(configJSON: Self.configJSON(quantization: .some(nil)))
        }
    }

    @Test(
        arguments: [
            ["hidden_size": 0],
            ["num_hidden_layers": 0],
            ["num_hidden_layers": 100_000],
            ["layer_types": ["hybrid_sliding"]],
            ["num_key_value_heads": 5],
            ["swa_head_dim": 0],
            ["sliding_window_size": 0],
            ["sconv_kernel_size": 1],
            ["log_scaling_n_floor": 0],
            ["num_experts_per_tok": 200],
            ["unpadded_vocab_size": 300_000],
            ["n_layers_per_attn_res_block": 0],
            // The loop has to start and end where blocks do, after the first layer, and run
            // more than once.
            ["loop_config": ["core_start": 0, "core_end": 12, "num_passes": 3, "gate_rank": 64]],
            ["loop_config": ["core_start": 6, "core_end": 17, "num_passes": 3, "gate_rank": 64]],
            ["loop_config": ["core_start": 6, "core_end": 30, "num_passes": 3, "gate_rank": 64]],
            ["loop_config": ["core_start": 6, "core_end": 18, "num_passes": 1, "gate_rank": 64]],
            ["loop_config": ["core_start": 6, "core_end": 18, "num_passes": 3, "gate_rank": 0]],
            // Experts whose width the packing does not divide.
            ["intermediate_size": 1000],
            ["hidden_size": 2300],
        ] as [[String: any Sendable]]
    )
    func refusesValuesTheModelCannotBeBuiltWith(override: [String: any Sendable]) {
        #expect {
            try Inkling2Configuration(configJSON: Self.configJSON(override.mapValues { $0 as Any? }))
        } throws: { error in
            if case Inkling2ConfigurationError.invalid = error { true } else { false }
        }
    }

    @Test func refusesAMissingLoopAndAnUnknownPacking() {
        #expect(throws: Inkling2ConfigurationError.invalid("loop_config is missing")) {
            try Inkling2Configuration(configJSON: Self.configJSON(["loop_config": nil]))
        }
        #expect(throws: Inkling2ConfigurationError.invalid("unknown quantization mode mxfp4")) {
            try Inkling2Configuration(configJSON: Self.configJSON(quantization: ["mode": "mxfp4"]))
        }
    }
}
