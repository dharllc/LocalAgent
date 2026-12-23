import AppCore
import Foundation
import Synchronization
import Testing

@testable import ModelCatalog

/// Classifying the video model and its text encoder: docs/spec/models.md, "Video models".
@Suite final class VideoModelClassificationTests {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    /// The `config` of an LTX-2.3 checkpoint's metadata, as JSON text: the joint transformer,
    /// both autoencoders and the vocoder.
    static func checkpointConfig(transformer: String = "AVTransformer3DModel") -> String {
        String(
            decoding: Sample.json([
                "transformer": ["_class_name": transformer, "num_layers": 48],
                "vae": ["_class_name": "CausalVideoAutoencoder"],
                "audio_vae": ["model": [:] as [String: Any]],
                "vocoder": ["vocoder": [:] as [String: Any]],
            ]),
            as: UTF8.self
        )
    }

    /// The `config` of a latent upscaler's metadata.
    static func upscalerConfig(spatial: Bool = true, temporal: Bool = false, scale: Double = 2, rational: Bool = false)
        -> String
    {
        String(
            decoding: Sample.json([
                "_class_name": "LatentUpsampler", "spatial_upsample": spatial, "temporal_upsample": temporal,
                "spatial_scale": scale, "rational_resampler": rational,
            ]),
            as: UTF8.self
        )
    }

    static let checkpoint = "split/diffusion_models/ltxv23_fp8mixed.safetensors"
    static let upscaler = "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"

    /// A synthetic LTX-2.3 folder in the ComfyUI layout:
    /// the checkpoint and the upscaler, laid out for ComfyUI, with the projections the
    /// checkpoint also holds, the model card and its workflows.
    static func ltxFiles() -> [String: Data] {
        [
            checkpoint: Sample.safetensors(
                metadata: ["config": checkpointConfig(), "model_version": "2.3.0"],
                payload: 900
            ),
            upscaler: Sample.safetensors(metadata: ["config": upscalerConfig()], payload: 90),
            "split/text_encoders/ltxv23_projections.safetensors": Sample.safetensors(
                format: nil,
                payload: 200
            ),
            "README.md": Data("A video model.".utf8),
            "workflow_examples/LTXV23_T2AV.json": Sample.json(["nodes": [String]()]),
        ]
    }

    /// The files of an MLX conversion of Gemma 3 12B: the text encoder.
    static func gemmaFiles(width: Int = 3840, layers: Int = 48, modelType: String = "gemma3") -> [String: Data] {
        [
            "config.json": Sample.json([
                "model_type": modelType,
                "quantization": ["group_size": 64, "bits": 4],
                "text_config": ["hidden_size": width, "num_hidden_layers": layers, "max_position_embeddings": 131_072],
            ]),
            "tokenizer.json": Sample.tokenizer,
            "tokenizer_config.json": Sample.tokenizerConfig(),
            "model.safetensors": Sample.safetensors(format: "mlx", payload: 400),
        ]
    }

    static let videoRepo = "Example/LTX-2.3-FP8"
    static let encoderRepo = "mlx-community/gemma-3-12b-it-4bit"

    private func scan(_ folders: [URL]? = nil) -> [ModelDescriptor] {
        ModelScanner().scan(folders: folders ?? [fixture.root])
    }

    private func model(_ repoID: String, in models: [ModelDescriptor]) throws -> ModelDescriptor {
        try #require(models.first { $0.ref.repoID == repoID })
    }

    // MARK: Whole

    @Test func aWholeVideoModelWithItsTextEncoderIsAVideoModelAndNotSelectable() throws {
        let files = Self.ltxFiles()
        try fixture.addHubModel(Self.videoRepo, files: files)
        let encoderSnapshot = try fixture.addHubModel(Self.encoderRepo, files: Self.gemmaFiles())

        let models = scan()
        #expect(models.count == 2)
        let video = try model(Self.videoRepo, in: models)
        #expect(video.format == .videoGeneration)
        #expect(video.isVideoModel)
        #expect(video.availability == .unavailable(reason: "A video model. The agent's generate_video tool uses it."))
        #expect(video.textEncoderDirectory == encoderSnapshot)
        #expect(video.modelType == "LTX-2.3")
        #expect(video.sizeOnDisk == Int64(files.values.reduce(0) { $0 + $1.count }))
        // Nothing about it says it is a chat model, or an image model.
        #expect(!video.hasChatTemplate)
        #expect(!video.supportsTools)
        #expect(!video.isImageModel)
        #expect(video.memoryBytes == nil, "the figure is the engine's, given by the catalog")

        // The text encoder is a chat model of its own as well.
        let encoder = try model(Self.encoderRepo, in: models)
        #expect(encoder.format == .mlx)
        #expect(encoder.availability.isAvailable)
        #expect(encoder.modelType == "gemma3")
        #expect(encoder.textEncoderDirectory == nil)
        #expect(!encoder.isVideoModel)
    }

    @Test func aWholeVideoModelWithoutItsTextEncoderSaysWhichDownloadItNeeds() throws {
        try fixture.addHubModel(Self.videoRepo, files: Self.ltxFiles())
        let video = try model(Self.videoRepo, in: scan())
        #expect(video.format == .unsupported)
        #expect(!video.isVideoModel)
        #expect(video.textEncoderDirectory == nil)
        #expect(
            video.availability
                == .unavailable(
                    reason: "A video model. The generate_video tool also needs an MLX Gemma 3 12B text encoder."
                )
        )
        #expect(video.availability.unavailableReason == ModelScanner.noTextEncoderReason)
        #expect(video.modelType == "LTX-2.3")
    }

    @Test func theFilesAreFoundAtTheTopOfTheFolderToo() throws {
        // As Lightricks publishes them, without ComfyUI's folders.
        let files = [
            "ltx-2.3-22b-distilled.safetensors": Sample.safetensors(metadata: ["config": Self.checkpointConfig()]),
            "ltx-2.3-spatial-upscaler-x2-1.1.safetensors": Sample.safetensors(
                metadata: ["config": Self.upscalerConfig()]
            ),
        ]
        try fixture.addHubModel("Lightricks/LTX-2.3", files: files)
        try fixture.addHubModel(Self.encoderRepo, files: Self.gemmaFiles())
        #expect(try model("Lightricks/LTX-2.3", in: scan()).isVideoModel)
    }

    @Test func plainFoldersInDifferentModelFoldersArePairedToo() throws {
        let one = try fixture.folder("one")
        let two = try fixture.folder("two")
        let snapshot = try fixture.addPlainModel("LTX-2.3", in: one, files: Self.ltxFiles())
        let encoder = try fixture.addPlainModel("gemma-3-12b", in: two, files: Self.gemmaFiles())

        let models = scan([one, two])
        let video = try model("LTX-2.3", in: models)
        #expect(video.directory == snapshot)
        #expect(video.textEncoderDirectory == encoder)
        #expect(video.isVideoModel)
    }

    // MARK: The text encoder

    @Test func onlyGemma3TwelveBEncodersArePairedInCatalogOrder() throws {
        try fixture.addHubModel(Self.videoRepo, files: Self.ltxFiles())
        // Other sizes of Gemma 3, and another kind of model of the same size, are not it.
        try fixture.addHubModel("mlx-community/gemma-3-4b-it-4bit", files: Self.gemmaFiles(width: 2560, layers: 34))
        try fixture.addHubModel("mlx-community/gemma-3-27b-it-4bit", files: Self.gemmaFiles(width: 5376, layers: 62))
        try fixture.addHubModel("mlx-community/other-12b-4bit", files: Self.gemmaFiles(modelType: "llama"))
        #expect(!(try model(Self.videoRepo, in: scan())).isVideoModel)

        let plain = try fixture.addHubModel(Self.encoderRepo, files: Self.gemmaFiles())
        #expect(try model(Self.videoRepo, in: scan()).textEncoderDirectory == plain)
        let second = try fixture.addPlainModel("other-encoder", files: Self.gemmaFiles())
        let videoModel = try model(Self.videoRepo, in: scan())
        #expect(videoModel.videoEncoders.map(\.directory) == [plain, second])
        // A text-only conversion (`gemma3_text`) is one too.
        let textOnly = try fixture.folder("text")
        let encoder = try fixture.addPlainModel(
            "gemma-3-12b-text",
            in: textOnly,
            files: Self.gemmaFiles(modelType: "gemma3_text")
        )
        let video = try fixture.addPlainModel("ltx", in: textOnly, files: Self.ltxFiles())
        let models = scan([textOnly])
        #expect(models.first { $0.directory == video }?.textEncoderDirectory == encoder)
    }

    @Test func aTextEncoderThatIsNotWholeIsNotUsed() throws {
        try fixture.addHubModel(Self.videoRepo, files: Self.ltxFiles())
        try fixture.addHubModel(Self.encoderRepo, files: Self.gemmaFiles().with(["model.safetensors": nil]))
        let models = scan()
        #expect(!(try model(Self.encoderRepo, in: models)).availability.isAvailable)
        #expect(
            try model(Self.videoRepo, in: models).availability.unavailableReason == ModelScanner.noTextEncoderReason
        )
    }

    @Test func theConfigGivesTheLanguageModelsWidthAndLayers() throws {
        let decode = { (json: String) in try JSONDecoder().decode(ConfigFile.self, from: Data(json.utf8)) }
        let nested = try decode(
            #"{"model_type": "gemma3", "text_config": {"hidden_size": 3840, "num_hidden_layers": 48}}"#
        )
        #expect(nested.hiddenSize == 3840)
        #expect(nested.layerCount == 48)
        let flat = try decode(#"{"model_type": "gemma3_text", "hidden_size": 3840, "num_hidden_layers": 48}"#)
        #expect(flat.hiddenSize == 3840)
        #expect(flat.layerCount == 48)
        let none = try decode(#"{"model_type": "gemma3"}"#)
        #expect(none.hiddenSize == nil)
        #expect(none.layerCount == nil)
    }

    // MARK: Missing files

    @Test func aVideoModelWithoutItsUpscalerNamesIt() throws {
        try fixture.addHubModel(Self.videoRepo, files: Self.ltxFiles().with([Self.upscaler: nil]))
        try fixture.addHubModel(Self.encoderRepo, files: Self.gemmaFiles())
        let video = try model(Self.videoRepo, in: scan())
        #expect(video.format == .unsupported)
        #expect(
            video.availability
                == .unavailable(
                    reason: "The video model is missing"
                        + " split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors."
                )
        )
        #expect(!video.isVideoModel)
        #expect(video.textEncoderDirectory == nil)
    }

    @Test(arguments: [
        (true, true, 1.5, false), (true, false, 2.0, true), (false, true, 2.0, false), (false, false, 2.0, false),
    ])
    func anotherUpscalerIsNotTheOneTheModelNeeds(spatial: Bool, temporal: Bool, scale: Double, rational: Bool) throws {
        let other = Sample.safetensors(
            metadata: [
                "config": Self.upscalerConfig(spatial: spatial, temporal: temporal, scale: scale, rational: rational)
            ]
        )
        try fixture.addHubModel(Self.videoRepo, files: Self.ltxFiles().with([Self.upscaler: other]))
        #expect(try model(Self.videoRepo, in: scan()).format == .unsupported)
    }

    @Test func anUpscalerThatStatesNoScaleIsTakenToDouble() throws {
        // A scale it does not state is taken to be two, as `LTXVideoCheckpoint` takes it.
        let unstated = Sample.safetensors(
            metadata: [
                "config": String(
                    decoding: Sample.json(["_class_name": "LatentUpsampler", "spatial_upsample": true]),
                    as: UTF8.self
                )
            ],
            payload: 90
        )
        try fixture.addHubModel(Self.videoRepo, files: Self.ltxFiles().with([Self.upscaler: unstated]))
        try fixture.addHubModel(Self.encoderRepo, files: Self.gemmaFiles())
        #expect(try model(Self.videoRepo, in: scan()).isVideoModel)
    }

    @Test func aCheckpointOfAnotherModelIsNotTheVideoModel() throws {
        let other = Sample.safetensors(metadata: ["config": Self.checkpointConfig(transformer: "Transformer3DModel")])
        try fixture.addHubModel("org/other", files: Self.ltxFiles().with([Self.checkpoint: other]))
        // A checkpoint without the autoencoders, or with no configuration, or no header at all.
        let partial = Sample.safetensors(
            metadata: [
                "config": String(
                    decoding: Sample.json(["transformer": ["_class_name": "AVTransformer3DModel"]]),
                    as: UTF8.self
                )
            ]
        )
        try fixture.addHubModel("org/partial", files: Self.ltxFiles().with([Self.checkpoint: partial]))
        try fixture.addHubModel(
            "org/plain",
            files: Self.ltxFiles().with([Self.checkpoint: Sample.safetensors(format: "pt")])
        )
        try fixture.addHubModel("org/short", files: Self.ltxFiles().with([Self.checkpoint: Data(count: 4)]))
        try fixture.addHubModel(
            "org/garbled",
            files: Self.ltxFiles().with([Self.checkpoint: Sample.safetensors(metadata: ["config": "not json"])])
        )
        for repo in ["org/other", "org/partial", "org/plain", "org/short", "org/garbled"] {
            let model = try model(repo, in: scan())
            #expect(!model.isVideoModel, "\(repo)")
            #expect(model.format != .videoGeneration, "\(repo)")
            #expect(model.modelType != "LTX-2.3", "\(repo)")
        }
    }

    @Test func aFolderWithAConfigOfItsOwnIsNotLookedAtForTheVideoModel() throws {
        // A chat model whose folder also has the checkpoint's layout is still a chat model.
        try fixture.addHubModel("org/chat", files: Sample.mlxModel().merging(Self.ltxFiles()) { first, _ in first })
        #expect(try model("org/chat", in: scan()).format == .mlx)
    }

    @Test func aVideoModelStillDownloadingIsIncomplete() throws {
        try fixture.addHubModel(Self.videoRepo, files: Self.ltxFiles().with([Self.upscaler: nil]))
        try fixture.addHubModel(Self.encoderRepo, files: Self.gemmaFiles())
        let unfinished = fixture.repository(Self.videoRepo).appending(path: "blobs/652c322e.incomplete")
        try fixture.write(Data(count: 1000), to: unfinished)

        let downloading = try model(Self.videoRepo, in: scan())
        #expect(downloading.format == .incomplete)
        #expect(downloading.availability == .unavailable(reason: "Download incomplete"))
        #expect(downloading.textEncoderDirectory == nil)

        // A leftover unfinished file does not hide a whole model.
        let snapshot = try #require(downloading.directory)
        try fixture.write(
            Sample.safetensors(metadata: ["config": Self.upscalerConfig()]),
            to: snapshot.appending(path: Self.upscaler)
        )
        #expect(try model(Self.videoRepo, in: scan()).isVideoModel)
    }

    // MARK: The memory figure

    /// The catalog asks the engine for the video model's figure once the scan has given it
    /// its text encoder's folder, so the figure can count the text encoder's weights.
    @Test func theCatalogAsksTheVideoModelsFigureOnceItHasItsTextEncoder() async throws {
        try fixture.addHubModel(Self.videoRepo, files: Self.ltxFiles())
        try fixture.addHubModel(Self.encoderRepo, files: Self.gemmaFiles())
        let alternative = try fixture.addPlainModel("other-encoder", files: Self.gemmaFiles())
        let asked = Mutex<[ModelDescriptor]>([])
        let catalog = ModelCatalog(
            folders: [fixture.root],
            memoryBytes: { model in
                asked.withLock { $0.append(model) }
                if model.textEncoderDirectory == alternative { return 35 << 30 }
                return model.textEncoderDirectory == nil ? nil : 31 << 30
            },
            watcher: FakeWatcher()
        )
        let models = await catalog.models()
        let video = try #require(models.first { $0.isVideoModel })
        #expect(video.memoryBytes == 31 << 30)
        #expect(video.videoEncoders.map(\.pairMemoryBytes) == [31 << 30, 35 << 30])
        #expect(asked.withLock { $0.contains { $0.ref.repoID == Self.videoRepo && $0.textEncoderDirectory != nil } })
    }

    // MARK: The cache layout of newer Hub clients

    /// A newer Hub client keeps each large file once, in a store of its own beside the
    /// repositories (`<cache>/blobs/<2 hex digits>/<hash>`): the repository's blob is a link
    /// to it, and the snapshot's file a link to that blob. Small files are the
    /// repository's own blobs, as before.
    ///
    /// - Returns: The snapshot, and where in the store each large file was put, by its name.
    @discardableResult
    private func addSharedLayoutModel(
        _ repoID: String,
        files: [String: Data],
        revision: String = "5e48"
    ) throws -> (snapshot: URL, stored: [String: URL]) {
        let repository = fixture.repository(repoID)
        let snapshot = repository.appending(path: "snapshots/\(revision)", directoryHint: .isDirectory)
        let store = fixture.root.appending(path: "blobs")
        try fixture.write(Data("1".utf8), to: store.appending(path: ".huggingface-shared-blobs"))
        var stored: [String: URL] = [:]
        for (index, name) in files.keys.sorted().enumerated() {
            let contents = files[name] ?? Data()
            let etag = "\(repoID.replacingOccurrences(of: "/", with: "-"))-\(index)"
            let blob = repository.appending(path: "blobs/\(etag)")
            if name.hasSuffix(".safetensors") {
                let hash = String(format: "%02x", (index * 37 + repoID.count) % 256) + "\(index)f00d"
                let prefix = String(hash.prefix(2))
                let file = store.appending(path: "\(prefix)/\(hash)")
                try fixture.write(contents, to: file)
                try fixture.write(Data(), to: store.appending(path: "\(prefix)/\(hash).lock"))
                try fixture.write(
                    Data("\(repository.lastPathComponent)/blobs/\(etag)\n".utf8),
                    to: store.appending(path: "\(prefix)/\(hash).refs")
                )
                try fixture.link(blob, to: "../../blobs/\(prefix)/\(hash)")
                stored[name] = file
            } else {
                try fixture.write(contents, to: blob)
            }
            let depth = name.split(separator: "/").count + 1
            try fixture.link(
                snapshot.appending(path: name),
                to: String(repeating: "../", count: depth) + "blobs/\(etag)"
            )
        }
        try fixture.write(Data(revision.utf8), to: repository.appending(path: "refs/main"))
        return (snapshot, stored)
    }

    /// The image model of the older layout, beside the others, to show it is read as it was.
    private static func kleinFiles() -> [String: Data] {
        [
            "model_index.json": Sample.json(["_class_name": "Flux2KleinPipeline"]),
            "scheduler/scheduler_config.json": Sample.json([:]),
            "text_encoder/config.json": Sample.json(["model_type": "qwen3"]),
            "text_encoder/model.safetensors": Sample.safetensors(format: "pt", payload: 300),
            "tokenizer/tokenizer.json": Sample.tokenizer,
            "transformer/config.json": Sample.json([:]),
            "transformer/diffusion_pytorch_model.safetensors": Sample.safetensors(format: "pt", payload: 400),
            "vae/config.json": Sample.json([:]),
            "vae/diffusion_pytorch_model.safetensors": Sample.safetensors(format: "pt", payload: 50),
        ]
    }

    @Test func theNewerCacheLayoutIsReadThroughBothLinksAndItsStoreIsNoModel() throws {
        let videoFiles = Self.ltxFiles()
        let encoderFiles = Self.gemmaFiles()
        let chatFiles = Sample.mlxModel()
        let video = try addSharedLayoutModel(Self.videoRepo, files: videoFiles).snapshot
        let encoder = try addSharedLayoutModel(Self.encoderRepo, files: encoderFiles).snapshot
        try addSharedLayoutModel("mlx-community/Shared-4bit", files: chatFiles)
        // Models downloaded before, in the older layout, in the same cache.
        try fixture.addHubModel("black-forest-labs/FLUX.2-klein-4B", files: Self.kleinFiles())
        try fixture.addHubModel("mlx-community/Older-4bit", files: Sample.mlxModel())

        let models = scan()
        #expect(
            models.map(\.ref.repoID).sorted()
                == [
                    "Example/LTX-2.3-FP8",
                    "mlx-community/gemma-3-12b-it-4bit",
                    "black-forest-labs/FLUX.2-klein-4B", "mlx-community/Older-4bit", "mlx-community/Shared-4bit",
                ].sorted(),
            "the cache's own store is not listed"
        )
        let paired = try model(Self.videoRepo, in: models)
        #expect(paired.isVideoModel)
        #expect(paired.directory == video)
        #expect(paired.textEncoderDirectory == encoder)
        // Sizes are the files' own, reached through both links.
        #expect(paired.sizeOnDisk == Int64(videoFiles.values.reduce(0) { $0 + $1.count }))
        #expect(
            try model(Self.encoderRepo, in: models).sizeOnDisk == Int64(encoderFiles.values.reduce(0) { $0 + $1.count })
        )
        let shared = try model("mlx-community/Shared-4bit", in: models)
        #expect(shared.availability.isAvailable)
        #expect(shared.format == .mlx)
        #expect(shared.sizeOnDisk == Int64(chatFiles.values.reduce(0) { $0 + $1.count }))
        // The models of the older layout are as they were.
        #expect(try model("black-forest-labs/FLUX.2-klein-4B", in: models).isImageModel)
        #expect(try model("mlx-community/Older-4bit", in: models).availability.isAvailable)
    }

    @Test func aDownloadInProgressInTheNewerLayoutIsIncompleteWhicheverBlobsFolderHoldsIt() throws {
        let partial = Self.ltxFiles().with([Self.upscaler: nil])
        try addSharedLayoutModel(Self.videoRepo, files: partial)
        try addSharedLayoutModel(Self.encoderRepo, files: Self.gemmaFiles())
        let missing = try model(Self.videoRepo, in: scan())
        #expect(
            missing.availability
                == .unavailable(
                    reason: "The video model is missing"
                        + " split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors."
                )
        )

        // The client writes the file beside the repository's other blobs while it downloads it.
        let own = fixture.repository(Self.videoRepo).appending(path: "blobs/652c322e954046df.incomplete")
        try fixture.write(Data(count: 100), to: own)
        #expect(try model(Self.videoRepo, in: scan()).availability == .unavailable(reason: "Download incomplete"))
        try FileManager.default.removeItem(at: own)

        // An unfinished file in the shared store says the same.
        let stored = fixture.root.appending(path: "blobs/65/652c322e954046df.incomplete")
        try fixture.write(Data(count: 100), to: stored)
        #expect(try model(Self.videoRepo, in: scan()).availability == .unavailable(reason: "Download incomplete"))
    }

    @Test func aLinkChainThatEndsNowhereInTheNewerLayoutIsIncomplete() throws {
        let stored = try addSharedLayoutModel(Self.videoRepo, files: Self.ltxFiles()).stored
        try addSharedLayoutModel(Self.encoderRepo, files: Self.gemmaFiles())
        #expect(try model(Self.videoRepo, in: scan()).isVideoModel)

        // The store's copy of the upscaler is gone: the snapshot's file leads nowhere.
        try FileManager.default.removeItem(at: try #require(stored[Self.upscaler]))
        let broken = try model(Self.videoRepo, in: scan())
        #expect(broken.format == .incomplete)
        #expect(!broken.isVideoModel)
    }
}
