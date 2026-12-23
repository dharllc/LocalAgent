import AppCore
import Foundation
import MLX
import Testing

@testable import Inference

extension Flux2MLXTests {
    /// `MLXImageEngine` with the small Z-Image fixture model: the engine's own path from a
    /// folder and a prompt to pixels, in the default suite, with no released weights.
    ///
    /// The model is the one `ZImageReferenceTests` checks part by part; here the engine tells
    /// it from FLUX.2 by its `model_index.json`, loads it, and makes the reference's image
    /// (`pipeline.image` in the fixture: 64 by 48 pixels, 3 steps, seed 7).
    @Suite struct ZImageEngineTests {
        typealias Reports = Flux2EngineTests.Reports

        static func loadedEngine(precision: DType = .float32, reports: Reports = Reports()) async throws
            -> MLXImageEngine
        {
            ModelTests.locateMetalLibrary()
            let engine = MLXImageEngine(settings: .released, precision: precision)
            try await engine.load(try #require(ZImageFixture.directory)) { reports.record($0) }
            return engine
        }

        /// In 32-bit floats the engine's picture is the reference's, to within one level of 255
        /// at any colour value. It says what it is doing as it goes, the steps counted from 1.
        @Test func makesTheReferencesImage() async throws {
            let reports = Reports()
            let engine = try await Self.loadedEngine(reports: reports)
            #expect(reports.loading.first == 0 && reports.loading.last == 1)
            #expect(reports.loading == reports.loading.sorted())

            let pixels = try await engine.generate(ZImageFixture.request) { reports.record($0) }
            #expect(pixels.width == 64 && pixels.height == 48)
            let reference = try #require(try await ZImageFixture().expected["pipeline.image"]).asArray(UInt8.self)
            let levels = zip(pixels.rgb, reference).map { abs(Int($0) - Int($1)) }
            #expect((levels.max() ?? 0) <= 1)
            #expect(
                reports.generation == [
                    .encodingPrompt, .denoising(step: 1, of: 3), .denoising(step: 2, of: 3),
                    .denoising(step: 3, of: 3), .decoding,
                ]
            )
        }

        /// A request that names no number of steps is made in the model's own eight, and the
        /// same request makes the same picture, in bfloat16 as the app runs it.
        @Test func takesItsOwnStepsAndRepeatsItself() async throws {
            let engine = try await Self.loadedEngine(precision: .bfloat16)
            let reports = Reports()
            let request = ImageGenerationRequest(prompt: "a red circle", width: 32, height: 48, seed: 3)
            let first = try await engine.generate(request) { reports.record($0) }
            #expect(reports.generation.contains(.denoising(step: 8, of: 8)))
            #expect(!reports.generation.contains(.denoising(step: 9, of: 9)))
            #expect(try await engine.generate(request) { _ in } == first)
            var other = request
            other.seed = 4
            #expect(try await engine.generate(other) { _ in } != first)
        }

        /// Z-Image Turbo cannot start from a picture: a request that has one is refused before
        /// anything is done, and the engine goes on to make the next image.
        @Test func refusesAPictureToStartFrom() async throws {
            let engine = try await Self.loadedEngine()
            let reports = Reports()
            var request = ZImageFixture.request
            request.references = [try Data(contentsOf: try Flux2ReferenceFixture.url("portrait"))]
            await #expect(
                throws: InferenceError.generationFailed(detail: "this image model cannot start from a picture")
            ) {
                try await engine.generate(request) { reports.record($0) }
            }
            #expect(reports.generation.isEmpty)
            _ = try await engine.generate(ZImageFixture.request) { _ in }
        }

        /// A folder that is not the model is refused with what is wrong with it.
        @Test func refusesAFolderThatIsNotTheModel() async throws {
            ModelTests.locateMetalLibrary()
            let fixture = try #require(ZImageFixture.directory)
            let scratch = FileManager.default.temporaryDirectory.appending(path: "zimage-engine-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let engine = try await Self.loadedEngine()

            // A transformer with a file of its numbered set gone.
            let partial = scratch.appending(path: "partial")
            try FileManager.default.copyItem(at: fixture, to: partial)
            try FileManager.default.removeItem(
                at: partial.appending(path: "transformer/diffusion_pytorch_model-00002-of-00002.safetensors")
            )
            await #expect(
                throws: InferenceError.modelFilesMissing(
                    detail: "transformer/diffusion_pytorch_model-00002-of-00002.safetensors"
                )
            ) {
                try await engine.load(partial) { _ in }
            }
            await #expect(throws: InferenceError.generationFailed(detail: "no image model is loaded")) {
                try await engine.generate(ZImageFixture.request) { _ in }
            }

            // A scheduler the port does not build.
            let dynamic = scratch.appending(path: "dynamic")
            try FileManager.default.copyItem(at: fixture, to: dynamic)
            try Data(#"{"shift": 3.0, "use_dynamic_shifting": true}"#.utf8)
                .write(to: dynamic.appending(path: "scheduler/scheduler_config.json"))
            await #expect(
                throws: InferenceError.loadFailed(
                    detail: "scheduler/scheduler_config.json: dynamic shifting is not supported"
                )
            ) {
                try await engine.load(dynamic) { _ in }
            }

            // A transformer in ComfyUI's layout whose fused projection is not three of the
            // model's width.
            let fused = scratch.appending(path: "fused")
            try FileManager.default.copyItem(at: fixture, to: fused)
            let transformer = fused.appending(path: "transformer")
            try FileManager.default.removeItem(at: transformer)
            try FileManager.default.createDirectory(at: transformer, withIntermediateDirectories: true)
            try FileManager.default.copyItem(
                at: fixture.appending(path: "transformer/config.json"),
                to: transformer.appending(path: "config.json")
            )
            try save(
                arrays: ["layers.0.attention.qkv.weight": MLXArray.zeros([5, 48])],
                url: transformer.appending(path: "diffusion_pytorch_model.safetensors")
            )
            await #expect(
                throws: InferenceError.loadFailed(
                    detail: "transformer: layers.0.attention.qkv.weight is not three projections"
                )
            ) {
                try await engine.load(fused) { _ in }
            }

            // And the real folder loads again afterwards.
            try await engine.load(fixture) { _ in }
            _ = try await engine.generate(ZImageFixture.request) { _ in }
        }

        /// A transformer in ComfyUI's layout, as fine-tunes are published, makes the same
        /// picture as the same weights in diffusers'.
        @Test func readsATransformerInComfyUIsLayout() async throws {
            ModelTests.locateMetalLibrary()
            let fixture = try #require(ZImageFixture.directory)
            let scratch = FileManager.default.temporaryDirectory.appending(path: "zimage-comfy-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            try FileManager.default.copyItem(at: fixture, to: scratch)
            let folder = scratch.appending(path: "transformer")
            var weights: [String: MLXArray] = [:]
            for file in ZImageCheckpoint.weightFiles(of: .transformer, in: fixture) {
                for (key, value) in try loadArrays(url: file) { weights[key] = value }
            }
            // diffusers' names as ComfyUI writes them, the projections fused, under ComfyUI's
            // prefix.
            var comfy: [String: MLXArray] = [:]
            for (key, value) in weights {
                var name = key
                for (theirs, ours) in ZImageCheckpoint.ComfyUI.suffixes where name.hasSuffix(ours) {
                    name = name.dropLast(ours.count) + theirs
                }
                for (theirs, ours) in ZImageCheckpoint.ComfyUI.prefixes where name.hasPrefix(ours) {
                    name = theirs + name.dropFirst(ours.count)
                }
                if name.hasSuffix("attention.to_q.weight") {
                    let block = name.dropLast("attention.to_q.weight".count)
                    comfy["model.diffusion_model.\(block)attention.qkv.weight"] = concatenated(
                        ["to_q", "to_k", "to_v"].map { try! #require(weights["\(block)attention.\($0).weight"]) },
                        axis: 0
                    )
                } else if !name.hasSuffix("attention.to_k.weight") && !name.hasSuffix("attention.to_v.weight") {
                    comfy["model.diffusion_model.\(name)"] = value
                }
            }
            #expect(comfy.keys.contains("model.diffusion_model.x_embedder.weight"))
            #expect(comfy.keys.contains("model.diffusion_model.layers.1.attention.out.weight"))
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where file.lastPathComponent != "config.json" {
                try FileManager.default.removeItem(at: file)
            }
            try save(arrays: comfy, url: folder.appending(path: "diffusion_pytorch_model.safetensors"))

            let engine = MLXImageEngine(settings: .released, precision: .float32)
            try await engine.load(scratch) { _ in }
            let pixels = try await engine.generate(ZImageFixture.request) { _ in }
            let reference = try #require(try await ZImageFixture().expected["pipeline.image"]).asArray(UInt8.self)
            #expect(zip(pixels.rgb, reference).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
        }
    }
}
