import AppCore
import CoreGraphics
import Foundation
import ImageIO
import MLX
import Synchronization
import Testing

@testable import Inference

extension Flux2MLXTests {
    /// `MLXImageEngine` with the small fixture model: the engine's own path from a folder and a
    /// prompt to pixels, in the default suite, with no released weights.
    ///
    /// The model is the one `Flux2ReferenceTests` checks part by part; here the engine loads it
    /// and makes the image the reference's `generate_image` made (`pipeline.image` in the
    /// fixture: 64 by 48 pixels, 3 steps, seed 7).
    @Suite struct Flux2EngineTests {
        /// What an engine was told of a generation, in order.
        final class Reports: Sendable {
            private let stages = Mutex<[ImageGenerationProgress]>([])
            private let fractions = Mutex<[Double]>([])

            var generation: [ImageGenerationProgress] { stages.withLock { $0 } }
            var loading: [Double] { fractions.withLock { $0 } }

            func record(_ stage: ImageGenerationProgress) { stages.withLock { $0.append(stage) } }
            func record(_ fraction: Double) { fractions.withLock { $0.append(fraction) } }
        }

        static func loadedEngine(precision: DType = .float32, reports: Reports = Reports()) async throws
            -> MLXImageEngine
        {
            ModelTests.locateMetalLibrary()
            let engine = MLXImageEngine(settings: .released, precision: precision)
            try await engine.load(try #require(Flux2Fixture.directory)) { reports.record($0) }
            return engine
        }

        /// The largest difference of a colour value from the reference's picture, and the mean.
        static func distance(
            of pixels: GeneratedPixels,
            precision: DType,
            from name: String = "pipeline.image"
        ) throws -> (worst: Int, mean: Double) {
            let reference = try #require(try Flux2Fixture.answers(precision: precision)[name])
            #expect(reference.shape == [pixels.height, pixels.width, 3])
            let levels = zip(pixels.rgb, reference.asArray(UInt8.self)).map { abs(Int($0) - Int($1)) }
            return (levels.max() ?? 0, Double(levels.reduce(0, +)) / Double(levels.count))
        }

        /// In 32-bit floats the engine's picture is the reference's, to within one level of 255
        /// at any colour value. It says what it is doing as it goes, the steps counted from 1.
        @Test func makesTheReferencesImage() async throws {
            let reports = Reports()
            let engine = try await Self.loadedEngine(reports: reports)
            #expect(reports.loading.first == 0)
            #expect(reports.loading.last == 1)
            #expect(reports.loading == reports.loading.sorted())
            #expect(reports.loading.count > 3)

            let pixels = try await engine.generate(Flux2Fixture.request) { reports.record($0) }
            #expect(pixels.width == 64)
            #expect(pixels.height == 48)
            #expect(pixels.rgb.count == 64 * 48 * 3)
            let distance = try Self.distance(of: pixels, precision: .float32)
            #expect(distance.worst <= 1, "\(distance)")
            #expect(
                reports.generation == [
                    .encodingPrompt, .denoising(step: 1, of: 3), .denoising(step: 2, of: 3),
                    .denoising(step: 3, of: 3), .decoding,
                ]
            )
        }

        /// As the app runs it, in bfloat16: as close to the reference's bfloat16 picture as
        /// `Flux2ReferenceTests.anImageMatchesTheReferenceInTheReleasedPrecision` finds the
        /// steps to be.
        @Test func makesTheReferencesImageInTheReleasedPrecision() async throws {
            ModelTests.locateMetalLibrary()
            let engine = MLXImageEngine()
            try await engine.load(try #require(Flux2Fixture.directory)) { _ in }
            let pixels = try await engine.generate(Flux2Fixture.request) { _ in }
            let distance = try Self.distance(of: pixels, precision: .bfloat16)
            #expect(distance.worst <= 24 && distance.mean < 2.5, "\(distance)")
        }

        /// The seed decides the picture, and a second image comes from the weights already
        /// loaded.
        @Test func theSameRequestMakesTheSameImage() async throws {
            let engine = try await Self.loadedEngine()
            let first = try await engine.generate(Flux2Fixture.request) { _ in }
            let again = try await engine.generate(Flux2Fixture.request) { _ in }
            #expect(first == again)

            var other = Flux2Fixture.request
            other.seed = 8
            #expect(try await engine.generate(other) { _ in } != first)
            other = Flux2Fixture.request
            other.prompt = "a watercolor painting of a lighthouse at dawn"
            #expect(try await engine.generate(other) { _ in } != first)

            // Another size and another number of steps, from the same weights.
            other = ImageGenerationRequest(prompt: "", width: 32, height: 80, steps: 1, seed: 1)
            let tall = try await engine.generate(other) { _ in }
            #expect(tall.rgb.count == 32 * 80 * 3)
        }

        /// A generation cancelled while it runs stops at its next step and throws
        /// `CancellationError`; the engine makes the next image as if nothing had happened.
        @Test func cancellationStopsAGeneration() async throws {
            let engine = try await Self.loadedEngine()
            let reports = Reports()
            let cancelled = Task {
                try await engine.generate(Flux2Fixture.request) { stage in
                    reports.record(stage)
                    // The second step has begun: cancel the task that is generating.
                    if stage == .denoising(step: 2, of: 3) {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
            }
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            #expect(reports.generation == [.encodingPrompt, .denoising(step: 1, of: 3), .denoising(step: 2, of: 3)])

            // Cancelled before it starts, it does nothing at all.
            let before = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await engine.generate(Flux2Fixture.request) { reports.record($0) }
            }
            await #expect(throws: CancellationError.self) { try await before.value }
            #expect(reports.generation.count == 3)

            let pixels = try await engine.generate(Flux2Fixture.request) { _ in }
            #expect(try Self.distance(of: pixels, precision: .float32).worst <= 1)
        }

        /// What the engine refuses, and how it says so. No error holds the prompt.
        @Test func refusesWhatItCannotMake() async throws {
            ModelTests.locateMetalLibrary()
            let secret = "a prompt that must not appear in an error"
            func failure(_ request: ImageGenerationRequest, on engine: MLXImageEngine) async -> String {
                do {
                    _ = try await engine.generate(request) { _ in }
                    return "no error"
                } catch InferenceError.generationFailed(let detail) {
                    return detail
                } catch {
                    return "another error: \(error)"
                }
            }
            var request = ImageGenerationRequest(prompt: secret, width: 64, height: 48, steps: 3, seed: 7)

            let engine = MLXImageEngine(settings: .released, precision: .float32)
            #expect(await failure(request, on: engine) == "no image model is loaded")

            try await engine.load(try #require(Flux2Fixture.directory)) { _ in }
            request.width = 70
            #expect(
                await failure(request, on: engine)
                    == "an image's width and height must be multiples of 16; got 70 by 48"
            )
            request.width = 64
            request.steps = 0
            #expect(await failure(request, on: engine) == "an image takes between 1 and 200 steps; got 0")
            request.steps = 3
            #expect(await failure(request, on: engine) == "no error")

            await engine.unload()
            #expect(await failure(request, on: engine) == "no image model is loaded")
        }

        /// A folder that is not the model is refused with what is wrong with it, and leaves
        /// nothing loaded.
        @Test func refusesAFolderThatIsNotTheModel() async throws {
            ModelTests.locateMetalLibrary()
            let fixture = try #require(Flux2Fixture.directory)
            let scratch = FileManager.default.temporaryDirectory.appending(path: "flux2-engine-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let engine = try await Self.loadedEngine()

            // Nothing there.
            let empty = scratch.appending(path: "empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            await #expect {
                try await engine.load(empty) { _ in }
            } throws: { error in
                guard case InferenceError.modelFilesMissing(let detail) = error else { return false }
                return detail.contains("model_index.json")
                    && detail.contains("transformer/diffusion_pytorch_model.safetensors")
            }
            // The model that was loaded is gone: a failed load does not leave the old one.
            await #expect(throws: InferenceError.generationFailed(detail: "no image model is loaded")) {
                try await engine.generate(Flux2Fixture.request) { _ in }
            }

            // A base model: the same pipeline, not distilled.
            let base = scratch.appending(path: "base")
            try FileManager.default.copyItem(at: fixture, to: base)
            try Data(#"{"_class_name": "Flux2KleinPipeline", "is_distilled": false}"#.utf8)
                .write(to: base.appending(path: "model_index.json"))
            await #expect(
                throws: InferenceError.loadFailed(detail: "model_index.json does not describe a distilled model")
            ) {
                try await engine.load(base) { _ in }
            }

            // A config that is not JSON.
            let broken = scratch.appending(path: "broken")
            try FileManager.default.copyItem(at: fixture, to: broken)
            try Data("{".utf8).write(to: broken.appending(path: "vae/config.json"))
            await #expect(throws: InferenceError.loadFailed(detail: "vae/config.json could not be read")) {
                try await engine.load(broken) { _ in }
            }

            // Weights for another shape of model: a transformer config that asks for more.
            let wider = scratch.appending(path: "wider")
            try FileManager.default.copyItem(at: fixture, to: wider)
            let config = wider.appending(path: "transformer/config.json")
            let text = try String(contentsOf: config, encoding: .utf8)
                .replacingOccurrences(of: #""num_single_layers": 3"#, with: #""num_single_layers": 4"#)
            try Data(text.utf8).write(to: config)
            await #expect {
                try await engine.load(wider) { _ in }
            } throws: { error in
                guard case InferenceError.loadFailed = error else { return false }
                return true
            }

            // And the real folder loads again afterwards.
            try await engine.load(fixture) { _ in }
            _ = try await engine.generate(Flux2Fixture.request) { _ in }
        }

        /// Started from one picture and from two, the engine's picture is the reference's
        /// edit (`edit.image`, `edit2.image`: 64 by 48 pixels, 3 steps, seed 7), to within one
        /// level of 255 at any colour value in 32-bit floats. It says it is reading the
        /// pictures after the prompt and before the first step.
        @Test(arguments: [1, 2])
        func makesTheReferencesEdit(pictures: Int) async throws {
            let engine = try await Self.loadedEngine()
            let reports = Reports()
            let request = try Flux2Fixture.editRequest(pictures: pictures)
            let pixels = try await engine.generate(request) { reports.record($0) }
            #expect(pixels.width == 64 && pixels.height == 48)
            let name = pictures == 1 ? "edit.image" : "edit2.image"
            let distance = try Self.distance(of: pixels, precision: .float32, from: name)
            #expect(distance.worst <= 1, "\(distance)")
            #expect(
                reports.generation == [
                    .encodingPrompt, .encodingImages, .denoising(step: 1, of: 3), .denoising(step: 2, of: 3),
                    .denoising(step: 3, of: 3), .decoding,
                ]
            )
            // The same prompt and seed without the pictures make another picture.
            var alone = request
            alone.references = []
            #expect(try await engine.generate(alone) { _ in } != pixels)
        }

        /// As the app runs it, in bfloat16: as close to the reference's bfloat16 edit as
        /// `Flux2ReferenceTests.anEditMatchesTheReferenceInTheReleasedPrecision` finds the
        /// steps to be.
        @Test func makesTheReferencesEditInTheReleasedPrecision() async throws {
            ModelTests.locateMetalLibrary()
            let engine = MLXImageEngine()
            try await engine.load(try #require(Flux2Fixture.directory)) { _ in }
            let pixels = try await engine.generate(try Flux2Fixture.editRequest(pictures: 1)) { _ in }
            let distance = try Self.distance(of: pixels, precision: .bfloat16, from: "edit.image")
            #expect(distance.worst <= 24 && distance.mean < 2.5, "\(distance)")
        }

        /// Cancelled while the pictures are read, a generation stops before its first step.
        @Test func cancellationStopsAnEditBeforeItsFirstStep() async throws {
            let engine = try await Self.loadedEngine()
            let reports = Reports()
            let request = try Flux2Fixture.editRequest(pictures: 1)
            let cancelled = Task {
                try await engine.generate(request) { stage in
                    reports.record(stage)
                    if stage == .encodingImages {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
            }
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            #expect(reports.generation == [.encodingPrompt, .encodingImages])
        }

        /// A picture that cannot be read, or is too small to, is refused with what is wrong
        /// with it, and the error says nothing of the prompt or the picture.
        @Test func refusesAPictureItCannotRead() async throws {
            let engine = try await Self.loadedEngine()
            var request = try Flux2Fixture.editRequest(pictures: 1)
            request.prompt = "a prompt that must not appear in an error"
            request.references = [Data("not a picture".utf8)]
            await #expect(throws: InferenceError.generationFailed(detail: "a picture to start from could not be read"))
            {
                try await engine.generate(request) { _ in }
            }

            // 300 by 10 pixels: a side under 16.
            request.references = [
                try Data(contentsOf: try Flux2ReferenceFixture.url("portrait")), try Self.grey(width: 300, height: 10),
            ]
            await #expect(
                throws: InferenceError.generationFailed(
                    detail:
                        "a picture to start from must be at least 16 pixels on each side once scaled to a megapixel; "
                        + "got 300 by 10"
                )
            ) {
                try await engine.generate(request) { _ in }
            }
        }

        /// A grey PNG of the size given.
        static func grey(width: Int, height: Int) throws -> Data {
            let provider = try #require(CGDataProvider(data: Data(repeating: 128, count: width * height * 3) as CFData))
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let image = try #require(
                CGImage(
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bitsPerPixel: 24,
                    bytesPerRow: width * 3,
                    space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                )
            )
            let data = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            #expect(CGImageDestinationFinalize(destination))
            return data as Data
        }

        @Test func reportsPeakMemory() async throws {
            let engine = try await Self.loadedEngine()
            await engine.resetPeakMemory()
            _ = try await engine.generate(Flux2Fixture.request) { _ in }
            #expect(try #require(await engine.peakMemoryBytes()) > 0)
        }
    }
}
