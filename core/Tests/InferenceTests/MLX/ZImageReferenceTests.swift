import AppCore
import Foundation
import MLX
import Testing

@testable import Inference

/// The small Z-Image model of the fixtures, loaded as the app loads the released one.
///
/// `Fixtures/ZImage/tiny` is a checkpoint in the published layout with random weights: a
/// transformer of 2 refiner blocks of each kind and 2 main blocks 48 wide, the decoder of an
/// AutoencoderKL with channels 32/32/64/64, a Qwen3 text encoder of 6 layers 16 wide, and a
/// tokenizer of 303 tokens. Beside it are the answers of the reference implementation, mflux,
/// for it, checked there against diffusers' (`make_fixtures.py`, which says what each answer
/// is).
struct ZImageFixture {
    static let directory = Bundle.module.url(
        forResource: "tiny",
        withExtension: nil,
        subdirectory: "Fixtures/ZImage"
    )

    let model: ZImageModel
    let expected: [String: MLXArray]
    let precision: DType

    /// - Parameter precision: 32-bit floats, where rounding leaves little room, or
    ///   bfloat16, which is what the released model computes in.
    init(precision: DType = .float32) async throws {
        ModelTests.locateMetalLibrary()
        let directory = try #require(Self.directory)
        self.precision = precision
        model = try await ZImageModel.load(from: directory, settings: .released, precision: precision) { _ in }
        let name = precision == .float32 ? "expected.safetensors" : "expected_bf16.safetensors"
        expected = try loadArrays(url: directory.appending(path: name))
    }

    /// An input of the reference's, in the precision the model computes in.
    func input(_ name: String) throws -> MLXArray {
        try #require(expected[name]).asType(precision)
    }

    /// How far `actual` is from the reference's answer of that name.
    func difference(_ actual: MLXArray, from name: String) throws -> Flux2Fixture.Distance {
        let reference = try #require(expected[name])
        try #require(actual.shape == reference.shape, "\(name): \(actual.shape) is not \(reference.shape)")
        let distance = abs(actual.asType(.float32) - reference.asType(.float32))
        return Flux2Fixture.Distance(
            largest: distance.max().item(Float.self),
            mean: distance.mean().item(Float.self),
            share: (distance .> 0).asType(.float32).mean().item(Float.self)
        )
    }

    /// The transformer's answers for one of the reference's inputs (`padded` or `whole`), at
    /// each of its times, as the reference lays them out: `[channels, 1, height, width]`.
    func velocities(_ name: String) throws -> [MLXArray] {
        let image = try input("transformer.\(name).image")
        let latents = image.reshaped(image.dim(0), image.dim(2), image.dim(3))
        let caption = try input("transformer.\(name).caption")
        return try #require(expected["transformer.\(name).times"]).asArray(Float.self).map { time in
            model.transformer(latents: latents, caption: caption, time: time).expandedDimensions(axis: 1)
        }
    }

    /// The decoder's image for the reference's latents, laid out as the reference's.
    func decoded(stripRows: Int, attentionChunk: Int) throws -> MLXArray {
        var settings = model.settings
        settings.decoderStripRows = stripRows
        settings.decoderAttentionChunk = attentionChunk
        let latent = try input("vae.latent")
        let scale = MLXArray(Float(model.latentScale)).asType(precision)
        let shift = MLXArray(Float(model.latentShift)).asType(precision)
        return model.decoder.decode(
            (latent / scale + shift).transposed(0, 2, 3, 1),
            stripRows: stripRows,
            attentionChunk: attentionChunk
        ).transposed(0, 3, 1, 2)
    }

    /// The image the pipeline answers are for.
    static let request = ImageGenerationRequest(
        prompt: "a red circle on a white table, 35mm photo",
        width: 64,
        height: 48,
        steps: 3,
        seed: 7
    )

    /// One image, step by step, each step set beside the reference's.
    struct Run {
        var tokensMatch: Bool
        var embedding: Flux2Fixture.Distance
        var noise: Flux2Fixture.Distance
        var sigmasMatch: Bool
        var velocities: [Flux2Fixture.Distance] = []
        var latents: [Flux2Fixture.Distance] = []
        var decoded = Flux2Fixture.Distance(largest: 0, mean: 0, share: 0)
        /// The largest difference of an 8-bit colour value, and the mean.
        var pixels: (worst: Int, mean: Double) = (0, 0)
    }

    func run() throws -> Run {
        let request = Self.request
        let geometry = try Flux2Geometry(of: request)
        let steps = try #require(request.steps)
        let tokens = model.tokens(for: request.prompt)
        let ids = try #require(expected["pipeline.input_ids"]).asArray(Int32.self)
        let mask = try #require(expected["pipeline.attention_mask"]).asArray(Int32.self)
        let caption = model.encode(tokens)
        let schedule = model.schedule(steps: steps)
        var latents = model.noise(seed: request.seed, geometry: geometry)
        let sigmas = try #require(expected["pipeline.sigmas"]).asArray(Float.self)
        let timesteps = try #require(expected["pipeline.timesteps"]).asArray(Float.self)
        var run = Run(
            tokensMatch: tokens == Array(ids.prefix(Int(mask.reduce(0, +)))),
            embedding: try difference(caption, from: "pipeline.prompt_embeds"),
            noise: try difference(latents.expandedDimensions(axis: 1), from: "pipeline.noise"),
            sigmasMatch: schedule.sigmas == sigmas && schedule.timesteps == timesteps
        )
        for step in 0..<steps {
            let velocity = model.velocity(latents: latents, caption: caption, schedule: schedule, step: step)
            latents = model.advanced(latents, along: velocity, schedule: schedule, step: step)
            eval(latents)
            run.velocities.append(
                try difference(velocity.expandedDimensions(axis: 1), from: "pipeline.velocity_\(step)")
            )
            run.latents.append(try difference(latents.expandedDimensions(axis: 1), from: "pipeline.latents_\(step)"))
        }
        let decoded = model.decode(latents)
        run.decoded = try difference(decoded.transposed(0, 3, 1, 2), from: "pipeline.decoded")
        let pixels = Flux2Pixels.image(decoded, geometry: geometry)
        let reference = try #require(expected["pipeline.image"]).asArray(UInt8.self)
        try #require(pixels.rgb.count == reference.count)
        let levels = zip(pixels.rgb, reference).map { abs(Int($0) - Int($1)) }
        run.pixels = (levels.max() ?? 0, Double(levels.reduce(0, +)) / Double(levels.count))
        return run
    }
}

extension Flux2MLXTests {
    /// The Z-Image port against its reference implementation, number for number.
    ///
    /// The reference is mflux's modules, which the fixture script checks against diffusers'
    /// transformer (to 2e-4 in 32-bit floats), run through the steps of diffusers'
    /// `ZImagePipeline`.
    @Suite struct ZImageReferenceTests {
        /// The transformer alone: a latent image whose tokens and caption are both padded to
        /// 32, and one that needs no padding, each at three times.
        @Test func theTransformerMatchesTheReference() async throws {
            let fixture = try await ZImageFixture()
            for name in ["padded", "whole"] {
                let velocities = try fixture.velocities(name)
                for (index, velocity) in velocities.enumerated() {
                    let difference = try fixture.difference(velocity, from: "transformer.\(name).velocity_\(index)")
                    #expect(difference.largest < 1e-4, "\(name), time \(index): \(difference)")
                }
                // The time matters.
                #expect(try fixture.difference(velocities[2], from: "transformer.\(name).velocity_0").largest > 0.01)
            }
        }

        /// The decoder alone: in one strip, as a small image is decoded, and in strips of 5
        /// rows with the attention's queries 7 at a time, as a large one is.
        @Test func theDecoderMatchesTheReference() async throws {
            let fixture = try await ZImageFixture()
            let whole = try fixture.difference(
                try fixture.decoded(stripRows: 128, attentionChunk: 4096),
                from: "vae.decoded"
            )
            #expect(whole.largest < 1e-4, "\(whole)")
            let strips = try fixture.difference(
                try fixture.decoded(stripRows: 5, attentionChunk: 7),
                from: "vae.decoded_strips"
            )
            #expect(strips.largest < 1e-4, "\(strips)")
        }

        /// The text encoder alone: the second to last hidden state, the one the pipeline reads.
        @Test func theTextEncoderMatchesTheReference() async throws {
            let fixture = try await ZImageFixture()
            let ids = try #require(fixture.expected["text.input_ids"]).asArray(Int32.self)
            let hidden = fixture.model.encode(ids)
            #expect(hidden.shape == [23, 16])
            #expect(try fixture.difference(hidden, from: "text.hidden").largest < 1e-4)
        }

        /// A seed gives the reference's noise, in 32-bit floats, for a small image, a seed
        /// past 32 bits, and a 1024 by 1024 image (every 997th of its 262,144 numbers).
        @Test func aSeedGivesTheReferencesNoise() async throws {
            let fixture = try await ZImageFixture()
            let small = try Flux2Geometry(width: 64, height: 48)
            let noise = fixture.model.noise(seed: 7, geometry: small)
            #expect(noise.dtype == .float32 && noise.shape == [16, 6, 8])
            #expect(
                try fixture.difference(noise.expandedDimensions(axis: 1), from: "noise.small_seed7").largest <= 1e-6
            )

            let halves = try #require(fixture.expected["noise.large_seed"]).asArray(UInt32.self)
            let seed = UInt64(halves[0]) << 32 | UInt64(halves[1])
            let large = fixture.model.noise(seed: seed, geometry: small).expandedDimensions(axis: 1)
            #expect(try fixture.difference(large, from: "noise.small_large_seed").largest <= 1e-6)
            #expect(try fixture.difference(large, from: "noise.small_seed7").largest > 1)

            let full = fixture.model.noise(seed: 42, geometry: try Flux2Geometry(width: 1024, height: 1024))
            #expect(full.shape == [16, 128, 128])
            let all = full.asArray(Float.self)
            let sample = stride(from: 0, to: all.count, by: 997).map { all[$0] }
            let reference = try #require(fixture.expected["noise.full_seed42_every_997th"]).asArray(Float.self)
            #expect(sample.count == reference.count)
            #expect(zip(sample, reference).allSatisfy { abs($0 - $1) <= 1e-6 })
        }

        /// One image through every part, 64 by 48 pixels in 3 steps, against the same steps
        /// of the reference: the same tokens and schedule, and every stage close to its.
        @Test func anImageMatchesTheReferenceStepByStep() async throws {
            let run = try await ZImageFixture().run()
            #expect(run.tokensMatch)
            #expect(run.sigmasMatch)
            #expect(run.noise.largest <= 1e-6)
            #expect(run.embedding.largest < 1e-4, "\(run.embedding)")
            #expect(run.velocities.count == 3)
            #expect(run.velocities.allSatisfy { $0.largest < 1e-4 }, "\(run.velocities)")
            #expect(run.latents.allSatisfy { $0.largest < 1e-4 }, "\(run.latents)")
            #expect(run.decoded.largest < 1e-4, "\(run.decoded)")
            #expect(run.pixels.worst <= 1, "\(run.pixels)")
        }

        /// In bfloat16, the released model's precision, with the weights rounded to it as the
        /// loader rounds them.
        @Test func matchesTheReferenceInTheReleasedPrecision() async throws {
            let fixture = try await ZImageFixture(precision: .bfloat16)
            for name in ["padded", "whole"] {
                for (index, velocity) in try fixture.velocities(name).enumerated() {
                    #expect(velocity.dtype == .bfloat16)
                    let difference = try fixture.difference(velocity, from: "transformer.\(name).velocity_\(index)")
                    #expect(difference.largest <= 0.04 && difference.share <= 0.05, "\(name) \(index): \(difference)")
                }
            }
            let ids = try #require(fixture.expected["text.input_ids"]).asArray(Int32.self)
            let text = fixture.model.encode(ids)
            #expect(text.dtype == .bfloat16)
            let textDifference = try fixture.difference(text, from: "text.hidden")
            #expect(textDifference.largest <= 0.016 && textDifference.share <= 0.01, "\(textDifference)")
            for (stripRows, chunk, name) in [(128, 4096, "vae.decoded"), (5, 7, "vae.decoded_strips")] {
                let decoded = try fixture.decoded(stripRows: stripRows, attentionChunk: chunk)
                #expect(decoded.dtype == .bfloat16)
                let difference = try fixture.difference(decoded, from: name)
                #expect(difference.largest < 0.2 && difference.mean < 0.02, "\(name): \(difference)")
            }
        }

        /// One image in bfloat16 against the reference's steps in bfloat16.
        @Test func anImageMatchesTheReferenceInTheReleasedPrecision() async throws {
            let run = try await ZImageFixture(precision: .bfloat16).run()
            #expect(run.tokensMatch)
            #expect(run.sigmasMatch)
            #expect(run.embedding.largest <= 0.016 && run.embedding.share <= 0.01, "\(run.embedding)")
            #expect(run.velocities.allSatisfy { $0.largest <= 0.06 && $0.share <= 0.25 }, "\(run.velocities)")
            #expect(run.latents.allSatisfy { $0.largest <= 0.06 }, "\(run.latents)")
            #expect(run.decoded.largest < 0.2 && run.decoded.mean < 0.02, "\(run.decoded)")
            #expect(run.pixels.worst <= 24 && run.pixels.mean < 2.5, "\(run.pixels)")
        }
    }
}
