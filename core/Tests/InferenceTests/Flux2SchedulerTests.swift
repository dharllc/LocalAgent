import Foundation
import Testing

@testable import Inference

/// The noise schedule against the reference's, for several sizes and numbers of steps.
///
/// `Fixtures/Flux2Klein/schedules.json` holds what mflux's
/// `FlowMatchEulerDiscreteScheduler.get_timesteps_and_sigmas` returns (`make_fixtures.py`).
struct Flux2SchedulerTests {
    struct Fixture: Decodable {
        struct Case: Decodable {
            var width: Int
            var height: Int
            var steps: Int
            var imageTokens: Int
            var mu: Double
            var sigmas: [Float]
            var timesteps: [Float]

            private enum CodingKeys: String, CodingKey {
                case width, height, steps, mu, sigmas, timesteps
                case imageTokens = "image_tokens"
            }
        }

        var cases: [Case]
    }

    static func fixture() throws -> Fixture {
        let url = try #require(
            Bundle.module.url(forResource: "schedules", withExtension: "json", subdirectory: "Fixtures/Flux2Klein")
        )
        return try JSONDecoder().decode(Fixture.self, from: try Data(contentsOf: url))
    }

    /// How many representable 32-bit floats apart two positive numbers are.
    static func bitsApart(_ a: Float, _ b: Float) -> Int {
        abs(Int(a.bitPattern) - Int(b.bitPattern))
    }

    /// The shift is the reference's exactly. The sigmas and timesteps are the reference's
    /// to the last bit of a 32-bit float or the one before it: the reference computes them
    /// on the GPU, whose `exp` rounds differently in places. For the size and steps the
    /// model is run at, 1024 by 1024 in 4, they are the reference's exactly.
    @Test func matchesTheReferencesSchedules() throws {
        let cases = try Self.fixture().cases
        #expect(cases.count == 9)
        for reference in cases {
            let name = "\(reference.width) by \(reference.height) in \(reference.steps)"
            let geometry = try Flux2Geometry(width: reference.width, height: reference.height)
            #expect(geometry.imageTokens == reference.imageTokens, "\(name)")
            #expect(
                Flux2Schedule.empiricalMu(imageTokens: geometry.imageTokens, steps: reference.steps) == reference.mu
            )

            let schedule = Flux2Schedule(steps: reference.steps, imageTokens: geometry.imageTokens)
            #expect(schedule.steps == reference.steps)
            #expect(schedule.sigmas.count == reference.steps + 1)
            #expect(schedule.sigmas.first == 1)
            #expect(schedule.sigmas.last == 0)
            let worst = zip(schedule.sigmas + schedule.timesteps, reference.sigmas + reference.timesteps)
                .map { Self.bitsApart($0, $1) }.max()
            #expect(try #require(worst) <= 1, "\(name): \(schedule.sigmas) \(reference.sigmas)")
        }
        let released = try #require(cases.first { $0.width == 1024 && $0.steps == 4 })
        let schedule = Flux2Schedule(steps: 4, imageTokens: 4096)
        #expect(schedule.sigmas == released.sigmas)
        #expect(schedule.timesteps == released.timesteps)
        #expect(schedule.sigmas == [1, 0.96738404, 0.90814394, 0.76719993, 0])
    }

    /// A larger image is shifted further towards noise, until the shift stops depending on
    /// the number of steps at 4,300 tokens.
    @Test func theShiftGrowsWithTheImage() {
        let small = Flux2Schedule.empiricalMu(imageTokens: 256, steps: 4)
        let large = Flux2Schedule.empiricalMu(imageTokens: 4096, steps: 4)
        #expect(small < large)
        #expect(
            Flux2Schedule.empiricalMu(imageTokens: 4096, steps: 4)
                != Flux2Schedule.empiricalMu(imageTokens: 4096, steps: 50)
        )
        #expect(
            Flux2Schedule.empiricalMu(imageTokens: 4301, steps: 4)
                == Flux2Schedule.empiricalMu(imageTokens: 4301, steps: 50)
        )
        #expect(Flux2Schedule.empiricalMu(imageTokens: 4301, steps: 4) == 0.00016927 * 4301 + 0.45666666)
    }

    /// Each step goes down to the next sigma, the last to 0; a timestep is a sigma times
    /// the scheduler's `num_train_timesteps`.
    @Test func stepsGoDownToZero() {
        let schedule = Flux2Schedule(steps: 4, imageTokens: 4096)
        #expect((0..<4).allSatisfy { schedule.stepSize($0) < 0 })
        #expect(schedule.stepSize(0) == schedule.sigmas[1] - 1)
        #expect(schedule.stepSize(3) == -schedule.sigmas[3])
        #expect((0..<4).reduce(Float(1)) { $0 + schedule.stepSize($1) }.magnitude < 1e-6)
        #expect(schedule.timesteps[0] == 1000)
        #expect(Flux2Schedule(steps: 4, imageTokens: 4096, trainTimesteps: 500).timesteps[0] == 500)
        // One step goes from all noise to none.
        let single = Flux2Schedule(steps: 1, imageTokens: 4096)
        #expect(single.sigmas == [1, 0])
        #expect(single.stepSize(0) == -1)
    }
}
