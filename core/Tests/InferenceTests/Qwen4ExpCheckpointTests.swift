import AppCore
import Foundation
import Testing

@testable import Inference

@Suite struct Qwen4ExpCheckpointTests {
    @Test(arguments: [
        ("language_model.model.layers.0.mlp.switch_mlp.gate_proj.weight", true),
        ("language_model.model.layers.1.ple.key_proj.scales", true),
        ("language_model.model.layers.1.ple.ple_embedding.ngram_embedding.weight_scale", true),
        ("language_model.lm_head.weight", true),
        // The n-gram table, under both spellings of a shard's name.
        ("language_model.model.layers.1.ple.ple_embedding.ngram_embedding.shards.17.weight", false),
        ("model.language_model.layers.1.ple.ple_embedding.ngram_embedding.shard_17.biases", false),
        // The vision tower, under both spellings.
        ("vision_tower.blocks.0.attn.qkv.weight", true),
        ("model.visual.patch_embed.proj.weight", true),
        // The draft head.
        ("mtp.layers.0.mlp.gate.weight", false),
        ("model.mtp.fc_hidden.weight", false),
        ("language_model.mtp.fc_hidden.weight", false),
        // What the checkpoint records about its hashing.
        ("language_model.model.layers.1.ple.ple_embedding.layer_multipliers", false),
        ("language_model.model.layers.1.ple.ple_embedding.ngram_heads_vocab_sizes", false),
        ("language_model.model.layers.1.ple.ple_embedding.ngram_heads_offsets", false),
    ])
    func saysWhichTensorsAreReadIntoMemory(key: String, isLoaded: Bool) {
        #expect(Qwen4ExpCheckpoint.isLoaded(key) == isLoaded)
    }

    @Test func recognizesTheHashingRecords() {
        #expect(Qwen4ExpCheckpoint.isHashingRecord("x.ple_embedding.layer_multipliers"))
        #expect(!Qwen4ExpCheckpoint.isHashingRecord("x.ple_embedding.ngram_embedding.weight_scale"))
    }

    @Test func recognizesTheVisionTowersTensors() {
        #expect(Qwen4ExpCheckpoint.isVisionTower("vision_tower.merger.linear_fc1.weight"))
        #expect(Qwen4ExpCheckpoint.isVisionTower("model.visual.pos_embed.weight"))
        #expect(!Qwen4ExpCheckpoint.isVisionTower("language_model.model.embed_tokens.weight"))
    }

    /// A conversion can describe a tower in its config and leave the weights out. Whether
    /// the tower is there is read from the weight files' tables of contents.
    @Test func findsAVisionTowerInTheWeightFiles() throws {
        let directory = try SafetensorsFixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!Qwen4ExpCheckpoint.hasVisionTower(in: directory))
        try SafetensorsFixture.file([tensor("language_model.lm_head.weight", bytes: 16)])
            .write(to: directory.appending(path: "model-00001-of-00002.safetensors"))
        #expect(!Qwen4ExpCheckpoint.hasVisionTower(in: directory))
        try Data("not a weight file".utf8).write(to: directory.appending(path: "model-00002-of-00002.safetensors"))
        #expect(!Qwen4ExpCheckpoint.hasVisionTower(in: directory))
        try SafetensorsFixture.file([tensor("vision_tower.pos_embed.weight", bytes: 16)])
            .write(to: directory.appending(path: "model-00002-of-00002.safetensors"))
        #expect(Qwen4ExpCheckpoint.hasVisionTower(in: directory))
        #expect(!Qwen4ExpCheckpoint.hasMTP(in: directory))
        try Data("not a weight file".utf8).write(to: directory.appending(path: "model-00003-of-00003.safetensors"))
        #expect(!Qwen4ExpCheckpoint.hasMTP(in: directory))
        try SafetensorsFixture.file([tensor("mtp.fc_hidden.weight", bytes: 16)])
            .write(to: directory.appending(path: "model-00003-of-00003.safetensors"))
        #expect(Qwen4ExpCheckpoint.hasMTP(in: directory))
    }

    private func model(type: String? = "qwen4_exp", directory: URL?) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/model", revision: ""),
            directory: directory,
            format: .mlx,
            availability: .available,
            sizeOnDisk: 1000,
            modelType: type
        )
    }

    private func tensor(_ name: String, bytes: Int) -> SafetensorsFixture.Tensor {
        .init(name: name, dtype: "F32", shape: [bytes / 4], bytes: Array(repeating: 0, count: bytes))
    }

    /// Two weight files named by the index, and one beside them that is not the model's.
    @Test func addsUpTheTensorsThatAreLoaded() throws {
        let directory = try SafetensorsFixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let table = "language_model.model.layers.1.ple.ple_embedding.ngram_embedding.shards.0"
        try SafetensorsFixture.file([
            tensor("language_model.lm_head.weight", bytes: 400),
            tensor("\(table).weight", bytes: 4000),
            tensor("vision_tower.pos_embed.weight", bytes: 80),
        ]).write(to: directory.appending(path: "model-00001-of-00002.safetensors"))
        try SafetensorsFixture.file([
            tensor("language_model.model.embed_tokens.weight", bytes: 240),
            tensor("mtp.fc_hidden.weight", bytes: 120),
        ]).write(to: directory.appending(path: "model-00002-of-00002.safetensors"))
        try SafetensorsFixture.file([tensor("stray", bytes: 8000)])
            .write(to: directory.appending(path: "model-extra.safetensors"))
        try JSONSerialization.data(withJSONObject: [
            "weight_map": [
                "language_model.lm_head.weight": "model-00001-of-00002.safetensors",
                "language_model.model.embed_tokens.weight": "model-00002-of-00002.safetensors",
            ]
        ]).write(to: directory.appending(path: "model.safetensors.index.json"))

        #expect(
            Qwen4ExpCheckpoint.weightFiles(in: directory).map(\.lastPathComponent)
                == ["model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"]
        )
        // When physical memory has room, the MTP draft head (120 bytes) and n-gram table
        // (4000 bytes) are loaded into memory alongside the 720 bytes of model weights;
        // when memory is tight, both stay on disk.
        let roomy: Int64 = 16 << 30
        let tight: Int64 = 5000
        #expect(Qwen4ExpCheckpoint.hasMTP(in: directory))
        #expect(!Qwen4ExpCheckpoint.hasMTP(in: directory.appending(path: "absent")))
        #expect(Qwen4ExpCheckpoint.bytesInMemory(of: model(directory: directory), physicalMemoryBytes: roomy) == 4840)
        #expect(
            Qwen4ExpCheckpoint.bytesInMemory(
                of: model(type: "qwen4_moe", directory: directory),
                physicalMemoryBytes: roomy
            )
                == 4840
        )
        #expect(Qwen4ExpCheckpoint.bytesInMemory(of: model(directory: directory), physicalMemoryBytes: tight) == 720)
        #expect(Qwen4ExpCheckpoint.shouldLoadMTP(in: directory, physicalMemoryBytes: roomy))
        #expect(!Qwen4ExpCheckpoint.shouldLoadMTP(in: directory, physicalMemoryBytes: tight))
        #expect(!Qwen4ExpCheckpoint.shouldLoadMTP(in: directory.appending(path: "absent")))
        #expect(!Qwen4ExpCheckpoint.keepsMTPInMemory(loadedBytes: 720, mtpBytes: 0, physicalMemoryBytes: roomy))
        #expect(Qwen4ExpCheckpoint.shouldKeepNGramTableInMemory(in: directory, physicalMemoryBytes: roomy))
        #expect(!Qwen4ExpCheckpoint.shouldKeepNGramTableInMemory(in: directory, physicalMemoryBytes: tight))
        #expect(!Qwen4ExpCheckpoint.shouldKeepNGramTableInMemory(in: directory.appending(path: "absent")))
        #expect(
            !Qwen4ExpCheckpoint.keepsNGramTableInMemory(loadedBytes: 720, ngramBytes: 0, physicalMemoryBytes: roomy)
        )
        // Only a Qwen4-Exp model with a folder is looked at.
        #expect(Qwen4ExpCheckpoint.bytesInMemory(of: model(type: "llama", directory: directory)) == nil)
        #expect(Qwen4ExpCheckpoint.bytesInMemory(of: model(type: nil, directory: directory)) == nil)
        #expect(Qwen4ExpCheckpoint.bytesInMemory(of: model(directory: nil)) == nil)
    }

    /// Without an index, every `model*.safetensors` in the folder is a weight file.
    @Test func findsWeightFilesWithoutAnIndex() throws {
        let directory = try SafetensorsFixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(Qwen4ExpCheckpoint.weightFiles(in: directory).isEmpty)
        #expect(Qwen4ExpCheckpoint.weightFiles(in: directory.appending(path: "absent")).isEmpty)
        #expect(Qwen4ExpCheckpoint.bytesInMemory(of: model(directory: directory)) == nil)

        try SafetensorsFixture.file([tensor("language_model.lm_head.weight", bytes: 16)])
            .write(to: directory.appending(path: "model.safetensors"))
        try Data("{}".utf8).write(to: directory.appending(path: "config.json"))
        try Data().write(to: directory.appending(path: "adapter.safetensors"))
        #expect(Qwen4ExpCheckpoint.weightFiles(in: directory).map(\.lastPathComponent) == ["model.safetensors"])
        #expect(Qwen4ExpCheckpoint.bytesInMemory(of: model(directory: directory)) == 16)

        // A weight file that cannot be read leaves the size unknown.
        try Data([1, 2, 3]).write(to: directory.appending(path: "model-2.safetensors"))
        #expect(Qwen4ExpCheckpoint.bytesInMemory(of: model(directory: directory)) == nil)
    }
}
