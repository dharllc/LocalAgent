import AppCore
import Foundation
import Testing

@testable import Inference

/// What is in a Z-Image checkpoint's folder, how its tensors are named, and how much of it
/// loading reads.
///
/// The folder is the fixture model's (`Fixtures/ZImage/tiny`), which is laid out as the
/// released checkpoint is: a transformer and a text encoder in two files each with an index,
/// an autoencoder in one file, and in the autoencoder's file some tensors of an encoder that
/// nothing reads.
struct ZImageCheckpointTests {
    static func fixture() throws -> URL {
        try #require(ZImageFixture.directory)
    }

    /// A copy of the fixture's folder that a test may damage.
    static func copy() throws -> URL {
        let copy = FileManager.default.temporaryDirectory.appending(path: "zimage-checkpoint-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: try fixture(), to: copy)
        return copy
    }

    @Test func namesTheModel() {
        #expect(ZImageCheckpoint.repositoryID == "Tongyi-MAI/Z-Image-Turbo")
        #expect(ZImageSettings.released.standardSteps == 8)
    }

    /// The bytes loading reads are those of the transformer, the decoder, and the text
    /// encoder up to its fifth block, at two bytes a number: the fixture's are stored in four.
    /// The sixth block, the final normalization and the image encoder's tensors are in the
    /// files and are not counted.
    @Test func countsTheBytesLoadingReads() throws {
        let directory = try Self.fixture()
        let sizes = try JSONDecoder().decode(
            Flux2KleinCheckpointTests.Sizes.self,
            from: try Data(contentsOf: directory.appending(path: "sizes.json"))
        )
        #expect(ZImageCheckpoint.loadedBytes(in: directory) == sizes.loadedBytes / 2)
        #expect(sizes.loadedBytes < sizes.storedBytes)
    }

    /// A Z-Image model's figure is what loading reads; any other model, or a Z-Image folder
    /// that cannot be read, has none.
    @Test func givesAZImageModelItsMemoryFigure() throws {
        let directory = try Self.fixture()
        let model = ModelDescriptor(
            ref: ModelRef(sourceFolder: "/m", repoID: "tiny", revision: ""),
            directory: directory,
            format: .imageGeneration,
            availability: .unavailable(reason: "An image model.")
        )
        #expect(ZImageCheckpoint.bytesInMemory(of: model) == ZImageCheckpoint.loadedBytes(in: directory))
        var klein = model
        klein.directory = try #require(Flux2Fixture.directory)
        #expect(ZImageCheckpoint.bytesInMemory(of: klein) == nil)
        var chat = model
        chat.format = .mlx
        #expect(ZImageCheckpoint.bytesInMemory(of: chat) == nil)
        var nowhere = model
        nowhere.directory = nil
        #expect(ZImageCheckpoint.bytesInMemory(of: nowhere) == nil)
    }

    @Test func readsTheDiffusersNames() {
        func targets(_ key: String, _ part: Flux2KleinCheckpoint.Part = .transformer) -> [ZImageCheckpoint.Target] {
            ZImageCheckpoint.targets(of: key, in: part, textEncoderDepth: 35)
        }
        func name(_ key: String) -> String? {
            let found = targets(key)
            return found.count == 1 && found[0].third == nil ? found[0].name : nil
        }
        // What diffusers keeps under a patch size or in a sequence takes the app's name.
        #expect(name("all_x_embedder.2-1.weight") == "x_embedder.weight")
        #expect(name("all_x_embedder.2-1.bias") == "x_embedder.bias")
        #expect(name("all_final_layer.2-1.linear.weight") == "final_layer.linear.weight")
        #expect(name("all_final_layer.2-1.adaLN_modulation.1.bias") == "final_layer.modulation.bias")
        #expect(name("t_embedder.mlp.0.weight") == "t_embedder.linear_1.weight")
        #expect(name("t_embedder.mlp.2.bias") == "t_embedder.linear_2.bias")
        #expect(name("cap_embedder.0.weight") == "cap_embedder.norm.weight")
        #expect(name("cap_embedder.1.weight") == "cap_embedder.linear.weight")
        #expect(name("x_pad_token") == "x_pad_token")
        #expect(name("cap_pad_token") == "cap_pad_token")
        // A block's parameters keep their names, in each kind of block.
        for block in ["layers.29", "noise_refiner.1", "context_refiner.0"] {
            for parameter in [
                "attention.to_q.weight", "attention.to_out.0.weight", "attention.norm_k.weight",
                "feed_forward.w2.weight", "ffn_norm1.weight", "adaLN_modulation.0.bias",
            ] {
                #expect(name("\(block).\(parameter)") == "\(block).\(parameter)")
            }
        }
        // Anything else is not read.
        #expect(targets("norm_final.weight").isEmpty)
        #expect(targets("all_x_embedder.4-1.weight").isEmpty)
    }

    @Test func readsComfyUIsNames() {
        func targets(_ key: String) -> [ZImageCheckpoint.Target] {
            ZImageCheckpoint.targets(of: key, in: .transformer, textEncoderDepth: 35)
        }
        #expect(targets("x_embedder.weight") == [.init(name: "x_embedder.weight")])
        #expect(targets("final_layer.linear.bias") == [.init(name: "final_layer.linear.bias")])
        #expect(
            targets("final_layer.adaLN_modulation.1.weight") == [.init(name: "final_layer.modulation.weight")]
        )
        #expect(targets("layers.3.attention.out.weight") == [.init(name: "layers.3.attention.to_out.0.weight")])
        #expect(targets("layers.3.attention.q_norm.weight") == [.init(name: "layers.3.attention.norm_q.weight")])
        #expect(
            targets("context_refiner.1.attention.k_norm.weight")
                == [.init(name: "context_refiner.1.attention.norm_k.weight")]
        )
        // The fused projection is three parameters, a third of its rows each.
        #expect(
            targets("noise_refiner.0.attention.qkv.weight") == [
                .init(name: "noise_refiner.0.attention.to_q.weight", third: 0),
                .init(name: "noise_refiner.0.attention.to_k.weight", third: 1),
                .init(name: "noise_refiner.0.attention.to_v.weight", third: 2),
            ]
        )
        // The prefix of a whole ComfyUI checkpoint is taken off.
        #expect(
            targets("model.diffusion_model.layers.0.feed_forward.w1.weight")
                == [.init(name: "layers.0.feed_forward.w1.weight")]
        )
        #expect(targets("model.diffusion_model.x_pad_token") == [.init(name: "x_pad_token")])
    }

    @Test func readsTheDecoderAndTheTextEncoderUpToTheHiddenStateUsed() {
        func name(_ key: String, _ part: Flux2KleinCheckpoint.Part) -> String? {
            ZImageCheckpoint.targets(of: key, in: part, textEncoderDepth: 35).first?.name
        }
        #expect(name("decoder.conv_in.weight", .vae) == "decoder.conv_in.weight")
        #expect(name("encoder.conv_in.weight", .vae) == nil)
        #expect(name("quant_conv.weight", .vae) == nil)
        #expect(name("post_quant_conv.weight", .vae) == nil)
        #expect(name("model.embed_tokens.weight", .textEncoder) == "embed_tokens.weight")
        #expect(name("model.layers.34.mlp.up_proj.weight", .textEncoder) == "layers.34.mlp.up_proj.weight")
        #expect(name("model.layers.35.mlp.up_proj.weight", .textEncoder) == nil)
        #expect(name("model.norm.weight", .textEncoder) == nil)
    }

    @Test func findsEachPartsWeightFiles() throws {
        let directory = try Self.fixture()
        #expect(
            ZImageCheckpoint.weightFiles(of: .textEncoder, in: directory).map(\.lastPathComponent)
                == ["model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"]
        )
        #expect(
            ZImageCheckpoint.weightFiles(of: .transformer, in: directory).map(\.lastPathComponent) == [
                "diffusion_pytorch_model-00001-of-00002.safetensors",
                "diffusion_pytorch_model-00002-of-00002.safetensors",
            ]
        )
        #expect(
            ZImageCheckpoint.weightFiles(of: .vae, in: directory).map(\.lastPathComponent)
                == ["diffusion_pytorch_model.safetensors"]
        )
    }

    /// A transformer is one file, or the files its index names, or else every numbered file.
    /// One file wins over the others, as a fine-tune put beside the released index does.
    @Test func findsATransformerInEachLayout() throws {
        let directory = try Self.copy()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appending(path: "transformer")
        func names() -> [String] { DiffusersWeightFiles.files(in: folder).map(\.lastPathComponent) }
        let shards = [
            "diffusion_pytorch_model-00001-of-00002.safetensors", "diffusion_pytorch_model-00002-of-00002.safetensors",
        ]
        #expect(names() == shards)
        try FileManager.default.removeItem(at: folder.appending(path: "diffusion_pytorch_model.safetensors.index.json"))
        #expect(names() == shards)
        try FileManager.default.copyItem(
            at: folder.appending(path: shards[0]),
            to: folder.appending(path: "diffusion_pytorch_model.safetensors")
        )
        #expect(names() == ["diffusion_pytorch_model.safetensors"])
        let empty = directory.appending(path: "nothing")
        #expect(DiffusersWeightFiles.files(in: empty).isEmpty)
    }

    /// A whole snapshot lacks nothing; one with files gone, or cut short, is told from it
    /// by name, and has no memory figure.
    @Test func namesWhatASnapshotLacks() throws {
        #expect(ZImageCheckpoint.missingFiles(in: try Self.fixture()).isEmpty)

        let directory = try Self.copy()
        defer { try? FileManager.default.removeItem(at: directory) }
        func remove(_ path: String) throws {
            try FileManager.default.removeItem(at: directory.appending(path: path))
        }
        try remove("scheduler/scheduler_config.json")
        try remove("transformer/diffusion_pytorch_model-00002-of-00002.safetensors")
        #expect(
            ZImageCheckpoint.missingFiles(in: directory) == [
                "scheduler/scheduler_config.json", "transformer/diffusion_pytorch_model-00002-of-00002.safetensors",
            ]
        )
        #expect(ZImageCheckpoint.loadedBytes(in: directory) == nil)

        // A text encoder cut off in copying, and one with no config to say how deep it is.
        let shard = directory.appending(path: "text_encoder/model-00001-of-00002.safetensors")
        try Data(contentsOf: shard).prefix(2_000).write(to: shard)
        #expect(
            ZImageCheckpoint.missingFiles(in: directory).contains(
                "text_encoder/model-00001-of-00002.safetensors (incomplete)"
            )
        )
        try remove("text_encoder/config.json")
        #expect(ZImageCheckpoint.loadedBytes(in: directory) == nil)

        // No weights at all.
        try remove("transformer/diffusion_pytorch_model.safetensors.index.json")
        try remove("transformer/diffusion_pytorch_model-00001-of-00002.safetensors")
        try remove("text_encoder/model.safetensors.index.json")
        try remove("text_encoder/model-00001-of-00002.safetensors")
        try remove("text_encoder/model-00002-of-00002.safetensors")
        let missing = ZImageCheckpoint.missingFiles(in: directory)
        #expect(missing.contains("transformer/diffusion_pytorch_model.safetensors"))
        #expect(missing.contains("text_encoder/model.safetensors"))
    }

    /// The memory figure of a folder whose text encoder's config is there but whose weights
    /// are not, or cannot be read.
    @Test func hasNoFigureForWeightsItCannotRead() throws {
        let directory = try Self.copy()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not weights".utf8).write(to: directory.appending(path: "vae/diffusion_pytorch_model.safetensors"))
        #expect(ZImageCheckpoint.loadedBytes(in: directory) == nil)
        try FileManager.default.removeItem(at: directory.appending(path: "vae/diffusion_pytorch_model.safetensors"))
        try FileManager.default.removeItem(at: directory.appending(path: "transformer"))
        #expect(ZImageCheckpoint.loadedBytes(in: directory) == nil)
    }
}
