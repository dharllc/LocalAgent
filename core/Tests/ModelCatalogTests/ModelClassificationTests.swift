import AppCore
import Foundation
import Testing

@testable import ModelCatalog

/// Classifying a model: the table in docs/spec/models.md.
@Suite final class ModelClassificationTests {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    /// Scans the fixture and returns its one model.
    private func onlyModel(_ scanner: ModelScanner = ModelScanner()) throws -> ModelDescriptor {
        let models = scanner.scan(folders: [fixture.root])
        try #require(models.count == 1)
        return models[0]
    }

    private func hubModel(_ repoID: String, _ files: [String: Data]) throws -> ModelDescriptor {
        try fixture.addHubModel(repoID, files: files)
        return try onlyModel()
    }

    private func hubModel(_ files: [String: Data]) throws -> ModelDescriptor {
        try hubModel("org/model", files)
    }

    private func unsupported(_ reason: String) -> ModelAvailability {
        .unavailable(reason: reason)
    }

    // MARK: - GGUF

    @Test func ggufIsUnavailableWithTheExactReason() throws {
        let model = try hubModel("unsloth/Tiny-GGUF", ["tiny.Q4_K_M.gguf": Data(repeating: 0, count: 500)])
        #expect(model.format == .gguf)
        #expect(
            model.availability == .unavailable(reason: "GGUF is not supported. Download the MLX version of this model.")
        )
        #expect(model.sizeOnDisk == 500)
        #expect(model.directory != nil)
    }

    @Test func ggufInASubdirectoryOrAlongsideOtherFilesIsStillGGUF() throws {
        let model = try hubModel([
            "config.json": Sample.config(quantizationBits: nil),
            "tokenizer.json": Sample.tokenizer,
            "quantized/model.gguf": Data(repeating: 0, count: 10),
        ])
        #expect(model.format == .gguf)
        #expect(model.availability.unavailableReason == ModelScanner.ggufReason)
        // What config.json says is still reported.
        #expect(model.modelType == "llama")
    }

    @Test func ggufStaysGGUFWhileItIsStillDownloading() throws {
        let snapshot = try fixture.addHubModel("org/model", files: ["a.gguf": Data(count: 10)])
        try fixture.link(snapshot.appending(path: "b.gguf"), to: "../../blobs/not-downloaded-yet")
        try fixture.write(Data(count: 5), to: fixture.repository("org/model").appending(path: "blobs/x.incomplete"))
        #expect(try onlyModel().format == .gguf)
    }

    @Test func aCompleteSafetensorsModelWithAGGUFBesideItIsUsable() throws {
        let model = try hubModel(Sample.mlxModel().with(["extra.gguf": Data(count: 10)]))
        #expect(model.format == .mlx)
        #expect(model.availability == .available)
    }

    // MARK: - Incomplete

    @Test func aLinkToAMissingBlobMeansIncomplete() throws {
        let snapshot = try fixture.addHubModel("org/model", files: Sample.mlxModel())
        try fixture.link(snapshot.appending(path: "special_tokens_map.json"), to: "../../blobs/deleted")

        let model = try onlyModel()
        #expect(model.format == .incomplete)
        #expect(model.availability == .unavailable(reason: "Download incomplete"))
        #expect(model.ref.revision == "rev1")
        #expect(model.directory != nil)
        #expect(model.quantizationBits == 4)
    }

    @Test func aMissingWeightShardMeansIncomplete() throws {
        let files = Sample.mlxModel().with([
            "model.safetensors": nil,
            "model-00001-of-00003.safetensors": Sample.safetensors(),
            "model-00003-of-00003.safetensors": Sample.safetensors(),
        ])
        let snapshot = try fixture.addHubModel("org/model", files: files)
        #expect(try onlyModel().format == .incomplete)

        try fixture.write(Sample.safetensors(), to: snapshot.appending(path: "model-00002-of-00003.safetensors"))
        let complete = try onlyModel()
        #expect(complete.format == .mlx)
        #expect(complete.availability == .available)
    }

    @Test func shardNamesAreUnderstood() {
        #expect(ModelScanner.hasEveryShard([]))
        #expect(ModelScanner.hasEveryShard(["model.safetensors", "adapter-of-doom.safetensors", "a-b-c.safetensors"]))
        #expect(ModelScanner.hasEveryShard(["model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"]))
        #expect(ModelScanner.hasEveryShard(["1-of-1.safetensors"]))
        #expect(ModelScanner.hasEveryShard(["my-model-1-of-2.SAFETENSORS", "my-model-2-of-2.safetensors"]))
        #expect(!ModelScanner.hasEveryShard(["model-00001-of-00002.safetensors"]))
        #expect(!ModelScanner.hasEveryShard(["model-00002-of-00002.safetensors", "other-00001-of-00002.safetensors"]))
        #expect(!ModelScanner.hasEveryShard(["model.safetensors", "model-00001-of-00002.safetensors"]))
    }

    @Test func aMissingRequiredFileWithADownloadInProgressMeansIncomplete() throws {
        // The downloader has fetched the small files; the weights are still coming.
        try fixture.addHubModel("org/model", files: Sample.mlxModel().with(["model.safetensors": nil]))
        let unfinished = fixture.repository("org/model").appending(path: "blobs/6df85b39.incomplete")
        try fixture.write(Data(count: 1000), to: unfinished)

        let downloading = try onlyModel()
        #expect(downloading.format == .incomplete)
        #expect(downloading.availability == .unavailable(reason: "Download incomplete"))

        // Without the unfinished file the same snapshot is simply not runnable.
        try FileManager.default.removeItem(at: unfinished)
        #expect(try onlyModel().format == .unsupported)
    }

    @Test func aLeftoverUnfinishedFileDoesNotHideACompleteModel() throws {
        try fixture.addHubModel("org/model", files: Sample.mlxModel())
        try fixture.write(
            Data(count: 10),
            to: fixture.repository("org/model").appending(path: "blobs/stale.incomplete")
        )
        #expect(try onlyModel().availability == .available)
    }

    @Test func aPlainDirectoryStillDownloadingIsIncomplete() throws {
        let directory = try fixture.addPlainModel("model", files: Sample.mlxModel().with(["tokenizer.json": nil]))
        try fixture.write(Data(count: 10), to: directory.appending(path: ".cache/huggingface/download/abc.incomplete"))
        #expect(try onlyModel().format == .incomplete)
    }

    // MARK: - Unsupported

    @Test func noWeightsIsUnsupported() throws {
        let model = try hubModel(
            Sample.mlxModel().with(["model.safetensors": nil, "pytorch_model.bin": Data(count: 9)])
        )
        #expect(model.format == .unsupported)
        #expect(
            model.availability == unsupported("No safetensors weights found. Download the MLX version of this model.")
        )
        #expect(model.sizeOnDisk > 9)
    }

    @Test func anEmptySnapshotIsUnsupported() throws {
        let model = try hubModel([:])
        #expect(model.format == .unsupported)
        #expect(model.sizeOnDisk == 0)
        #expect(model.availability.unavailableReason?.isEmpty == false)
    }

    @Test func missingConfigIsUnsupported() throws {
        let model = try hubModel(Sample.mlxModel().with(["config.json": nil]))
        #expect(model.format == .unsupported)
        #expect(model.availability == unsupported("config.json is missing."))
    }

    @Test func missingTokenizerIsUnsupported() throws {
        let model = try hubModel(Sample.mlxModel().with(["tokenizer.json": nil]))
        #expect(model.format == .unsupported)
        #expect(model.availability == unsupported("tokenizer.json is missing."))
        // The rest of what is known is still reported.
        #expect(model.quantizationBits == 4)
        #expect(model.hasChatTemplate)
    }

    @Test(arguments: ["{ not json", "", "[1, 2, 3]", "\"just a string\"", "null"])
    func malformedConfigIsUnsupportedAndDoesNotCrash(contents: String) throws {
        let model = try hubModel(Sample.mlxModel().with(["config.json": Data(contents.utf8)]))
        #expect(model.format == .unsupported)
        #expect(model.availability == unsupported("config.json could not be read."))
        #expect(model.modelType == nil)
        #expect(model.quantizationBits == nil)
        #expect(model.contextLength == nil)
    }

    @Test func aConfigThatIsADirectoryIsUnsupported() throws {
        let directory = try fixture.addPlainModel("model", files: Sample.mlxModel().with(["config.json": nil]))
        try fixture.write(Data(), to: directory.appending(path: "config.json/inner"))
        #expect(try onlyModel().availability == unsupported("config.json is missing."))
    }

    @Test func malformedTokenizerConfigIsUnsupported() throws {
        let model = try hubModel(Sample.mlxModel().with(["tokenizer_config.json": Data("{{".utf8)]))
        #expect(model.format == .unsupported)
        #expect(model.availability == unsupported("tokenizer_config.json could not be read."))
    }

    @Test func aModelWithoutATokenizerConfigIsStillUsable() throws {
        let model = try hubModel(Sample.mlxModel().with(["tokenizer_config.json": nil]))
        #expect(model.availability == .available)
        #expect(!model.hasChatTemplate)
    }

    @Test(arguments: [nil, ""])
    func aConfigWithoutAModelTypeIsUnsupported(modelType: String?) throws {
        let model = try hubModel(Sample.mlxModel(modelType: modelType))
        #expect(model.format == .unsupported)
        #expect(model.availability == unsupported("config.json does not name a model type."))
        #expect(model.modelType == nil)
    }

    // MARK: - Architecture support

    @Test func theScanItselfDoesNotJudgeArchitectures() throws {
        let model = try hubModel(Sample.mlxModel(modelType: "an-architecture-nobody-implements"))
        #expect(model.availability == .available)
        #expect(model.format == .mlx)
    }

    @Test func anArchitectureTheEngineLacksIsUnavailableAndNamed() throws {
        // Named so that the unsupported models sort first until the check moves them down.
        try fixture.addHubModel("mlx-community/Zebra-Supported", files: Sample.mlxModel(modelType: "llama"))
        try fixture.addHubModel("mlx-community/Mamba-4bit", files: Sample.mlxModel(modelType: "mamba"))
        try fixture.addHubModel("alpha/mamba", files: Sample.plainModel(modelType: "mamba"))
        try fixture.addHubModel("alpha/gguf", files: ["model.gguf": Data(count: 8)])
        let scanned = ModelScanner().scan(folders: [fixture.root])
        #expect(
            scanned.map(\.displayName)
                == ["alpha/mamba", "mlx-community/Mamba-4bit", "mlx-community/Zebra-Supported", "alpha/gguf"]
        )
        #expect(ModelScanner.architectures(in: scanned) == ["llama", "mamba"])

        let models = ModelScanner.applyingArchitectureSupport(to: scanned) { $0 != "mamba" }

        // Sorted again after the check: available first.
        #expect(
            models.map(\.displayName)
                == ["mlx-community/Zebra-Supported", "alpha/gguf", "alpha/mamba", "mlx-community/Mamba-4bit"]
        )
        #expect(models[0].availability == .available)
        #expect(models[1].availability == .unavailable(reason: ModelScanner.ggufReason))
        // The format stays what the files are; only the availability changes.
        #expect(models[2].format == .safetensors)
        #expect(models[3].format == .mlx)
        for model in models[2...] {
            #expect(
                model.availability == .unavailable(reason: "Model type \"mamba\" is not supported by the MLX engine.")
            )
            #expect(model.modelType == "mamba")
        }
    }

    @Test func theArchitectureCheckIsAskedOnlyAboutModelsItCanChange() throws {
        // Unavailable for other reasons, though config.json names a type: not asked about.
        try fixture.addHubModel(
            "org/no-tokenizer",
            files: Sample.mlxModel(modelType: "exotic").with(["tokenizer.json": nil])
        )
        try fixture.addHubModel("org/usable", files: Sample.plainModel(modelType: "qwen3"))
        try fixture.addHubModel("org/usable-too", files: Sample.mlxModel(modelType: "qwen3"))
        let scanned = ModelScanner().scan(folders: [fixture.root])
        #expect(ModelScanner.architectures(in: scanned) == ["qwen3"])

        let asked = Counter()
        let models = ModelScanner.applyingArchitectureSupport(to: scanned) { type in
            #expect(type == "qwen3")
            asked.increment()
            return true
        }
        #expect(asked.value == 2)
        #expect(models == scanned)
        #expect(ModelScanner.applyingArchitectureSupport(to: [], isSupported: { _ in false }).isEmpty)
    }

    // MARK: - MLX or plain safetensors

    @Test func plainSafetensorsWithASupportedTypeIsAvailable() throws {
        let model = try hubModel("Qwen/Tiny-Base", Sample.plainModel())
        #expect(model.format == .safetensors)
        #expect(model.availability == .available)
        #expect(model.quantizationBits == nil)
        #expect(model.quantizationLabel == nil)
        #expect(model.modelType == "qwen3")
    }

    @Test func aQuantizationEntryMeansMLXWhateverTheWeightsSay() throws {
        let files = Sample.mlxModel(quantizationBits: 4).with(["model.safetensors": Sample.safetensors(format: "pt")])
        #expect(try hubModel(files).format == .mlx)
    }

    @Test func theWeightsHeaderIdentifiesAnUnquantizedConversion() throws {
        // A local conversion with no quantization: nothing in config.json or the name says MLX.
        try fixture.addPlainModel("converted-fp16", files: Sample.mlxModel(quantizationBits: nil))
        let model = try onlyModel()
        #expect(model.format == .mlx)
        #expect(model.quantizationBits == nil)
    }

    @Test func theFirstShardIsTheOneRead() throws {
        let files = Sample.mlxModel(quantizationBits: nil).with([
            "model.safetensors": nil,
            "model-00001-of-00002.safetensors": Sample.safetensors(format: "mlx"),
            "model-00002-of-00002.safetensors": Sample.safetensors(format: "pt"),
        ])
        #expect(try hubModel(files).format == .mlx)
    }

    @Test func theOrganizationDecidesOnlyWhenTheHeaderNamesNoFormat() throws {
        let noFormat = Sample.mlxModel(quantizationBits: nil).with([
            "model.safetensors": Sample.safetensors(format: nil)
        ])
        try fixture.addHubModel("MLX-Community/No-Metadata", files: noFormat)
        try fixture.addHubModel("someone/No-Metadata", files: noFormat)
        try fixture.addHubModel(
            "mlx-community/Says-PyTorch",
            files: noFormat.with(["model.safetensors": Sample.safetensors(format: "pt")])
        )
        try fixture.addPlainModel("mlx-community", files: noFormat)

        let formats = Dictionary(
            uniqueKeysWithValues: ModelScanner().scan(folders: [fixture.root]).map { ($0.displayName, $0.format) }
        )
        #expect(
            formats == [
                "MLX-Community/No-Metadata": .mlx,
                "someone/No-Metadata": .safetensors,
                "mlx-community/Says-PyTorch": .safetensors,
                "mlx-community": .safetensors,
            ]
        )
    }

    @Test func weightsThatAreNotReallySafetensorsDoNotCrashTheScan() throws {
        let garbage: [Data] = [
            Data(),
            Data([1, 2, 3]),
            Sample.safetensors(header: Data(), declaredLength: 0),
            Sample.safetensors(header: Data("{}".utf8), declaredLength: UInt64.max),
            Sample.safetensors(header: Data("{}".utf8), declaredLength: 5000),
            Sample.safetensors(header: Data("not json".utf8)),
            Sample.safetensors(header: Data("[]".utf8)),
            Sample.safetensors(header: Sample.json(["__metadata__": ["format": 7]])),
            Sample.safetensors(header: Sample.json(["__metadata__": "mlx"])),
        ]
        for (index, weights) in garbage.enumerated() {
            let files = Sample.mlxModel(quantizationBits: nil).with(["model.safetensors": weights])
            try fixture.addHubModel("someone/garbage-\(index)", files: files)
        }
        let models = ModelScanner().scan(folders: [fixture.root])
        #expect(models.count == garbage.count)
        #expect(models.allSatisfy { $0.format == .safetensors && $0.availability == .available })
    }

    // MARK: - Chat template

    @Test(arguments: [
        ("{{ messages }}", true),
        ("", false),
    ])
    func chatTemplateAsAString(template: String, expected: Bool) throws {
        let files = Sample.mlxModel().with(["tokenizer_config.json": Sample.tokenizerConfig(chatTemplate: template)])
        let model = try hubModel(files)
        #expect(model.hasChatTemplate == expected)
        #expect(model.availability == .available)
    }

    @Test func chatTemplateAsAListOfNamedTemplates() throws {
        let named: [[String: String]] = [
            ["name": "default", "template": "{{ messages }}"],
            ["name": "tool_use", "template": "{{ tools }}"],
        ]
        let files = Sample.mlxModel().with(["tokenizer_config.json": Sample.tokenizerConfig(chatTemplate: named)])
        #expect(try hubModel(files).hasChatTemplate)
    }

    @Test func chatTemplateOfAnotherShapeDoesNotCount() throws {
        for (index, template) in ([[String](), 42, ["a": "b"], NSNull()] as [Any]).enumerated() {
            let files = Sample.mlxModel().with(["tokenizer_config.json": Sample.tokenizerConfig(chatTemplate: template)]
            )
            try fixture.addHubModel("org/model-\(index)", files: files)
        }
        let models = ModelScanner().scan(folders: [fixture.root])
        #expect(models.count == 4)
        #expect(models.allSatisfy { !$0.hasChatTemplate && $0.availability == .available })
    }

    @Test(arguments: ["chat_template.jinja", "chat_template.json"])
    func chatTemplateInASeparateFile(name: String) throws {
        let files = Sample.mlxModel().with([
            "tokenizer_config.json": Sample.tokenizerConfig(chatTemplate: nil),
            name: Data("{{ messages }}".utf8),
        ])
        #expect(try hubModel(files).hasChatTemplate)
    }

    @Test func aModelWithoutAChatTemplateStaysAvailable() throws {
        let model = try hubModel(Sample.plainModel())
        #expect(!model.hasChatTemplate)
        #expect(model.availability == .available)
    }

    // MARK: - Fields from config.json

    @Test func oddlyTypedConfigFieldsAreIgnored() throws {
        let config = Sample.json([
            "model_type": "llama",
            "quantization": ["bits": "eight"],
            "max_position_embeddings": "4096",
        ])
        let model = try hubModel(Sample.mlxModel().with(["config.json": config]))
        #expect(model.format == .mlx)
        #expect(model.availability == .available)
        #expect(model.quantizationBits == nil)
        #expect(model.contextLength == nil)
    }

    @Test func nonPositiveNumbersAreIgnoredAndWholeFloatsAccepted() throws {
        let config = Data(
            #"{"model_type": "llama", "quantization": {"bits": 0}, "max_position_embeddings": -1}"#.utf8
        )
        let model = try hubModel(Sample.mlxModel().with(["config.json": config]))
        #expect(model.quantizationBits == nil)
        #expect(model.contextLength == nil)

        let floats = Data(
            #"{"model_type": "llama", "quantization": {"bits": 8.0}, "max_position_embeddings": 32768.0}"#.utf8
        )
        try fixture.write(floats, to: fixture.repository("org/model").appending(path: "blobs/rev1-config.json"))
        let second = try onlyModel()
        #expect(second.quantizationBits == 8)
        #expect(second.contextLength == 32768)
    }

    @Test func aQuantizationEntryThatIsNotAnObjectDoesNotCount() throws {
        let config = Sample.json(["model_type": "llama", "quantization": "4bit"])
        let files = Sample.mlxModel().with([
            "config.json": config,
            "model.safetensors": Sample.safetensors(format: "pt"),
        ])
        let model = try hubModel(files)
        #expect(model.format == .safetensors)
        #expect(model.quantizationBits == nil)
    }

    // MARK: - Generation defaults

    private func generationDefaults(_ json: String) throws -> GenerationSettingsOverrides {
        try JSONDecoder().decode(GenerationConfigFile.self, from: Data(json.utf8)).overrides
    }

    @Test func noGenerationConfigMeansNoDefaults() throws {
        let model = try hubModel(Sample.mlxModel())
        #expect(model.generationDefaults.isEmpty)
    }

    @Test func readsSamplingDefaults() throws {
        let defaults = try generationDefaults(
            #"{"do_sample": true, "temperature": 0.6, "top_p": 0.95, "top_k": 20, "repetition_penalty": 1.05, "max_new_tokens": 2048, "eos_token_id": [1, 2]}"#
        )
        #expect(
            defaults == GenerationSettingsOverrides(temperature: 0.6, topP: 0.95, topK: 20, repetitionPenalty: 1.05)
        )
        // Token limits and everything else are left to the app.
        #expect(defaults.maxTokens == .inherit)
        #expect(defaults.contextWindow == .inherit)
        #expect(defaults.seed == .inherit)
    }

    @Test func samplingValuesCountWithoutDoSample() throws {
        let defaults = try generationDefaults(#"{"temperature": 1, "top_k": 50.0}"#)
        #expect(defaults == GenerationSettingsOverrides(temperature: 1.0, topK: 50))
    }

    @Test func doSampleFalseMeansGreedy() throws {
        // What Qwen3-1.7B-Base ships.
        let bare = try generationDefaults(#"{"bos_token_id": 1, "do_sample": false, "max_new_tokens": 2048}"#)
        #expect(bare == GenerationSettingsOverrides(temperature: 0))

        // Sampling values are inert under greedy decoding; the repetition penalty is not.
        let mixed = try generationDefaults(
            #"{"do_sample": false, "temperature": 0.7, "top_p": 0.8, "top_k": 20, "repetition_penalty": 1.2}"#
        )
        #expect(mixed == GenerationSettingsOverrides(temperature: 0, repetitionPenalty: 1.2))
        #expect(GenerationSettings.resolve(modelDefaults: mixed).temperature == 0)
    }

    @Test func malformedGenerationValuesAreIgnored() throws {
        let wrongTypes = try generationDefaults(
            #"{"do_sample": "no", "temperature": "hot", "top_p": [0.9], "top_k": 2.5, "repetition_penalty": true}"#
        )
        #expect(wrongTypes.isEmpty)

        let outOfRange = try generationDefaults(
            #"{"temperature": -0.1, "top_p": 1.5, "top_k": 0, "repetition_penalty": 0}"#
        )
        #expect(outOfRange.isEmpty)

        let edges = try generationDefaults(#"{"temperature": 0, "top_p": 1, "top_k": 1, "repetition_penalty": 1}"#)
        #expect(edges == GenerationSettingsOverrides(temperature: 0, topP: 1, topK: 1, repetitionPenalty: 1))

        #expect(try generationDefaults(#"{"top_p": 0}"#).isEmpty)
        #expect(try generationDefaults(#"{"do_sample": null, "temperature": null}"#).isEmpty)
    }

    @Test(arguments: ["{ nope", "[]", ""])
    func aMalformedGenerationConfigIsIgnored(contents: String) throws {
        let model = try hubModel(Sample.mlxModel().with(["generation_config.json": Data(contents.utf8)]))
        #expect(model.generationDefaults.isEmpty)
        #expect(model.availability == .available)
    }

    @Test func generationDefaultsAreReadFromTheModelFolder() throws {
        let config = Data(#"{"do_sample": false, "repetition_penalty": 1.1}"#.utf8)
        let model = try hubModel(Sample.plainModel().with(["generation_config.json": config]))
        #expect(model.generationDefaults == GenerationSettingsOverrides(temperature: 0, repetitionPenalty: 1.1))
    }
}
