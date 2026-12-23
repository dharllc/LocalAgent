import AppCore
import Foundation
import Testing

@testable import Inference

/// The video model's files, found by what their headers say, which of their tensors are
/// read, and how much memory they take: docs/spec/video-generation.md, "The video model".
/// The folders are made for each test, with small `.safetensors` files whose headers say
/// what the real ones do.
@Suite final class LTXVideoCheckpointTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "ltx-checkpoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    /// A tensor of a fixture file: its type and how many bytes it takes.
    struct Tensor {
        var dtype: String
        var bytes: Int
    }

    /// A `.safetensors` file with `tensors` one after another and `metadata`, cut short by
    /// `missing` bytes.
    static func safetensors(_ tensors: [String: Tensor], metadata: [String: String]?, missing: Int = 0) -> Data {
        var header: [String: Any] = [:]
        var offset = 0
        for (name, tensor) in tensors.sorted(by: { $0.key < $1.key }) {
            header[name] = [
                "dtype": tensor.dtype, "shape": [tensor.bytes], "data_offsets": [offset, offset + tensor.bytes],
            ]
            offset += tensor.bytes
        }
        if let metadata { header["__metadata__"] = metadata }
        let json = try! JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        let length = UInt64(json.count)
        return Data((0..<8).map { UInt8(truncatingIfNeeded: length >> (8 * UInt64($0))) }) + json
            + Data(count: max(offset - missing, 0))
    }

    static func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static let checkpointMetadata = [
        "config": json([
            "transformer": ["_class_name": "AVTransformer3DModel"], "vae": [:] as [String: Any],
            "audio_vae": [:] as [String: Any], "vocoder": [:] as [String: Any],
        ]),
        "model_version": "2.3.0",
    ]

    static func upscalerMetadata(
        temporal: Bool = false,
        scale: Double = 2,
        rational: Bool = false,
        spatial: Bool = true
    )
        -> [String: String]
    {
        [
            "config": json([
                "_class_name": "LatentUpsampler", "spatial_upsample": spatial, "temporal_upsample": temporal,
                "spatial_scale": scale, "rational_resampler": rational,
            ])
        ]
    }

    /// One tensor of each kind the checkpoint holds, the ones that are not read included.
    static let checkpointTensors: [String: Tensor] = [
        "model.diffusion_model.transformer_blocks.2.attn1.to_q.weight": Tensor(dtype: "F8_E4M3", bytes: 64),
        "model.diffusion_model.transformer_blocks.2.attn1.to_q.weight_scale": Tensor(dtype: "F32", bytes: 4),
        "model.diffusion_model.transformer_blocks.2.attn1.to_q.comfy_quant": Tensor(dtype: "U8", bytes: 27),
        "model.diffusion_model.adaln_single.linear.weight": Tensor(dtype: "BF16", bytes: 32),
        "model.diffusion_model.video_embeddings_connector.learnable_registers": Tensor(dtype: "BF16", bytes: 16),
        "text_embedding_projection.video_aggregate_embed.weight": Tensor(dtype: "BF16", bytes: 40),
        "vae.decoder.conv_in.conv.weight": Tensor(dtype: "BF16", bytes: 10),
        "vae.per_channel_statistics.mean-of-means": Tensor(dtype: "BF16", bytes: 2),
        "vae.encoder.conv_in.conv.weight": Tensor(dtype: "BF16", bytes: 1000),
        "audio_vae.decoder.conv_in.conv.weight": Tensor(dtype: "BF16", bytes: 6),
        "audio_vae.per_channel_statistics.std-of-means": Tensor(dtype: "F32", bytes: 4),
        "audio_vae.encoder.conv_in.conv.weight": Tensor(dtype: "BF16", bytes: 1000),
        "vocoder.vocoder.conv_pre.weight": Tensor(dtype: "BF16", bytes: 8),
        "vocoder.mel_stft.stft_fn.inverse_basis": Tensor(dtype: "BF16", bytes: 1000),
        "other.thing": Tensor(dtype: "BF16", bytes: 1000),
    ]

    /// The bytes those tensors take in memory: as stored for the transformer (64 + 4 + 32)
    /// and the connectors (16 + 40), twice as many for the 16-bit tensors of the decoders and
    /// the vocoder (10 + 2 + 6 + 8), the 32-bit one as stored (4).
    static let checkpointMemory = 100 + 56 + 2 * 26 + 4

    static let upscalerTensors: [String: Tensor] = [
        "initial_conv.weight": Tensor(dtype: "BF16", bytes: 20), "initial_conv.bias": Tensor(dtype: "F32", bytes: 8),
    ]
    static let upscalerMemory = 2 * 20 + 8

    static let encoderTensors: [String: Tensor] = [
        "language_model.model.embed_tokens.weight": Tensor(dtype: "U32", bytes: 50),
        "language_model.model.embed_tokens.scales": Tensor(dtype: "BF16", bytes: 6),
    ]
    static let encoderMemory = 56

    func write(_ data: Data, to path: String, in folder: URL) throws {
        let file = folder.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    /// A video model folder in the ComfyUI layout.
    func videoFolder(
        checkpoint: Data = safetensors(checkpointTensors, metadata: checkpointMetadata),
        upscaler: Data? = safetensors(upscalerTensors, metadata: upscalerMetadata())
    ) throws -> URL {
        let folder = root.appending(path: "video-\(UUID().uuidString)")
        try write(checkpoint, to: "split/diffusion_models/ltxv23_fp8mixed.safetensors", in: folder)
        if let upscaler {
            try write(
                upscaler,
                to: "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors",
                in: folder
            )
        }
        try write(Data("card".utf8), to: "README.md", in: folder)
        return folder
    }

    /// A text encoder's folder: Gemma 3 12B, converted for MLX, in two files with an index.
    func encoderFolder(weights: Data? = safetensors(encoderTensors, metadata: ["format": "mlx"])) throws -> URL {
        let folder = root.appending(path: "gemma-\(UUID().uuidString)")
        try write(Data(#"{"model_type": "gemma3"}"#.utf8), to: "config.json", in: folder)
        try write(Data("{}".utf8), to: "tokenizer.json", in: folder)
        try write(Data("{}".utf8), to: "tokenizer_config.json", in: folder)
        if let weights { try write(weights, to: "model.safetensors", in: folder) }
        return folder
    }

    // MARK: Finding the files

    @Test func theFilesAreFoundByWhatTheirHeadersSay() throws {
        let folder = try videoFolder()
        #expect(
            LTXVideoCheckpoint.checkpoint(in: folder)?.lastPathComponent
                == "ltxv23_fp8mixed.safetensors"
        )
        #expect(
            LTXVideoCheckpoint.upscaler(in: folder)?.lastPathComponent == "ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
        )
        // Beside a file that is something else, and at the top of the folder as Lightricks
        // publishes them.
        let lightricks = root.appending(path: "lightricks")
        try write(Self.safetensors([:], metadata: ["format": "pt"]), to: "a-first.safetensors", in: lightricks)
        try write(
            Self.safetensors([:], metadata: Self.checkpointMetadata),
            to: "ltx-2.3-22b.safetensors",
            in: lightricks
        )
        try write(Self.safetensors([:], metadata: Self.upscalerMetadata()), to: "upscaler.safetensors", in: lightricks)
        #expect(LTXVideoCheckpoint.checkpoint(in: lightricks)?.lastPathComponent == "ltx-2.3-22b.safetensors")
        #expect(LTXVideoCheckpoint.upscaler(in: lightricks)?.lastPathComponent == "upscaler.safetensors")
        // An empty folder has neither.
        #expect(LTXVideoCheckpoint.checkpoint(in: root.appending(path: "nowhere")) == nil)
    }

    @Test func aHeaderIsReadForWhatItSaysItIs() {
        #expect(LTXVideoCheckpoint.isCheckpoint(metadata: Self.checkpointMetadata))
        // Another transformer, a checkpoint without its autoencoders, no configuration, or
        // one that is not JSON.
        #expect(
            !LTXVideoCheckpoint.isCheckpoint(
                metadata: ["config": Self.json(["transformer": ["_class_name": "Transformer3DModel"]])]
            )
        )
        #expect(
            !LTXVideoCheckpoint.isCheckpoint(
                metadata: ["config": Self.json(["transformer": ["_class_name": "AVTransformer3DModel"]])]
            )
        )
        #expect(!LTXVideoCheckpoint.isCheckpoint(metadata: [:]))
        #expect(!LTXVideoCheckpoint.isCheckpoint(metadata: ["config": "not json"]))
        #expect(LTXVideoCheckpoint.isSpatialUpscaler(metadata: Self.upscalerMetadata()))
        #expect(!LTXVideoCheckpoint.isSpatialUpscaler(metadata: Self.upscalerMetadata(temporal: true)))
        #expect(!LTXVideoCheckpoint.isSpatialUpscaler(metadata: Self.upscalerMetadata(scale: 1.5)))
        #expect(!LTXVideoCheckpoint.isSpatialUpscaler(metadata: Self.upscalerMetadata(rational: true)))
        #expect(!LTXVideoCheckpoint.isSpatialUpscaler(metadata: Self.upscalerMetadata(spatial: false)))
        #expect(!LTXVideoCheckpoint.isSpatialUpscaler(metadata: Self.checkpointMetadata))
        // A scale it does not state is taken to be two.
        #expect(
            LTXVideoCheckpoint.isSpatialUpscaler(
                metadata: ["config": Self.json(["_class_name": "LatentUpsampler", "spatial_upsample": true])]
            )
        )
    }

    // MARK: What is missing

    @Test func aWholeModelAndTextEncoderLackNothing() throws {
        #expect(LTXVideoCheckpoint.missingFiles(in: try videoFolder(), textEncoder: try encoderFolder()).isEmpty)
    }

    @Test func whatIsMissingIsNamed() throws {
        let empty = root.appending(path: "empty")
        let encoder = try encoderFolder(weights: nil)
        try FileManager.default.removeItem(at: encoder.appending(path: "tokenizer.json"))
        #expect(
            LTXVideoCheckpoint.missingFiles(in: empty, textEncoder: encoder) == [
                "split/diffusion_models/<LTX-2.3 checkpoint>.safetensors",
                "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors",
                "text_encoder/model.safetensors",
                "text_encoder/tokenizer.json",
            ]
        )
    }

    @Test func aFileCutShortIsIncompleteAndOneTheIndexNamesIsMissing() throws {
        let folder = try videoFolder(
            checkpoint: Self.safetensors(Self.checkpointTensors, metadata: Self.checkpointMetadata, missing: 10)
        )
        // An index that names a file that is not there.
        let encoder = try encoderFolder()
        try write(
            Data(#"{"weight_map": {"a": "model.safetensors", "b": "model-00002-of-00002.safetensors"}}"#.utf8),
            to: "model.safetensors.index.json",
            in: encoder
        )
        #expect(
            LTXVideoCheckpoint.missingFiles(in: folder, textEncoder: encoder) == [
                "split/diffusion_models/ltxv23_fp8mixed.safetensors (incomplete)",
                "text_encoder/model-00002-of-00002.safetensors",
            ]
        )
    }

    @Test func aFileOutsideTheFolderIsNamedByItsName() {
        let folder = URL(fileURLWithPath: "/models/ltx")
        #expect(
            LTXVideoCheckpoint.relativePath(of: URL(fileURLWithPath: "/models/ltx/split/a.safetensors"), in: folder)
                == "split/a.safetensors"
        )
        #expect(
            LTXVideoCheckpoint.relativePath(of: URL(fileURLWithPath: "/elsewhere/b.safetensors"), in: folder)
                == "b.safetensors"
        )
    }

    // MARK: Which tensors are read

    @Test func eachTensorBelongsToAPartOrIsNotRead() {
        func part(_ key: String) -> String? {
            LTXVideoCheckpoint.part(of: key).map { "\($0.part.rawValue) \($0.name)" }
        }
        #expect(
            part("model.diffusion_model.transformer_blocks.0.attn1.to_q.weight")
                == "transformer transformer_blocks.0.attn1.to_q.weight"
        )
        #expect(
            part("model.diffusion_model.audio_embeddings_connector.transformer_1d_blocks.0.ff.net.2.bias")
                == "textConnector audio_embeddings_connector.transformer_1d_blocks.0.ff.net.2.bias"
        )
        #expect(
            part("model.diffusion_model.video_embeddings_connector.learnable_registers")
                == "textConnector video_embeddings_connector.learnable_registers"
        )
        #expect(
            part("text_embedding_projection.audio_aggregate_embed.bias")
                == "textConnector text_embedding_projection.audio_aggregate_embed.bias"
        )
        #expect(part("vae.decoder.up_blocks.1.conv.conv.weight") == "videoDecoder up_blocks.1.conv.conv.weight")
        #expect(part("vae.per_channel_statistics.std-of-means") == "videoDecoder per_channel_statistics.std-of-means")
        #expect(part("audio_vae.decoder.conv_out.conv.bias") == "audioDecoder conv_out.conv.bias")
        #expect(
            part("audio_vae.per_channel_statistics.mean-of-means")
                == "audioDecoder per_channel_statistics.mean-of-means"
        )
        #expect(part("vocoder.bwe_generator.ups.0.weight") == "vocoder bwe_generator.ups.0.weight")
        #expect(part("vocoder.mel_stft.mel_basis") == "vocoder mel_stft.mel_basis")
        // Not read: the encoders, the inverse STFT, the 8-bit format's description of
        // itself, and anything else.
        for key in [
            "vae.encoder.conv_in.conv.weight", "audio_vae.encoder.conv_in.conv.weight",
            "vocoder.mel_stft.stft_fn.inverse_basis", "model.diffusion_model.transformer_blocks.2.ff.net.2.comfy_quant",
            "something.else", "vae.other",
        ] {
            #expect(part(key) == nil, "\(key)")
        }
    }

    @Test func convolutionsAreTurnedIntoMLXsLayout() {
        typealias Checkpoint = LTXVideoCheckpoint
        #expect(Checkpoint.mlxAxes(of: "up_blocks.1.conv.conv.weight", in: .videoDecoder, rank: 5) == [0, 2, 3, 4, 1])
        #expect(Checkpoint.mlxAxes(of: "initial_conv.weight", in: nil, rank: 5) == [0, 2, 3, 4, 1])
        #expect(Checkpoint.mlxAxes(of: "conv_in.conv.weight", in: .audioDecoder, rank: 4) == [0, 2, 3, 1])
        #expect(Checkpoint.mlxAxes(of: "upsampler.0.weight", in: nil, rank: 4) == [0, 2, 3, 1])
        // A transposed convolution is stored (input, output, kernel); every other (output,
        // input, kernel).
        #expect(Checkpoint.mlxAxes(of: "vocoder.ups.0.weight", in: .vocoder, rank: 3) == [1, 2, 0])
        #expect(Checkpoint.mlxAxes(of: "vocoder.conv_pre.weight", in: .vocoder, rank: 3) == [0, 2, 1])
        #expect(
            Checkpoint.mlxAxes(of: "vocoder.resblocks.0.acts1.0.upsample.filter", in: .vocoder, rank: 3) == [0, 2, 1]
        )
        // Everything else is used as stored.
        #expect(Checkpoint.mlxAxes(of: "vocoder.mel_stft.mel_basis", in: .vocoder, rank: 2) == nil)
        #expect(Checkpoint.mlxAxes(of: "conv_in.conv.bias", in: .videoDecoder, rank: 1) == nil)
        #expect(Checkpoint.mlxAxes(of: "transformer_blocks.0.attn1.to_q.weight", in: .transformer, rank: 2) == nil)
        #expect(Checkpoint.mlxAxes(of: "x", in: .textConnector, rank: 5) == nil)
        // The decoders, the vocoder and the upscaler compute in 32 bits; the rest as stored.
        #expect(!Checkpoint.isWidened(.transformer))
        #expect(!Checkpoint.isWidened(.textConnector))
        #expect(Checkpoint.isWidened(.videoDecoder))
        #expect(Checkpoint.isWidened(.audioDecoder))
        #expect(Checkpoint.isWidened(.vocoder))
        #expect(Checkpoint.isWidened(nil))
        #expect(LTXVideoCheckpoint.Part.allCases.count == 5)
    }

    // MARK: Memory

    @Test func theFigureCountsWhatIsReadAtThePrecisionItIsUsedIn() throws {
        let folder = try videoFolder()
        let encoder = try encoderFolder()
        let expected = Int64(Self.checkpointMemory + Self.upscalerMemory + Self.encoderMemory)
        #expect(LTXVideoCheckpoint.loadedBytes(in: folder, textEncoder: encoder) == expected)

        let model = ModelDescriptor(
            ref: ModelRef(sourceFolder: "/m", repoID: "Example/LTX-2.3-FP8", revision: ""),
            directory: folder,
            format: .videoGeneration,
            availability: .unavailable(reason: "A video model."),
            videoEncoders: [.init(ref: ModelRef(sourceFolder: "/m", repoID: "gemma", revision: ""), directory: encoder)]
        )
        #expect(LTXVideoCheckpoint.bytesInMemory(of: model) == expected)
        // Any other model, or one without its text encoder or its folder, has no figure.
        var alone = model
        alone.videoEncoders = []
        var nowhere = model
        nowhere.directory = nil
        var chat = model
        chat.format = .mlx
        for other in [alone, nowhere, chat] {
            #expect(LTXVideoCheckpoint.bytesInMemory(of: other) == nil)
        }
    }

    @Test func aFigureNeedsEveryFileItCounts() throws {
        let encoder = try encoderFolder()
        // No upscaler, no text encoder weights, or a text encoder file that is no header.
        #expect(LTXVideoCheckpoint.loadedBytes(in: try videoFolder(upscaler: nil), textEncoder: encoder) == nil)
        #expect(
            LTXVideoCheckpoint.loadedBytes(in: try videoFolder(), textEncoder: try encoderFolder(weights: nil)) == nil
        )
        #expect(
            LTXVideoCheckpoint.loadedBytes(
                in: try videoFolder(),
                textEncoder: try encoderFolder(weights: Data(count: 3))
            )
                == nil
        )
    }

    // MARK: The header's metadata

    @Test func aHeaderKeepsItsMetadataStrings() throws {
        let file = root.appending(path: "metadata.safetensors")
        try Self.safetensors(["a": Tensor(dtype: "BF16", bytes: 2)], metadata: ["format": "pt", "config": "{}"]).write(
            to: file
        )
        let header = try SafetensorsHeader(contentsOf: file)
        #expect(header.metadata == ["format": "pt", "config": "{}"])
        #expect(header.tensors.keys.sorted() == ["a"])
        // None, or values that are not strings, is none.
        let bare = root.appending(path: "bare.safetensors")
        try Self.safetensors(["a": Tensor(dtype: "BF16", bytes: 2)], metadata: nil).write(to: bare)
        #expect(try SafetensorsHeader(contentsOf: bare).metadata.isEmpty)
        let odd = try SafetensorsHeader(json: Data(#"{"__metadata__": {"n": 3}}"#.utf8), dataStart: 8, file: "odd")
        #expect(odd.metadata.isEmpty)
    }
}
