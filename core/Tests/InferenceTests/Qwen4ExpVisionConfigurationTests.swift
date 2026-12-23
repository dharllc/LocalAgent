import Foundation
import Testing

@testable import Inference

@Suite struct Qwen4ExpVisionConfigurationTests {
    /// `vision_config` as Qwen3.8-Flash-Next states it, with `overrides` applied (a `nil`
    /// value removes a key), inside a config with the released language model.
    static func configJSON(_ overrides: [String: Any?] = [:], topLevel: [String: Any] = [:]) -> Data {
        var vision: [String: Any] = [
            "deepstack_visual_indexes": [Int](),
            "depth": 27,
            "hidden_act": "gelu_pytorch_tanh",
            "hidden_size": 1152,
            "in_channels": 3,
            "initializer_range": 0.02,
            "intermediate_size": 4304,
            "model_type": "qwen4_exp",
            "num_heads": 16,
            "num_position_embeddings": 2304,
            "out_hidden_size": 2560,
            "patch_size": 16,
            "spatial_merge_size": 2,
            "temporal_patch_size": 2,
        ]
        for (key, value) in overrides {
            vision[key] = value
        }
        var root = try! JSONSerialization.jsonObject(with: Qwen4ExpConfigurationTests.configJSON()) as! [String: Any]
        root["vision_config"] = vision
        root["image_token_id"] = 248056
        root["vision_start_token_id"] = 248053
        root["vision_end_token_id"] = 248054
        for (key, value) in topLevel {
            root[key] = value
        }
        return try! JSONSerialization.data(withJSONObject: root)
    }

    @Test func readsTheReleasedModelsTower() throws {
        let vision = try #require(try Qwen4ExpVisionConfiguration(configJSON: Self.configJSON()))
        #expect(vision.depth == 27 && vision.hiddenSize == 1152 && vision.heads == 16)
        #expect(vision.intermediateSize == 4304 && vision.outputSize == 2560)
        #expect(vision.patchSize == 16 && vision.temporalPatchSize == 2 && vision.mergeSize == 2)
        #expect(vision.positionEmbeddings == 2304 && vision.positionGridSide == 48 && vision.channels == 3)
        #expect(vision.imageToken == 248056 && vision.visionStartToken == 248053 && vision.visionEndToken == 248054)
        // One image token stands for 32 by 32 pixels; a patch is 3 * 2 * 16 * 16 values.
        #expect(vision.tokenSide == 32 && vision.patchValues == 1536)

        // The whole configuration carries it, and the planes of the rotary encoding.
        let config = try Qwen4ExpConfiguration(configJSON: Self.configJSON())
        #expect(config.vision == vision)
        #expect(config.mropeSection == [11, 11, 10] && config.rotaryDimensions == 64)
    }

    @Test func fillsInWhatAConfigLeavesOut() throws {
        let bare: [String: Any?] = [
            "patch_size": nil, "temporal_patch_size": nil, "spatial_merge_size": nil,
            "num_position_embeddings": nil, "in_channels": nil, "deepstack_visual_indexes": nil, "hidden_act": nil,
        ]
        var root = try JSONSerialization.jsonObject(with: Self.configJSON(bare)) as! [String: Any]
        for key in ["image_token_id", "vision_start_token_id", "vision_end_token_id"] { root[key] = nil }
        let vision = try #require(
            try Qwen4ExpVisionConfiguration(configJSON: try JSONSerialization.data(withJSONObject: root))
        )
        #expect(vision == (try Qwen4ExpVisionConfiguration(configJSON: Self.configJSON())))
    }

    /// A conversion of the language model alone keeps no tower, or an empty description.
    @Test func aConfigWithoutATowerHasNone() throws {
        #expect(try Qwen4ExpVisionConfiguration(configJSON: Qwen4ExpConfigurationTests.configJSON()) == nil)
        var root = try JSONSerialization.jsonObject(with: Self.configJSON()) as! [String: Any]
        root["vision_config"] = [String: Any]()
        let empty = try JSONSerialization.data(withJSONObject: root)
        #expect(try Qwen4ExpVisionConfiguration(configJSON: empty) == nil)
        #expect(try Qwen4ExpConfiguration(configJSON: empty).vision == nil)
        #expect(throws: Qwen4ExpConfigurationError.unreadable) {
            try Qwen4ExpVisionConfiguration(configJSON: Data("[]".utf8))
        }
    }

    @Test(
        arguments: [
            (["depth": 0], "vision sizes must be positive"),
            (["num_heads": 7], "vision heads do not divide"),
            // A head must split into four: half for rows, half for columns, in pairs.
            (["num_heads": 128], "vision heads do not divide"),
            (["patch_size": 0], "vision patches"),
            (["in_channels": 4], "vision patches"),
            (["num_position_embeddings": 2300], "num_position_embeddings must be a square"),
            (["deepstack_visual_indexes": [8, 16]], "deepstack_visual_indexes must be empty"),
            (["hidden_act": "relu"], "vision hidden_act must be gelu_pytorch_tanh"),
        ] as [([String: any Sendable], String)]
    )
    func refusesATowerItCannotBuild(override: [String: any Sendable], message: String) {
        #expect(throws: Qwen4ExpConfigurationError.invalid(message)) {
            try Qwen4ExpVisionConfiguration(configJSON: Self.configJSON(override.mapValues { $0 as Any? }))
        }
    }

    @Test func refusesATowerOfAnotherWidthThanTheLanguageModel() {
        #expect(
            throws: Qwen4ExpConfigurationError.invalid(
                "the vision tower's out_hidden_size is not the language model's hidden_size"
            )
        ) {
            try Qwen4ExpConfiguration(configJSON: Self.configJSON(["out_hidden_size": 2048]))
        }
    }

    @Test func refusesPositionsWithoutThreePlanes() throws {
        let rope: [String: Any] = ["mrope_section": [16, 16], "partial_rotary_factor": 0.25, "rope_theta": 10_000_000]
        #expect(throws: Qwen4ExpConfigurationError.invalid("mrope_section must have three entries")) {
            try Qwen4ExpConfiguration(configJSON: Qwen4ExpConfigurationTests.configJSON(["rope_parameters": rope]))
        }
        // A config that names none gets the reference's default.
        let config = try Qwen4ExpConfiguration(
            configJSON: Qwen4ExpConfigurationTests.configJSON(["rope_parameters": nil])
        )
        #expect(config.mropeSection == [11, 11, 10])
    }
}

@Suite struct Qwen4ExpImageSettingsTests {
    /// `preprocessor_config.json` as the released checkpoint has it.
    static let released = """
        {
            "size": {"longest_edge": 16777216, "shortest_edge": 65536},
            "patch_size": 16, "temporal_patch_size": 2, "merge_size": 2,
            "image_mean": [0.5, 0.5, 0.5], "image_std": [0.5, 0.5, 0.5],
            "processor_class": "Qwen3VLProcessor", "image_processor_type": "Qwen2VLImageProcessorFast"
        }
        """

    static func settings(_ json: String) throws -> Qwen4ExpImageSettings {
        try Qwen4ExpImageSettings(preprocessorJSON: Data(json.utf8))
    }

    /// The limits are areas, whatever the file calls them.
    @Test func readsTheReleasedSettings() throws {
        let settings = try Self.settings(Self.released)
        #expect(settings.minPixels == 65536 && settings.maxPixels == 16_777_216)
        #expect(settings.patchSize == 16 && settings.temporalPatchSize == 2 && settings.mergeSize == 2)
        #expect(settings.tokenSide == 32)
        #expect(settings.mean == [0.5, 0.5, 0.5] && settings.std == [0.5, 0.5, 0.5])
        let vision = try #require(
            try Qwen4ExpVisionConfiguration(configJSON: Qwen4ExpVisionConfigurationTests.configJSON())
        )
        #expect(settings.matches(vision))
        #expect(!(try Self.settings(#"{"patch_size": 14}"#)).matches(vision))
        #expect(!(try Self.settings(#"{"temporal_patch_size": 1}"#)).matches(vision))
        #expect(!(try Self.settings(#"{"merge_size": 4}"#)).matches(vision))
    }

    /// A model without the file, or with an empty one, gets the reference's defaults:
    /// between 3,136 and 1,003,520 pixels.
    @Test func withoutAFileTheReferencesDefaultsApply() throws {
        let defaults = Qwen4ExpImageSettings()
        #expect(defaults.minPixels == 3136 && defaults.maxPixels == 1_003_520 && defaults.patchSize == 16)
        #expect(try Qwen4ExpImageSettings(preprocessorJSON: nil) == defaults)
        #expect(try Self.settings("{}") == defaults)
        // A limit given as null is one not given.
        #expect(try Self.settings(#"{"max_pixels": null, "min_pixels": null}"#) == defaults)
    }

    /// `min_pixels` and `max_pixels` beside `size` win over it, as in the reference.
    @Test func explicitLimitsWinOverTheSize() throws {
        let settings = try Self.settings(
            #"{"size": {"longest_edge": 9000, "shortest_edge": 100}, "max_pixels": 5000, "min_pixels": 200}"#
        )
        #expect(settings.minPixels == 200 && settings.maxPixels == 5000)
    }

    @Test(arguments: [
        ("[1]", "preprocessor_config.json cannot be read"),
        (#"{"patch_size": 0}"#, "image patch sizes must be positive"),
        (#"{"min_pixels": 0}"#, "image pixel limits are out of order"),
        (#"{"min_pixels": 5000, "max_pixels": 4000}"#, "image pixel limits are out of order"),
        (#"{"image_mean": [0.5]}"#, "image mean and std need three values"),
        (#"{"image_std": [0.5, 0, 0.5]}"#, "image mean and std need three values"),
        (#"{"do_rescale": false}"#, "image rescaling other than 1/255, or none, is not implemented"),
        (#"{"do_normalize": false}"#, "image rescaling other than 1/255, or none, is not implemented"),
        (#"{"rescale_factor": 0.5}"#, "image rescaling other than 1/255, or none, is not implemented"),
    ])
    func refusesSettingsItDoesNotImplement(json: String, message: String) {
        #expect(throws: Qwen4ExpConfigurationError.invalid(message)) { try Self.settings(json) }
    }

    @Test func acceptsTheRescalingTheReferenceDoes() throws {
        let settings = try Self.settings(
            #"{"do_rescale": true, "do_normalize": true, "rescale_factor": 0.00392156862745098}"#
        )
        #expect(settings == Qwen4ExpImageSettings())
    }
}
