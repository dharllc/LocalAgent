import AppCore
import Foundation
import Synchronization
import Testing

@testable import AppUI

@MainActor
@Suite("DashboardViewModel", .hangBackstop)
struct DashboardViewModelTests {
    private static let day: TimeInterval = 86_400
    private static let fast = "mlx-community/Fast-4B-4bit@aaaaaaa1"
    private static let slow = "mlx-community/Slow-70B-4bit@bbbbbbb2"
    private static let rare = "other-org/Rare-1B@ccccccc3"

    let harness = Harness()

    private func ago(_ seconds: TimeInterval) -> Date { Harness.now.addingTimeInterval(-seconds) }

    private func makeModel(_ records: [GenerationRecord]? = nil) async -> DashboardViewModel {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let model = DashboardViewModel(
            reader: harness.reader,
            now: { Harness.now },
            calendar: calendar,
            locale: Locale(identifier: "en_US")
        )
        if let records {
            harness.reader.setRecords(records)
            await model.reload()
        }
        return model
    }

    /// Three models over the last ten days: `slow` is used most, `fast` is fastest, and
    /// `rare` has only one response, too short to have a median.
    private var sample: [GenerationRecord] {
        [
            .sample(Self.slow, at: ago(9 * Self.day), speed: 10, tokens: 100, ttft: 900, generationMs: 10_000),
            .sample(Self.slow, at: ago(5 * Self.day), speed: 12, tokens: 200, ttft: 800, generationMs: 20_000),
            .sample(Self.fast, at: ago(4 * Self.day), speed: 90, tokens: 300, ttft: 90, generationMs: 3000),
            .sample(Self.rare, at: ago(3 * Self.day), speed: 500, tokens: 4, ttft: 50, generationMs: 10),
            .sample(Self.slow, at: ago(2 * Self.day), speed: 8, tokens: 400, ttft: 1000, generationMs: 50_000),
            .sample(Self.fast, at: ago(3600), speed: 110, tokens: 500, ttft: 110, generationMs: 5000),
        ]
    }

    // MARK: Reading

    @Test("Before the first read there is nothing to show, and nothing is assumed")
    func loading() async {
        let model = await makeModel()
        #expect(model.state == .loading)
        #expect(model.rows.isEmpty)
        #expect(!model.canExport)
        #expect(model.chartModel == nil)
        #expect(model.selectedModelRef == nil)
        #expect(harness.reader.recordReads == 0)
    }

    @Test("With no rows the dashboard is empty, and Export is off")
    func empty() async {
        let model = await makeModel([])
        #expect(model.state == .empty)
        #expect(model.rows.isEmpty)
        #expect(model.modelOptions.isEmpty)
        #expect(model.totals == AnalyticsTotals())
        #expect(model.speedPoints.isEmpty)
        #expect(!model.canExport)
        #expect(!model.isFiltered)
    }

    @Test("Rows are summarized per model, with totals over everything")
    func content() async throws {
        let model = await makeModel(sample)
        #expect(model.state == .content)
        #expect(model.canExport)

        // The default order: fastest first, the model with no median last.
        #expect(model.rows.map(\.modelRef) == [Self.fast, Self.slow, Self.rare])
        #expect(model.rows.map(\.name) == ["Fast-4B-4bit", "Slow-70B-4bit", "Rare-1B"])
        let slow = try #require(model.rows.first { $0.modelRef == Self.slow })
        #expect(slow.medianGenerationTPS == 10)
        #expect(slow.medianTTFTMs == 900)
        #expect(slow.responses == 3)
        #expect(slow.outputTokens == 700)
        #expect(slow.generationMs == 80_000)
        let rare = try #require(model.rows.first { $0.modelRef == Self.rare })
        #expect(rare.medianGenerationTPS == nil)
        #expect(rare.responses == 1)

        #expect(model.totals == AnalyticsTotals(responses: 6, outputTokens: 1504, generationMs: 88_010, models: 3))
        #expect(
            model.tiles == [
                DashboardTile(label: "Responses", value: "6"),
                DashboardTile(label: "Tokens generated", value: "1,504"),
                DashboardTile(label: "Time generating", value: "1m 28s"),
                DashboardTile(label: "Models", value: "3"),
            ]
        )
        #expect(model.tiles.map(\.id) == ["Responses", "Tokens generated", "Time generating", "Models"])

        #expect(
            model.modelOptions == [
                DashboardModelOption(modelRef: Self.fast, name: "Fast-4B-4bit"),
                DashboardModelOption(modelRef: Self.rare, name: "Rare-1B"),
                DashboardModelOption(modelRef: Self.slow, name: "Slow-70B-4bit"),
            ]
        )
        #expect(model.modelOptions.map(\.id) == [Self.fast, Self.rare, Self.slow])
        #expect(model.modelName(Self.slow) == "Slow-70B-4bit")
        #expect(model.modelName("org/unknown") == "")
        #expect(model.modelName(nil) == "")
    }

    @Test("A failed read shows the failure, not stale numbers, and the next good read recovers")
    func failure() async {
        let model = await makeModel(sample)
        harness.reader.setFailing(true)
        await model.reload()
        #expect(model.state == .failed)
        #expect(model.rows.isEmpty)
        #expect(model.totals == AnalyticsTotals())
        #expect(!model.canExport)

        harness.reader.setFailing(false)
        await model.reload()
        #expect(model.state == .content)
        #expect(model.rows.count == 3)
    }

    @Test("It reads once, then again each time the stored metrics change, until its task ends")
    func followsChanges() async {
        let model = await makeModel()
        harness.reader.setRecords([.sample(Self.fast)])
        let task = Task { await model.run() }
        await eventually { model.state == .content }
        #expect(model.totals.responses == 1)
        #expect(harness.reader.subscriberCount == 1)

        // A response is recorded.
        harness.reader.setRecords([.sample(Self.fast), .sample(Self.slow)])
        harness.reader.signalChange()
        await eventually { model.totals.responses == 2 }
        #expect(model.rows.count == 2)

        // Analytics are deleted in Settings.
        harness.reader.setRecords([])
        harness.reader.signalChange()
        await eventually { model.state == .empty }

        harness.reader.finishChanges()
        await task.value
    }

    @Test("Closing the window ends the loop")
    func cancellation() async {
        let model = await makeModel()
        let task = Task { await model.run() }
        await eventually { model.state == .empty }
        task.cancel()
        await task.value
    }

    // MARK: Filters

    @Test("The date presets narrow everything: table, totals, charts")
    func datePresets() async {
        let model = await makeModel(sample)
        #expect(model.rangePreset == .allTime)
        #expect(!model.isCustomRange)

        model.rangePreset = .last7Days
        #expect(model.isFiltered)
        #expect(model.totals.responses == 5)
        #expect(model.rows.first { $0.modelRef == Self.slow }?.responses == 2)

        model.rangePreset = .last24Hours
        #expect(model.rows.map(\.modelRef) == [Self.fast])
        #expect(model.totals == AnalyticsTotals(responses: 1, outputTokens: 500, generationMs: 5000, models: 1))
        #expect(model.rows.map(\.medianGenerationTPS) == [110])
        #expect(model.speedPoints.map(\.tokensPerSecond) == [110])
        // The menu still offers every model, so the choice does not vanish with the range.
        #expect(model.modelOptions.count == 3)
        #expect(model.rows.first?.name == "Fast-4B-4bit")

        model.rangePreset = .last30Days
        #expect(model.totals.responses == 6)

        model.rangePreset = .allTime
        #expect(!model.isFiltered)
    }

    @Test("A custom range is whole days, both included, in either order")
    func customRange() async {
        let model = await makeModel(sample)
        // Until changed, the custom range is the last seven days including today.
        model.rangePreset = .custom
        #expect(model.isCustomRange)
        #expect(model.customEnd == Harness.now)
        #expect(model.customStart == ago(6 * Self.day))
        #expect(model.totals.responses == 5)

        model.customStart = ago(5 * Self.day)
        model.customEnd = ago(3 * Self.day)
        #expect(model.totals.responses == 3)
        #expect(Set(model.rows.map(\.modelRef)) == [Self.slow, Self.fast, Self.rare])

        model.customStart = ago(2 * Self.day)
        model.customEnd = ago(9 * Self.day)
        #expect(model.totals.responses == 5, "The days were given backwards")

        // The dates are kept while another preset is in use, and do nothing.
        model.rangePreset = .allTime
        #expect(model.totals.responses == 6)
        #expect(model.customStart == ago(2 * Self.day))
    }

    @Test("The model filter shows one model everywhere")
    func modelFilter() async {
        let model = await makeModel(sample)
        model.modelFilter = Self.slow
        #expect(model.modelFilter == Self.slow)
        #expect(model.isFiltered)
        #expect(model.rows.map(\.modelRef) == [Self.slow])
        #expect(model.totals == AnalyticsTotals(responses: 3, outputTokens: 700, generationMs: 80_000, models: 1))
        #expect(model.chartModel?.modelRef == Self.slow)

        model.modelFilter = nil
        #expect(model.rows.count == 3)
    }

    @Test("When nothing matches, the state says so, and the filters can be reset in one step")
    func noMatches() async {
        let model = await makeModel(sample)
        model.modelFilter = Self.rare
        model.rangePreset = .last24Hours
        #expect(model.state == .noMatches)
        #expect(model.rows.isEmpty)
        #expect(model.chartModel == nil)
        #expect(model.canExport, "The export is everything, so it is still on")

        model.resetFilters()
        #expect(model.state == .content)
        #expect(model.rangePreset == .allTime)
        #expect(model.modelFilter == nil)
        #expect(!model.isFiltered)
        #expect(model.rows.count == 3)
    }

    @Test("A filtered model whose rows are all deleted stops being the filter")
    func filteredModelDisappears() async {
        let model = await makeModel(sample)
        model.modelFilter = Self.rare
        harness.reader.setRecords(sample.filter { $0.modelRef != Self.rare })
        await model.reload()
        #expect(model.modelFilter == nil)
        #expect(model.rows.count == 2)

        // One that is still there stays.
        model.modelFilter = Self.slow
        await model.reload()
        #expect(model.modelFilter == Self.slow)
    }

    // MARK: Where a response was asked

    /// `sample`, with two quick-ask responses of the fast model added.
    private var withQuickAsk: [GenerationRecord] {
        sample + [
            .sample(Self.fast, at: ago(1800), speed: 100, tokens: 50, generationMs: 500, origin: .quickAsk),
            .sample(Self.fast, at: ago(900), speed: 120, tokens: 70, generationMs: 600, origin: .quickAsk),
        ]
    }

    @Test("The origin filter is offered only when something was asked from the quick-ask panel")
    func originFilterIsOfferedWhenThereIsSomethingToFilter() async {
        let model = await makeModel(sample)
        #expect(!model.hasSeveralOrigins)
        #expect(model.originFilter == nil)
        // Without quick-ask responses there is nothing to choose between, and a choice
        // that cannot be seen is not taken.
        model.originFilter = .quickAsk
        #expect(model.originFilter == nil)
        #expect(!model.isFiltered)
        #expect(model.state == .content)

        harness.reader.setRecords(withQuickAsk)
        await model.reload()
        #expect(model.hasSeveralOrigins)
        #expect(model.originOptions == [.window, .quickAsk])
        #expect(model.originLabel(nil) == "Windows and Quick Ask")
        #expect(model.originLabel(.window) == "Windows")
        #expect(model.originLabel(.quickAsk) == "Quick Ask")
    }

    /// `sample`, with one scheduled task's response of the slow model added.
    private var withScheduledTask: [GenerationRecord] {
        sample + [
            .sample(Self.slow, at: ago(600), speed: 30, tokens: 400, generationMs: 9000, origin: .scheduledTask)
        ]
    }

    @Test("A scheduled task's responses are an origin of their own, offered when there are some")
    func scheduledTaskOrigin() async throws {
        let model = await makeModel(withScheduledTask)
        #expect(model.hasSeveralOrigins)
        #expect(model.originOptions == [.window, .scheduledTask])
        #expect(model.originLabel(nil) == "Windows and Scheduled Tasks")
        #expect(model.originLabel(.scheduledTask) == "Scheduled Tasks")
        #expect(model.totals.responses == 7)

        model.originFilter = .scheduledTask
        #expect(model.isFiltered)
        #expect(model.totals == AnalyticsTotals(responses: 1, outputTokens: 400, generationMs: 9000, models: 1))
        #expect(model.rows.map(\.modelRef) == [Self.slow])
        model.originFilter = .window
        #expect(model.totals.responses == 6)

        // With all three, "all" names all three, in the order the menu lists them.
        harness.reader.setRecords(withQuickAsk + withScheduledTask.suffix(1))
        await model.reload()
        #expect(model.originOptions == [.window, .quickAsk, .scheduledTask])
        #expect(model.originLabel(nil) == "Windows, Quick Ask and Scheduled Tasks")
        #expect(model.originFilter == .window)
    }

    @Test("A choice of origin whose last response is gone stops applying, while others remain")
    func originGoesWithItsLastResponse() async throws {
        harness.reader.setRecords(withQuickAsk + withScheduledTask.suffix(1))
        let model = await makeModel(withQuickAsk + withScheduledTask.suffix(1))
        model.originFilter = .scheduledTask
        #expect(model.totals.responses == 1)

        harness.reader.setRecords(withQuickAsk)
        await model.reload()
        #expect(model.hasSeveralOrigins)
        #expect(model.originOptions == [.window, .quickAsk])
        #expect(model.originFilter == nil)
        #expect(model.totals.responses == 8)
    }

    @Test("The origin filter narrows everything: table, totals, charts")
    func originFilterNarrowsEverything() async throws {
        let model = await makeModel(withQuickAsk)
        #expect(model.totals.responses == 8)
        #expect(model.rows.count == 3)

        model.originFilter = .quickAsk
        #expect(model.isFiltered)
        #expect(model.rows.map(\.modelRef) == [Self.fast])
        #expect(model.rows.first?.responses == 2)
        #expect(model.rows.first?.medianGenerationTPS == 110)
        #expect(model.totals == AnalyticsTotals(responses: 2, outputTokens: 120, generationMs: 1100, models: 1))
        #expect(model.speedPoints.map(\.tokensPerSecond) == [100, 120])
        // The filter is on the view, not on what there is to choose from.
        #expect(model.modelOptions.count == 3)
        #expect(model.hasSeveralOrigins)

        model.originFilter = .window
        #expect(model.totals.responses == 6)
        #expect(model.rows.count == 3)
        #expect(try #require(model.rows.first { $0.modelRef == Self.fast }).responses == 2)

        // It combines with the other two.
        model.originFilter = .quickAsk
        model.modelFilter = Self.slow
        #expect(model.state == .noMatches)
        model.resetFilters()
        #expect(model.originFilter == nil)
        #expect(model.totals.responses == 8)
    }

    @Test("When the last quick-ask response is deleted the origin filter stops applying")
    func originFilterGoesWithTheLastQuickAskResponse() async {
        let model = await makeModel(withQuickAsk)
        model.originFilter = .quickAsk
        #expect(model.totals.responses == 2)

        harness.reader.setRecords(sample)
        await model.reload()
        #expect(!model.hasSeveralOrigins)
        #expect(model.originFilter == nil)
        #expect(model.state == .content)
        #expect(model.totals.responses == 6)

        // "Windows" goes the same way: with nothing else to tell them from, it is everything.
        harness.reader.setRecords(withQuickAsk)
        await model.reload()
        model.originFilter = .window
        harness.reader.setRecords(sample)
        await model.reload()
        #expect(model.originFilter == nil)
        #expect(!model.isFiltered)
    }

    // MARK: Tools and images

    @Test("The totals gain tool calls and the rejection rate when a response in view was offered tools")
    func toolTotals() async {
        let model = await makeModel(sample)
        #expect(model.tiles.map(\.label) == ["Responses", "Tokens generated", "Time generating", "Models"])
        #expect(!model.showsToolColumn)

        let tools: [GenerationRecord] = [
            .sample(Self.fast, at: ago(600), toolsOffered: 6, toolCalls: 30),
            .sample(Self.fast, at: ago(500), toolsOffered: 6, toolCalls: 7, toolCallsRejected: 3),
            .sample(Self.slow, at: ago(400), toolsOffered: 6, toolCallsRejected: 1, origin: .quickAsk),
        ]
        harness.reader.setRecords(sample + tools)
        await model.reload()
        #expect(
            model.tiles.suffix(2) == [
                DashboardTile(label: "Tool calls", value: "37"),
                DashboardTile(label: "Tool calls rejected", value: "9.8%"),
            ]
        )
        #expect(model.tiles.count == 6)
        #expect(Set(model.tiles.map(\.id)).count == 6)

        // Offered and never called: the count is zero and there is no rate to give.
        harness.reader.setRecords(sample + [.sample(Self.fast, at: ago(600), toolsOffered: 6)])
        await model.reload()
        #expect(
            model.tiles.suffix(2) == [
                DashboardTile(label: "Tool calls", value: "0"),
                DashboardTile(label: "Tool calls rejected", value: "—"),
            ]
        )

        // The filters apply to them like to everything else.
        harness.reader.setRecords(sample + tools)
        await model.reload()
        model.modelFilter = Self.rare
        #expect(model.tiles.count == 4)
        model.modelFilter = nil
        model.originFilter = .quickAsk
        #expect(
            model.tiles.suffix(2) == [
                DashboardTile(label: "Tool calls", value: "0"),
                DashboardTile(label: "Tool calls rejected", value: "100%"),
            ]
        )
    }

    @Test("The table shows a rejection rate per model, only while a model in view wrote a tool call")
    func toolColumn() async throws {
        let tools: [GenerationRecord] = [
            .sample(Self.fast, at: ago(600), toolsOffered: 6, toolCalls: 37, toolCallsRejected: 3),
            .sample(Self.slow, at: ago(500), toolsOffered: 6, toolCalls: 1),
        ]
        let model = await makeModel(sample + tools)
        #expect(model.showsToolColumn)
        let fast = try #require(model.rows.first { $0.modelRef == Self.fast })
        let slow = try #require(model.rows.first { $0.modelRef == Self.slow })
        let rare = try #require(model.rows.first { $0.modelRef == Self.rare })
        #expect(model.shareText(fast.toolRejectionRate) == "7.5%")
        #expect(model.shareText(slow.toolRejectionRate) == "0%")
        #expect(model.shareText(rare.toolRejectionRate) == "—")
        #expect(model.toolCallsHelp(for: fast) == "3 of 40 tool calls rejected")
        #expect(model.toolCallsHelp(for: slow) == "0 of 1 tool call rejected")
        #expect(model.notes.contains(DashboardViewModel.toolNote))

        // Sorted by it: the most reliable first, the model with no calls last.
        model.sortOrder = [.initial(.toolRejectionRate)]
        #expect(model.rows.map(\.modelRef) == [Self.slow, Self.fast, Self.rare])

        // In view, only a model that wrote no call: the column would be empty, so it goes.
        model.modelFilter = Self.rare
        #expect(!model.showsToolColumn)
        #expect(!model.notes.contains(DashboardViewModel.toolNote))
        model.modelFilter = nil
        model.rangePreset = .last24Hours
        #expect(model.showsToolColumn)
        model.rangePreset = .allTime
        #expect(model.showsToolColumn)
    }

    @Test("Image turns are left out of prompt speed and first token, and shown in a column of their own")
    func imageColumns() async throws {
        let model = await makeModel(sample)
        #expect(!model.showsImageColumn)
        #expect(model.notes == [DashboardViewModel.medianNote])
        let before = try #require(model.rows.first { $0.modelRef == Self.fast })

        let images: [GenerationRecord] = [
            .sample(Self.fast, at: ago(700), speed: 100, promptSpeed: 80, ttft: 6000, images: 1),
            .sample(Self.fast, at: ago(600), speed: 100, promptSpeed: 120, ttft: 8000, images: 2),
        ]
        harness.reader.setRecords(sample + images)
        await model.reload()
        #expect(model.showsImageColumn)
        let fast = try #require(model.rows.first { $0.modelRef == Self.fast })
        // The plain medians are what they were before the image turns existed.
        #expect(fast.medianPromptTPS == before.medianPromptTPS)
        #expect(fast.medianTTFTMs == before.medianTTFTMs)
        #expect(fast.medianTTFTMs == 100)
        #expect(model.imageTurnsText(for: fast) == "100.0 tok/s · 7.0 s")
        // Generation speed takes them in: 90, 100, 100, 110.
        #expect(fast.medianGenerationTPS == 100)
        #expect(fast.responses == 4)
        // A model with none shows a dash there.
        let slow = try #require(model.rows.first { $0.modelRef == Self.slow })
        #expect(model.imageTurnsText(for: slow) == "—")
        // A model whose image turns have a first token and no prompt speed shows what it has.
        var partial = slow
        partial.medianImageTTFTMs = 400
        #expect(model.imageTurnsText(for: partial) == "— · 0.4 s")
        #expect(model.notes == [DashboardViewModel.medianNote, DashboardViewModel.imageNote])

        model.sortOrder = [.initial(.imageTimeToFirstToken)]
        #expect(model.rows.first?.modelRef == Self.fast)

        // With only models that have no image turns in view, the columns are not shown.
        model.modelFilter = Self.slow
        #expect(!model.showsImageColumn)
        #expect(model.notes == [DashboardViewModel.medianNote])
    }

    @Test("A share is a percentage with at most one decimal, or a dash")
    func shareText() async {
        let model = await makeModel([])
        #expect(model.shareText(nil) == "—")
        #expect(model.shareText(0) == "0%")
        #expect(model.shareText(0.075) == "7.5%")
        #expect(model.shareText(1.0 / 3) == "33.3%")
        #expect(model.shareText(1) == "100%")
        #expect(model.shareText(.nan) == "—")
    }

    @Test("The presets end now: a later read moves the window")
    func rollingWindow() async {
        let clock = MovableClock(Harness.now)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let model = DashboardViewModel(reader: harness.reader, now: { clock.now }, calendar: calendar)
        harness.reader.setRecords([.sample(Self.fast, at: ago(3600))])
        await model.reload()
        model.rangePreset = .last24Hours
        #expect(model.state == .content)

        clock.set(Harness.now.addingTimeInterval(2 * Self.day))
        await model.reload()
        #expect(model.state == .noMatches)
    }

    // MARK: Table

    @Test("The table sorts by whichever column is first in its sort order")
    func sorting() async {
        let model = await makeModel(sample)
        #expect(model.sortOrder == [ModelTableSort(column: .generationSpeed, order: .reverse)])

        model.sortOrder = [ModelTableSort(column: .responses, order: .reverse), .initial(.generationSpeed)]
        #expect(model.rows.map(\.modelRef) == [Self.slow, Self.fast, Self.rare])

        model.sortOrder = [ModelTableSort(column: .name, order: .forward)]
        #expect(model.rows.map(\.name) == ["Fast-4B-4bit", "Rare-1B", "Slow-70B-4bit"])

        model.sortOrder = [ModelTableSort(column: .generationSpeed, order: .forward)]
        #expect(model.rows.map(\.modelRef) == [Self.slow, Self.fast, Self.rare], "No median stays last")

        // The order survives a filter change and a new read.
        model.sortOrder = [ModelTableSort(column: .outputTokens, order: .forward)]
        model.rangePreset = .last30Days
        await model.reload()
        #expect(model.rows.map(\.modelRef) == [Self.rare, Self.slow, Self.fast])
    }

    @Test("The selected row is the model charted; by default the most-used one")
    func selection() async {
        let model = await makeModel(sample)
        #expect(model.selectedModelRef == Self.slow)
        #expect(model.chartModel?.name == "Slow-70B-4bit")
        #expect(model.speedPoints.map(\.tokensPerSecond) == [10, 12, 8])

        model.selectedModelRef = Self.fast
        #expect(model.selectedModelRef == Self.fast)
        #expect(model.speedPoints.map(\.tokensPerSecond) == [90, 110])

        // The chosen model drops out of the range: the chart falls back, and comes back
        // to the choice when it is in range again.
        model.rangePreset = .custom
        model.customStart = ago(9 * Self.day)
        model.customEnd = ago(5 * Self.day)
        #expect(model.selectedModelRef == Self.slow)
        model.rangePreset = .allTime
        #expect(model.selectedModelRef == Self.fast)

        // Clicking empty space in the table clears the choice.
        model.selectedModelRef = nil
        #expect(model.selectedModelRef == Self.slow)

        // A model with nothing long enough to chart can still be selected.
        model.selectedModelRef = Self.rare
        #expect(model.chartModel?.modelRef == Self.rare)
        #expect(model.speedPoints.isEmpty)
        #expect(model.trendPoints.isEmpty)
    }

    @Test("Models used equally often: the default is the first by name")
    func selectionTie() async {
        let model = await makeModel([.sample("org/zeta@r1"), .sample("org/alpha@r1")])
        #expect(model.selectedModelRef == "org/alpha@r1")
    }

    // MARK: Speed over time

    @Test("The chart has the responses, their rolling median, and the app updates")
    func chart() async {
        var records: [GenerationRecord] = []
        for index in 0..<12 {
            records.append(
                .sample(
                    Self.fast,
                    at: ago(Double(12 - index) * 3600),
                    speed: index == 3 ? 5 : (index < 6 ? 100 : 80),
                    appVersion: index < 6 ? "0.1.0" : "0.2.0"
                )
            )
        }
        let model = await makeModel(records)
        #expect(model.speedPoints.count == 12)
        #expect(model.speedPoints.map(\.id) == records.map(\.id))
        #expect(model.speedPoints[3].tokensPerSecond == 5)
        #expect(model.trendPoints.count == 12)
        #expect(model.trendPoints[3].tokensPerSecond == 100, "The slow response does not move the trend")
        #expect(model.trendPoints[11].tokensPerSecond == 80)
        #expect(model.versionChanges == [VersionChange(date: records[6].createdAt, appVersion: "0.2.0")])
    }

    @Test("A long history is drawn with a bounded number of marks")
    func thinning() async {
        let count = DashboardViewModel.maxChartPoints * 3
        let records = (0..<count).map { index in
            GenerationRecord.sample(Self.fast, at: ago(Double(count - index) * 60), speed: 50 + Double(index % 7))
        }
        let model = await makeModel(records)
        #expect(model.totals.responses == count)
        #expect(model.speedPoints.count == DashboardViewModel.maxChartPoints)
        #expect(model.trendPoints.count == DashboardViewModel.maxChartPoints)
        #expect(model.speedPoints.first?.id == records.first?.id)
        #expect(model.speedPoints.last?.id == records.last?.id)
        #expect(model.trendPoints.map(\.id) == model.speedPoints.map(\.id))
        // The median in the table is over every response, not the sample drawn.
        #expect(model.rows.first?.medianGenerationTPS == 53)
    }

    @Test("Hovering picks the nearest response and describes it")
    func hover() async throws {
        let model = await makeModel(sample)
        #expect(model.highlightedPoint == nil)

        model.hoveredDate = ago(5 * Self.day + 4000)
        let point = try #require(model.highlightedPoint)
        #expect(point.tokensPerSecond == 12)
        // 5 days before 2026-11-18 11:06:40 UTC.
        // Some system versions put a narrow no-break space before "AM".
        let detail = model.detail(for: point).replacing("\u{202F}", with: " ")
        #expect(detail == "12.0 tok/s · 200 tokens · Nov 13, 2026 at 11:06 AM")

        model.hoveredDate = ago(0)
        #expect(model.highlightedPoint?.tokensPerSecond == 8, "Past the last response, the last one")
        model.hoveredDate = ago(100 * Self.day)
        #expect(model.highlightedPoint?.tokensPerSecond == 10)

        // A different chart is not hovered yet.
        model.selectedModelRef = Self.fast
        #expect(model.hoveredDate == nil)
        #expect(model.highlightedPoint == nil)

        model.hoveredDate = ago(0)
        model.selectedModelRef = Self.rare
        #expect(model.highlightedPoint == nil, "Nothing to point at")
    }

    // MARK: Text

    @Test("Cells show a dash for what was not measured")
    func cellText() async {
        let model = await makeModel([])
        #expect(model.speedText(48.25) == "48.2 tok/s")
        #expect(model.speedText(2194.3) == "2,194.3 tok/s")
        #expect(model.speedText(nil) == "—")
        #expect(model.timeToFirstTokenText(400) == "0.4 s")
        #expect(model.timeToFirstTokenText(45) == "45 ms")
        #expect(model.timeToFirstTokenText(nil) == "—")
        #expect(model.countText(0) == "0")
        #expect(model.countText(1_234_567) == "1,234,567")
    }

    @Test("Total time is shown in at most two units")
    func totalTimeText() async {
        let model = await makeModel([])
        #expect(model.totalTimeText(milliseconds: 0) == "0s")
        #expect(model.totalTimeText(milliseconds: 45_000) == "45s")
        #expect(model.totalTimeText(milliseconds: 192_000) == "3m 12s")
        #expect(model.totalTimeText(milliseconds: 8_040_000) == "2h 14m")
        #expect(model.totalTimeText(milliseconds: 108_000_000) == "30h")
        #expect(model.totalTimeText(milliseconds: .nan) == "—")
        #expect(model.totalTimeText(milliseconds: .infinity) == "—")
        #expect(model.totalTimeText(milliseconds: -5) == "—")
    }

    @Test("The note under the charts states the rule the numbers follow")
    func medianNote() {
        #expect(DashboardViewModel.medianNote.contains("fewer than 8 tokens"))
        #expect(GenerationMetrics.minimumTokensForAverages == 8)
    }

    // MARK: Export

    @Test("Export is the whole table, whatever the filters show, read at that moment")
    func export() async throws {
        let sample = sample
        let model = await makeModel(sample)
        model.rangePreset = .last24Hours
        model.modelFilter = Self.fast
        #expect(model.rows.count == 1)
        #expect(model.exportData == nil)
        #expect(model.exportFilename == "LocalAgent-generations-2026-11-18")

        // A response recorded since the last read is in the export too.
        let latest = GenerationRecord.sample(Self.slow, at: Harness.now, anonymous: true)
        harness.reader.setRecords(sample + [latest])
        model.exportCSV()
        #expect(model.isPreparingExport)
        #expect(!model.canExport)
        model.exportCSV()
        await model.exportTask?.value

        #expect(!model.isPreparingExport)
        #expect(model.canExport)
        #expect(model.isExportPresented)
        #expect(harness.reader.recordReads == 2, "One read for the dashboard, one for the export; not doubled")
        let data = try #require(model.exportData)
        #expect(String(decoding: data, as: UTF8.self) == GenerationsCSV.text(for: sample + [latest]))
        #expect(model.exportMessage == nil)

        model.isExportPresented = false
        model.exportFinished(.success(URL(fileURLWithPath: "/tmp/export.csv")))
        #expect(model.exportMessage == "Exported 7 responses.")
        #expect(model.exportData == nil)
    }

    @Test("The export says how it ended: one response, a failed save, a dismissed panel")
    func exportOutcomes() async {
        let model = await makeModel([.sample(Self.fast)])
        model.exportCSV()
        await model.exportTask?.value
        model.exportFinished(.success(URL(fileURLWithPath: "/tmp/export.csv")))
        #expect(model.exportMessage == "Exported 1 response.")

        model.exportCSV()
        #expect(model.exportMessage == nil, "A new export clears the last outcome")
        await model.exportTask?.value
        model.exportFinished(.failure(FakeFailure()))
        #expect(model.exportMessage == DashboardViewModel.saveFailure)
        #expect(model.exportMessage?.contains(FakeFailure.secret) == false)
        #expect(model.exportData == nil)

        model.exportCSV()
        await model.exportTask?.value
        #expect(model.exportData != nil)
        model.exportCancelled()
        #expect(model.exportData == nil)
        #expect(model.exportMessage == nil)
    }

    @Test("If the table cannot be read for the export, no panel opens and the message says so")
    func exportReadFailure() async {
        let model = await makeModel(sample)
        harness.reader.setFailing(true)
        model.exportCSV()
        await model.exportTask?.value
        #expect(!model.isExportPresented)
        #expect(model.exportData == nil)
        #expect(model.exportMessage == DashboardViewModel.readFailure)
        #expect(!model.isPreparingExport)
    }

    @Test("The export file is named for the day in the user's calendar")
    func exportFilename() async throws {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        // 23:30 UTC on 5 January is already 6 January in Tokyo.
        let late = try #require(
            Calendar(identifier: .gregorian).date(
                from: DateComponents(timeZone: .gmt, year: 2027, month: 1, day: 5, hour: 23, minute: 30)
            )
        )
        let model = DashboardViewModel(reader: harness.reader, now: { late }, calendar: tokyo)
        #expect(model.exportFilename == "LocalAgent-generations-2027-01-06")
    }

    // MARK: Wiring

    @Test("Where the save panel was is not left in preferences, saved or cancelled")
    func exportForgetsPanelFolder() async {
        harness.reader.setRecords(sample)
        let model = harness.session.makeDashboard()
        await model.reload()
        model.exportCSV()
        await model.exportTask?.value
        harness.defaults.set("/Users/someone/Desktop", forKey: "NSNavLastRootDirectory")
        model.exportCancelled()
        #expect(harness.defaults.object(forKey: "NSNavLastRootDirectory") == nil)

        model.exportCSV()
        await model.exportTask?.value
        harness.defaults.set("/Users/someone/Desktop", forKey: "NSNavLastCurrentDirectory")
        model.exportFinished(.success(URL(fileURLWithPath: "/tmp/export.csv")))
        #expect(harness.defaults.object(forKey: "NSNavLastCurrentDirectory") == nil)
        #expect(model.exportMessage == "Exported 6 responses.")
    }

    @Test("The session builds the dashboard over the metrics reader, with the app's clock")
    func sessionFactory() async {
        harness.reader.setRecords(sample)
        let model = harness.session.makeDashboard()
        await model.reload()
        #expect(model.state == .content)
        #expect(model.exportFilename == "LocalAgent-generations-2026-11-18")
        #expect(harness.log.all.isEmpty, "It asked nothing of the chat library, the stores or the engine")
        #expect(harness.anonymousStores.all.isEmpty)
    }
}

/// A clock a test can move forward.
private final class MovableClock: Sendable {
    private let date: Mutex<Date>

    init(_ date: Date) {
        self.date = Mutex(date)
    }

    var now: Date { date.withLock { $0 } }

    func set(_ date: Date) {
        self.date.withLock { $0 = date }
    }
}
