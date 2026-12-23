import AppCore
import Foundation
import Testing

@testable import Inference

/// What is read from a Z-Image checkpoint's config files, and what is refused.
///
/// The JSON here is the released checkpoint's own (`Tongyi-MAI/Z-Image-Turbo`, revision
/// f332072), cut down to the fields that are read.
struct ZImageConfigurationTests {
    static func invalid(_ message: String) -> Flux2ConfigurationError { .invalid(message) }

    static func json(_ text: String, changing changes: [String: Any]) throws -> Data {
        try Flux2ConfigurationTests.json(text, changing: changes)
    }

    // MARK: model_index.json

    @Test func tellsThePipelinesApart() throws {
        #expect(try ImagePipelineKind(modelIndexJSON: Data(#"{"_class_name": "ZImagePipeline"}"#.utf8)) == .zImage)
        #expect(
            try ImagePipelineKind(modelIndexJSON: Data(#"{"_class_name": "Flux2KleinPipeline"}"#.utf8)) == .flux2Klein
        )
        for json in [#"{"_class_name": "FluxPipeline"}"#, "{}"] {
            #expect(throws: Self.invalid("model_index.json does not describe a pipeline the app runs")) {
                try ImagePipelineKind(modelIndexJSON: Data(json.utf8))
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("model_index.json")) {
            try ImagePipelineKind(modelIndexJSON: Data("[]".utf8))
        }
    }

    @Test func tellsAFolderItsPipeline() throws {
        #expect(ImagePipelineKind.of(try #require(ZImageFixture.directory)) == .zImage)
        #expect(ImagePipelineKind.of(try #require(Flux2Fixture.directory)) == .flux2Klein)
        #expect(ImagePipelineKind.of(FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) == nil)
    }

    // MARK: transformer/config.json

    static let transformerJSON = """
        {
          "_class_name": "ZImageTransformer2DModel",
          "all_f_patch_size": [1],
          "all_patch_size": [2],
          "axes_dims": [32, 48, 48],
          "axes_lens": [1536, 512, 512],
          "cap_feat_dim": 2560,
          "dim": 3840,
          "in_channels": 16,
          "n_heads": 30,
          "n_kv_heads": 30,
          "n_layers": 30,
          "n_refiner_layers": 2,
          "norm_eps": 1e-05,
          "qk_norm": true,
          "rope_theta": 256.0,
          "t_scale": 1000.0
        }
        """

    static func transformer(_ changes: [String: Any] = [:]) throws -> ZImageTransformerConfiguration {
        try ZImageTransformerConfiguration(configJSON: try json(transformerJSON, changing: changes))
    }

    @Test func readsTheReleasedTransformer() throws {
        let configuration = try Self.transformer()
        #expect(configuration.inChannels == 16)
        #expect(configuration.dimensions == 3840)
        #expect(configuration.layers == 30)
        #expect(configuration.refinerLayers == 2)
        #expect(configuration.heads == 30)
        #expect(configuration.headDimensions == 128)
        #expect(configuration.captionDimensions == 2560)
        #expect(configuration.epsilon == 1e-5)
        #expect(configuration.rotaryTheta == 256)
        #expect(configuration.rotaryAxes == [32, 48, 48])
        #expect(configuration.timeScale == 1000)
        #expect(configuration.patchChannels == 64)
        #expect(configuration.feedForwardSize == 10240)
        #expect(configuration.timeDimensions == 256)
        // The defaults are diffusers', which the released config states.
        #expect(try ZImageTransformerConfiguration(configJSON: Data("{}".utf8)) == configuration)
        // A narrow model embeds the time no wider than itself.
        #expect(
            try Self.transformer(["dim": 48, "n_heads": 2, "n_kv_heads": 2, "axes_dims": [8, 8, 8]]).timeDimensions
                == 48
        )
    }

    @Test func refusesATransformerItDoesNotBuild() {
        let cases: [([String: Any], String)] = [
            (["all_patch_size": [1]], "the only patch sizes supported are 2 and a frame patch size of 1"),
            (["all_patch_size": [2, 4]], "the only patch sizes supported are 2 and a frame patch size of 1"),
            (["all_f_patch_size": [2]], "the only patch sizes supported are 2 and a frame patch size of 1"),
            (["in_channels": 0], "sizes must be positive, and the width a multiple of the heads"),
            (["dim": 0], "sizes must be positive, and the width a multiple of the heads"),
            (["n_heads": 0], "sizes must be positive, and the width a multiple of the heads"),
            (["cap_feat_dim": 0], "sizes must be positive, and the width a multiple of the heads"),
            (["n_heads": 7], "sizes must be positive, and the width a multiple of the heads"),
            (["n_kv_heads": 10], "n_kv_heads must equal n_heads"),
            (["qk_norm": false], "a model without qk_norm is not supported"),
            (["siglip_feat_dim": 1152], "the Omni model, with image inputs, is not supported"),
            (["n_layers": 0], "bad depth"),
            (["n_layers": 257], "bad depth"),
            (["n_refiner_layers": -1], "bad depth"),
            (["n_refiner_layers": 65], "bad depth"),
            (["norm_eps": 0], "eps, rope_theta and t_scale must be positive"),
            (["rope_theta": 0], "eps, rope_theta and t_scale must be positive"),
            (["t_scale": 0], "eps, rope_theta and t_scale must be positive"),
            (["axes_dims": [64, 64]], "axes_dims must be three even numbers that add up to a head's width"),
            (["axes_dims": [31, 49, 48]], "axes_dims must be three even numbers that add up to a head's width"),
            (["axes_dims": [32, 48, 50]], "axes_dims must be three even numbers that add up to a head's width"),
            (["axes_dims": [0, 64, 64]], "axes_dims must be three even numbers that add up to a head's width"),
        ]
        for (changes, message) in cases {
            #expect(throws: Self.invalid("transformer/config.json: \(message)"), "\(changes)") {
                try Self.transformer(changes)
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("transformer/config.json")) {
            try ZImageTransformerConfiguration(configJSON: Data())
        }
    }

    // MARK: vae/config.json

    static let vaeJSON = """
        {
          "_class_name": "AutoencoderKL",
          "block_out_channels": [128, 256, 512, 512],
          "latent_channels": 16,
          "layers_per_block": 2,
          "mid_block_add_attention": true,
          "norm_num_groups": 32,
          "out_channels": 3,
          "scaling_factor": 0.3611,
          "shift_factor": 0.1159,
          "use_post_quant_conv": false,
          "use_quant_conv": false
        }
        """

    static func vae(_ changes: [String: Any] = [:]) throws -> (
        decoder: Flux2VAEConfiguration, scale: Double, shift: Double
    ) {
        try ZImageVAEConfiguration.decoder(configJSON: try json(vaeJSON, changing: changes))
    }

    @Test func readsTheReleasedDecoder() throws {
        let vae = try Self.vae()
        #expect(vae.scale == 0.3611 && vae.shift == 0.1159)
        #expect(vae.decoder.latentChannels == 16)
        #expect(vae.decoder.outChannels == 3)
        #expect(vae.decoder.blockChannels == [128, 256, 512, 512])
        #expect(vae.decoder.layersPerBlock == 2)
        #expect(vae.decoder.groups == 32)
        #expect(vae.decoder.latents == .scaled)
        #expect(vae.decoder.batchNormEpsilon == nil)
        #expect(vae.decoder.scale == 8)
        // Only the scale and the shift have no default.
        let bare = try ZImageVAEConfiguration.decoder(
            configJSON: Data(#"{"scaling_factor": 0.3611, "shift_factor": 0.1159}"#.utf8)
        )
        #expect(bare.decoder == vae.decoder)
    }

    @Test func refusesADecoderItDoesNotBuild() {
        let cases: [([String: Any], String)] = [
            (["_class_name": "AutoencoderKLFlux2"], "the autoencoder must be an AutoencoderKL"),
            (["scaling_factor": 0], "scaling_factor must be positive"),
            (["use_post_quant_conv": true], "a decoder with post_quant_conv is not supported"),
            (["mid_block_add_attention": false], "a decoder without attention is not supported"),
            (["out_channels": 4], "the decoder must make three channels"),
            (["block_out_channels": [128, 256, 512]], "block_out_channels must have four levels"),
        ]
        for (changes, message) in cases {
            #expect(throws: Self.invalid("vae/config.json: \(message)"), "\(changes)") {
                try Self.vae(changes)
            }
        }
        for missing in ["scaling_factor", "shift_factor"] {
            var object = (try? JSONSerialization.jsonObject(with: Data(Self.vaeJSON.utf8))) as? [String: Any] ?? [:]
            object[missing] = nil
            #expect(throws: Self.invalid("vae/config.json: scaling_factor and shift_factor must be given")) {
                try ZImageVAEConfiguration.decoder(configJSON: try JSONSerialization.data(withJSONObject: object))
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("vae/config.json")) {
            try ZImageVAEConfiguration.decoder(configJSON: Data())
        }
    }

    @Test func aDecoderIsBuiltFromItsSizes() throws {
        let packed = try Flux2VAEConfiguration(
            latentChannels: 32,
            outChannels: 3,
            blockChannels: [32, 32, 64, 64],
            layersPerBlock: 2,
            groups: 32,
            latents: .packed(batchNormEpsilon: 1e-4)
        )
        #expect(packed.batchNormEpsilon == 1e-4)
        #expect(throws: Self.invalid("vae/config.json: batch_norm_eps must be positive")) {
            try Flux2VAEConfiguration(
                latentChannels: 32,
                outChannels: 3,
                blockChannels: [32, 32, 64, 64],
                layersPerBlock: 2,
                groups: 32,
                latents: .packed(batchNormEpsilon: 0)
            )
        }
    }

    // MARK: scheduler/scheduler_config.json

    static let schedulerJSON = """
        {
          "_class_name": "FlowMatchEulerDiscreteScheduler",
          "num_train_timesteps": 1000,
          "use_dynamic_shifting": false,
          "shift": 3.0
        }
        """

    static func scheduler(_ changes: [String: Any] = [:]) throws -> ZImageSchedulerConfiguration {
        try ZImageSchedulerConfiguration(configJSON: try json(schedulerJSON, changing: changes))
    }

    @Test func readsTheReleasedScheduler() throws {
        let configuration = try Self.scheduler()
        #expect(configuration.trainTimesteps == 1000)
        #expect(configuration.shift == 3)
        let bare = try ZImageSchedulerConfiguration(configJSON: Data("{}".utf8))
        #expect(bare.trainTimesteps == 1000 && bare.shift == 1)
    }

    @Test func refusesASchedulerItDoesNotBuild() {
        let cases: [([String: Any], String)] = [
            (["num_train_timesteps": 0], "num_train_timesteps must be positive"),
            (["shift": 0], "shift must be positive"),
            (["use_dynamic_shifting": true], "dynamic shifting is not supported"),
            (["shift_terminal": 0.02], "shift_terminal is not supported"),
        ]
        for (changes, message) in cases {
            #expect(throws: Self.invalid("scheduler/scheduler_config.json: \(message)"), "\(changes)") {
                try Self.scheduler(changes)
            }
        }
        #expect(throws: Flux2ConfigurationError.unreadable("scheduler/scheduler_config.json")) {
            try ZImageSchedulerConfiguration(configJSON: Data())
        }
    }

    // MARK: The pipeline's own numbers

    @Test func theReleasedSettingsFitTheReleasedModel() throws {
        let settings = ZImageSettings.released
        #expect(settings.maximumTextTokens == 512)
        #expect(settings.standardSteps == 8)
        #expect(settings.sequenceMultiple == 32)
        #expect(settings.queryKeyNormEpsilon == 1e-5)
        #expect(settings.decoderStripRows == 128 && settings.decoderAttentionChunk == 4096)
        let text = try Flux2ConfigurationTests.text()
        #expect(ZImageSettings.hiddenLayer(of: text) == 35)
        try settings.validate(transformer: try Self.transformer(), vae: try Self.vae().decoder, textEncoder: text)
    }

    @Test func refusesSettingsAndConfigsThatDoNotFit() throws {
        let transformer = try Self.transformer()
        let decoder = try Self.vae().decoder
        let text = try Flux2ConfigurationTests.text()
        func refuses(_ message: String, _ check: () throws -> Void) {
            #expect(throws: Self.invalid(message)) { try check() }
        }
        for change in [
            { (s: inout ZImageSettings) in s.maximumTextTokens = 0 },
            { s in s.standardSteps = 0 },
            { s in s.sequenceMultiple = 0 },
            { s in s.queryKeyNormEpsilon = 0 },
            { s in s.decoderStripRows = 0 },
            { s in s.decoderAttentionChunk = 0 },
        ] {
            var settings = ZImageSettings.released
            change(&settings)
            refuses("bad settings") { try settings.validate(transformer: transformer, vae: decoder, textEncoder: text) }
        }
        refuses("the text encoder has no second to last hidden state") {
            try ZImageSettings.released.validate(
                transformer: transformer,
                vae: decoder,
                textEncoder: try Flux2ConfigurationTests.text(["num_hidden_layers": 1])
            )
        }
        refuses("the text encoder's width is not the transformer's cap_feat_dim") {
            try ZImageSettings.released.validate(
                transformer: try Self.transformer(["cap_feat_dim": 4096]),
                vae: decoder,
                textEncoder: text
            )
        }
        refuses("the transformer's channels are not the decoder's latent channels") {
            try ZImageSettings.released.validate(
                transformer: try Self.transformer(["in_channels": 32]),
                vae: decoder,
                textEncoder: text
            )
        }
    }
}
