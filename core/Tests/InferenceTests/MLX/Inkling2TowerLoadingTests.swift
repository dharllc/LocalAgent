import AppCore
import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import Inference

/// An Inkling 2 checkpoint is loaded with a vision tower only when it has one: when its
/// `config.json` describes it and its weight files hold it. Checked by building the fixture
/// models the way the loader does (`Inkling2Loader.factory(for:)`) and loading their weights
/// with the library, from copies of the fixtures whose `config.json` says something else of
/// the tower. In the default suite: the fixture models are small and random.
@Suite(.serialized) struct Inkling2TowerLoadingTests {
    /// A copy of a fixture checkpoint in a folder of its own, with `config.json` changed.
    static func checkpoint(_ variant: String, edit: (inout [String: Any]) -> Void) throws -> URL {
        let source = try #require(
            Bundle.module.url(forResource: variant, withExtension: nil, subdirectory: "Fixtures/Inkling2")
        )
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "inkling2-tower-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["model.safetensors", "model.safetensors.index.json"] {
            try FileManager.default.copyItem(at: source.appending(path: name), to: directory.appending(path: name))
        }
        let data = try Data(contentsOf: source.appending(path: "config.json"))
        var config = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        edit(&config)
        try JSONSerialization.data(withJSONObject: config).write(to: directory.appending(path: "config.json"))
        return directory
    }

    /// The model as the loader builds it for the checkpoint in `directory`, with its
    /// weights loaded by the library, as when the app loads it.
    static func load(_ directory: URL) async throws -> Inkling2Model {
        ModelTests.locateMetalLibrary()
        let data = try Data(contentsOf: directory.appending(path: "config.json"))
        let base = try JSONDecoder.json5().decode(BaseConfiguration.self, from: data)
        let built = try await Inkling2Loader.factory(for: directory).typeRegistry
            .createModel(configuration: data, modelType: base.modelType)
        let model = try #require(built as? Inkling2Model)
        try await loadWeights(modelDirectory: directory, model: model, perLayerQuantization: base.perLayerQuantization)
        model.train(false)
        return model
    }

    /// The model's scores for a short prompt of text.
    static func scores(_ model: Inkling2Model) throws -> [Float] {
        let tokens: [Int32] = [3, 17, 5, 9, 40, 2, 11, 63, 7, 21, 30, 4]
        let output = model(MLXArray(tokens, [1, tokens.count]), cache: try model.newCache(parameters: nil))
        return output.asArray(Float.self)
    }

    /// What a `config.json` can say that describes no tower.
    static let withoutATower: [(name: String, edit: @Sendable (inout [String: Any]) -> Void)] = [
        ("no vision_config", { $0["vision_config"] = nil }),
        ("an empty vision_config", { $0["vision_config"] = [String: Any]() }),
        ("a null vision_config", { $0["vision_config"] = NSNull() }),
        ("a partial vision_config", { $0["vision_config"] = ["model_type": "inkling2_vision", "hidden_size": 32] }),
    ]

    /// A checkpoint whose weight files hold a tower that its `config.json` does not
    /// describe is loaded as a language model: no tower is built, the tower's tensors are
    /// left in the file, and its text scores are those of the checkpoint loaded whole.
    @Test func aCheckpointWhoseConfigDescribesNoTowerLoadsAsTextOnly() async throws {
        let whole = try Self.checkpoint("vision-f32") { _ in }
        defer { try? FileManager.default.removeItem(at: whole) }
        let withTower = try await Self.load(whole)
        #expect(withTower.visionTower != nil)
        #expect(withTower.configuration.vision != nil)
        #expect(Inkling2Checkpoint.hasVisionTower(in: whole))
        let reference = try Self.scores(withTower)
        let wholeBytes = try #require(Inkling2Checkpoint.bytesInMemory(of: Self.descriptor(whole)))

        for (name, edit) in Self.withoutATower {
            let directory = try Self.checkpoint("vision-f32", edit: edit)
            defer { try? FileManager.default.removeItem(at: directory) }

            #expect(!Inkling2Checkpoint.hasVisionTower(in: directory), "\(name)")
            #expect(Inkling2Checkpoint.holdsVisionTowerTensors(in: directory), "\(name)")
            let model = try await Self.load(directory)
            #expect(model.visionTower == nil, "\(name)")
            #expect(model.configuration.vision == nil, "\(name)")
            #expect(try Self.scores(model) == reference, "\(name): text is as it is with the tower")
            // It is not shown images, refuses them itself, and is said to take less memory.
            #expect(await MLXSupport.takesImages(Self.descriptor(directory)) == false, "\(name)")
            #expect(throws: Inkling2ImageError.noVisionTower) {
                try model.imageFeatures(MLXArray.zeros([1, 8, 8, 3]), grids: [(rows: 1, cols: 1)])
            }
            let bytes = try #require(Inkling2Checkpoint.bytesInMemory(of: Self.descriptor(directory)))
            #expect(bytes < wholeBytes, "\(name)")
        }
        #expect(await MLXSupport.takesImages(Self.descriptor(whole)))
    }

    /// A text-only conversion that kept the whole `vision_config` has no tower either:
    /// built with one, the model would ask the weight files for tensors they do not hold,
    /// and the load would fail.
    @Test func aCheckpointWithoutTheTowersTensorsLoadsAsTextOnly() async throws {
        let vision = try Self.checkpoint("vision-f32") { _ in }
        defer { try? FileManager.default.removeItem(at: vision) }
        let visionConfig = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: vision.appending(path: "config.json")))
                as? [String: Any]
        )
        let text = try Self.checkpoint("f32") { _ in }
        defer { try? FileManager.default.removeItem(at: text) }
        let described = try Self.checkpoint("f32") {
            $0["vision_config"] = visionConfig["vision_config"]
            $0["image_token_id"] = visionConfig["image_token_id"]
        }
        defer { try? FileManager.default.removeItem(at: described) }

        let config = try Data(contentsOf: described.appending(path: "config.json"))
        #expect(Inkling2VisionConfiguration.described(in: config) != nil)
        #expect(!Inkling2Checkpoint.holdsVisionTowerTensors(in: described))
        #expect(!Inkling2Checkpoint.hasVisionTower(in: described))

        let model = try await Self.load(described)
        #expect(model.visionTower == nil)
        #expect(try Self.scores(model) == Self.scores(try await Self.load(text)))
        #expect(await MLXSupport.takesImages(Self.descriptor(described)) == false)
        #expect(
            Inkling2Checkpoint.bytesInMemory(of: Self.descriptor(described))
                == Inkling2Checkpoint.bytesInMemory(of: Self.descriptor(text))
        )
        // Taken at its word, the same file builds a tower the weights cannot fill, which
        // is what loading did before it looked.
        let trusting = Inkling2Model(try Inkling2Configuration(configJSON: config))
        let base = try JSONDecoder.json5().decode(BaseConfiguration.self, from: config)
        #expect(throws: (any Error).self) {
            try loadWeights(modelDirectory: described, model: trusting, perLayerQuantization: base.perLayerQuantization)
        }
    }

    static func descriptor(_ directory: URL) -> ModelDescriptor {
        Inkling2VisionTowerPresenceTests.descriptor(directory)
    }
}
