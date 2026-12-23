import AppCore
import CoreGraphics
import Foundation
import ImageIO
import MLX
import Synchronization
import Testing

@testable import Inference

/// The released FLUX.2 [klein] 4B through the app's engine: the model `MLXImageEngine` was
/// written for.
///
/// Off by default and separate from `make test-model`, because loading it reads 14 GB into
/// memory. Run it with `LOCALAGENT_FLUX2_TESTS=1 swift test --filter Flux2ModelTests`. It is
/// skipped when the model is not, whole, in the Hugging Face cache.
///
/// The reference's numbers are in `Fixtures/Flux2Klein/released`
/// (`make_released_reference.py`, which says how they were made and what the yardstick is).
/// With `LOCALAGENT_FLUX2_OUTPUT` naming a folder, the tests also write there the picture
/// (`port.png`) and every stage of it (`port.safetensors`,
/// `port-reference-epsilon.safetensors`), for that script to set beside the reference's
/// whole; docs/spec/inference.md has the result.
enum Flux2ModelFixture {
    static let isEnabled = ProcessInfo.processInfo.environment["LOCALAGENT_FLUX2_TESTS"] == "1"

    /// The snapshot in the Hugging Face cache, when all of it is there.
    static let snapshot: URL? = {
        let folder = ModelTests.hubFolder.appending(
            path: "models--" + Flux2KleinCheckpoint.repositoryID.replacingOccurrences(of: "/", with: "--")
        )
        guard let ref = try? String(contentsOf: folder.appending(path: "refs/main"), encoding: .utf8) else {
            return nil
        }
        let snapshot = folder.appending(path: "snapshots/\(ref.trimmingCharacters(in: .whitespacesAndNewlines))")
        return Flux2KleinCheckpoint.missingFiles(in: snapshot).isEmpty ? snapshot : nil
    }()

    static let output = ProcessInfo.processInfo.environment["LOCALAGENT_FLUX2_OUTPUT"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }

    /// The image the reference's numbers are for.
    static let request = ImageGenerationRequest(
        prompt: "A red fox sitting in fresh snow at sunrise, soft golden light, shallow depth of field",
        width: 1024,
        height: 1024,
        steps: Flux2KleinCheckpoint.standardSteps,
        seed: 42
    )

    static func expected() throws -> [String: MLXArray] {
        ModelTests.locateMetalLibrary()
        let url = try #require(
            Bundle.module.url(
                forResource: "expected",
                withExtension: "safetensors",
                subdirectory: "Fixtures/Flux2Klein/released"
            )
        )
        return try loadArrays(url: url)
    }

    /// How far two pictures are apart: the peak signal-to-noise ratio in decibels, and the
    /// mean difference of a colour value in levels of 255.
    static func distance(_ a: [UInt8], _ b: [UInt8]) -> (psnr: Double, mean: Double) {
        let differences = zip(a, b).map { Double(abs(Int($0) - Int($1))) }
        let squares = differences.reduce(0) { $0 + $1 * $1 } / Double(differences.count)
        let mean = differences.reduce(0, +) / Double(differences.count)
        return (squares == 0 ? .infinity : 10 * log10(255 * 255 / squares), mean)
    }

    /// The middle 256 by 256 pixels of a 1024 by 1024 picture, which is what the fixture
    /// keeps of the reference's.
    static func crop(_ pixels: GeneratedPixels) -> [UInt8] {
        let (side, top, left) = (256, (pixels.height - 256) / 2, (pixels.width - 256) / 2)
        var crop: [UInt8] = []
        crop.reserveCapacity(side * side * 3)
        for row in top..<top + side {
            let start = (row * pixels.width + left) * 3
            crop += pixels.rgb[start..<start + side * 3]
        }
        return crop
    }

    // MARK: Starting from a picture

    /// The image started from a picture that the reference's numbers are for
    /// (`make_released_reference.py --edit`).
    static let editPrompt = "Turn this drawing into a photograph of a red wooden cabin in a snowy meadow at sunset"

    /// The picture the edit starts from, 1024 by 1024 pixels, row by row from the top: a sky,
    /// a sun, a field, a house and a tree, drawn with whole numbers exactly as the script's
    /// `edit_picture` draws them, so that no picture has to be kept.
    static func editPicture() -> GeneratedPixels {
        let size = 1024
        var rgb = Data(count: size * size * 3)
        func square(_ value: Int) -> Int { value * value }
        for y in 0..<size {
            for x in 0..<size {
                var colour =
                    y < 600
                    ? (40 + y * 80 / 600, 90 + y * 100 / 600, 200 - y * 60 / 600)
                    : (70 + (y - 600) * 40 / 424, 140 - (y - 600) * 50 / 424, 60)
                // In the script's order: a later shape covers an earlier one.
                if square(x - 760) + square(y - 220) < square(90) { colour = (250, 200, 60) }
                if x >= 220 && x < 520 && y >= 430 && y < 700 { colour = (180, 60, 50) }
                if y >= 300 + abs(x - 370) * 130 / 170 && y < 430 { colour = (90, 50, 40) }
                if x >= 340 && x < 400 && y >= 590 && y < 700 { colour = (70, 40, 30) }
                if x >= 250 && x < 310 && y >= 480 && y < 540 { colour = (230, 230, 150) }
                if x >= 700 && x < 730 && y >= 520 && y < 700 { colour = (100, 70, 40) }
                if square(x - 715) + square(y - 480) < square(80) { colour = (40, 110, 50) }
                let pixel = (y * size + x) * 3
                rgb[pixel] = UInt8(colour.0)
                rgb[pixel + 1] = UInt8(colour.1)
                rgb[pixel + 2] = UInt8(colour.2)
            }
        }
        return GeneratedPixels(width: size, height: size, rgb: rgb)
    }

    static func pngData(_ pixels: GeneratedPixels) throws -> Data {
        let file = FileManager.default.temporaryDirectory.appending(path: "flux2-edit-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try writePNG(pixels, to: file)
        return try Data(contentsOf: file)
    }

    static func editRequest() throws -> ImageGenerationRequest {
        ImageGenerationRequest(
            prompt: editPrompt,
            width: 1024,
            height: 1024,
            steps: Flux2KleinCheckpoint.standardSteps,
            seed: 42,
            references: [try pngData(editPicture())]
        )
    }

    static func expectedEdit() throws -> [String: MLXArray] {
        ModelTests.locateMetalLibrary()
        let url = try #require(
            Bundle.module.url(
                forResource: "expected_edit",
                withExtension: "safetensors",
                subdirectory: "Fixtures/Flux2Klein/released"
            )
        )
        return try loadArrays(url: url)
    }

    static func writePNG(_ pixels: GeneratedPixels, to url: URL) throws {
        let provider = try #require(CGDataProvider(data: pixels.rgb as CFData))
        let image = try #require(
            CGImage(
                width: pixels.width,
                height: pixels.height,
                bitsPerComponent: 8,
                bitsPerPixel: 24,
                bytesPerRow: pixels.width * 3,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }
}

@Suite(.enabled(if: Flux2ModelFixture.isEnabled && Flux2ModelFixture.snapshot != nil), .serialized)
struct Flux2ModelTests {
    /// When each stage of a generation was reported.
    final class Timeline: Sendable {
        private let events = Mutex<[(stage: ImageGenerationProgress, time: ContinuousClock.Instant)]>([])
        private let loads = Mutex<Int>(0)

        var stages: [(stage: ImageGenerationProgress, time: ContinuousClock.Instant)] { events.withLock { $0 } }
        var loadReports: Int { loads.withLock { $0 } }

        func record(_ stage: ImageGenerationProgress) {
            events.withLock { $0.append((stage, ContinuousClock.now)) }
        }

        func recordLoad() { loads.withLock { $0 += 1 } }
        func clear() { events.withLock { $0 = [] } }
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// The released tokenizer, loaded from the snapshot's files as the engine loads it,
    /// makes the reference tokenizer's tokens of five prompts (`prompts.json`): plain, with
    /// a line break and quotes, empty, in Japanese with an emoji, and far over 512 tokens.
    /// No weights are read.
    @Test func theReleasedTokenizerMakesTheReferencesTokens() async throws {
        let directory = try #require(Flux2ModelFixture.snapshot).appending(path: "tokenizer")
        let tokenizer = try await LocalTokenizerLoader().load(from: directory)
        let padToken = try #require(
            Flux2Prompt.paddingToken(
                tokenizerConfigJSON: try Data(contentsOf: directory.appending(path: "tokenizer_config.json"))
            )
        )
        let padding = try #require(tokenizer.convertTokenToId(padToken))
        let fixture = try Flux2PromptTests.fixture()
        for reference in fixture.cases {
            #expect(padding == reference.releasedPadID)
            let ids = tokenizer.encode(text: Flux2Prompt.formatted(reference.prompt), addSpecialTokens: true)
            let tokens = Flux2Prompt.padded(ids, to: fixture.maxLength, padding: padding)
            let real = reference.releasedIDs.count
            #expect(Array(tokens.ids.prefix(real)) == reference.releasedIDs.map(Int32.init))
            #expect(tokens.isReal == (0..<fixture.maxLength).map { $0 < real })
        }
    }

    /// Loads the snapshot, makes the image twice, cancels a third, and says how long it all
    /// took and how much memory. The numbers are printed for docs/spec/inference.md; none of
    /// them is the prompt.
    @Test func makesAnImageWithTheReleasedWeights() async throws {
        ModelTests.locateMetalLibrary()
        let snapshot = try #require(Flux2ModelFixture.snapshot)
        let request = Flux2ModelFixture.request
        let clock = ContinuousClock()
        let timeline = Timeline()
        let engine = MLXImageEngine()

        let weights = try #require(Flux2KleinCheckpoint.loadedBytes(in: snapshot))
        // 6.23 GB of the text encoder's 8.05, the transformer's 7.75 and the decoder's 0.10.
        #expect(weights > 14_000_000_000 && weights < 14_200_000_000, "\(weights)")

        let before = MLX.Memory.activeMemory
        var started = clock.now
        try await engine.load(snapshot) { _ in timeline.recordLoad() }
        let loadTime = Self.seconds(clock.now - started)
        let loaded = MLX.Memory.activeMemory - before
        #expect(abs(Double(loaded) - Double(weights)) < 0.01 * Double(weights), "\(loaded) \(weights)")
        let loadReports = timeline.loadReports
        #expect(loadReports > 10)

        // The first image.
        await engine.resetPeakMemory()
        started = clock.now
        let first = try await engine.generate(request) { timeline.record($0) }
        let firstTime = Self.seconds(clock.now - started)
        let finished = clock.now
        let peak = try #require(await engine.peakMemoryBytes())
        #expect(first.width == 1024 && first.height == 1024 && first.rgb.count == 1024 * 1024 * 3)
        let stages = timeline.stages
        #expect(
            stages.map(\.stage) == [.encodingPrompt] + (1...4).map { .denoising(step: $0, of: 4) } + [.decoding]
        )
        let times = stages.map(\.time) + [finished]
        let durations = zip(times, times.dropFirst()).map { Self.seconds($1 - $0) }

        // A second, from the weights already loaded: nothing is read again, and the same
        // request makes the same picture.
        started = clock.now
        let second = try await engine.generate(request) { _ in }
        let secondTime = Self.seconds(clock.now - started)
        #expect(second == first)
        #expect(timeline.loadReports == loadReports)

        // The picture is the reference's, as nearly as the reference's own is when it is
        // made another way: see `theStagesAreTheReferences`.
        let expected = try Flux2ModelFixture.expected()
        let crop = Flux2ModelFixture.crop(first)
        let fromReference = Flux2ModelFixture.distance(crop, try #require(expected["image_crop"]).asArray(UInt8.self))
        let fromDirect = Flux2ModelFixture.distance(
            crop,
            try #require(expected["direct.image_crop"]).asArray(UInt8.self)
        )
        #expect(fromReference.psnr > 28, "\(fromReference)")
        #expect(fromDirect.psnr > 28, "\(fromDirect)")
        // It is a picture: not one flat colour.
        #expect(Set(first.rgb.prefix(300_000)).count > 100)

        // Cancelled as its second step begins, a generation stops there.
        timeline.clear()
        let cancelled = Task {
            try await engine.generate(request) { stage in
                timeline.record(stage)
                if stage == .denoising(step: 2, of: 4) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(timeline.stages.map(\.stage).last == .denoising(step: 2, of: 4))

        // And the engine goes on: another size, another seed.
        var other = request
        other.width = 768
        other.height = 512
        other.seed = 7
        let wide = try await engine.generate(other) { _ in }
        #expect(wide.rgb.count == 768 * 512 * 3)
        #expect(Set(wide.rgb.prefix(300_000)).count > 100)

        if let output = Flux2ModelFixture.output {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try Flux2ModelFixture.writePNG(first, to: output.appending(path: "port.png"))
            try Flux2ModelFixture.writePNG(wide, to: output.appending(path: "port-768x512.png"))
        }

        await engine.unload()
        #expect(MLX.Memory.activeMemory - before < 100_000_000)

        func gigabytes(_ bytes: Int64) -> String { String(format: "%.2f GB", Double(bytes) / 1e9) }
        print(
            """
            FLUX.2 klein, 1024 by 1024 in 4 steps:
              weights loaded      \(gigabytes(weights)) (active memory after loading: \(gigabytes(Int64(loaded))))
              load                \(String(format: "%.1f", loadTime)) s
              first image         \(String(format: "%.1f", firstTime)) s
              second image        \(String(format: "%.1f", secondTime)) s
              prompt, steps, decoding   \(durations.map { String(format: "%.2f", $0) }.joined(separator: ", ")) s
              peak memory         \(gigabytes(peak))
              picture against the reference's (middle 256 by 256): \
            \(String(format: "%.1f dB, %.2f levels", fromReference.psnr, fromReference.mean)); \
            against the reference called directly with the checkpoint's epsilon: \
            \(String(format: "%.1f dB, %.2f levels", fromDirect.psnr, fromDirect.mean))
            """
        )
    }

    /// How far a stage is from the reference's, over the numbers the fixture keeps.
    struct Distance: CustomStringConvertible {
        var largest: Float
        /// The size of the difference as a share of the size of the reference's numbers.
        var relative: Float
        /// The share of the numbers that differ at all.
        var share: Float

        init(_ actual: MLXArray, _ reference: MLXArray) {
            let difference = (actual.asType(.float32) - reference.asType(.float32)).reshaped(-1)
            largest = abs(difference).max().item(Float.self)
            relative =
                MLX.sqrt((difference * difference).sum() / (reference * reference).sum()).item(Float.self)
            share = (abs(difference) .> 0).asType(.float32).mean().item(Float.self)
        }

        var description: String {
            String(format: "largest %.6f, relative %.6f, differing %.2f%%", largest, relative, share * 100)
        }
    }

    /// A way of running the model that the reference was run in too.
    enum Run: String, CaseIterable, CustomTestStringConvertible {
        /// As the app runs it: bfloat16, the checkpoint's epsilon. Set beside mflux with
        /// its transformer called directly and that epsilon.
        case app
        /// With mflux's own epsilon, beside mflux as it runs on this Mac.
        case referenceEpsilon
        /// With mflux's epsilon and every activation in 32-bit floats, beside mflux run so.
        case float32

        var testDescription: String { rawValue }

        var settings: Flux2KleinSettings {
            var settings = Flux2KleinSettings.released
            if self != .app { settings.queryKeyNormEpsilon = 1e-5 }
            return settings
        }

        /// What the model computes in.
        var precision: DType { self == .float32 ? .float32 : .bfloat16 }

        /// Where the fixture keeps the reference run this way.
        var prefix: String {
            switch self {
            case .app: "direct."
            case .referenceEpsilon: ""
            case .float32: "float32."
            }
        }

        /// The reference's whole stages, in `LOCALAGENT_FLUX2_OUTPUT`, and the port's.
        var files: (reference: String, port: String) {
            switch self {
            case .app: ("direct-checkpoint-epsilon", "port")
            case .referenceEpsilon: ("direct", "port-reference-epsilon")
            case .float32: ("float32", "port-float32")
            }
        }

        var name: String {
            switch self {
            case .app: "as the app runs it, against mflux called directly with the checkpoint's epsilon"
            case .referenceEpsilon: "with mflux's epsilon, against mflux as it runs here"
            case .float32: "in 32-bit floats with mflux's epsilon, against mflux in 32-bit floats"
            }
        }
    }

    /// Every stage of the image against the reference's: the tokens, the prompt's
    /// features, the noise, each step's velocity and latents, and the picture.
    ///
    /// **In 32-bit floats** (the weights are the bfloat16 numbers they are; everything
    /// computed from them is 32 bits wide) the port is the reference: the first velocity
    /// differs by a ten-thousandth of its size, the final latents by four, and the pictures
    /// are 71 dB apart, 1 colour value in 200 differing at all. This is where a wrong term
    /// would show.
    ///
    /// **In bfloat16**, as the model is released and run, there is no one set of numbers
    /// to reach. A rounding that falls the other way in one multiplication is spread by
    /// the layers after it (the transformer's residual stream reaches 65,000, where
    /// bfloat16 counts in steps of 512), so mflux differs from itself by 1.8% at the first
    /// velocity and 5% at the final latents between calling its transformer through
    /// `mx.compile` (as it does on this Mac) and directly (as it does on an M1), and by 11%
    /// and 24% between bfloat16 and 32-bit activations (`released/yardstick.json`). The
    /// port's operations are mflux's, and its numbers are mflux's to the last bit up to
    /// the first large matrix product, which the Swift build of MLX rounds differently
    /// from the Python build in one number in two thousand (docs/spec/inference.md). From
    /// there it is 3% from mflux at the first velocity and 6 to 8% at the final latents:
    /// about where mflux's own ways of running are from each other, and far inside what
    /// bfloat16 itself costs. What is checked here is every 61st number of each stage and
    /// the middle of the picture; the script compares them whole.
    @Test(arguments: Run.allCases)
    func theStagesAreTheReferences(_ run: Run) async throws {
        ModelTests.locateMetalLibrary()
        let snapshot = try #require(Flux2ModelFixture.snapshot)
        let expected = try Flux2ModelFixture.expected()
        let request = Flux2ModelFixture.request
        let model = try await Flux2KleinModel.load(from: snapshot, settings: run.settings, progress: { _ in })
        defer { MLX.Memory.clearCache() }

        var stages: [String: MLXArray] = [:]
        var distances: [String: Distance] = [:]
        func record(_ name: String, _ stage: MLXArray) throws {
            stages[name] = stage.asType(.float32)
            // Every 61st number, which is what the fixture keeps.
            let kept = stage.asType(.float32).reshaped(-1)[.stride(by: 61)]
            distances[name] = Distance(kept, try #require(expected[run.prefix + name]))
        }

        let geometry = try Flux2Geometry(of: request)
        let tokens = model.tokens(for: request.prompt)
        #expect(tokens.ids == (try #require(expected["input_ids"])).asArray(Int32.self))
        #expect(tokens.isReal == (try #require(expected["attention_mask"])).asArray(Int32.self).map { $0 == 1 })

        let text = model.encode(tokens, precision: run.precision)
        eval(text)
        #expect(text.dtype == run.precision)
        stages["prompt_embeds"] = text.asType(.float32)
        distances["prompt_embeds"] = Distance(
            text[0].take(try #require(expected["rows"]), axis: 0),
            try #require(expected[run.prefix + "prompt_embeds_rows"])
        )

        let steps = try #require(request.steps)
        let schedule = model.schedule(steps: steps, geometry: geometry)
        #expect(schedule.sigmas == (try #require(expected["sigmas"])).asArray(Float.self))
        #expect(schedule.timesteps == (try #require(expected["timesteps"])).asArray(Float.self))

        var latents = model.noise(seed: request.seed, geometry: geometry, precision: run.precision)
        try record("noise", latents)
        for step in 0..<steps {
            let velocity = model.velocity(
                latents: latents,
                text: text,
                schedule: schedule,
                step: step,
                geometry: geometry
            )
            latents = model.advanced(latents, along: velocity, schedule: schedule, step: step)
            eval(latents)
            #expect(latents.dtype == run.precision)
            try record("velocity_\(step)", velocity)
            try record("latents_\(step)", latents)
        }
        let decoded = model.decode(latents, geometry: geometry)
        let pixels = model.pixels(decoded, geometry: geometry)
        let picture = Flux2ModelFixture.distance(
            Flux2ModelFixture.crop(pixels),
            try #require(expected[run.prefix + "image_crop"]).asArray(UInt8.self)
        )

        print("FLUX.2 klein stages, \(run.name):")
        for stage in distances.keys.sorted() { print("  \(stage): \(try #require(distances[stage]))") }
        print(String(format: "  picture (middle 256 by 256): %.1f dB, %.2f levels", picture.psnr, picture.mean))

        let features = try #require(distances["prompt_embeds"])
        let noise = try #require(distances["noise"])
        let first = try #require(distances["velocity_0"])
        let last = try #require(distances["latents_3"])
        switch run {
        case .float32:
            // The arithmetic, with little rounding in the way. Measured: 0.0001, 0.0003 and
            // 68 dB over the middle of the picture.
            #expect(noise.largest < 1e-6, "\(noise)")
            #expect(features.relative < 1e-4, "\(features)")
            #expect(first.relative < 0.001, "\(first)")
            #expect(last.relative < 0.005, "\(last)")
            #expect(picture.psnr > 55, "\(picture)")
        case .app, .referenceEpsilon:
            // The noise is the reference's exactly, and so are the prompt's features at
            // the tokens the fixture keeps (over all 512, 3 numbers in 100 differ).
            #expect(noise.largest == 0, "\(noise)")
            #expect(features.relative < 0.005, "\(features)")
            // The rest is as far as bfloat16's rounding takes it. Measured: 3.2% and 6.5%
            // as the app runs it, 3.4% and 8.6% with mflux's epsilon against mflux through
            // `mx.compile`; mflux against itself is 1.8% and 5 to 7%, and 11% and 24%
            // between its two precisions.
            #expect(first.relative < 0.06, "\(first)")
            #expect(last.relative < 0.15, "\(last)")
            #expect(picture.psnr > 26, "\(picture)")
        }

        if let output = Flux2ModelFixture.output {
            // Everything, for `make_released_reference.py --compare`.
            stages["input_ids"] = MLXArray(tokens.ids, [1, tokens.ids.count])
            stages["decoded"] = decoded.asType(.float32).transposed(0, 3, 1, 2)
            stages["image"] = MLXArray(Array(pixels.rgb), [pixels.height, pixels.width, 3])
            // The transformer and the decoder alone, on the inputs of the reference that
            // computes as this run does, so that a difference shows where it starts.
            let reference = output.appending(path: "\(run.files.reference).safetensors")
            if FileManager.default.fileExists(atPath: reference.path) {
                let theirs = try loadArrays(url: reference)
                stages["velocity_alone"] = model.velocity(
                    latents: try #require(theirs["noise"]).asType(run.precision),
                    text: try #require(theirs["prompt_embeds"]).asType(run.precision),
                    schedule: schedule,
                    step: 0,
                    geometry: geometry
                ).asType(.float32)
                let theirLatents = try #require(theirs["latents_3"]).asType(run.precision)
                stages["decoded_alone"] = model.decode(theirLatents, geometry: geometry)
                    .asType(.float32).transposed(0, 3, 1, 2)
                stages["alone_inputs"] = MLXArray(Array(run.files.reference.utf8))
            }
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try save(arrays: stages, url: output.appending(path: "\(run.files.port).safetensors"))
            if run == .float32 {
                try Flux2ModelFixture.writePNG(pixels, to: output.appending(path: "port-float32.png"))
            }
        }
    }

    // MARK: Starting from a picture

    /// Loads the snapshot and makes the image started from a picture: 1024 by 1024 in 4 steps
    /// from a picture of a megapixel, as the app makes one. Says how long each stage took and
    /// how much memory it needed, and holds the picture to the reference's.
    @Test func makesAnEditWithTheReleasedWeights() async throws {
        ModelTests.locateMetalLibrary()
        let snapshot = try #require(Flux2ModelFixture.snapshot)
        let request = try Flux2ModelFixture.editRequest()
        let clock = ContinuousClock()
        let timeline = Timeline()
        let engine = MLXImageEngine()

        let weights = try #require(Flux2KleinCheckpoint.loadedBytes(in: snapshot))
        // The text encoder's 6.23 GB of 8.05, the transformer's 7.75 and the autoencoder's 0.17.
        #expect(weights > 14_100_000_000 && weights < 14_200_000_000, "\(weights)")
        try await engine.load(snapshot) { _ in }

        await engine.resetPeakMemory()
        var started = clock.now
        let edit = try await engine.generate(request) { timeline.record($0) }
        let editTime = Self.seconds(clock.now - started)
        let finished = clock.now
        let peak = try #require(await engine.peakMemoryBytes())
        #expect(edit.width == 1024 && edit.height == 1024)
        let stages = timeline.stages
        #expect(
            stages.map(\.stage)
                == [.encodingPrompt, .encodingImages] + (1...4).map { .denoising(step: $0, of: 4) } + [.decoding]
        )
        let times = stages.map(\.time) + [finished]
        let durations = zip(times, times.dropFirst()).map { Self.seconds($1 - $0) }

        // Again, from the weights already loaded: the same picture.
        started = clock.now
        let again = try await engine.generate(request) { _ in }
        let againTime = Self.seconds(clock.now - started)
        #expect(again == edit)

        // The picture is the reference's, as nearly as the reference's own is when it is
        // made another way: see `theEditStagesAreTheReferences`.
        let expected = try Flux2ModelFixture.expectedEdit()
        let crop = Flux2ModelFixture.crop(edit)
        let fromReference = Flux2ModelFixture.distance(crop, try #require(expected["image_crop"]).asArray(UInt8.self))
        let fromDirect = Flux2ModelFixture.distance(
            crop,
            try #require(expected["direct.image_crop"]).asArray(UInt8.self)
        )
        #expect(fromReference.psnr > 28, "\(fromReference)")
        #expect(fromDirect.psnr > 28, "\(fromDirect)")
        // The prompt without the picture makes another picture.
        var alone = request
        alone.references = []
        let unedited = try await engine.generate(alone) { _ in }
        #expect(Flux2ModelFixture.distance(Array(edit.rgb), Array(unedited.rgb)).psnr < 20)

        if let output = Flux2ModelFixture.output {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try Flux2ModelFixture.writePNG(edit, to: output.appending(path: "port-edit.png"))
            try Flux2ModelFixture.writePNG(
                Flux2ModelFixture.editPicture(),
                to: output.appending(path: "port-edit-picture.png")
            )
        }
        await engine.unload()

        func gigabytes(_ bytes: Int64) -> String { String(format: "%.2f GB", Double(bytes) / 1e9) }
        print(
            """
            FLUX.2 klein, 1024 by 1024 in 4 steps from a picture of 1024 by 1024:
              weights loaded      \(gigabytes(weights))
              edit                \(String(format: "%.1f", editTime)) s
              again               \(String(format: "%.1f", againTime)) s
              prompt, picture, steps, decoding   \(durations.map { String(format: "%.2f", $0) }.joined(separator: ", ")) s
              peak memory         \(gigabytes(peak))
              picture against the reference's (middle 256 by 256): \
            \(String(format: "%.1f dB, %.2f levels", fromReference.psnr, fromReference.mean)); \
            against the reference called directly with the checkpoint's epsilon: \
            \(String(format: "%.1f dB, %.2f levels", fromDirect.psnr, fromDirect.mean))
            """
        )
    }

    /// Every stage of the image started from a picture against the reference's: the
    /// picture as the encoder is given it, the tokens it becomes, the prompt's features, the
    /// noise, each step's velocity and latents, and the picture made. See
    /// `theStagesAreTheReferences` for the yardstick.
    @Test(arguments: Run.allCases)
    func theEditStagesAreTheReferences(_ run: Run) async throws {
        ModelTests.locateMetalLibrary()
        let snapshot = try #require(Flux2ModelFixture.snapshot)
        let expected = try Flux2ModelFixture.expectedEdit()
        let request = try Flux2ModelFixture.editRequest()
        let model = try await Flux2KleinModel.load(from: snapshot, settings: run.settings, progress: { _ in })
        defer { MLX.Memory.clearCache() }

        var stages: [String: MLXArray] = [:]
        var distances: [String: Distance] = [:]
        func record(_ name: String, _ stage: MLXArray) throws {
            stages[name] = stage.asType(.float32)
            let kept = stage.asType(.float32).reshaped(-1)[.stride(by: 61)]
            distances[name] = Distance(kept, try #require(expected[run.prefix + name]))
        }

        // The picture as the encoder is given it: the reference's numbers, every one.
        let pictures = try request.references.map(Flux2ReferenceImage.init(data:))
        let given = MLXArray(pictures[0].values, [1, 1024, 1024, 3]).transposed(0, 3, 1, 2).reshaped(-1)
        #expect(
            given[.stride(by: 61)].asArray(Float.self) == (try #require(expected["picture"])).asArray(Float.self)
        )

        let geometry = try Flux2Geometry(of: request)
        let tokens = model.tokens(for: request.prompt)
        #expect(tokens.ids == (try #require(expected["input_ids"])).asArray(Int32.self))
        let text = model.encode(tokens, precision: run.precision)
        eval(text)
        stages["prompt_embeds"] = text.asType(.float32)
        distances["prompt_embeds"] = Distance(
            text[0].take(try #require(expected["rows"]), axis: 0),
            try #require(expected[run.prefix + "prompt_embeds_rows"])
        )

        let references = try model.referenceTokens(pictures, precision: run.precision)
        eval(references.tokens)
        #expect(references.tokens.dtype == run.precision)
        #expect(references.positions == geometry.positions(time: 10))
        try record("reference_tokens", references.tokens)

        let steps = try #require(request.steps)
        let schedule = model.schedule(steps: steps, geometry: geometry)
        var latents = model.noise(seed: request.seed, geometry: geometry, precision: run.precision)
        try record("noise", latents)
        for step in 0..<steps {
            let velocity = model.velocity(
                latents: latents,
                text: text,
                references: references,
                schedule: schedule,
                step: step,
                geometry: geometry
            )
            latents = model.advanced(latents, along: velocity, schedule: schedule, step: step)
            eval(latents)
            try record("velocity_\(step)", velocity)
            try record("latents_\(step)", latents)
        }
        let decoded = model.decode(latents, geometry: geometry)
        let pixels = model.pixels(decoded, geometry: geometry)
        let picture = Flux2ModelFixture.distance(
            Flux2ModelFixture.crop(pixels),
            try #require(expected[run.prefix + "image_crop"]).asArray(UInt8.self)
        )

        print("FLUX.2 klein edit stages, \(run.name):")
        for stage in distances.keys.sorted() { print("  \(stage): \(try #require(distances[stage]))") }
        print(String(format: "  picture (middle 256 by 256): %.1f dB, %.2f levels", picture.psnr, picture.mean))

        let reference = try #require(distances["reference_tokens"])
        let noise = try #require(distances["noise"])
        let first = try #require(distances["velocity_0"])
        let last = try #require(distances["latents_3"])
        switch run {
        case .float32:
            #expect(noise.largest < 1e-6, "\(noise)")
            #expect(reference.relative < 1e-4, "\(reference)")
            #expect(first.relative < 0.001, "\(first)")
            #expect(last.relative < 0.005, "\(last)")
            #expect(picture.psnr > 55, "\(picture)")
        case .app, .referenceEpsilon:
            #expect(noise.largest == 0, "\(noise)")
            #expect(reference.relative < 0.01, "\(reference)")
            #expect(first.relative < 0.06, "\(first)")
            #expect(last.relative < 0.15, "\(last)")
            #expect(picture.psnr > 26, "\(picture)")
        }

        if let output = Flux2ModelFixture.output {
            // Everything, for `make_released_reference.py --edit --compare`.
            stages["input_ids"] = MLXArray(tokens.ids, [1, tokens.ids.count])
            stages["decoded"] = decoded.asType(.float32).transposed(0, 3, 1, 2)
            stages["image"] = MLXArray(Array(pixels.rgb), [pixels.height, pixels.width, 3])
            // The transformer and the decoder alone, on the inputs of the reference that
            // computes as this run does, so that a difference shows where it starts.
            let file = "edit-\(run.files.reference)"
            let reference = output.appending(path: "\(file).safetensors")
            if FileManager.default.fileExists(atPath: reference.path) {
                let theirs = try loadArrays(url: reference)
                let theirReferences = Flux2References(
                    tokens: try #require(theirs["reference_tokens"]).asType(run.precision),
                    positions: references.positions
                )
                stages["velocity_alone"] = model.velocity(
                    latents: try #require(theirs["noise"]).asType(run.precision),
                    text: try #require(theirs["prompt_embeds"]).asType(run.precision),
                    references: theirReferences,
                    schedule: schedule,
                    step: 0,
                    geometry: geometry
                ).asType(.float32)
                let theirLatents = try #require(theirs["latents_3"]).asType(run.precision)
                stages["decoded_alone"] = model.decode(theirLatents, geometry: geometry)
                    .asType(.float32).transposed(0, 3, 1, 2)
                stages["alone_inputs"] = MLXArray(Array(file.utf8))
            }
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let name = run.files.port.replacingOccurrences(of: "port", with: "port-edit")
            try save(arrays: stages, url: output.appending(path: "\(name).safetensors"))
            if run == .float32 {
                try Flux2ModelFixture.writePNG(pixels, to: output.appending(path: "port-edit-float32.png"))
            }
        }
    }
}
