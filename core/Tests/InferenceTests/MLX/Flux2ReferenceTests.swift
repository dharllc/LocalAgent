import AppCore
import Foundation
import MLX
import Testing

@testable import Inference

/// The small FLUX.2 [klein] model of the fixtures, loaded as the app loads the released one.
///
/// `Fixtures/Flux2Klein/tiny` is a checkpoint in the published layout with random weights:
/// a transformer of 2 two-stream and 3 one-stream blocks 32 wide, the decoder of the
/// autoencoder with channels 32/32/64/64, a Qwen3 text encoder of 28 layers 16 wide, and a
/// tokenizer of 303 tokens. Beside it are the answers of the reference implementation,
/// mflux, for it (`make_fixtures.py`, which says what each answer is).
struct Flux2Fixture {
    static let directory = Bundle.module.url(
        forResource: "tiny",
        withExtension: nil,
        subdirectory: "Fixtures/Flux2Klein"
    )

    let model: Flux2KleinModel
    let expected: [String: MLXArray]
    let precision: DType

    /// - Parameter precision: 32-bit floats, where rounding leaves little room, or
    ///   bfloat16, which is what the released model computes in.
    init(precision: DType = .float32, settings: Flux2KleinSettings = .released) async throws {
        ModelTests.locateMetalLibrary()
        let directory = try #require(Self.directory)
        self.precision = precision
        model = try await Flux2KleinModel.load(
            from: directory,
            settings: settings,
            precision: precision,
            progress: { _ in }
        )
        expected = try Self.answers(precision: precision)
    }

    /// The reference's answers, computed in 32-bit floats or in bfloat16.
    static func answers(precision: DType) throws -> [String: MLXArray] {
        ModelTests.locateMetalLibrary()
        let name = precision == .float32 ? "expected.safetensors" : "expected_bf16.safetensors"
        return try loadArrays(url: try #require(directory).appending(path: name))
    }

    /// An input of the reference's, in the precision the model computes in.
    func input(_ name: String) throws -> MLXArray {
        try #require(expected[name]).asType(precision)
    }

    /// How far an answer is from the reference's.
    struct Distance {
        /// The largest difference at any element.
        var largest: Float
        /// The mean difference.
        var mean: Float
        /// The share of the elements that differ at all.
        var share: Float
    }

    /// How far `actual` is from the reference's answer of that name.
    func difference(_ actual: MLXArray, from name: String) throws -> Distance {
        let reference = try #require(expected[name])
        try #require(actual.shape == reference.shape, "\(name): \(actual.shape) is not \(reference.shape)")
        let distance = abs(actual.asType(.float32) - reference.asType(.float32))
        return Distance(
            largest: distance.max().item(Float.self),
            mean: distance.mean().item(Float.self),
            share: (distance .> 0).asType(.float32).mean().item(Float.self)
        )
    }

    /// Tokens as the reference's tokenizer made them.
    func tokens(_ ids: String, mask: String?) throws -> Flux2Prompt.Tokens {
        let ids = try #require(expected[ids]).asArray(Int32.self)
        let isReal = try mask.map { try #require(expected[$0]).asArray(Int32.self).map { $0 == 1 } }
        return Flux2Prompt.Tokens(ids: ids, isReal: isReal ?? Array(repeating: true, count: ids.count))
    }

    /// The transformer's answers for the reference's inputs, at each of its timesteps.
    func velocities() throws -> [MLXArray] {
        let text = try input("transformer.text")
        // The grid is 3 rows of 4, not square, and there are 7 text tokens, not the 512
        // the pipeline pads to.
        let geometry = try Flux2Geometry(width: 64, height: 48)
        #expect(geometry.imagePositions == (try #require(expected["transformer.image_ids"])).asArray(Int32.self))
        let textPositions = Flux2Geometry.textPositions(count: text.dim(1))
        #expect(textPositions == (try #require(expected["transformer.text_ids"])).asArray(Int32.self))
        return try #require(expected["transformer.timesteps"]).asArray(Float.self).map { timestep in
            model.transformer(
                latents: try input("transformer.latents"),
                text: text,
                timestep: timestep,
                imagePositions: geometry.imagePositions,
                textPositions: textPositions
            )
        }
    }

    /// The decoder's image for the reference's latents, laid out as the reference's.
    func decoded(stripRows: Int, attentionChunk: Int) throws -> MLXArray {
        model.decoder(
            try input("vae.packed").transposed(0, 2, 3, 1),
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
        var embedding: Distance
        var noise: Distance
        var velocities: [Distance] = []
        var latents: [Distance] = []
        var decoded: Distance
        /// The largest difference of an 8-bit colour value, and the mean.
        var pixels: (worst: Int, mean: Double)
    }

    func run() throws -> Run {
        let request = Self.request
        let geometry = try Flux2Geometry(of: request)
        let tokens = model.tokens(for: request.prompt)
        let text = model.encode(tokens)
        let steps = try #require(request.steps)
        let schedule = model.schedule(steps: steps, geometry: geometry)
        var latents = model.noise(seed: request.seed, geometry: geometry)
        var run = Run(
            tokensMatch: tokens == (try self.tokens("pipeline.input_ids", mask: "pipeline.attention_mask")),
            embedding: try difference(text, from: "pipeline.prompt_embeds"),
            noise: try difference(latents, from: "pipeline.noise"),
            decoded: Distance(largest: 0, mean: 0, share: 0),
            pixels: (0, 0)
        )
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
            run.velocities.append(try difference(velocity, from: "pipeline.velocity_\(step)"))
            run.latents.append(try difference(latents, from: "pipeline.latents_\(step)"))
        }
        let decoded = model.decode(latents, geometry: geometry)
        run.decoded = try difference(decoded.transposed(0, 3, 1, 2), from: "pipeline.decoded")
        let pixels = model.pixels(decoded, geometry: geometry)
        let reference = try #require(expected["pipeline.image"]).asArray(UInt8.self)
        try #require(pixels.rgb.count == reference.count)
        let levels = zip(pixels.rgb, reference).map { abs(Int($0) - Int($1)) }
        run.pixels = (levels.max() ?? 0, Double(levels.reduce(0, +)) / Double(levels.count))
        return run
    }

    // MARK: Starting from pictures

    /// The pictures of `Fixtures/Flux2Klein/references` the edits start from, in order:
    /// `portrait.png` (53 by 71 pixels, read at 48 by 64) and `wide.png` (90 by 40 with
    /// transparency, read at 80 by 32).
    static let editPictures = ["portrait", "wide"]

    /// An image started from the first `count` of `editPictures`, as the reference's
    /// `Flux2KleinEdit.generate_image` made it: `edit.*` for one picture, `edit2.*` for two.
    static func editRequest(pictures count: Int) throws -> ImageGenerationRequest {
        ImageGenerationRequest(
            prompt: "make the circle blue and put a small yellow star beside it",
            width: 64,
            height: 48,
            steps: 3,
            seed: 7,
            references: try editPictures.prefix(count).map { try Data(contentsOf: try Flux2ReferenceFixture.url($0)) }
        )
    }

    /// The encoder's latents for the reference's picture, laid out as the reference's. The
    /// picture is given in 32-bit floats whatever the model computes in, as the reference
    /// gives it.
    func encoded() throws -> MLXArray {
        let picture = try #require(expected["encoder.image"]).asType(.float32).transposed(0, 2, 3, 1)
        return model.encoder(picture, precision: precision).transposed(0, 3, 1, 2)
    }

    /// One image started from pictures, step by step, each step set beside the reference's.
    struct EditRun {
        var tokensMatch: Bool
        var positionsMatch: Bool
        var embedding: Distance
        var noise: Distance
        var references: Distance
        var velocities: [Distance] = []
        var latents: [Distance] = []
        var decoded = Distance(largest: 0, mean: 0, share: 0)
        /// The largest difference of an 8-bit colour value, and the mean.
        var pixels: (worst: Int, mean: Double) = (0, 0)
    }

    func edit(pictures count: Int) throws -> EditRun {
        let request = try Self.editRequest(pictures: count)
        let prefix = count == 1 ? "edit" : "edit\(count)"
        let geometry = try Flux2Geometry(of: request)
        let tokens = model.tokens(for: request.prompt)
        let text = model.encode(tokens)
        let references = try model.referenceTokens(request.references.map(Flux2ReferenceImage.init(data:)))
        let steps = try #require(request.steps)
        let schedule = model.schedule(steps: steps, geometry: geometry)
        var latents = model.noise(seed: request.seed, geometry: geometry)
        let positions = try #require(expected["\(prefix).reference_positions"]).asArray(Int32.self)
        var run = EditRun(
            // The prompt is the same for both edits, and the fixture keeps what is made of it once.
            tokensMatch: tokens == (try self.tokens("edit.input_ids", mask: "edit.attention_mask")),
            positionsMatch: references.positions == positions,
            embedding: try difference(text, from: "edit.prompt_embeds"),
            noise: try difference(latents, from: "\(prefix).noise"),
            references: try difference(references.tokens, from: "\(prefix).reference_tokens")
        )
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
            run.velocities.append(try difference(velocity, from: "\(prefix).velocity_\(step)"))
            run.latents.append(try difference(latents, from: "\(prefix).latents_\(step)"))
        }
        let decoded = model.decode(latents, geometry: geometry)
        run.decoded = try difference(decoded.transposed(0, 3, 1, 2), from: "\(prefix).decoded")
        let pixels = model.pixels(decoded, geometry: geometry)
        let reference = try #require(expected["\(prefix).image"]).asArray(UInt8.self)
        try #require(pixels.rgb.count == reference.count)
        let levels = zip(pixels.rgb, reference).map { abs(Int($0) - Int($1)) }
        run.pixels = (levels.max() ?? 0, Double(levels.reduce(0, +)) / Double(levels.count))
        return run
    }
}

/// The FLUX.2 suites that compute on the GPU, kept to one test at a time between them. The
/// default suite already runs several models' reference tests side by side.
@Suite(.serialized) enum Flux2MLXTests {}

extension Flux2MLXTests {
    /// The FLUX.2 [klein] port against its reference implementation, number for number.
    ///
    /// In 32-bit floats every part agrees with the reference to a few millionths, on numbers
    /// that span about ±4. That is as close as two builds of MLX are to each other: followed
    /// layer by layer, the decoder's numbers are the reference's to the last bit until its
    /// attention layer, whose normalization MLX computes with a kernel that rounds the last bit
    /// of a 32-bit float differently in the Python build the reference ran on and in the Swift
    /// one.
    @Suite struct Flux2ReferenceTests {
        /// The transformer alone, both kinds of block, at three timesteps.
        ///
        /// The fixture also holds mflux's answer with its own epsilon for the normalization of
        /// queries and keys, 1e-5, where the checkpoint, Black Forest Labs' code and diffusers
        /// have 1e-6 (`Flux2KleinSettings.queryKeyNormEpsilon`). The two answers are 1.4e-6
        /// apart, and the port is told apart by them: with the checkpoint's number it is within
        /// 5e-7 of the first and 1.4e-6 from the second, and with mflux's the other way round.
        @Test func theTransformerMatchesTheReference() async throws {
            let fixture = try await Flux2Fixture()
            let velocities = try fixture.velocities()
            for (index, velocity) in velocities.enumerated() {
                let difference = try fixture.difference(velocity, from: "transformer.velocity_\(index)")
                #expect(difference.largest < 1e-4, "timestep \(index): \(difference)")
            }
            // A timestep of 1 or less is a sigma; the third is 0.5, read as 500.
            #expect(try fixture.difference(velocities[2], from: "transformer.velocity_0").largest > 0.01)

            let own = try fixture.difference(velocities[0], from: "transformer.velocity_0").largest
            let other = try fixture.difference(velocities[0], from: "transformer.velocity_reference_epsilon").largest
            #expect(own < other, "\(own) \(other)")

            var settings = Flux2KleinSettings.released
            settings.queryKeyNormEpsilon = 1e-5
            let asReference = try await Flux2Fixture(settings: settings)
            let velocity = try asReference.velocities()[0]
            let swapped = try asReference.difference(velocity, from: "transformer.velocity_reference_epsilon").largest
            #expect(swapped < 1e-4, "\(swapped)")
            #expect(swapped < (try asReference.difference(velocity, from: "transformer.velocity_0").largest))
        }

        /// The decoder alone: in one strip, as a small image is decoded, and in strips of 5
        /// rows with the attention's queries 7 at a time, as a large one is.
        @Test func theDecoderMatchesTheReference() async throws {
            let fixture = try await Flux2Fixture()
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

        /// The text encoder alone: 512 tokens of which 23 are real, as the pipeline feeds it,
        /// and 40 with no padding.
        @Test func theTextEncoderMatchesTheReference() async throws {
            let fixture = try await Flux2Fixture()
            let padded = fixture.model.encode(try fixture.tokens("text.input_ids", mask: "text.attention_mask"))
            #expect(padded.shape == [1, 512, 48])
            #expect(try fixture.difference(padded, from: "text.prompt_embeds").largest < 1e-4)
            let unpadded = fixture.model.encode(try fixture.tokens("text.input_ids_unpadded", mask: nil))
            #expect(try fixture.difference(unpadded, from: "text.prompt_embeds_unpadded").largest < 1e-4)
        }

        /// A seed gives the reference's noise: MLX draws the same random bits in Python and in
        /// Swift. Checked for a small image, for a seed past 32 bits, and for a 1024 by 1024
        /// image (every 997th of its 524,288 numbers).
        ///
        /// In bfloat16, which is what the released model starts from, every number is the
        /// reference's. In 32-bit floats a number in a thousand differs in its last bit (3e-8):
        /// the bits are made into a normal distribution by a kernel that the two builds of MLX
        /// round differently.
        @Test func aSeedGivesTheReferencesNoise() async throws {
            for precision in [DType.float32, .bfloat16] {
                let fixture = try await Flux2Fixture(precision: precision)
                let tolerance: Float = precision == .float32 ? 1e-6 : 0
                let small = try Flux2Geometry(width: 64, height: 48)
                let noise = fixture.model.noise(seed: 7, geometry: small)
                #expect(noise.dtype == precision)
                #expect(try fixture.difference(noise, from: "noise.small_seed7").largest <= tolerance)

                let halves = try #require(fixture.expected["noise.large_seed"]).asArray(UInt32.self)
                let seed = UInt64(halves[0]) << 32 | UInt64(halves[1])
                #expect(seed > UInt64(UInt32.max))
                let large = fixture.model.noise(seed: seed, geometry: small)
                let difference = try fixture.difference(large, from: "noise.small_large_seed")
                #expect(difference.largest <= tolerance && difference.share < 0.01, "\(difference)")
                #expect(try fixture.difference(large, from: "noise.small_seed7").largest > 1)

                let full = fixture.model.noise(seed: 42, geometry: try Flux2Geometry(width: 1024, height: 1024))
                #expect(full.shape == [1, 4096, 128])
                let all = full.asType(.float32).asArray(Float.self)
                let sample = stride(from: 0, to: all.count, by: 997).map { all[$0] }
                let reference = try #require(fixture.expected["noise.full_seed42_every_997th"]).asArray(Float.self)
                #expect(sample.count == reference.count)
                #expect(zip(sample, reference).allSatisfy { abs($0 - $1) <= tolerance })
            }
        }

        /// One image through every part: the reference's own `generate_image`, 64 by 48 pixels
        /// in 3 steps, against the same steps here. The tokens are the same; the prompt's
        /// features, the velocity and the latents of every step and the decoded image agree to
        /// 1.3e-5; and no colour value of the finished picture is more than one level of 255
        /// from the reference's.
        @Test func anImageMatchesTheReferenceStepByStep() async throws {
            let run = try await Flux2Fixture().run()
            #expect(run.tokensMatch)
            #expect(run.noise.largest == 0)
            #expect(run.embedding.largest < 1e-4, "\(run.embedding)")
            #expect(run.velocities.count == 3)
            #expect(run.velocities.allSatisfy { $0.largest < 1e-4 }, "\(run.velocities)")
            #expect(run.latents.allSatisfy { $0.largest < 1e-4 }, "\(run.latents)")
            #expect(run.decoded.largest < 1e-4, "\(run.decoded)")
            #expect(run.pixels.worst <= 1, "\(run.pixels)")
        }

        /// In bfloat16, the released model's precision, with the weights rounded to it as the
        /// loader rounds them. Here the port's arithmetic can be seen to be the reference's
        /// operation for operation: the transformer's answers and the text encoder's are the
        /// reference's to the last bit, at every element. (A step that the reference widens to
        /// 32 bits and this did not, or the other way round, would move most of the numbers by
        /// a bfloat16 rounding or more, as the reference's own answers move by 0.015 and 0.13
        /// between bfloat16 and 32-bit floats.)
        ///
        /// The decoder cannot be that close. Its attention layer's normalization is computed in
        /// 32 bits by an MLX kernel that differs in the last bit between the two builds of MLX
        /// (see the suite), and rounding that to bfloat16 falls the other way for a value or
        /// two; the layers after it spread the difference over the image. The port is then
        /// within 0.09 of the reference at the worst pixel and 0.008 on average, on values that
        /// span about ±2. The reference is that far from itself: decoding in strips of 5 rows
        /// instead of one strip moves its own bfloat16 answer by up to 0.05 and 0.005 on
        /// average, and its bfloat16 answer is 0.13 from its 32-bit one.
        @Test func matchesTheReferenceInTheReleasedPrecision() async throws {
            let fixture = try await Flux2Fixture(precision: .bfloat16)
            for (index, velocity) in try fixture.velocities().enumerated() {
                #expect(velocity.dtype == .bfloat16)
                let difference = try fixture.difference(velocity, from: "transformer.velocity_\(index)")
                #expect(difference.largest <= 0.016 && difference.share <= 0.01, "timestep \(index): \(difference)")
            }
            let text = fixture.model.encode(try fixture.tokens("text.input_ids", mask: "text.attention_mask"))
            #expect(text.dtype == .bfloat16)
            let textDifference = try fixture.difference(text, from: "text.prompt_embeds")
            #expect(textDifference.largest <= 0.016 && textDifference.share <= 0.01, "\(textDifference)")

            for (stripRows, chunk, name) in [(128, 4096, "vae.decoded"), (5, 7, "vae.decoded_strips")] {
                let decoded = try fixture.decoded(stripRows: stripRows, attentionChunk: chunk)
                #expect(decoded.dtype == .bfloat16)
                let difference = try fixture.difference(decoded, from: name)
                #expect(difference.largest < 0.2 && difference.mean < 0.02, "\(name): \(difference)")
            }
        }

        /// One image in bfloat16, against the reference's own `generate_image` in bfloat16.
        ///
        /// The tokens, the noise and the prompt's features are the reference's exactly, and so
        /// are the first step's velocity and latents. From the second step a few numbers in a
        /// hundred differ by one rounding (0.004 to 0.016): the reference runs its transformer
        /// as one compiled graph, which MLX rounds differently in places, and the schedule's
        /// third sigma is one bit of a 32-bit float from the reference's (`Flux2Schedule`). The
        /// decoder then differs as it does alone. The finished pictures are 1.2 levels of 255
        /// apart on average and 11 at the worst value; the reference's bfloat16 picture is 1.4
        /// and 14 from its own 32-bit one.
        /// The encoder alone, on a picture of 64 by 48 pixels: its latents are the reference's
        /// to 2e-6, on values that span about ±1.1.
        @Test func theEncoderMatchesTheReference() async throws {
            let fixture = try await Flux2Fixture()
            let latents = try fixture.encoded()
            #expect(latents.shape == [1, 32, 6, 8])
            let difference = try fixture.difference(latents, from: "encoder.latents")
            #expect(difference.largest < 1e-4, "\(difference)")
        }

        /// The pictures the edits start from, read from their files and encoded: the tokens
        /// are the reference's to 3e-6, and each is where the reference puts it, the first
        /// picture's at time 10 and the second's at 20.
        @Test func thePicturesBecomeTheReferencesTokens() async throws {
            let fixture = try await Flux2Fixture()
            let pictures = try Flux2Fixture.editRequest(pictures: 2).references.map(Flux2ReferenceImage.init(data:))
            let references = try fixture.model.referenceTokens(pictures)
            #expect(references.tokens.shape == [1, 12 + 10, 128])
            let difference = try fixture.difference(references.tokens, from: "reference.tokens")
            #expect(difference.largest < 1e-4, "\(difference)")
            #expect(references.positions == (try #require(fixture.expected["reference.positions"])).asArray(Int32.self))
        }

        /// One image started from one picture and one from two, through every part: the
        /// reference's own `Flux2KleinEdit.generate_image`, 64 by 48 pixels in 3 steps, against
        /// the same steps here. The tokens, the noise and the pictures' positions are the same;
        /// the prompt's features, the pictures' tokens, the velocity and the latents of every
        /// step and the decoded image agree to 1.3e-5; and one colour value of the finished
        /// picture is one level of 255 from the reference's.
        @Test(arguments: [1, 2])
        func anEditMatchesTheReferenceStepByStep(pictures: Int) async throws {
            let run = try await Flux2Fixture().edit(pictures: pictures)
            #expect(run.tokensMatch && run.positionsMatch)
            #expect(run.noise.largest == 0)
            #expect(run.embedding.largest < 1e-4, "\(run.embedding)")
            #expect(run.references.largest < 1e-4, "\(run.references)")
            #expect(run.velocities.count == 3)
            #expect(run.velocities.allSatisfy { $0.largest < 1e-4 }, "\(run.velocities)")
            #expect(run.latents.allSatisfy { $0.largest < 1e-4 }, "\(run.latents)")
            #expect(run.decoded.largest < 1e-4, "\(run.decoded)")
            #expect(run.pixels.worst <= 1, "\(run.pixels)")
        }

        /// The edits in bfloat16, against the reference's own in bfloat16.
        ///
        /// The tokens, the noise and the prompt's features are the reference's exactly. The
        /// encoder is the reference's operation for operation: followed layer by layer, its
        /// numbers are the reference's to the last bit except at its group normalizations,
        /// which MLX computes with the kernel that rounds the last bit of a 32-bit float
        /// differently in the two builds (see the suite) in about half the values. Rounded to
        /// bfloat16, 4 values in 100,000 fall the other way, and the layers after spread that:
        /// the latents are within one bfloat16 rounding of the reference's (0.016 on values
        /// that span ±1.1, 0.003 on average), as far as the reference's own bfloat16 latents
        /// are from its 32-bit ones (0.017 and 0.004). From there the steps move as the
        /// text-to-image steps do (`anImageMatchesTheReferenceInTheReleasedPrecision`), and the
        /// finished pictures are 1.3 levels of 255 apart on average and 13 at the worst value.
        @Test(arguments: [1, 2])
        func anEditMatchesTheReferenceInTheReleasedPrecision(pictures: Int) async throws {
            let fixture = try await Flux2Fixture(precision: .bfloat16)
            let encoded = try fixture.encoded()
            #expect(encoded.dtype == .bfloat16)
            let encoder = try fixture.difference(encoded, from: "encoder.latents")
            #expect(encoder.largest <= 0.04 && encoder.mean < 0.01, "\(encoder)")

            let run = try fixture.edit(pictures: pictures)
            #expect(run.tokensMatch && run.positionsMatch)
            #expect(run.noise.largest == 0 && run.embedding.largest == 0)
            #expect(run.references.largest <= 0.04 && run.references.mean < 0.01, "\(run.references)")
            #expect(run.velocities.allSatisfy { $0.largest <= 0.04 && $0.share <= 0.4 }, "\(run.velocities)")
            #expect(run.latents.allSatisfy { $0.largest <= 0.04 && $0.share <= 0.25 }, "\(run.latents)")
            #expect(run.decoded.largest < 0.2 && run.decoded.mean < 0.02, "\(run.decoded)")
            #expect(run.pixels.worst <= 24 && run.pixels.mean < 2.5, "\(run.pixels)")
        }

        @Test func anImageMatchesTheReferenceInTheReleasedPrecision() async throws {
            let run = try await Flux2Fixture(precision: .bfloat16).run()
            #expect(run.tokensMatch)
            #expect(run.noise.largest == 0)
            #expect(run.embedding.largest <= 0.016 && run.embedding.share <= 0.01, "\(run.embedding)")
            #expect(run.velocities[0].largest <= 0.016 && run.velocities[0].share <= 0.01, "\(run.velocities)")
            #expect(run.velocities.allSatisfy { $0.largest <= 0.04 && $0.share <= 0.25 }, "\(run.velocities)")
            #expect(run.latents.allSatisfy { $0.largest <= 0.04 && $0.share <= 0.25 }, "\(run.latents)")
            #expect(run.decoded.largest < 0.2 && run.decoded.mean < 0.02, "\(run.decoded)")
            #expect(run.pixels.worst <= 24 && run.pixels.mean < 2.5, "\(run.pixels)")
        }
    }
}
