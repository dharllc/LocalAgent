import AppCore
import Foundation
import Testing

@testable import Inference

/// What is read from a FLUX.2 [klein] checkpoint's config files, and what is refused.
///
/// The JSON here is the released checkpoint's own (`black-forest-labs/FLUX.2-klein-4B`,
/// revision e7b7dc2), cut down to the fields that are read.
struct Flux2ConfigurationTests {
    static func invalid(_ message: String) -> Flux2ConfigurationError { .invalid(message) }

    // MARK: model_index.json

    @Test func aDistilledKleinPipelineIsAccepted() throws {
        _ = try Flux2ModelIndex(json: Data(#"{"_class_name": "Flux2KleinPipeline", "is_distilled": true}"#.utf8))
    }

    @Test func otherPipelinesAreRefused() {
        #expect(throws: Self.invalid("model_index.json does not describe a Flux2KleinPipeline")) {
            try Flux2ModelIndex(json: Data(#"{"_class_name": "FluxPipeline", "is_distilled": true}"#.utf8))
        }
        // A base model, and one that does not say.
        for json in [
            #"{"_class_name": "Flux2KleinPipeline", "is_distilled": false}"#, #"{"_class_name": "Flux2KleinPipeline"}"#,
        ] {
            #expect(throws: Self.invalid("model_index.json does not describe a distilled model")) {
                try Flux2ModelIndex(json: Data(json.utf8))
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("model_index.json")) {
            try Flux2ModelIndex(json: Data("[]".utf8))
        }
    }

    // MARK: transformer/config.json

    static let transformerJSON = """
        {
          "_class_name": "Flux2Transformer2DModel",
          "attention_head_dim": 128,
          "axes_dims_rope": [32, 32, 32, 32],
          "eps": 1e-06,
          "guidance_embeds": false,
          "in_channels": 128,
          "joint_attention_dim": 7680,
          "mlp_ratio": 3.0,
          "num_attention_heads": 24,
          "num_layers": 5,
          "num_single_layers": 20,
          "out_channels": null,
          "patch_size": 1,
          "rope_theta": 2000,
          "timestep_guidance_channels": 256
        }
        """

    static func transformer(_ changes: [String: Any] = [:]) throws -> Flux2TransformerConfiguration {
        try Flux2TransformerConfiguration(configJSON: try json(transformerJSON, changing: changes))
    }

    /// A config with some fields replaced.
    static func json(_ text: String, changing changes: [String: Any]) throws -> Data {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        object.merge(changes) { _, new in new }
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test func readsTheReleasedTransformer() throws {
        let configuration = try Self.transformer()
        #expect(configuration.inChannels == 128)
        #expect(configuration.outChannels == 128)
        #expect(configuration.doubleBlocks == 5)
        #expect(configuration.singleBlocks == 20)
        #expect(configuration.heads == 24)
        #expect(configuration.headDimensions == 128)
        #expect(configuration.hiddenSize == 3072)
        #expect(configuration.feedForwardSize == 9216)
        #expect(configuration.textDimensions == 7680)
        #expect(configuration.timestepChannels == 256)
        #expect(configuration.rotaryAxes == [32, 32, 32, 32])
        #expect(configuration.rotaryTheta == 2000)
        #expect(configuration.epsilon == 1e-6)
        // A file that says nothing describes the same model: the reference's defaults.
        #expect(try Flux2TransformerConfiguration(configJSON: Data("{}".utf8)) == configuration)
        #expect(try Self.transformer(["out_channels": 64]).outChannels == 64)
    }

    @Test func refusesATransformerItDoesNotBuild() {
        let cases: [([String: Any], String)] = [
            (["patch_size": 2], "patch_size must be 1"),
            (["guidance_embeds": true], "guidance_embeds is not supported"),
            (["num_attention_heads": 0], "sizes must be positive"),
            (["joint_attention_dim": -1], "sizes must be positive"),
            (["num_layers": -1], "bad depth"),
            (["num_single_layers": 1000], "bad depth"),
            (["timestep_guidance_channels": 255], "timestep_guidance_channels must be even"),
            (["mlp_ratio": 0], "ratios must be positive"),
            (["eps": 0], "ratios must be positive"),
            (
                ["axes_dims_rope": [32, 32, 32]],
                "axes_dims_rope must be four even numbers that add up to attention_head_dim"
            ),
            (
                ["axes_dims_rope": [31, 33, 32, 32]],
                "axes_dims_rope must be four even numbers that add up to attention_head_dim"
            ),
            (
                ["attention_head_dim": 64],
                "axes_dims_rope must be four even numbers that add up to attention_head_dim"
            ),
        ]
        for (changes, message) in cases {
            #expect(throws: Self.invalid("transformer/config.json: \(message)"), "\(changes)") {
                try Self.transformer(changes)
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("transformer/config.json")) {
            try Flux2TransformerConfiguration(configJSON: Data("{".utf8))
        }
    }

    // MARK: vae/config.json

    static let vaeJSON = """
        {
          "_class_name": "AutoencoderKLFlux2",
          "batch_norm_eps": 0.0001,
          "block_out_channels": [128, 256, 512, 512],
          "in_channels": 3,
          "latent_channels": 32,
          "layers_per_block": 2,
          "mid_block_add_attention": true,
          "norm_num_groups": 32,
          "out_channels": 3,
          "patch_size": [2, 2],
          "use_post_quant_conv": true,
          "use_quant_conv": true
        }
        """

    static func vae(_ changes: [String: Any] = [:]) throws -> Flux2VAEConfiguration {
        try Flux2VAEConfiguration(configJSON: try json(vaeJSON, changing: changes))
    }

    @Test func readsTheReleasedDecoder() throws {
        let configuration = try Self.vae()
        #expect(configuration.latentChannels == 32)
        #expect(configuration.outChannels == 3)
        #expect(configuration.blockChannels == [128, 256, 512, 512])
        #expect(configuration.layersPerBlock == 2)
        #expect(configuration.groups == 32)
        #expect(configuration.batchNormEpsilon == 1e-4)
        #expect(configuration.scale == 8)
        #expect(Flux2VAEConfiguration.groupNormEpsilon == 1e-6)
        #expect(try Flux2VAEConfiguration(configJSON: Data("{}".utf8)) == configuration)
    }

    @Test func refusesADecoderItDoesNotBuild() {
        let cases: [([String: Any], String)] = [
            (["out_channels": 4], "the decoder must make three channels"),
            (["latent_channels": 0], "the decoder must make three channels"),
            (["layers_per_block": 0], "sizes must be positive"),
            (["norm_num_groups": 0], "sizes must be positive"),
            (["block_out_channels": [128, 256, 512]], "block_out_channels must have four levels"),
            (["block_out_channels": [100, 256, 512, 512]], "channels must divide into the groups"),
            (["batch_norm_eps": 0], "batch_norm_eps must be positive"),
            (["patch_size": [1, 1]], "patch_size must be 2 by 2"),
            (["mid_block_add_attention": false], "a decoder without attention is not supported"),
            (["use_post_quant_conv": false], "a decoder without post_quant_conv is not supported"),
            (["in_channels": 4], "the encoder must read three channels"),
            (["use_quant_conv": false], "an encoder without quant_conv is not supported"),
        ]
        for (changes, message) in cases {
            #expect(throws: Self.invalid("vae/config.json: \(message)"), "\(changes)") {
                try Self.vae(changes)
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("vae/config.json")) {
            try Flux2VAEConfiguration(configJSON: Data())
        }
    }

    // MARK: text_encoder/config.json

    static let textJSON = """
        {
          "architectures": ["Qwen3ForCausalLM"],
          "attention_bias": false,
          "head_dim": 128,
          "hidden_size": 2560,
          "intermediate_size": 9728,
          "model_type": "qwen3",
          "num_attention_heads": 32,
          "num_hidden_layers": 36,
          "num_key_value_heads": 8,
          "rms_norm_eps": 1e-06,
          "rope_theta": 1000000,
          "vocab_size": 151936
        }
        """

    static func text(_ changes: [String: Any] = [:]) throws -> Flux2TextEncoderConfiguration {
        try Flux2TextEncoderConfiguration(configJSON: try json(textJSON, changing: changes))
    }

    @Test func readsTheReleasedTextEncoder() throws {
        let configuration = try Self.text()
        #expect(configuration.vocabularySize == 151_936)
        #expect(configuration.hiddenSize == 2560)
        #expect(configuration.layers == 36)
        #expect(configuration.heads == 32)
        #expect(configuration.keyValueHeads == 8)
        #expect(configuration.headDimensions == 128)
        #expect(configuration.intermediateSize == 9728)
        #expect(configuration.rotaryTheta == 1_000_000)
        #expect(configuration.rmsNormEpsilon == 1e-6)
        #expect(try Flux2TextEncoderConfiguration(configJSON: Data("{}".utf8)) == configuration)
    }

    @Test func refusesATextEncoderItDoesNotBuild() {
        let cases: [([String: Any], String)] = [
            (["hidden_size": 0], "sizes must be positive"),
            (["num_hidden_layers": 5000], "sizes must be positive"),
            (["num_key_value_heads": 5], "attention heads must be a multiple of key-value heads"),
            (["num_attention_heads": 0], "attention heads must be a multiple of key-value heads"),
            (["head_dim": 127], "head_dim must be even"),
            (["rope_theta": 0], "rope_theta and rms_norm_eps must be positive"),
            (["attention_bias": true], "attention_bias is not supported"),
        ]
        for (changes, message) in cases {
            #expect(throws: Self.invalid("text_encoder/config.json: \(message)"), "\(changes)") {
                try Self.text(changes)
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("text_encoder/config.json")) {
            try Flux2TextEncoderConfiguration(configJSON: Data("7".utf8))
        }
    }

    // MARK: scheduler/scheduler_config.json

    static let schedulerJSON = """
        {
          "_class_name": "FlowMatchEulerDiscreteScheduler",
          "base_image_seq_len": 256,
          "base_shift": 0.5,
          "max_image_seq_len": 4096,
          "max_shift": 1.15,
          "num_train_timesteps": 1000,
          "shift": 3.0,
          "shift_terminal": null,
          "time_shift_type": "exponential",
          "use_dynamic_shifting": true
        }
        """

    @Test func readsTheReleasedScheduler() throws {
        #expect(try Flux2SchedulerConfiguration(configJSON: Data(Self.schedulerJSON.utf8)).trainTimesteps == 1000)
        #expect(try Flux2SchedulerConfiguration(configJSON: Data("{}".utf8)).trainTimesteps == 1000)
    }

    @Test func refusesAScheduleItDoesNotBuild() throws {
        let cases: [([String: Any], String)] = [
            (["num_train_timesteps": 0], "num_train_timesteps must be positive"),
            (["use_dynamic_shifting": false], "only dynamic shifting is supported"),
            (["time_shift_type": "linear"], "only an exponential shift is supported"),
            (["shift_terminal": 0.02], "shift_terminal is not supported"),
        ]
        for (changes, message) in cases {
            let json = try Self.json(Self.schedulerJSON, changing: changes)
            #expect(throws: Self.invalid("scheduler/scheduler_config.json: \(message)"), "\(changes)") {
                try Flux2SchedulerConfiguration(configJSON: json)
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("scheduler/scheduler_config.json")) {
            try Flux2SchedulerConfiguration(configJSON: Data("no".utf8))
        }
    }

    // MARK: The pipeline's own numbers

    @Test func theReleasedSettingsAreTheReferences() throws {
        let settings = Flux2KleinSettings.released
        #expect(settings.maximumTextTokens == 512)
        #expect(settings.hiddenLayers == [9, 18, 27])
        #expect(settings.textEncoderDepth == 27)
        #expect(settings.queryKeyNormEpsilon == nil)
        #expect(settings.decoderStripRows == 128)
        #expect(settings.decoderAttentionChunk == 4096)
        #expect(settings == Flux2KleinSettings())
        // Three hidden layers of 2,560 make up the 7,680 the transformer reads.
        try settings.validate(transformer: try Self.transformer(), vae: try Self.vae(), textEncoder: try Self.text())
    }

    @Test func settingsMustDescribeTheCheckpoint() throws {
        func failure(
            _ change: (inout Flux2KleinSettings) -> Void = { _ in },
            transformer: [String: Any] = [:],
            text: [String: Any] = [:]
        ) throws -> Flux2ConfigurationError? {
            var settings = Flux2KleinSettings.released
            change(&settings)
            do {
                try settings.validate(
                    transformer: try Self.transformer(transformer),
                    vae: try Self.vae(),
                    textEncoder: try Self.text(text)
                )
                return nil
            } catch let error as Flux2ConfigurationError {
                return error
            }
        }
        #expect(try failure() == nil)
        #expect(try failure({ $0.maximumTextTokens = 0 }) == Self.invalid("bad settings"))
        #expect(try failure({ $0.decoderStripRows = 0 }) == Self.invalid("bad settings"))
        let noLayer = Self.invalid("the text encoder has no hidden layer of that number")
        #expect(try failure({ $0.hiddenLayers = [] }) == noLayer)
        #expect(try failure({ $0.hiddenLayers = [9, 18, 37] }) == noLayer)
        #expect(try failure(text: ["num_hidden_layers": 20]) == noLayer)
        var none = Flux2KleinSettings.released
        none.hiddenLayers = []
        #expect(none.textEncoderDepth == 0)
        let width = Self.invalid(
            "the text encoder's hidden layers do not make up the transformer's joint_attention_dim"
        )
        #expect(try failure({ $0.hiddenLayers = [9, 18] }) == width)
        #expect(try failure(text: ["hidden_size": 1024, "head_dim": 32]) == width)
        let channels = Self.invalid("the transformer's channels are not four of the decoder's latent pixels")
        #expect(try failure(transformer: ["in_channels": 64]) == channels)
        #expect(try failure(transformer: ["out_channels": 64]) == channels)
    }

    // MARK: Errors

    @Test func aFailedLoadSaysWhatWasWrong() {
        let passed = InferenceError.modelFilesMissing(detail: "vae/config.json")
        #expect(Flux2ConfigurationError.loadFailure(passed) == passed)
        #expect(
            Flux2ConfigurationError.loadFailure(Flux2ConfigurationError.unreadable("vae/config.json"))
                == .loadFailed(detail: "vae/config.json could not be read")
        )
        #expect(
            Flux2ConfigurationError.loadFailure(Self.invalid("vae/config.json: sizes must be positive"))
                == .loadFailed(detail: "vae/config.json: sizes must be positive")
        )
        struct Other: Error, CustomStringConvertible {
            var description: String { "something else" }
        }
        #expect(Flux2ConfigurationError.loadFailure(Other()) == .loadFailed(detail: "something else"))
    }
}
