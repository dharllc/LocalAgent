import AppCore
import Foundation
import Testing

@testable import Inference

/// Whether an Inkling 2 checkpoint has a vision tower, asked of made-up checkpoints: the
/// configuration the model is built from, the memory it is said to take, and whether it is
/// shown images have to give one answer. See docs/spec/inference.md, "Inkling 2 and
/// images", and docs/spec/models.md, "Image support".
@Suite struct Inkling2VisionTowerPresenceTests {
    /// One made-up checkpoint: what its `config.json` says of a tower, and whether its
    /// weight files hold one.
    struct Checkpoint: CustomTestStringConvertible, Sendable {
        var name: String
        /// The text put after `"vision_config": `, or `nil` for no key at all.
        var visionConfig: String?
        var hasTowerTensors: Bool
        /// Whether `config.json` describes a tower.
        var describesTower: Bool

        var hasTower: Bool { describesTower && hasTowerTensors }
        var testDescription: String { "\(name), \(hasTowerTensors ? "with" : "without") the tower's tensors" }
    }

    static let full = """
        {"model_type": "inkling2_vision", "text_hidden_size": 64, "native_patch_size": 4, "adapter_merge_size": 2,
         "projection_hidden_dim": 96, "hidden_size": 32, "num_hidden_layers": 3, "num_attention_heads": 2,
         "mlp_ratio": 4.0, "posemb_grid_size": 6}
        """

    /// What a `config.json` can say of a tower, and whether that describes one.
    static let configs: [(name: String, visionConfig: String?, describesTower: Bool)] = [
        ("no vision_config", nil, false),
        ("an empty vision_config", "{}", false),
        ("a null vision_config", "null", false),
        ("a vision_config that is not an object", #""inkling2_vision""#, false),
        ("a list for a vision_config", "[1, 2]", false),
        // Partial: something is there, and not the tower's size.
        ("a partial vision_config", #"{"model_type": "inkling2_vision", "hidden_size": 32}"#, false),
        ("a vision_config without its layers", #"{"hidden_size": 32, "num_attention_heads": 2}"#, false),
        (
            "a vision_config with a null size",
            #"{"hidden_size": null, "num_hidden_layers": 3, "num_attention_heads": 2}"#, false
        ),
        (
            "a vision_config with a size in words",
            #"{"hidden_size": "wide", "num_hidden_layers": 3, "num_attention_heads": 2}"#, false
        ),
        (
            "a vision_config with another setting in words",
            #"{"hidden_size": 32, "num_hidden_layers": 3, "num_attention_heads": 2, "mlp_ratio": "four"}"#, false
        ),
        ("the tower's size alone", #"{"hidden_size": 32, "num_hidden_layers": 3, "num_attention_heads": 2}"#, true),
        ("a full vision_config", full, true),
    ]

    /// Every config, with the tower's tensors in the weight files and without.
    static let checkpoints: [Checkpoint] = configs.flatMap { config in
        [true, false].map {
            Checkpoint(
                name: config.name,
                visionConfig: config.visionConfig,
                hasTowerTensors: $0,
                describesTower: config.describesTower
            )
        }
    }

    static let languageModelBytes = 640
    static let towerBytes = 80

    /// The whole `config.json`: the released language model's, with `vision_config` as given.
    static func configJSON(visionConfig: String?) throws -> Data {
        let text = String(decoding: try Inkling2ConfigurationTests.configJSON(), as: UTF8.self)
        guard let visionConfig else { return Data(text.utf8) }
        let end = try #require(text.lastIndex(of: "}"))
        return Data((text[..<end] + #", "vision_config": \#(visionConfig)}"#).utf8)
    }

    /// Writes the checkpoint to a folder of its own: `config.json`, and weight files that
    /// hold a language model, with or without a tower's tensors, behind a weight index.
    static func write(_ checkpoint: Checkpoint) throws -> URL {
        let directory = try SafetensorsFixture.temporaryDirectory()
        func tensor(_ name: String, bytes: Int) -> SafetensorsFixture.Tensor {
            .init(name: name, dtype: "F32", shape: [bytes / 4], bytes: Array(repeating: 0, count: bytes))
        }
        try SafetensorsFixture.file([tensor("model.embed.weight", bytes: 400), tensor("lm_head.weight", bytes: 240)])
            .write(to: directory.appending(path: "model-00001-of-00002.safetensors"))
        let second =
            checkpoint.hasTowerTensors
            ? [tensor("vision_tower.proj_in.weight", bytes: towerBytes)]
            : [tensor("model.layers.0.weight", bytes: 0)]
        try SafetensorsFixture.file(second).write(to: directory.appending(path: "model-00002-of-00002.safetensors"))
        try JSONSerialization.data(withJSONObject: [
            "weight_map": [
                "model.embed.weight": "model-00001-of-00002.safetensors",
                "other": "model-00002-of-00002.safetensors",
            ]
        ]).write(to: directory.appending(path: "model.safetensors.index.json"))
        try configJSON(visionConfig: checkpoint.visionConfig).write(to: directory.appending(path: "config.json"))
        return directory
    }

    static func descriptor(_ directory: URL?, supportsImages: Bool = false) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/inkling", revision: ""),
            directory: directory,
            format: .mlx,
            availability: .available,
            sizeOnDisk: 1000,
            hasChatTemplate: true,
            supportsImages: supportsImages,
            modelType: Inkling2Configuration.modelType
        )
    }

    // MARK: What the file describes

    @Test(
        arguments: configs.map {
            Checkpoint(
                name: $0.name,
                visionConfig: $0.visionConfig,
                hasTowerTensors: true,
                describesTower: $0.describesTower
            )
        }
    )
    func aVisionConfigDescribesATowerWhenItStatesTheTowersSize(checkpoint: Checkpoint) throws {
        let config = try Self.configJSON(visionConfig: checkpoint.visionConfig)
        #expect((Inkling2VisionConfiguration.described(in: config) != nil) == checkpoint.describesTower)
    }

    @Test func whatIsDescribedIsReadAsBefore() throws {
        let described = try #require(
            Inkling2VisionConfiguration.described(in: try Self.configJSON(visionConfig: Self.full))
        )
        #expect(described.hiddenSize == 32 && described.layerCount == 3 && described.headCount == 2)
        #expect(described.patchSize == 4 && described.mergeSize == 2 && described.positionGridSize == 6)
        // Trailing commas and comments turn up in real configs.
        let relaxed = Data(
            #"{"vision_config": {"hidden_size": 32, "num_hidden_layers": 3, "num_attention_heads": 2,}, /* note */ }"#
                .utf8
        )
        #expect(Inkling2VisionConfiguration.described(in: relaxed)?.hiddenSize == 32)
        #expect(Inkling2VisionConfiguration.described(in: Data("{".utf8)) == nil)
        #expect(Inkling2VisionConfiguration.described(in: Data("[1]".utf8)) == nil)
        #expect(
            Inkling2VisionConfiguration.requiredKeys == ["hidden_size", "num_hidden_layers", "num_attention_heads"]
        )
    }

    // MARK: The three places agree

    /// The model that is built, the memory it is said to take and whether it is shown
    /// images all come to the same answer, for every made-up checkpoint.
    @Test(arguments: checkpoints)
    func theConfigurationTheMemoryFigureAndImageSupportAgree(checkpoint: Checkpoint) async throws {
        let directory = try Self.write(checkpoint)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try Data(contentsOf: directory.appending(path: "config.json"))

        // The one answer.
        #expect(Inkling2Checkpoint.holdsVisionTowerTensors(in: directory) == checkpoint.hasTowerTensors)
        #expect(Inkling2Checkpoint.hasVisionTower(in: directory) == checkpoint.hasTower)

        // The configuration the loader builds the model from. A checkpoint without a tower
        // is a language model, and is not refused for what its `vision_config` holds.
        let built = try Inkling2Configuration(
            configJSON: config,
            hasVisionTowerTensors: Inkling2Checkpoint.holdsVisionTowerTensors(in: directory)
        )
        #expect((built.vision != nil) == checkpoint.hasTower)
        let text = try Inkling2Configuration(configJSON: try Self.configJSON(visionConfig: nil))
        var withoutTower = built
        withoutTower.vision = nil
        #expect(withoutTower == text, "The language model is the same whatever is said of a tower")

        // The memory figure counts the tower's tensors only for a model that keeps them.
        let expected = Self.languageModelBytes + (checkpoint.hasTower ? Self.towerBytes : 0)
        #expect(Inkling2Checkpoint.bytesInMemory(of: Self.descriptor(directory)) == Int64(expected))
        #expect(MLXSupport.memoryBytes(of: Self.descriptor(directory)) == Int64(expected))

        // Whether it is marked "Images", by the rule and through the real check.
        let library = ImageSupport.Library(
            implementsVisionModel: { _ in true },
            reconstructedProcessor: { _, _ in "Qwen3VLProcessor" }
        )
        #expect(await ImageSupport.takesImages(Self.descriptor(directory), library: library) == checkpoint.hasTower)
        #expect(await MLXSupport.takesImages(Self.descriptor(directory)) == checkpoint.hasTower)
        #expect(
            ImageSupport.hasInAppVisionTower(modelType: Inkling2Configuration.modelType, directory: directory)
                == checkpoint.hasTower
        )
    }

    /// A checkpoint without a tower refuses an image with the usual reason, before
    /// anything is loaded: the service goes by what the catalog recorded of the model,
    /// which is the answer above.
    @Test(arguments: checkpoints.filter { !$0.hasTower })
    func aCheckpointWithoutATowerRefusesAnImageWithTheUsualReason(checkpoint: Checkpoint) async throws {
        let directory = try Self.write(checkpoint)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = Self.descriptor(directory, supportsImages: await MLXSupport.takesImages(Self.descriptor(directory)))
        #expect(!model.supportsImages)

        let engine = ScriptedEngine(responses: [.reply("never")])
        let helper = ImagePromptTests()
        let events = await allEvents(
            helper.service(engine).generate(helper.request([ImagePromptTests.question]), using: model)
        )

        #expect(events == [.failed(.imagesNotSupported, nil)])
        #expect(await engine.loadRequests.isEmpty)
    }

    // MARK: The parts

    @Test func theTowersTensorsAreLookedForInTheWeightFilesTheIndexNames() throws {
        let directory = try SafetensorsFixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // No weight files at all.
        #expect(!Inkling2Checkpoint.holdsVisionTowerTensors(in: directory))
        #expect(!Inkling2Checkpoint.hasVisionTower(in: directory))

        // A file that is not a weight file does not count, and one that cannot be read
        // holds nothing.
        let tower = SafetensorsFixture.file([
            .init(name: "vision_tower.proj_in.weight", dtype: "F32", shape: [1], bytes: [0, 0, 0, 0])
        ])
        try tower.write(to: directory.appending(path: "mtp.safetensors"))
        try Data("not safetensors".utf8).write(to: directory.appending(path: "model.safetensors"))
        #expect(!Inkling2Checkpoint.holdsVisionTowerTensors(in: directory))

        try tower.write(to: directory.appending(path: "model.safetensors"))
        #expect(Inkling2Checkpoint.holdsVisionTowerTensors(in: directory))
        // Tensors and no `config.json`: nothing describes a tower.
        #expect(!Inkling2Checkpoint.hasVisionTower(in: directory))
        #expect(Inkling2Checkpoint.visionTowerPrefix == "vision_tower.")
    }

    /// With only the file to go by, the configuration takes the file's word: this is how
    /// the reference tests build the fixture models.
    @Test func withoutBeingToldOfTheWeightsTheConfigurationGoesByTheFile() throws {
        let described = try Inkling2Configuration(configJSON: try Self.configJSON(visionConfig: Self.full))
        #expect(described.vision?.hiddenSize == 32)
        let empty = try Inkling2Configuration(configJSON: try Self.configJSON(visionConfig: "{}"))
        #expect(empty.vision == nil)
        // A tower that is described and present but cannot be built is still refused, with
        // a reason: it is not quietly left out.
        let unbuildable = #"{"hidden_size": 30, "num_hidden_layers": 3, "num_attention_heads": 4}"#
        #expect {
            try Inkling2Configuration(configJSON: try Self.configJSON(visionConfig: unbuildable))
        } throws: { error in
            guard case Inkling2ConfigurationError.invalid(let message) = error else { return false }
            return message.hasPrefix("vision_config: ")
        }
        // The same checkpoint without the tower's tensors is a language model.
        #expect(
            try Inkling2Configuration(
                configJSON: try Self.configJSON(visionConfig: unbuildable),
                hasVisionTowerTensors: false
            ).vision == nil
        )
    }

    @Test func bothInAppVisionTowersRequireCheckpointFiles() {
        let nowhere = URL(filePath: "/nonexistent/model")
        #expect(!ImageSupport.hasInAppVisionTower(modelType: Qwen4ExpConfiguration.modelType, directory: nowhere))
        #expect(!ImageSupport.hasInAppVisionTower(modelType: Inkling2Configuration.modelType, directory: nowhere))
    }
}
