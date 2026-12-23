import AppCore
import Foundation
import Testing

@testable import ModelCatalog

/// Finding models: folder layouts, snapshots, names, sizes, ordering.
@Suite final class ModelScannerTests {
    let fixture: Fixture
    let scanner = ModelScanner()

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    private func scan() -> [ModelDescriptor] {
        scanner.scan(folders: [fixture.root])
    }

    private func onlyModel() throws -> ModelDescriptor {
        let models = scan()
        try #require(models.count == 1)
        return models[0]
    }

    // MARK: - Hugging Face cache layout

    @Test func describesAModelInTheHubCache() throws {
        let files = Sample.mlxModel(quantizationBits: 8, contextLength: 65536).with([
            "generation_config.json": Sample.json(["temperature": 0.6, "top_p": 0.9, "top_k": 40])
        ])
        let snapshot = try fixture.addHubModel(
            "mlx-community/Tiny-8bit",
            revision: "f001b878",
            files: files,
            refsMain: "f001b878\n"
        )

        let model = try onlyModel()
        #expect(
            model.ref
                == ModelRef(sourceFolder: fixture.root.path, repoID: "mlx-community/Tiny-8bit", revision: "f001b878")
        )
        #expect(model.directory?.path == snapshot.path)
        #expect(model.directory?.hasDirectoryPath == true)
        #expect(model.format == .mlx)
        #expect(model.availability == .available)
        #expect(model.quantizationBits == 8)
        #expect(model.quantizationLabel == "8bit")
        #expect(model.sizeOnDisk == Int64(files.values.reduce(0) { $0 + $1.count }))
        #expect(model.hasChatTemplate)
        #expect(model.contextLength == 65536)
        #expect(model.modelType == "llama")
        #expect(model.generationDefaults == GenerationSettingsOverrides(temperature: 0.6, topP: 0.9, topK: 40))
        #expect(model.displayName == "mlx-community/Tiny-8bit")
    }

    @Test func recognizesQwen4SegmentedChatOnlyWithItsDataFiles() throws {
        let config = Sample.json(["model_type": "qwen4_moe", "text_config": ["max_position_embeddings": 1048576]])
        let directory = try fixture.addPlainModel(
            "mlx",
            files: [
                "config.json": config, "tiktoken.model": Data(), "model.safetensors": Data(),
            ]
        )
        #expect(try onlyModel().format == .unsupported)
        try fixture.write(
            Sample.json(["tokenizer_class": "Qwen4Tokenizer"]),
            to: directory.appending(path: "tokenizer_config.json")
        )
        let model = try onlyModel()
        #expect(model.availability == .available)
        #expect(model.hasChatTemplate && model.supportsTools)
        #expect(model.contextLength == 1_048_576)
        try fixture.write(Sample.json(["model_type": "qwen4_exp"]), to: directory.appending(path: "config.json"))
        #expect(try onlyModel().format == .unsupported)
    }

    @Test func usesTheSnapshotNamedByRefsMain() throws {
        try fixture.addHubModel(
            "org/model",
            revision: "old",
            files: Sample.mlxModel(quantizationBits: 4),
            refsMain: nil
        )
        let newer = try fixture.addHubModel(
            "org/model",
            revision: "new",
            files: Sample.mlxModel(quantizationBits: 8),
            refsMain: "old"
        )
        // The other snapshot is the more recently modified one; refs/main still wins.
        try fixture.setModified(Date().addingTimeInterval(3600), of: newer)

        let model = try onlyModel()
        #expect(model.ref.revision == "old")
        #expect(model.quantizationBits == 4)
    }

    @Test(arguments: [nil, "missing", "", "../..", ".hidden", "a/b"])
    func fallsBackToTheMostRecentlyModifiedSnapshot(refsMain: String?) throws {
        let now = Date()
        for (revision, age) in [("aaa", 300.0), ("bbb", 100.0), ("ccc", 200.0)] {
            let snapshot = try fixture.addHubModel(
                "org/model",
                revision: revision,
                files: Sample.mlxModel(),
                refsMain: refsMain
            )
            try fixture.setModified(now.addingTimeInterval(-age), of: snapshot)
        }
        // Neither a stray file nor a hidden directory in snapshots/ is a snapshot.
        let snapshots = fixture.repository("org/model").appending(path: "snapshots")
        try fixture.write(Data(), to: snapshots.appending(path: "zzz-file"))
        try fixture.write(Data(), to: snapshots.appending(path: ".hidden/config.json"))
        try fixture.setModified(now.addingTimeInterval(500), of: snapshots.appending(path: "zzz-file"))
        try fixture.setModified(now.addingTimeInterval(500), of: snapshots.appending(path: ".hidden"))

        #expect(try onlyModel().ref.revision == "bbb")
    }

    @Test func snapshotsModifiedAtTheSameTimeResolveTheSameWayEveryScan() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for revision in ["bbb", "aaa", "ccc"] {
            let snapshot = try fixture.addHubModel(
                "org/model",
                revision: revision,
                files: Sample.mlxModel(),
                refsMain: nil
            )
            try fixture.setModified(date, of: snapshot)
        }
        #expect(try onlyModel().ref.revision == "aaa")
        #expect(try onlyModel().ref.revision == "aaa")
    }

    @Test func aRepositoryWithoutASnapshotIsIncomplete() throws {
        // What an interrupted download leaves: refs/main and nothing else.
        let repository = fixture.repository("unsloth/Tiny-GGUF")
        try fixture.write(Data("cb5cb81c".utf8), to: repository.appending(path: "refs/main"))
        // And one with an empty snapshots/ directory.
        try FileManager.default.createDirectory(
            at: fixture.repository("org/empty").appending(path: "snapshots"),
            withIntermediateDirectories: true
        )

        let models = scan()
        #expect(models.map(\.ref.repoID) == ["org/empty", "unsloth/Tiny-GGUF"])
        for model in models {
            #expect(model.ref.revision == "")
            #expect(model.directory == nil)
            #expect(model.format == .incomplete)
            #expect(model.availability == .unavailable(reason: "Download incomplete"))
            #expect(model.sizeOnDisk == 0)
        }
    }

    @Test func decodesRepositoryNames() throws {
        try fixture.addHubModel("mlx-community/With-Org", files: Sample.mlxModel())
        try fixture.addHubModel("gpt2", files: Sample.mlxModel())
        // Only the first "--" separates the organization from the name.
        try fixture.addHubModel("org/name--with--dashes", files: Sample.mlxModel())

        #expect(scan().map(\.ref.repoID) == ["gpt2", "mlx-community/With-Org", "org/name--with--dashes"])
        #expect(scan().map(\.ref.shortName) == ["gpt2", "With-Org", "name--with--dashes"])
    }

    @Test func ignoresEverythingInTheCacheThatIsNotAModel() throws {
        try fixture.addHubModel("org/model", files: Sample.mlxModel())
        let root = fixture.root
        // Other repository types, and names that decode to nothing.
        for name in ["datasets--org--data", "spaces--org--demo", "models--", "models----name", "models--org--"] {
            try fixture.write(Sample.config(), to: root.appending(path: "\(name)/snapshots/rev1/config.json"))
            try fixture.write(Sample.safetensors(), to: root.appending(path: "\(name)/model.safetensors"))
        }
        // Stray files, including one named like a repository.
        try fixture.write(
            Data("Signature: 8a477f597d28d172789f06886806bc55".utf8),
            to: root.appending(path: "CACHEDIR.TAG")
        )
        try fixture.write(Data(), to: root.appending(path: "models--org--a-file"))
        try fixture.write(Sample.config(), to: root.appending(path: "config.json"))
        // Hidden directories, even ones holding model files.
        try fixture.write(Data(), to: root.appending(path: ".locks/models--org--model/abc.lock"))
        try fixture.addPlainModel(".hidden-model", files: Sample.mlxModel())
        // The cache's shared blob store, and directories with nothing model-like in them.
        try fixture.write(Data(repeating: 1, count: 10), to: root.appending(path: "blobs/60/60b1ff7e"))
        try fixture.write(Data(), to: root.appending(path: "blobs/.huggingface-shared-blobs"))
        try fixture.write(Data("notes".utf8), to: root.appending(path: "notes/README.md"))
        try fixture.write(Sample.config(), to: root.appending(path: "nested/deeper/config.json"))

        #expect(scan().map(\.ref.repoID) == ["org/model"])
    }

    // MARK: - Plain folders

    @Test func describesAPlainModelDirectory() throws {
        let files = Sample.mlxModel(quantizationBits: 4)
        let directory = try fixture.addPlainModel("My-Local-Conversion", files: files)

        let model = try onlyModel()
        #expect(
            model.ref == ModelRef(sourceFolder: fixture.root.path, repoID: "My-Local-Conversion", revision: "")
        )
        #expect(model.ref.analyticsKey == "My-Local-Conversion")
        #expect(model.directory?.path == directory.path)
        #expect(model.format == .mlx)
        #expect(model.availability == .available)
        #expect(model.quantizationBits == 4)
        #expect(model.sizeOnDisk == Int64(files.values.reduce(0) { $0 + $1.count }))
    }

    @Test func aFolderMayMixBothLayouts() throws {
        try fixture.addHubModel("mlx-community/From-Hub", files: Sample.mlxModel())
        try fixture.addPlainModel("converted-locally", files: Sample.mlxModel())
        try fixture.addPlainModel("weights-only", files: ["model.safetensors": Sample.safetensors()])
        try fixture.addPlainModel("just-gguf", files: ["model.Q4_K_M.GGUF": Data(repeating: 0, count: 8)])

        let models = scan()
        #expect(
            models.map(\.ref.repoID) == ["converted-locally", "mlx-community/From-Hub", "just-gguf", "weights-only"]
        )
        #expect(models.map(\.format) == [.mlx, .mlx, .gguf, .unsupported])
        #expect(models.map(\.ref.revision) == ["", "rev1", "", ""])
    }

    @Test func followsALinkToAPlainModelDirectory() throws {
        let elsewhere = try fixture.folder("elsewhere")
        let folder = try fixture.folder("models")
        let real = try fixture.addPlainModel("real-model", in: elsewhere, files: Sample.mlxModel())
        try fixture.link(folder.appending(path: "linked-model"), to: real.path)

        let models = scanner.scan(folders: [folder])
        #expect(models.map(\.ref.repoID) == ["linked-model"])
        #expect(models.first?.availability == .available)
    }

    // MARK: - A model folder that is itself a model

    @Test func aFolderThatDirectlyHoldsAModelIsThatModel() throws {
        // What `mlx_lm.convert` writes, picked as a model folder in Settings.
        let files = Sample.mlxModel(quantizationBits: 4)
        let folder = try fixture.addPlainModel("mlx_model", files: files)
        // Subdirectories are part of the model, even one with its own config.json.
        try fixture.write(Sample.config(), to: folder.appending(path: "1_Pooling/config.json"))
        try fixture.write(Data(count: 50), to: folder.appending(path: "onnx/model.onnx"))

        let models = scanner.scan(folders: [folder.appending(path: "")])
        try #require(models.count == 1)
        #expect(models[0].ref == ModelRef(sourceFolder: folder.path, repoID: "mlx_model", revision: ""))
        #expect(models[0].directory?.path == folder.path)
        #expect(models[0].displayName == "mlx_model")
        #expect(models[0].format == .mlx)
        #expect(models[0].availability == .available)
        #expect(models[0].quantizationBits == 4)
        let size = files.values.reduce(0) { $0 + $1.count } + Sample.config().count + 50
        #expect(models[0].sizeOnDisk == Int64(size))
    }

    @Test func aFolderThatIsAModelIsClassifiedLikeAnyOther() throws {
        let gguf = try fixture.addPlainModel("just-gguf", files: ["model.gguf": Data(count: 8)])
        let downloading = try fixture.addPlainModel("downloading", files: ["config.json": Sample.config()])
        try fixture.write(Data(count: 9), to: downloading.appending(path: ".cache/huggingface/download/x.incomplete"))
        let weightsOnly = try fixture.addPlainModel("weights-only", files: ["model.safetensors": Sample.safetensors()])

        let models = scanner.scan(folders: [gguf, downloading, weightsOnly])
        #expect(models.map(\.ref.repoID) == ["downloading", "just-gguf", "weights-only"])
        #expect(models.map(\.format) == [.incomplete, .gguf, .unsupported])
        #expect(models.map(\.ref.sourceFolder) == [downloading.path, gguf.path, weightsOnly.path])
        #expect(models.allSatisfy { $0.ref.revision.isEmpty })
    }

    @Test func aFolderHoldingCacheEntriesIsNeverItselfAModel() throws {
        // Stray model files at the top of a cache do not turn the cache into one model.
        try fixture.addHubModel("org/model", files: Sample.mlxModel())
        try fixture.addPlainModel("", files: Sample.mlxModel())
        #expect(scan().map(\.ref.repoID) == ["org/model"])

        // The same holds for a cache that has no models in it yet.
        let other = try fixture.folder("other-cache")
        try fixture.addPlainModel("", in: other, files: Sample.mlxModel())
        try fixture.write(Data(), to: other.appending(path: "datasets--org--data/refs/main"))
        #expect(scanner.scan(folders: [other]).isEmpty)
    }

    @Test func aModelDirectoryReachedThroughTwoFoldersIsListedOnce() throws {
        // Both a folder of models and one of the models inside it are model folders.
        let model = try fixture.addPlainModel("converted", files: Sample.mlxModel())
        try fixture.addPlainModel("other", files: Sample.mlxModel())
        let alias = fixture.root.appending(path: "alias")
        try fixture.link(alias, to: model.path)

        // The folder listed first is the one the model belongs to.
        let outerFirst = scanner.scan(folders: [fixture.root, model, alias])
        #expect(outerFirst.map(\.ref.repoID) == ["alias", "converted", "other"])
        #expect(outerFirst.map(\.ref.sourceFolder) == [fixture.root.path, fixture.root.path, fixture.root.path])

        let innerFirst = scanner.scan(folders: [model, fixture.root])
        #expect(innerFirst.map(\.ref.repoID) == ["alias", "converted", "other"])
        #expect(innerFirst.map(\.ref.sourceFolder) == [fixture.root.path, model.path, fixture.root.path])
        #expect(innerFirst.map(\.directory?.path) == [alias.path, model.path, fixture.root.path + "/other"])
    }

    @Test func aMissingOrUnreadableFolderHasNoModels() throws {
        let file = fixture.root.appending(path: "a-file")
        try fixture.write(Data("x".utf8), to: file)
        #expect(scanner.scan(folders: [fixture.root.appending(path: "does-not-exist")]).isEmpty)
        #expect(scanner.scan(folders: [file]).isEmpty)
        #expect(scanner.scan(folders: []).isEmpty)
    }

    // MARK: - Size

    @Test func sizeFollowsChainsOfLinks() throws {
        // The cache can keep large files in a shared store: the snapshot links to the
        // repository's blob, which links on to the shared blob.
        let snapshot = try fixture.addHubModel("org/model", files: Sample.mlxModel().with(["model.safetensors": nil]))
        let repository = fixture.repository("org/model")
        let weights = Sample.safetensors(format: "mlx", payload: 5000)
        try fixture.write(weights, to: fixture.root.appending(path: "blobs/d5/d54534c7"))
        try fixture.link(repository.appending(path: "blobs/6df85b39"), to: "../../blobs/d5/d54534c7")
        try fixture.link(snapshot.appending(path: "model.safetensors"), to: "../../blobs/6df85b39")

        let model = try onlyModel()
        let small = Sample.mlxModel().with(["model.safetensors": nil]).values.reduce(0) { $0 + $1.count }
        #expect(model.sizeOnDisk == Int64(small + weights.count))
        #expect(model.format == .mlx)
        #expect(model.availability == .available)
    }

    @Test func sizeCountsSubdirectoriesAndSkipsHiddenEntries() throws {
        let directory = try fixture.addPlainModel("model", files: Sample.mlxModel())
        let base = Sample.mlxModel().values.reduce(0) { $0 + $1.count }
        try fixture.write(Data(repeating: 7, count: 300), to: directory.appending(path: "onnx/extra/model.onnx"))
        try fixture.write(Data(repeating: 7, count: 9000), to: directory.appending(path: ".git/objects/pack"))
        try fixture.write(Data(repeating: 7, count: 9000), to: directory.appending(path: ".DS_Store"))

        #expect(try onlyModel().sizeOnDisk == Int64(base + 300))
    }

    @Test func aFileReachedThroughTwoLinksIsCountedOnce() throws {
        let snapshot = try fixture.addHubModel("org/model", files: Sample.mlxModel())
        let base = Sample.mlxModel().values.reduce(0) { $0 + $1.count }
        try fixture.link(snapshot.appending(path: "weights-again.bin"), to: "../../blobs/rev1-model.safetensors")

        #expect(try onlyModel().sizeOnDisk == Int64(base))
    }

    @Test func aDirectoryLinkThatLoopsDoesNotHangTheScan() throws {
        let directory = try fixture.addPlainModel("model", files: Sample.mlxModel())
        try fixture.link(directory.appending(path: "loop"), to: directory.path)
        let base = Sample.mlxModel().values.reduce(0) { $0 + $1.count }

        let model = try onlyModel()
        #expect(model.sizeOnDisk == Int64(base))
        #expect(model.availability == .available)
    }

    // MARK: - Ordering and repeats

    @Test func availableModelsComeFirstEachGroupSortedByNameIgnoringCase() throws {
        try fixture.addHubModel("zeta/Model", files: Sample.mlxModel())
        try fixture.addHubModel("Alpha/model", files: Sample.mlxModel())
        try fixture.addPlainModel("beta-local", files: Sample.mlxModel())
        try fixture.addHubModel("alpha/Broken", files: ["model.gguf": Data(repeating: 0, count: 4)])
        try fixture.addHubModel("Zulu/Incomplete", files: [:], refsMain: nil)
        try fixture.addPlainModel("Beta-unsupported", files: ["config.json": Sample.config()])

        let models = scan()
        #expect(
            models.map(\.displayName) == [
                "Alpha/model", "beta-local", "zeta/Model",
                "alpha/Broken", "Beta-unsupported", "Zulu/Incomplete",
            ]
        )
        #expect(models.map(\.availability.isAvailable) == [true, true, true, false, false, false])
    }

    @Test func modelsWithTheSameNameKeepAStableOrder() throws {
        // Separate folders: the default macOS file system would fold "Model" and "model" together.
        let first = try fixture.folder("a")
        let second = try fixture.folder("b")
        let third = try fixture.folder("c")
        try fixture.addHubModel("org/model", in: second, files: Sample.mlxModel())
        try fixture.addHubModel("org/model", in: first, files: Sample.mlxModel())
        try fixture.addHubModel("org/Model", in: third, files: Sample.mlxModel())

        let models = scanner.scan(folders: [second, third, first])
        #expect(models.map(\.displayName) == ["org/Model", "org/model", "org/model"])
        #expect(models.map(\.ref.sourceFolder) == [third.path, first.path, second.path])
        #expect(Set(models.map(\.id)).count == 3)
    }

    @Test func aFolderListedTwiceIsScannedOnce() throws {
        try fixture.addHubModel("org/model", files: Sample.mlxModel())
        let alias = fixture.root.deletingLastPathComponent().appending(path: "alias-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
        defer { try? FileManager.default.removeItem(at: alias) }
        let spelledDifferently = fixture.root.appending(path: "nothing/..")

        let models = scanner.scan(folders: [fixture.root, fixture.root, spelledDifferently, alias])
        #expect(models.count == 1)
        #expect(models.first?.ref.sourceFolder == fixture.root.path)
    }

    @Test func twoEntriesThatWouldShareAnIdentityAreListedOnce() throws {
        // A snapshot-less repository "foo" and a plain directory "foo" both have an empty revision.
        try fixture.write(Data("abc".utf8), to: fixture.repository("foo").appending(path: "refs/main"))
        try fixture.addPlainModel("foo", files: Sample.mlxModel())

        let models = scan()
        #expect(models.count == 1)
        #expect(models.first?.availability == .available)
    }

    // MARK: - Read-only

    @Test func scanningChangesNothingOnDisk() throws {
        let hub = try fixture.folder("hub")
        let local = try fixture.folder("local")
        try fixture.addHubModel(
            "mlx-community/Complete",
            in: hub,
            files: Sample.mlxModel().with([
                "generation_config.json": Sample.json(["temperature": 0.5]),
                "chat_template.jinja": Data("{{ messages }}".utf8),
            ])
        )
        try fixture.addHubModel("Qwen/Plain", in: hub, files: Sample.plainModel())
        try fixture.addHubModel("org/Gguf", in: hub, files: ["model.gguf": Data(repeating: 0, count: 64)])
        try fixture.write(
            Data("abc".utf8),
            to: fixture.repository("org/No-Snapshot", in: hub).appending(path: "refs/main")
        )
        let downloading = try fixture.addHubModel("org/Downloading", in: hub, files: ["config.json": Sample.config()])
        try fixture.write(
            Data(count: 32),
            to: fixture.repository("org/Downloading", in: hub).appending(path: "blobs/abc.incomplete")
        )
        try fixture.link(downloading.appending(path: "tokenizer.json"), to: "../../blobs/not-there")
        try fixture.addHubModel("org/Broken", in: hub, files: Sample.mlxModel().with(["config.json": Data("{".utf8)]))
        try fixture.write(Data("tag".utf8), to: hub.appending(path: "CACHEDIR.TAG"))
        try fixture.write(Data(), to: hub.appending(path: ".locks/models--org--Gguf/x.lock"))
        try fixture.addPlainModel("converted", in: local, files: Sample.mlxModel(quantizationBits: nil))
        try fixture.addPlainModel("empty", in: local, files: [:])

        let before = try fixture.treeSnapshot()
        let models = scanner.scan(folders: [hub, local, fixture.root.appending(path: "missing")])
        let after = try fixture.treeSnapshot()

        #expect(models.count == 7)
        #expect(before.count > 30)
        #expect(before == after)
    }
}
