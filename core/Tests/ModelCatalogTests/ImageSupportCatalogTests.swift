import AppCore
import Foundation
import Testing

@testable import ModelCatalog

/// Which models the catalog reports as taking images: what the engine says about each model
/// whose files are whole, asked as the last step of a scan. See docs/spec/models.md, "Image
/// support". What the engine's answer rests on is tested with the engine
/// (`Tests/InferenceTests/ImageSupportTests.swift`).
@Suite final class ImageSupportCatalogTests {
    private let folder = URL(fileURLWithPath: "/models/a", isDirectory: true)
    private let watcher = FakeWatcher()
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    @Test func recordsWhichModelsTheEngineCanShowImages() async {
        let askedAboutImages = Log<String>()
        let askedAboutTypes = Log<String>()
        let stub = ScanStub([
            descriptor("a/vision-only", modelType: "vlm_only"),
            descriptor("b/vision-and-text", modelType: "gemma3"),
            descriptor("c/text", modelType: "llama"),
            descriptor("d/exotic", modelType: "exotic"),
            descriptor("e/gguf", available: false),
        ])
        let catalog = ModelCatalog(
            folders: [folder],
            isArchitectureSupported: { type in
                askedAboutTypes.append(type)
                return ["gemma3", "llama"].contains(type)
            },
            takesImages: { model in
                askedAboutImages.append(model.displayName)
                return ["a/vision-only", "b/vision-and-text"].contains(model.displayName)
            },
            watcher: watcher,
            quietPeriod: .milliseconds(100),
            maximumDelay: .seconds(60),
            scan: stub.scan
        )

        let models = await catalog.models()

        #expect(
            models.map(\.displayName) == ["a/vision-only", "b/vision-and-text", "c/text", "d/exotic", "e/gguf"]
        )
        #expect(models.map(\.supportsImages) == [true, true, false, false, false])
        // A vision model is available through the engine's vision models, whether or not
        // its type is also one of the engine's language models.
        #expect(models.map(\.availability.isAvailable) == [true, true, true, false, false])
        #expect(
            models[3].availability == .unavailable(reason: "Model type \"exotic\" is not supported by the MLX engine.")
        )
        // Asked about every model whose files are whole, and no other.
        #expect(askedAboutImages.values == ["a/vision-only", "b/vision-and-text", "c/text", "d/exotic"])
        // The language-model question is asked only where it still decides something.
        #expect(askedAboutTypes.values == ["exotic", "llama"])
    }

    /// A model the engine will not load as the vision model its files describe, and has no
    /// language model for, is listed with the engine's own reason. The engine is asked for
    /// one only about a model that is about to be listed as unsupported.
    @Test func aModelTheEngineWillNotRunIsListedWithTheEnginesOwnReason() async {
        let askedForAReason = Log<String>()
        let reason =
            "Model type \"pixtral\" cannot be used for chat: its image processor passes on only the last message."
        let stub = ScanStub([
            descriptor("a/vision", modelType: "qwen2_vl"),
            descriptor("b/last-message-only", modelType: "pixtral"),
            descriptor("c/text", modelType: "llama"),
            descriptor("d/exotic", modelType: "exotic"),
            descriptor("e/gguf", available: false),
        ])
        let catalog = ModelCatalog(
            folders: [folder],
            isArchitectureSupported: { $0 == "llama" },
            takesImages: { $0.modelType == "qwen2_vl" },
            unsupportedReason: { model in
                askedForAReason.append(model.displayName)
                return model.modelType == "pixtral" ? reason : nil
            },
            watcher: watcher,
            quietPeriod: .milliseconds(100),
            maximumDelay: .seconds(60),
            scan: stub.scan
        )

        let models = await catalog.models()

        #expect(
            models.map(\.displayName) == ["a/vision", "c/text", "b/last-message-only", "d/exotic", "e/gguf"]
        )
        #expect(models.map(\.supportsImages) == [true, false, false, false, false])
        #expect(models[2].availability == .unavailable(reason: reason))
        // With no reason of the engine's own, the general one.
        #expect(
            models[3].availability == .unavailable(reason: "Model type \"exotic\" is not supported by the MLX engine.")
        )
        #expect(askedForAReason.values == ["b/last-message-only", "d/exotic"])
    }

    @Test func whichModelsAreMarkedAsUnsupported() {
        var vision = descriptor("a/vision", modelType: "vlm_only")
        vision.supportsImages = true
        let text = descriptor("b/text", modelType: "vlm_only")
        let broken = descriptor("c/broken", available: false, modelType: "vlm_only")
        let untyped = descriptor("d/untyped")

        #expect(!ModelScanner.isUnsupported(vision) { _ in false })
        #expect(ModelScanner.isUnsupported(text) { _ in false })
        #expect(!ModelScanner.isUnsupported(text) { _ in true })
        #expect(!ModelScanner.isUnsupported(broken) { _ in false })
        #expect(!ModelScanner.isUnsupported(untyped) { _ in false })

        let models = ModelScanner.applyingArchitectureSupport(
            to: [vision, text],
            reason: { $0.displayName == "b/text" ? "A reason of the engine's own." : nil },
            isSupported: { _ in false }
        )
        #expect(models[0] == vision)
        #expect(models[1].availability == .unavailable(reason: "A reason of the engine's own."))
    }

    @Test func imageSupportIsAskedAgainOnEveryScan() async {
        let asked = Counter()
        let stub = ScanStub([descriptor("a/model", modelType: "gemma3")])
        let catalog = ModelCatalog(
            folders: [folder],
            isArchitectureSupported: { _ in true },
            takesImages: { _ in
                asked.increment()
                // The model's processor file arrived between the two scans.
                return asked.value > 1
            },
            watcher: watcher,
            quietPeriod: .milliseconds(100),
            maximumDelay: .seconds(60),
            scan: stub.scan
        )

        #expect(await catalog.models().map(\.supportsImages) == [false])
        #expect(await catalog.refresh().map(\.supportsImages) == [true])
        #expect(asked.value == 2)
    }

    @Test func aModelThatTakesImagesIsNeverMarkedAsAnUnsupportedArchitecture() {
        var vision = descriptor("a/vision", modelType: "vlm_only")
        vision.supportsImages = true
        let text = descriptor("b/text", modelType: "vlm_only")
        var broken = descriptor("c/broken", available: false, modelType: "other")
        broken.supportsImages = true

        // Only the model whose type still decides something is asked about.
        #expect(ModelScanner.architectures(in: [vision, text, broken]) == ["vlm_only"])
        #expect(ModelScanner.architectures(in: [vision]).isEmpty)

        let models = ModelScanner.applyingArchitectureSupport(to: [vision, text, broken]) { _ in false }
        #expect(models.map(\.displayName) == ["a/vision", "b/text", "c/broken"])
        #expect(models[0] == vision)
        #expect(
            models[1].availability
                == .unavailable(reason: "Model type \"vlm_only\" is not supported by the MLX engine.")
        )
        #expect(models[2] == broken)
    }

    @Test func byDefaultNoModelTakesImagesAndTheEngineIsAskedThroughThePublicCatalog() async throws {
        try fixture.addHubModel("mlx-community/Vision", files: Sample.mlxModel(modelType: "vlm_only"))
        try fixture.addHubModel("mlx-community/Text", files: Sample.mlxModel(modelType: "llama"))

        let plain = ModelCatalog(folders: [fixture.root])
        #expect(await plain.models().map(\.supportsImages) == [false, false])

        let catalog = ModelCatalog(
            folders: [fixture.root],
            isArchitectureSupported: { $0 == "llama" },
            takesImages: { $0.modelType == "vlm_only" && $0.directory != nil }
        )
        let models = await catalog.models()
        #expect(models.map(\.displayName) == ["mlx-community/Text", "mlx-community/Vision"])
        #expect(models.map(\.supportsImages) == [false, true])
        #expect(models.map(\.availability.isAvailable) == [true, true])
    }
}
