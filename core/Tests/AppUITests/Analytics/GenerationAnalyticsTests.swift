import AppCore
import Foundation
import Testing

@testable import AppUI

@Suite("GenerationAnalytics", .hangBackstop)
struct GenerationAnalyticsTests {
    private static let minimum = GenerationMetrics.minimumTokensForAverages
    private func at(_ seconds: TimeInterval) -> Date { Harness.now.addingTimeInterval(seconds) }

    // MARK: Model table

    @Test("One summary per model: medians over the responses that count, totals over all of them")
    func summaries() throws {
        let records: [GenerationRecord] = [
            .sample("org/a@r1", speed: 40, tokens: 100, promptSpeed: 1000, ttft: 300, generationMs: 2500),
            .sample("org/a@r1", speed: 50, tokens: 200, promptSpeed: 3000, ttft: 500, generationMs: 4000),
            // One slow response does not move a median.
            .sample("org/a@r1", speed: 2, tokens: 300, promptSpeed: 2000, ttft: 400, generationMs: 150_000),
            // Too short for its rates to mean anything: counted, not in the medians.
            .sample("org/a@r1", speed: 9000, tokens: Self.minimum - 1, promptSpeed: 9, ttft: 9, generationMs: 1),
            .sample("org/b@r1", speed: 10, tokens: 50, promptSpeed: 100, ttft: 900, generationMs: 5000),
        ]
        let summaries = GenerationAnalytics.summaries(of: records, names: ["org/a@r1": "a"])
        #expect(summaries.count == 2)

        let a = try #require(summaries.first { $0.modelRef == "org/a@r1" })
        #expect(a.id == "org/a@r1")
        #expect(a.name == "a")
        #expect(a.medianGenerationTPS == 40)
        #expect(a.medianPromptTPS == 2000)
        #expect(a.medianTTFTMs == 400)
        #expect(a.responses == 4)
        #expect(a.outputTokens == 600 + Self.minimum - 1)
        #expect(a.generationMs == 156_501)

        let b = try #require(summaries.first { $0.modelRef == "org/b@r1" })
        #expect(b.name == "org/b@r1", "A model with no display name is shown by its reference")
        #expect(b.medianGenerationTPS == 10)
        #expect(b.responses == 1)
    }

    @Test("The threshold is exactly the minimum: a response with that many tokens counts")
    func threshold() throws {
        let atMinimum = GenerationRecord.sample(speed: 70, tokens: Self.minimum)
        let below = GenerationRecord.sample(speed: 10, tokens: Self.minimum - 1)
        #expect(GenerationAnalytics.countsTowardMedians(atMinimum))
        #expect(!GenerationAnalytics.countsTowardMedians(below))

        let summary = try #require(GenerationAnalytics.summaries(of: [atMinimum, below], names: [:]).first)
        #expect(summary.medianGenerationTPS == 70)
        #expect(summary.responses == 2)
    }

    @Test("Missing and non-finite rates are skipped, each on its own")
    func missingRates() throws {
        let records: [GenerationRecord] = [
            .sample(speed: nil, promptSpeed: 500, ttft: nil),
            .sample(speed: 30, promptSpeed: nil, ttft: 200),
            .sample(speed: .infinity, promptSpeed: .nan, ttft: 400),
        ]
        let summary = try #require(GenerationAnalytics.summaries(of: records, names: [:]).first)
        #expect(summary.medianGenerationTPS == 30)
        #expect(summary.medianPromptTPS == 500)
        #expect(summary.medianTTFTMs == 300)
        #expect(summary.responses == 3)
    }

    @Test("A model with only short responses has totals and no medians")
    func shortOnly() throws {
        let records: [GenerationRecord] = [.sample(tokens: 2, generationMs: 40), .sample(tokens: 3, generationMs: 60)]
        let summary = try #require(GenerationAnalytics.summaries(of: records, names: [:]).first)
        #expect(summary.medianGenerationTPS == nil)
        #expect(summary.medianPromptTPS == nil)
        #expect(summary.medianTTFTMs == nil)
        #expect(summary.responses == 2)
        #expect(summary.outputTokens == 5)
        #expect(summary.generationMs == 100)
    }

    @Test("Cancelled, failed and anonymous responses count like any other")
    func cancelledAndAnonymous() throws {
        let records: [GenerationRecord] = [
            .sample(speed: 10, tokens: 20),
            .sample(speed: 20, tokens: 30, stopReason: .cancelled),
            .sample(speed: 30, tokens: 40, anonymous: true, stopReason: .error),
            .sample(speed: 40, tokens: 50, anonymous: true, stopReason: .maxTokens),
        ]
        let summary = try #require(GenerationAnalytics.summaries(of: records, names: [:]).first)
        #expect(summary.medianGenerationTPS == 25)
        #expect(summary.responses == 4)
        #expect(summary.outputTokens == 140)
    }

    @Test("Revisions of one repository are separate models")
    func revisions() {
        let records: [GenerationRecord] = [.sample("org/a@r1", speed: 10), .sample("org/a@r2", speed: 30)]
        let summaries = GenerationAnalytics.summaries(of: records, names: [:])
        #expect(Set(summaries.map(\.modelRef)) == ["org/a@r1", "org/a@r2"])
        #expect(Set(summaries.map(\.medianGenerationTPS)) == [10, 30])
    }

    // MARK: Image turns

    @Test("Prompt speed and time to first token leave out image turns, which get medians of their own")
    func imageTurns() throws {
        let records: [GenerationRecord] = [
            .sample(speed: 40, promptSpeed: 1000, ttft: 300),
            .sample(speed: 50, promptSpeed: 3000, ttft: 500),
            .sample(speed: 60, promptSpeed: 2000, ttft: 400),
            // Two turns with images: slow to read, as fast to write.
            .sample(speed: 70, promptSpeed: 90, ttft: 9000, images: 1),
            .sample(speed: 80, promptSpeed: 110, ttft: 7000, images: 3),
            // Too short to count toward anything, image or not.
            .sample(speed: 9000, tokens: Self.minimum - 1, promptSpeed: 1, ttft: 99_000, images: 1),
        ]
        let summary = try #require(GenerationAnalytics.summaries(of: records, names: [:]).first)

        // Without the image turns: what the three text turns say.
        #expect(summary.medianPromptTPS == 2000)
        #expect(summary.medianTTFTMs == 400)
        // The image turns on their own.
        #expect(summary.medianImagePromptTPS == 100)
        #expect(summary.medianImageTTFTMs == 8000)
        // Generation speed is not affected by images: every response that counts is in it.
        #expect(summary.medianGenerationTPS == 60)
        #expect(summary.responses == 6)

        // With the image turns in, the same medians would have been 1,000 and 500: the
        // skew this rule is for.
        let all = records.filter(GenerationAnalytics.countsTowardMedians)
        #expect(Statistics.median(all.compactMap(\.metrics.promptTPS)) == 1000)
        #expect(Statistics.median(all.compactMap(\.metrics.ttftMs)) == 500)
    }

    @Test("A model with no image turns has no image medians, and one with only image turns has no others")
    func imageTurnsOnlyOrNever() throws {
        let never = try #require(
            GenerationAnalytics.summaries(of: [.sample(speed: 40, promptSpeed: 1000, ttft: 300)], names: [:]).first
        )
        #expect(never.medianImagePromptTPS == nil)
        #expect(never.medianImageTTFTMs == nil)
        #expect(never.medianPromptTPS == 1000)

        let only = try #require(
            GenerationAnalytics.summaries(
                of: [.sample(speed: 40, promptSpeed: 80, ttft: 6000, images: 2)],
                names: [:]
            ).first
        )
        #expect(only.medianPromptTPS == nil)
        #expect(only.medianTTFTMs == nil)
        #expect(only.medianImagePromptTPS == 80)
        #expect(only.medianImageTTFTMs == 6000)
        #expect(only.medianGenerationTPS == 40)
    }

    @Test("What counts toward which median")
    func whatCounts() {
        let text = GenerationRecord.sample(tokens: Self.minimum)
        let image = GenerationRecord.sample(tokens: Self.minimum, images: 1)
        let short = GenerationRecord.sample(tokens: Self.minimum - 1)
        #expect(GenerationAnalytics.countsTowardMedians(text))
        #expect(GenerationAnalytics.countsTowardPromptMedians(text))
        #expect(GenerationAnalytics.countsTowardMedians(image))
        #expect(!GenerationAnalytics.countsTowardPromptMedians(image))
        #expect(!GenerationAnalytics.countsTowardMedians(short))
        #expect(!GenerationAnalytics.countsTowardPromptMedians(short))
    }

    @Test("The speed-over-time chart is generation speed, so image turns stay on it")
    func imageTurnsOnTheChart() {
        let records: [GenerationRecord] = [
            .sample("org/a@r1", at: at(10), speed: 41),
            .sample("org/a@r1", at: at(20), speed: 43, images: 2),
        ]
        #expect(GenerationAnalytics.speedSeries(of: records, modelRef: "org/a@r1").map(\.tokensPerSecond) == [41, 43])
    }

    // MARK: Tool calls

    @Test("The rejection rate is the calls refused over all the calls written")
    func rejectionRate() {
        #expect(GenerationAnalytics.rejectionRate(accepted: 0, rejected: 0) == nil)
        #expect(GenerationAnalytics.rejectionRate(accepted: 8, rejected: 0) == 0)
        #expect(GenerationAnalytics.rejectionRate(accepted: 0, rejected: 3) == 1)
        #expect(GenerationAnalytics.rejectionRate(accepted: 6, rejected: 2) == 0.25)
    }

    @Test("Tool calls are summed per model over every response, short and stopped ones too")
    func toolCallsPerModel() throws {
        let records: [GenerationRecord] = [
            .sample("org/a@r1", toolsOffered: 6, toolCalls: 2),
            .sample("org/a@r1", tokens: 3, toolsOffered: 6, toolCalls: 1, toolCallsRejected: 1),
            .sample("org/a@r1", stopReason: .cancelled, toolsOffered: 6, toolCallsRejected: 1),
            // Offered tools and never wrote a call: nothing to take a rate of.
            .sample("org/b@r1", toolsOffered: 6),
            // A plain chat.
            .sample("org/c@r1"),
        ]
        let summaries = GenerationAnalytics.summaries(of: records, names: [:])
        let a = try #require(summaries.first { $0.modelRef == "org/a@r1" })
        #expect(a.toolCalls == 3)
        #expect(a.toolCallsRejected == 2)
        #expect(a.toolRejectionRate == 0.4)
        let b = try #require(summaries.first { $0.modelRef == "org/b@r1" })
        #expect(b.toolCalls == 0)
        #expect(b.toolRejectionRate == nil)
        let c = try #require(summaries.first { $0.modelRef == "org/c@r1" })
        #expect(c.toolRejectionRate == nil)

        let totals = GenerationAnalytics.totals(of: records)
        #expect(totals.responsesOfferedTools == 4)
        #expect(totals.toolCalls == 3)
        #expect(totals.toolCallsRejected == 2)
        #expect(totals.toolRejectionRate == 0.4)
        #expect(GenerationAnalytics.totals(of: [records[4]]).responsesOfferedTools == 0)
        #expect(GenerationAnalytics.totals(of: [records[4]]).toolRejectionRate == nil)
    }

    @Test("No records, no summaries")
    func noRecords() {
        #expect(GenerationAnalytics.summaries(of: [], names: [:]).isEmpty)
        #expect(GenerationAnalytics.totals(of: []) == AnalyticsTotals())
    }

    // MARK: Totals

    @Test("Totals include every response, short ones too")
    func totals() {
        let records: [GenerationRecord] = [
            .sample("org/a@r1", tokens: 100, generationMs: 2000),
            .sample("org/a@r1", tokens: 3, generationMs: 50, stopReason: .cancelled),
            .sample("org/b@r1", tokens: 40, generationMs: 1000, anonymous: true),
        ]
        #expect(
            GenerationAnalytics.totals(of: records)
                == AnalyticsTotals(responses: 3, outputTokens: 143, generationMs: 3050, models: 2)
        )
    }

    // MARK: Speed over time

    @Test("The series is one model's countable responses, oldest first")
    func speedSeries() {
        let first = GenerationRecord.sample("org/a@r1", at: at(10), speed: 41, tokens: 80, appVersion: "0.1.0")
        let second = GenerationRecord.sample("org/a@r1", at: at(20), speed: 42, tokens: 90, appVersion: "0.2.0")
        let records: [GenerationRecord] = [
            second,
            .sample("org/b@r1", at: at(15), speed: 99),
            .sample("org/a@r1", at: at(12), speed: 500, tokens: 2),
            .sample("org/a@r1", at: at(14), speed: nil),
            .sample("org/a@r1", at: at(16), speed: .nan),
            first,
        ]
        #expect(
            GenerationAnalytics.speedSeries(of: records, modelRef: "org/a@r1") == [
                SpeedPoint(id: first.id, date: at(10), tokensPerSecond: 41, outputTokens: 80, appVersion: "0.1.0"),
                SpeedPoint(id: second.id, date: at(20), tokensPerSecond: 42, outputTokens: 90, appVersion: "0.2.0"),
            ]
        )
        #expect(GenerationAnalytics.speedSeries(of: records, modelRef: "org/none").isEmpty)
    }

    private func points(_ speeds: [Double], versions: [String]? = nil) -> [SpeedPoint] {
        speeds.enumerated().map { index, speed in
            SpeedPoint(
                id: UUID(),
                date: at(Double(index) * 60),
                tokensPerSecond: speed,
                outputTokens: 100,
                appVersion: versions?[index] ?? "0.1.0"
            )
        }
    }

    @Test("The trend is a rolling median: an outlier vanishes, a lasting change shows")
    func trend() {
        let series = points([50, 50, 5, 50, 50, 40, 40, 40, 40, 40])
        let trend = GenerationAnalytics.trend(of: series, halfWindow: 1)
        #expect(trend.map(\.tokensPerSecond) == [50, 50, 50, 50, 50, 40, 40, 40, 40, 40])
        #expect(trend.map(\.id) == series.map(\.id))
        #expect(trend.map(\.date) == series.map(\.date))

        // The window is cut off at the ends, never padded.
        let wide = GenerationAnalytics.trend(of: points([10, 20, 30, 40]), halfWindow: 4)
        #expect(wide.map(\.tokensPerSecond) == [25, 25, 25, 25])
        #expect(GenerationAnalytics.trend(of: points([7])).map(\.tokensPerSecond) == [7])
        // A window with no finite number in it has no median: the point is left as it is.
        #expect(GenerationAnalytics.trend(of: points([.infinity])).map(\.tokensPerSecond) == [.infinity])
        #expect(GenerationAnalytics.trend(of: []).isEmpty)
    }

    @Test("The default window is four responses on each side")
    func defaultWindow() {
        let series = points([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11])
        let trend = GenerationAnalytics.trend(of: series)
        #expect(trend[0].tokensPerSecond == 3, "The first five")
        #expect(trend[5].tokensPerSecond == 6, "The middle nine")
        #expect(trend[10].tokensPerSecond == 9, "The last five")
    }

    @Test("A version change is marked at the first response made with the new version")
    func versionChanges() {
        let series = points([1, 2, 3, 4, 5], versions: ["0.1.0", "0.1.0", "0.2.0", "0.2.0", "0.3.0"])
        let changes = GenerationAnalytics.versionChanges(in: series)
        #expect(
            changes == [
                VersionChange(date: series[2].date, appVersion: "0.2.0"),
                VersionChange(date: series[4].date, appVersion: "0.3.0"),
            ]
        )
        #expect(changes.map(\.id) == [series[2].date, series[4].date])
        #expect(GenerationAnalytics.versionChanges(in: points([1, 2, 3])).isEmpty)
        #expect(GenerationAnalytics.versionChanges(in: points([1])).isEmpty)
        #expect(GenerationAnalytics.versionChanges(in: []).isEmpty)
    }

    @Test("Thinning keeps the ends and spaces the rest evenly")
    func thinned() {
        let items = Array(0...100)
        #expect(GenerationAnalytics.thinned(items, to: 5) == [0, 25, 50, 75, 100])
        #expect(GenerationAnalytics.thinned(items, to: 2) == [0, 100])
        #expect(GenerationAnalytics.thinned(items, to: 101) == items)
        #expect(GenerationAnalytics.thinned(items, to: 500) == items)
        #expect(GenerationAnalytics.thinned(items, to: 1) == items, "A limit that cannot keep both ends is ignored")
        #expect(GenerationAnalytics.thinned([Int](), to: 5).isEmpty)
    }

    // MARK: Names

    @Test("A stored reference splits into repository and revision at the last @")
    func parse() {
        let full = GenerationAnalytics.parse(modelRef: "mlx-community/Example-7B-8bit@abc123")
        #expect(full.repoID == "mlx-community/Example-7B-8bit")
        #expect(full.revision == "abc123")
        #expect(full.shortName == "Example-7B-8bit")

        let bare = GenerationAnalytics.parse(modelRef: "local/NoRevision")
        #expect(bare.repoID == "local/NoRevision")
        #expect(bare.revision.isEmpty)

        let odd = GenerationAnalytics.parse(modelRef: "odd@name@rev")
        #expect(odd.repoID == "odd@name")
        #expect(odd.revision == "rev")

        // It is the inverse of what the app stores.
        let ref = ModelRef(sourceFolder: "/models", repoID: "org/Model", revision: "r9")
        let parsed = GenerationAnalytics.parse(modelRef: ref.analyticsKey)
        #expect(parsed.repoID == ref.repoID)
        #expect(parsed.revision == ref.revision)
    }

    @Test("Names are short, and say more only where two models would look the same")
    func displayNames() {
        let names = GenerationAnalytics.displayNames(for: [
            "mlx-community/Plain-7B-8bit@1111111aaaa",
            "mlx-community/Plain-7B-8bit@1111111aaaa",
            "mlx-community/Twice-4B-4bit@2222222bbbb",
            "mlx-community/Twice-4B-4bit@3333333cccc",
            "mlx-community/Shared-3B@4444444dddd",
            "other-org/Shared-3B@5555555eeee",
            "other-org/Shared-3B@6666666ffff",
            "local/NoRevision",
            "bare",
            "team/bare",
        ])
        #expect(
            names == [
                "mlx-community/Plain-7B-8bit@1111111aaaa": "Plain-7B-8bit",
                "mlx-community/Twice-4B-4bit@2222222bbbb": "Twice-4B-4bit @2222222",
                "mlx-community/Twice-4B-4bit@3333333cccc": "Twice-4B-4bit @3333333",
                "mlx-community/Shared-3B@4444444dddd": "Shared-3B (mlx-community)",
                "other-org/Shared-3B@5555555eeee": "Shared-3B @5555555 (other-org)",
                "other-org/Shared-3B@6666666ffff": "Shared-3B @6666666 (other-org)",
                "local/NoRevision": "NoRevision",
                "bare": "bare",
                "team/bare": "bare (team)",
            ]
        )
        #expect(GenerationAnalytics.displayNames(for: [String]()).isEmpty)
    }

    @Test("A repository seen with and without a revision: only the one that has it shows it")
    func mixedRevisions() {
        let names = GenerationAnalytics.displayNames(for: ["org/Model", "org/Model@abcdef123"])
        #expect(names == ["org/Model": "Model", "org/Model@abcdef123": "Model @abcdef1"])
    }
}
