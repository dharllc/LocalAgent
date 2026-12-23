import Foundation
import Testing

@testable import Inference

/// The arithmetic of the Z-Image pipeline that is not the network's, against diffusers' and
/// the released tokenizer's.
///
/// `Fixtures/ZImage/schedules.json` holds diffusers' sigmas and timesteps for several step
/// counts and shifts, and `prompts.json` what the released checkpoint's own chat template
/// writes for a few prompts and the tokens they make (`make_fixtures.py`).
struct ZImagePipelineMathTests {
    struct Schedules: Decodable {
        struct Case: Decodable {
            var steps: Int
            var shift: Double
            var sigmas: [Float]
            var timesteps: [Float]
        }

        var cases: [Case]
    }

    struct Prompts: Decodable {
        struct Case: Decodable {
            var prompt: String
            var formatted: String
            var releasedIDs: [Int]
            var tinyIDs: [Int]

            private enum CodingKeys: String, CodingKey {
                case prompt, formatted
                case releasedIDs = "released_ids"
                case tinyIDs = "tiny_ids"
            }
        }

        var maxLength: Int
        var cases: [Case]

        private enum CodingKeys: String, CodingKey {
            case cases
            case maxLength = "max_length"
        }
    }

    static func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/ZImage")
        )
        return try JSONDecoder().decode(type, from: try Data(contentsOf: url))
    }

    // MARK: The schedule

    /// The sigmas and timesteps are diffusers' to within two of the last bits of a 32-bit
    /// float: `torch.linspace` rounds a point here and there differently from the arithmetic
    /// it is documented to do, and the shift can double that. For the eight steps the model
    /// is run at they are diffusers' exactly.
    @Test func matchesDiffusersSchedules() throws {
        let cases = try Self.load("schedules", as: Schedules.self).cases
        #expect(cases.count == 7)
        for reference in cases {
            let schedule = ZImageSchedule(steps: reference.steps, shift: reference.shift)
            let name = "\(reference.steps) steps, shift \(reference.shift)"
            #expect(schedule.steps == reference.steps, "\(name)")
            #expect(schedule.sigmas.count == reference.sigmas.count, "\(name)")
            for (ours, theirs) in zip(schedule.sigmas, reference.sigmas) {
                #expect(Flux2SchedulerTests.bitsApart(ours, theirs) <= 2, "\(name): \(ours) \(theirs)")
            }
            for (ours, theirs) in zip(schedule.timesteps, reference.timesteps) {
                #expect(Flux2SchedulerTests.bitsApart(ours, theirs) <= 2, "\(name): \(ours) \(theirs)")
            }
            if reference.steps == 8 && reference.shift == 3 {
                #expect(schedule.sigmas == reference.sigmas && schedule.timesteps == reference.timesteps)
            }
        }
    }

    /// The time the transformer is told is how much of the noise is gone, as the pipeline
    /// computes it; a step moves the latents by the fall in sigma.
    @Test func tellsTheTimeAndTheStep() {
        let schedule = ZImageSchedule(steps: 8, shift: 3)
        #expect(schedule.sigmas.first == 1 && schedule.sigmas.last == 0)
        #expect(schedule.time(0) == 0)
        #expect(schedule.time(7) == (1000 - schedule.timesteps[7]) / 1000)
        #expect(schedule.time(7) > 0.6)
        #expect(schedule.stepSize(0) == schedule.sigmas[1] - 1)
        #expect(schedule.stepSize(7) == -schedule.sigmas[7])
        #expect((0..<8).allSatisfy { schedule.stepSize($0) < 0 })
        // Without a shift the sigmas are spaced evenly; one step goes from all noise to none.
        #expect(ZImageSchedule(steps: 4, shift: 1).sigmas == [1, 0.75, 0.5, 0.25, 0])
        #expect(ZImageSchedule(steps: 1, shift: 3).sigmas == [1, 0])
    }

    // MARK: The prompt

    /// The conversation is written as the released checkpoint's template writes it, with
    /// thinking left on: for a plain prompt, one with a line break, quotes and angle
    /// brackets, one in Japanese with an emoji, and one far longer than the encoder reads.
    @Test func writesTheConversationAsTheReleasedTemplateDoes() throws {
        let fixture = try Self.load("prompts", as: Prompts.self)
        #expect(fixture.cases.count == 4)
        #expect(fixture.maxLength == ZImageSettings.released.maximumTextTokens)
        for reference in fixture.cases {
            #expect(ZImagePrompt.formatted(reference.prompt) == reference.formatted)
        }
        #expect(ZImagePrompt.formatted("a cat") == "<|im_start|>user\na cat<|im_end|>\n<|im_start|>assistant\n")
    }

    /// The fixture model's tokenizer, loaded from its files as the engine loads it, makes
    /// the reference's tokens of every prompt, cut to 512 and never padded.
    @Test func tokenizesAsTheReferenceDoes() async throws {
        let fixture = try Self.load("prompts", as: Prompts.self)
        let directory = try #require(ZImageFixture.directory).appending(path: "tokenizer")
        let tokenizer = try await LocalTokenizerLoader().load(from: directory)
        for reference in fixture.cases {
            let ids = ZImagePrompt.truncated(
                tokenizer.encode(text: ZImagePrompt.formatted(reference.prompt), addSpecialTokens: true),
                to: fixture.maxLength
            )
            #expect(ids.map(Int.init) == reference.tinyIDs, "\(reference.prompt.prefix(20))")
        }
        // The released tokenizer makes the long prompt fill the 512 tokens exactly, the
        // reply's start cut off with the rest.
        let long = try #require(fixture.cases.last)
        #expect(long.releasedIDs.count == 512 && long.tinyIDs.count == 512)
        #expect(ZImagePrompt.truncated([1, 2, 3], to: 2) == [1, 2])
    }

    // MARK: The sequence

    /// A caption of 7 tokens and an image of 3 rows of 4: both padded to 32. The caption
    /// counts from 1 through its padding; the image's tokens come after it, its padding at 0.
    @Test func laysOutAPaddedSequence() {
        let sequence = ZImageSequence(captionTokens: 7, rows: 3, columns: 4)
        #expect(sequence.multiple == 32)
        #expect(sequence.imageTokens == 12)
        #expect(sequence.padding(of: 12) == 20)
        #expect(sequence.paddedCaptionTokens == 32 && sequence.paddedImageTokens == 32)
        let caption = sequence.captionPositions
        #expect(caption.count == 32 * 3)
        #expect(Array(caption.prefix(6)) == [1, 0, 0, 2, 0, 0])
        #expect(Array(caption.suffix(3)) == [32, 0, 0])
        let image = sequence.imagePositions
        #expect(image.count == 32 * 3)
        #expect(Array(image.prefix(6)) == [33, 0, 0, 33, 0, 1])
        #expect(Array(image[(11 * 3)..<(12 * 3)]) == [33, 2, 3])
        #expect(image[(12 * 3)...].allSatisfy { $0 == 0 })
    }

    /// A 1024 by 1024 image is 4,096 tokens and a caption of 32 fills its multiple: neither
    /// is padded.
    @Test func laysOutASequenceWithNoPadding() {
        let sequence = ZImageSequence(captionTokens: 32, rows: 64, columns: 64)
        #expect(sequence.padding(of: 4096) == 0 && sequence.padding(of: 32) == 0)
        #expect(sequence.paddedImageTokens == 4096 && sequence.paddedCaptionTokens == 32)
        #expect(Array(sequence.imagePositions.suffix(3)) == [33, 63, 63])
        #expect(sequence.captionPositions.count == 96)
        // The shapes the tool makes: 1344 by 768 is 84 by 48 tokens, a multiple of 32 too.
        #expect(ZImageSequence(captionTokens: 1, rows: 48, columns: 84).padding(of: 48 * 84) == 0)
    }
}
