import Foundation
import Testing

@testable import Inference

/// What is in a FLUX.2 [klein] checkpoint's folder, and how much of it loading reads.
///
/// The folder is the fixture model's (`Fixtures/Flux2Klein/tiny`), which is laid out as the
/// released checkpoint is: a text encoder in two files with an index, a transformer and an
/// autoencoder in one file each, and in the autoencoder's file, beside its encoder and its
/// decoder, a count that nothing reads.
struct Flux2KleinCheckpointTests {
    static func fixture() throws -> URL {
        try #require(Bundle.module.url(forResource: "tiny", withExtension: nil, subdirectory: "Fixtures/Flux2Klein"))
    }

    /// A copy of the fixture's folder that a test may damage.
    static func copy() throws -> URL {
        let copy = FileManager.default.temporaryDirectory.appending(path: "flux2-checkpoint-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: try fixture(), to: copy)
        return copy
    }

    struct Sizes: Decodable {
        var storedBytes: Int64
        var loadedBytes: Int64
        /// Of the loaded bytes, the autoencoder's encoder's and `quant_conv`'s. FLUX.2's only.
        var encoderBytes: Int64?

        private enum CodingKeys: String, CodingKey {
            case storedBytes = "stored_bytes"
            case loadedBytes = "loaded_bytes"
            case encoderBytes = "encoder_bytes"
        }
    }

    @Test func namesTheModel() {
        #expect(Flux2KleinCheckpoint.repositoryID == "black-forest-labs/FLUX.2-klein-4B")
        #expect(Flux2KleinCheckpoint.standardSteps == 4)
    }

    /// The bytes loading reads are those of the transformer, the autoencoder, and the text
    /// encoder up to its 27th block: the figure the fixture's script worked out from the
    /// tensors it wrote. The 28th block, the final normalization and the autoencoder's count
    /// of batches are in the files and are not counted.
    @Test func countsTheBytesLoadingReads() throws {
        let directory = try Self.fixture()
        let sizes = try JSONDecoder().decode(
            Sizes.self,
            from: try Data(contentsOf: directory.appending(path: "sizes.json"))
        )
        #expect(Flux2KleinCheckpoint.loadedBytes(in: directory) == sizes.loadedBytes)
        #expect(sizes.loadedBytes < sizes.storedBytes)

        // One more block of the text encoder is 2,352 numbers of 4 bytes; all of it but the
        // final normalization (16 numbers) and the count (one number of 8 bytes) is everything.
        let deeper = try #require(Flux2KleinCheckpoint.loadedBytes(in: directory, textEncoderDepth: 28))
        #expect(deeper - sizes.loadedBytes == 2352 * 4)
        #expect(sizes.storedBytes - deeper == 8 + 16 * 4)
        let shallow = try #require(Flux2KleinCheckpoint.loadedBytes(in: directory, textEncoderDepth: 0))
        #expect(sizes.loadedBytes - shallow == 27 * 2352 * 4)

        // Of the autoencoder's, the encoder's are those the script counted as the encoder's.
        let autoencoder = try SafetensorsHeader(
            contentsOf: try #require(Flux2KleinCheckpoint.weightFiles(of: .vae, in: directory).first)
        )
        let encoder = autoencoder.tensors.filter { Flux2KleinCheckpoint.isEncoderParameter($0.key) }
        #expect(encoder.count > 50)
        #expect(Int64(encoder.values.reduce(0) { $0 + $1.byteRange.count }) == sizes.encoderBytes)
    }

    @Test func decidesWhichTensorsAreRead() {
        func name(_ key: String, _ part: Flux2KleinCheckpoint.Part) -> String? {
            Flux2KleinCheckpoint.parameterName(of: key, in: part, textEncoderDepth: 27)
        }
        // The transformer's and the autoencoder's parameters are named as the file names them.
        #expect(
            name("transformer_blocks.0.attn.to_out.0.weight", .transformer)
                == "transformer_blocks.0.attn.to_out.0.weight"
        )
        #expect(
            name("decoder.up_blocks.3.resnets.0.conv_shortcut.weight", .vae)
                == "decoder.up_blocks.3.resnets.0.conv_shortcut.weight"
        )
        #expect(name("post_quant_conv.bias", .vae) == "post_quant_conv.bias")
        #expect(name("bn.running_mean", .vae) == "bn.running_mean")
        #expect(name("bn.running_var", .vae) == "bn.running_var")
        #expect(name("bn.num_batches_tracked", .vae) == nil)
        #expect(name("encoder.conv_in.weight", .vae) == "encoder.conv_in.weight")
        #expect(
            name("encoder.mid_block.attentions.0.to_out.0.weight", .vae)
                == "encoder.mid_block.attentions.0.to_out.0.weight"
        )
        #expect(name("quant_conv.weight", .vae) == "quant_conv.weight")
        #expect(name("unknown.weight", .vae) == nil)
        // The encoder and the convolution after it are one module; the rest of the file
        // another.
        #expect(Flux2KleinCheckpoint.isEncoderParameter("encoder.down_blocks.0.downsamplers.0.conv.weight"))
        #expect(Flux2KleinCheckpoint.isEncoderParameter("quant_conv.bias"))
        #expect(!Flux2KleinCheckpoint.isEncoderParameter("post_quant_conv.bias"))
        #expect(!Flux2KleinCheckpoint.isEncoderParameter("decoder.conv_in.weight"))
        #expect(!Flux2KleinCheckpoint.isEncoderParameter("bn.running_mean"))
        // The text encoder's are under `model.`, and stop at the last block that runs.
        #expect(name("model.embed_tokens.weight", .textEncoder) == "embed_tokens.weight")
        #expect(name("model.layers.0.self_attn.q_proj.weight", .textEncoder) == "layers.0.self_attn.q_proj.weight")
        #expect(name("model.layers.26.mlp.down_proj.weight", .textEncoder) == "layers.26.mlp.down_proj.weight")
        #expect(name("model.layers.27.mlp.down_proj.weight", .textEncoder) == nil)
        #expect(name("model.layers.35.input_layernorm.weight", .textEncoder) == nil)
        #expect(name("model.norm.weight", .textEncoder) == nil)
        #expect(name("model.layers.x.weight", .textEncoder) == nil)
        #expect(name("model.layers.3", .textEncoder) == nil)
        #expect(name("lm_head.weight", .textEncoder) == nil)
    }

    @Test func findsEachPartsWeightFiles() throws {
        let directory = try Self.fixture()
        #expect(
            Flux2KleinCheckpoint.weightFiles(of: .textEncoder, in: directory).map(\.lastPathComponent)
                == ["model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"]
        )
        for part in [Flux2KleinCheckpoint.Part.transformer, .vae] {
            let files = Flux2KleinCheckpoint.weightFiles(of: part, in: directory)
            #expect(files.map(\.lastPathComponent) == ["diffusion_pytorch_model.safetensors"])
            #expect(files[0].deletingLastPathComponent().lastPathComponent == part.rawValue)
        }
    }

    /// A whole snapshot lacks nothing; one with files gone, or cut short, is told from it
    /// by name, and has no memory figure.
    @Test func namesWhatASnapshotLacks() throws {
        #expect(Flux2KleinCheckpoint.missingFiles(in: try Self.fixture()).isEmpty)

        let directory = try Self.copy()
        defer { try? FileManager.default.removeItem(at: directory) }
        func remove(_ path: String) throws {
            try FileManager.default.removeItem(at: directory.appending(path: path))
        }
        #expect(Flux2KleinCheckpoint.missingFiles(in: directory).isEmpty)

        try remove("model_index.json")
        try remove("tokenizer/tokenizer.json")
        try remove("text_encoder/model-00002-of-00002.safetensors")
        #expect(
            Flux2KleinCheckpoint.missingFiles(in: directory) == [
                "model_index.json", "text_encoder/model-00002-of-00002.safetensors", "tokenizer/tokenizer.json",
            ]
        )
        #expect(Flux2KleinCheckpoint.loadedBytes(in: directory) == nil)

        // A transformer cut off in copying: its table of contents is whole, its data is not.
        let transformer = directory.appending(path: "transformer/diffusion_pytorch_model.safetensors")
        try Data(contentsOf: transformer).prefix(100_000).write(to: transformer)
        // An autoencoder that is not a weight file at all.
        try Data("not weights".utf8).write(to: directory.appending(path: "vae/diffusion_pytorch_model.safetensors"))
        // A text encoder with no index and no weight files.
        try remove("text_encoder/model.safetensors.index.json")
        try remove("text_encoder/model-00001-of-00002.safetensors")
        #expect(
            Flux2KleinCheckpoint.missingFiles(in: directory) == [
                "model_index.json", "text_encoder/model.safetensors", "tokenizer/tokenizer.json",
                "transformer/diffusion_pytorch_model.safetensors (incomplete)",
                "vae/diffusion_pytorch_model.safetensors (incomplete)",
            ]
        )
        #expect(Flux2KleinCheckpoint.loadedBytes(in: directory) == nil)

        // A link to a file that is not there, as an unfinished download leaves, is missing.
        try remove("vae/diffusion_pytorch_model.safetensors")
        try FileManager.default.createSymbolicLink(
            at: directory.appending(path: "vae/diffusion_pytorch_model.safetensors"),
            withDestinationURL: directory.appending(path: "blobs/unfinished")
        )
        #expect(Flux2KleinCheckpoint.missingFiles(in: directory).contains("vae/diffusion_pytorch_model.safetensors"))

        // Nothing at all.
        let empty = directory.appending(path: "empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(Flux2KleinCheckpoint.missingFiles(in: empty).count == 10)
        #expect(Flux2KleinCheckpoint.loadedBytes(in: empty) == nil)
    }
}
