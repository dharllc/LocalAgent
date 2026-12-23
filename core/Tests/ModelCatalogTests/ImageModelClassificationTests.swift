import AppCore
import Foundation
import Testing

@testable import ModelCatalog

/// Classifying an image model: docs/spec/models.md, "Image models".
@Suite final class ImageModelClassificationTests {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    /// The files of a FLUX.2 klein snapshot as it is published: the pipeline's index at
    /// the top and one subfolder for each part.
    private static func kleinFiles() -> [String: Data] {
        [
            "model_index.json": Sample.json(["_class_name": "Flux2KleinPipeline", "is_distilled": true]),
            "scheduler/scheduler_config.json": Sample.json([:]),
            "text_encoder/config.json": Sample.json(["model_type": "qwen3"]),
            "text_encoder/model-00001-of-00002.safetensors": Sample.safetensors(format: "pt", payload: 300),
            "text_encoder/model-00002-of-00002.safetensors": Sample.safetensors(format: "pt", payload: 200),
            "tokenizer/tokenizer.json": Sample.tokenizer,
            "transformer/config.json": Sample.json([:]),
            "transformer/diffusion_pytorch_model.safetensors": Sample.safetensors(format: "pt", payload: 400),
            "vae/config.json": Sample.json([:]),
            "vae/diffusion_pytorch_model.safetensors": Sample.safetensors(format: "pt", payload: 50),
        ]
    }

    /// The files of a Z-Image snapshot as it is published: the transformer, like the text
    /// encoder, in a numbered set of files with an index.
    private static func zImageFiles() -> [String: Data] {
        Self.kleinFiles().with([
            "model_index.json": Sample.json(["_class_name": "ZImagePipeline"]),
            "transformer/diffusion_pytorch_model.safetensors": nil,
            "transformer/diffusion_pytorch_model.safetensors.index.json": Sample.json([:]),
            "transformer/diffusion_pytorch_model-00001-of-00002.safetensors": Sample.safetensors(
                format: "pt",
                payload: 400
            ),
            "transformer/diffusion_pytorch_model-00002-of-00002.safetensors": Sample.safetensors(
                format: "pt",
                payload: 300
            ),
        ])
    }

    private func onlyModel() throws -> ModelDescriptor {
        let models = ModelScanner().scan(folders: [fixture.root])
        try #require(models.count == 1)
        return models[0]
    }

    @Test func aWholeImageModelIsAnImageModelAndNotSelectable() throws {
        let files = Self.kleinFiles()
        try fixture.addHubModel("black-forest-labs/FLUX.2-klein-4B", files: files)

        let model = try onlyModel()
        #expect(model.format == .imageGeneration)
        #expect(model.isImageModel)
        #expect(model.availability == .unavailable(reason: "An image model. The agent's generate_image tool uses it."))
        #expect(model.ref.repoID == "black-forest-labs/FLUX.2-klein-4B")
        #expect(model.directory != nil)
        #expect(model.sizeOnDisk == Int64(files.values.reduce(0) { $0 + $1.count }))
        // Nothing about it says it is a chat model.
        #expect(!model.hasChatTemplate)
        #expect(!model.supportsTools)
        #expect(!model.supportsImages)
        // Its pipeline is its architecture, and this one can change a picture it is given.
        #expect(model.modelType == "Flux2KleinPipeline")
        #expect(model.editsImages)
    }

    @Test func aChatModelIsNotAnImageModel() throws {
        try fixture.addHubModel("org/model", files: Sample.mlxModel())
        #expect(try !onlyModel().isImageModel)
    }

    @Test func aPlainFolderHoldingAnImageModelIsFound() throws {
        try fixture.addPlainModel("klein", files: Self.kleinFiles())
        let model = try onlyModel()
        #expect(model.format == .imageGeneration)
        #expect(model.ref.repoID == "klein")
    }

    @Test(arguments: [
        "scheduler/scheduler_config.json", "text_encoder/config.json", "tokenizer/tokenizer.json",
        "transformer/config.json", "transformer/diffusion_pytorch_model.safetensors", "vae/config.json",
        "vae/diffusion_pytorch_model.safetensors",
    ])
    func anImageModelWithAFileMissingNamesIt(missing: String) throws {
        try fixture.addHubModel("org/klein", files: Self.kleinFiles().with([missing: nil]))
        let model = try onlyModel()
        #expect(model.format == .unsupported)
        #expect(model.availability == .unavailable(reason: "The image model is missing \(missing)."))
        #expect(!model.isImageModel)
    }

    @Test func theTextEncoderNeedsEveryShardOfItsWeights() throws {
        let short = Self.kleinFiles().with(["text_encoder/model-00002-of-00002.safetensors": nil])
        try fixture.addHubModel("org/short", files: short)
        #expect(
            try onlyModel().availability
                == .unavailable(reason: "The image model is missing text_encoder/model.safetensors.")
        )
    }

    @Test func theTextEncoderNeedsWeightsAtAll() throws {
        let none = Self.kleinFiles().with([
            "text_encoder/model-00001-of-00002.safetensors": nil,
            "text_encoder/model-00002-of-00002.safetensors": nil,
        ])
        try fixture.addHubModel("org/none", files: none)
        #expect(try onlyModel().format == .unsupported)
    }

    @Test func anImageModelStillDownloadingIsIncomplete() throws {
        let partial = Self.kleinFiles().with(["transformer/diffusion_pytorch_model.safetensors": nil])
        try fixture.addHubModel("org/klein", files: partial)
        let unfinished = fixture.repository("org/klein").appending(path: "blobs/6df85b39.incomplete")
        try fixture.write(Data(count: 1000), to: unfinished)

        let downloading = try onlyModel()
        #expect(downloading.format == .incomplete)
        #expect(downloading.availability == .unavailable(reason: "Download incomplete"))

        // A leftover unfinished file does not hide a whole model.
        let snapshot = try #require(downloading.directory)
        try fixture.write(
            Sample.safetensors(format: "pt"),
            to: snapshot.appending(path: "transformer/diffusion_pytorch_model.safetensors")
        )
        #expect(try onlyModel().format == .imageGeneration)
    }

    @Test func aLinkToAMissingBlobMeansIncomplete() throws {
        let snapshot = try fixture.addHubModel(
            "org/klein",
            files: Self.kleinFiles().with(["vae/diffusion_pytorch_model.safetensors": nil])
        )
        try fixture.link(snapshot.appending(path: "vae/diffusion_pytorch_model.safetensors"), to: "../../../blobs/gone")
        #expect(try onlyModel().format == .incomplete)
    }

    @Test(arguments: ["StableDiffusionPipeline", ""])
    func aPipelineTheAppDoesNotRunIsNotAnImageModel(pipeline: String) throws {
        let files = Self.kleinFiles().with(["model_index.json": Sample.json(["_class_name": pipeline])])
        try fixture.addHubModel("org/other", files: files)
        let model = try onlyModel()
        #expect(model.format == .unsupported)
        #expect(!model.isImageModel)
    }

    @Test func anIndexThatCannotBeReadIsNotAnImageModel() throws {
        let files = Self.kleinFiles().with(["model_index.json": Data("[1, 2]".utf8)])
        try fixture.addHubModel("org/other", files: files)
        #expect(try onlyModel().format == .unsupported)

        #expect(try JSONDecoder().decode(ModelIndexFile.self, from: Data(#"{"_class_name": 3}"#.utf8)).pipeline == nil)
    }

    // MARK: Z-Image

    @Test func aWholeZImageModelIsAnImageModel() throws {
        try fixture.addHubModel("Tongyi-MAI/Z-Image-Turbo", files: Self.zImageFiles())
        let model = try onlyModel()
        #expect(model.format == .imageGeneration)
        #expect(model.availability == .unavailable(reason: ModelScanner.imageModelReason))
        // It makes images from a prompt alone.
        #expect(model.modelType == "ZImagePipeline")
        #expect(!model.editsImages)
    }

    /// A fine-tune's transformer in one file, put in a plain folder beside the released
    /// model's other parts.
    @Test func aZImageModelWithItsTransformerInOneFileIsAnImageModel() throws {
        let files = Self.zImageFiles().with([
            "transformer/diffusion_pytorch_model.safetensors.index.json": nil,
            "transformer/diffusion_pytorch_model-00001-of-00002.safetensors": nil,
            "transformer/diffusion_pytorch_model-00002-of-00002.safetensors": nil,
            "transformer/diffusion_pytorch_model.safetensors": Sample.safetensors(format: "pt", payload: 400),
        ])
        try fixture.addPlainModel("Z-Image-Turbo", files: files)
        let model = try onlyModel()
        #expect(model.format == .imageGeneration)
        #expect(model.ref.repoID == "Z-Image-Turbo")
    }

    /// The released repository downloaded without its transformer's weights, or with one
    /// of them: an index alone is not weights.
    @Test func aZImageTransformerNeedsEveryFileOfItsSet() throws {
        for removed in [
            ["transformer/diffusion_pytorch_model-00002-of-00002.safetensors"],
            [
                "transformer/diffusion_pytorch_model-00001-of-00002.safetensors",
                "transformer/diffusion_pytorch_model-00002-of-00002.safetensors",
            ],
        ] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            var files = Self.zImageFiles()
            for path in removed { files[path] = nil }
            try fixture.addHubModel("Tongyi-MAI/Z-Image-Turbo", files: files)
            let models = ModelScanner().scan(folders: [fixture.root])
            #expect(
                models.map(\.availability) == [
                    .unavailable(reason: "The image model is missing transformer/diffusion_pytorch_model.safetensors.")
                ],
                "\(removed)"
            )
        }
    }

    /// A file of the set that is a link to a blob that never arrived does not count.
    @Test func aZImageTransformerFileThatLinksNowhereIsMissing() throws {
        let snapshot = try fixture.addHubModel(
            "Tongyi-MAI/Z-Image-Turbo",
            files: Self.zImageFiles().with(["transformer/diffusion_pytorch_model-00002-of-00002.safetensors": nil])
        )
        try fixture.link(
            snapshot.appending(path: "transformer/diffusion_pytorch_model-00002-of-00002.safetensors"),
            to: "../../../blobs/gone"
        )
        #expect(try onlyModel().format == .incomplete)
    }
}
