import AppCore
import Foundation
import MLX
import Testing

@testable import Inference

/// A released Z-Image model through the app's engine: `Tongyi-MAI/Z-Image-Turbo`, or a
/// fine-tune of it in the same layout.
///
/// Off by default and separate from `make test-model`, because loading it reads 20 GB into
/// memory. Run it with `LOCALAGENT_ZIMAGE_TESTS=1 swift test --filter ZImageModelTests`. The
/// model is the folder `LOCALAGENT_ZIMAGE_MODEL` names, or else `Tongyi-MAI/Z-Image-Turbo` in
/// the Hugging Face cache; the tests are skipped when neither is whole.
///
/// With `LOCALAGENT_ZIMAGE_OUTPUT` naming a folder, the tests also write there the picture
/// (`port.png`) and every stage of it (`port.safetensors`), for
/// `Fixtures/ZImage/make_released_reference.py` to set beside the reference's; docs/spec/
/// inference.md, "Z-Image", has the result.
enum ZImageModelFixture {
    static let isEnabled = ProcessInfo.processInfo.environment["LOCALAGENT_ZIMAGE_TESTS"] == "1"

    /// The model's folder, when all of it is there.
    static let folder: URL? = {
        if let path = ProcessInfo.processInfo.environment["LOCALAGENT_ZIMAGE_MODEL"] {
            let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            return ZImageCheckpoint.missingFiles(in: folder).isEmpty ? folder : nil
        }
        let folder = ModelTests.hubFolder.appending(
            path: "models--" + ZImageCheckpoint.repositoryID.replacingOccurrences(of: "/", with: "--")
        )
        guard let ref = try? String(contentsOf: folder.appending(path: "refs/main"), encoding: .utf8) else {
            return nil
        }
        let snapshot = folder.appending(path: "snapshots/\(ref.trimmingCharacters(in: .whitespacesAndNewlines))")
        return ZImageCheckpoint.missingFiles(in: snapshot).isEmpty ? snapshot : nil
    }()

    static let output = ProcessInfo.processInfo.environment["LOCALAGENT_ZIMAGE_OUTPUT"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }

    /// The image the reference's numbers are for.
    static let request = ImageGenerationRequest(
        prompt: "A red fox sitting in fresh snow at sunrise, soft golden light, shallow depth of field",
        width: 1024,
        height: 1024,
        seed: 42
    )
}

@Suite(.enabled(if: ZImageModelFixture.isEnabled && ZImageModelFixture.folder != nil), .serialized)
struct ZImageModelTests {
    /// The engine loads the model, makes a 1024 by 1024 picture in its eight steps, and says
    /// where it has got to, step by step.
    @Test func makesAPicture() async throws {
        ModelTests.locateMetalLibrary()
        let folder = try #require(ZImageModelFixture.folder)
        let engine = MLXImageEngine()
        let clock = ContinuousClock()
        let loadStart = clock.now
        try await engine.load(folder) { _ in }
        let loadTime = clock.now - loadStart

        let timeline = Flux2ModelTests.Timeline()
        await engine.resetPeakMemory()
        let start = clock.now
        let pixels = try await engine.generate(ZImageModelFixture.request) { timeline.record($0) }
        let time = clock.now - start
        let peak = try #require(await engine.peakMemoryBytes())
        print("Z-Image: loaded in \(loadTime), made 1024x1024 in \(time), peak \(Double(peak) / 1e9) GB")

        #expect(pixels.width == 1024 && pixels.height == 1024)
        let steps = timeline.stages.compactMap { stage -> Int? in
            if case .denoising(let step, let of) = stage.stage, of == 8 { return step }
            return nil
        }
        #expect(steps == Array(1...8))
        // A picture, not a flat field or noise: its colours spread, and neighbouring pixels
        // are mostly alike.
        let values = pixels.rgb.map(Double.init)
        let mean = values.reduce(0, +) / Double(values.count)
        let spread = (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
        #expect(spread > 20, "\(spread)")
        var jumps = 0.0
        for index in stride(from: 3, to: pixels.rgb.count, by: 3) {
            jumps += abs(Double(pixels.rgb[index]) - Double(pixels.rgb[index - 3]))
        }
        #expect(jumps / Double(pixels.rgb.count / 3) < 20)

        if let output = ZImageModelFixture.output {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try Flux2ModelFixture.writePNG(pixels, to: output.appending(path: "port.png"))
        }
    }

    /// Every stage of the same picture, written for the reference script to compare whole.
    @Test(.enabled(if: ZImageModelFixture.output != nil)) func writesEveryStage() async throws {
        ModelTests.locateMetalLibrary()
        let folder = try #require(ZImageModelFixture.folder)
        let output = try #require(ZImageModelFixture.output)
        let model = try await ZImageModel.load(from: folder, settings: .released) { _ in }
        let request = ZImageModelFixture.request
        let geometry = try Flux2Geometry(of: request)
        var stages: [String: MLXArray] = [:]
        let tokens = model.tokens(for: request.prompt)
        stages["input_ids"] = MLXArray(tokens)
        let caption = model.encode(tokens)
        stages["prompt_embeds"] = caption.asType(.float32)
        let schedule = model.schedule(steps: model.standardSteps)
        stages["sigmas"] = MLXArray(schedule.sigmas)
        var latents = model.noise(seed: request.seed, geometry: geometry)
        stages["noise"] = latents
        for step in 0..<schedule.steps {
            let velocity = model.velocity(latents: latents, caption: caption, schedule: schedule, step: step)
            latents = model.advanced(latents, along: velocity, schedule: schedule, step: step)
            eval(latents)
            stages["velocity_\(step)"] = velocity.asType(.float32)
            stages["latents_\(step)"] = latents
        }
        let decoded = model.decode(latents)
        stages["decoded"] = decoded.asType(.float32)
        let pixels = Flux2Pixels.image(decoded, geometry: geometry)
        stages["image"] = MLXArray(Array(pixels.rgb), [pixels.height, pixels.width, 3])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try save(arrays: stages, url: output.appending(path: "port.safetensors"))
    }
}
