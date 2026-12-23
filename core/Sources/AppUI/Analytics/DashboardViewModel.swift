import AppCore
import Foundation
import Observation
import Persistence

/// One of the totals across the top of the dashboard.
struct DashboardTile: Identifiable, Hashable {
    var label: String
    var value: String

    var id: String { label }
}

/// A choice in the dashboard's model menu.
struct DashboardModelOption: Identifiable, Hashable {
    var modelRef: String
    var name: String

    var id: String { modelRef }
}

/// What the dashboard can export: each is one table, whole.
enum AnalyticsExport: String, CaseIterable, Hashable, Sendable {
    /// The `generations` table: one row per response.
    case responses
    /// The `tool_runs` table: one row per tool call.
    case toolCalls

    /// What the export control calls it.
    var title: String {
        switch self {
        case .responses: "Responses…"
        case .toolCalls: "Tool Calls…"
        }
    }

    /// The table's name, which is in the name of the file.
    var table: String {
        switch self {
        case .responses: "generations"
        case .toolCalls: "tool-runs"
        }
    }
}

/// What the window says where the responses would be, when it has tool calls to show and no
/// response: the Tools section follows the date range alone, so it can have rows when the
/// model table has none. See docs/spec/analytics.md, "Dashboard".
struct ResponsesNotice: Hashable, Sendable {
    var title: String
    var message: String
    /// The symbol beside the title.
    var systemImage: String
    /// Whether the filters are what hides the responses, so that showing all of them is
    /// offered.
    var offersReset: Bool

    /// No response was ever recorded; only tool calls were.
    static let noneRecorded = ResponsesNotice(
        title: "No Responses Yet",
        message: "Speed and token counts appear here once a model has answered. "
            + "The tool calls recorded so far are below.",
        systemImage: "chart.xyaxis.line",
        offersReset: false
    )

    /// There are responses, and the filters show none of them.
    static let noMatches = ResponsesNotice(
        title: "No Matching Responses",
        message: "No response was recorded for this date range, model and origin. "
            + "The tool calls of the date range are below: only the date range applies to them.",
        systemImage: "line.3.horizontal.decrease.circle",
        offersReset: true
    )
}

/// The analytics dashboard window. See docs/spec/analytics.md, "Dashboard".
///
/// It reads every `generations` row through `MetricsReader` (the database work happens off
/// the main actor, in `Persistence`), follows the reader's change signal, and summarizes the
/// rows in memory with `GenerationAnalytics`. A year of heavy use is tens of thousands of
/// small rows, which takes a few milliseconds to summarize, so changing a filter recomputes
/// on the spot.
///
/// Everything shown comes from those rows, which hold no conversation text and no reference
/// to a chat. Responses from anonymous chats are counted like any other and are not marked.
@MainActor
@Observable
final class DashboardViewModel {
    enum State: Hashable {
        /// Nothing has been read yet.
        case loading
        /// The rows could not be read.
        case failed
        /// There are no rows at all: no response and no tool call.
        case empty
        /// There are rows, but the filters show none of them: no response in the chosen
        /// date range, model and origin, and no tool call in the date range.
        case noMatches
        /// There is something to show: responses, tool calls, or both. With tool calls
        /// alone, `responsesNotice` says why the responses are not there.
        case content
    }

    static let readFailure = "The analytics could not be read."
    static let saveFailure = "The file could not be saved."
    static let medianNote =
        "Speeds are medians. Responses with fewer than \(GenerationMetrics.minimumTokensForAverages) tokens "
        + "are counted in the totals but left out of the medians and the chart."
    static let imageNote =
        "Responses to prompts with images are left out of prompt speed and time to first token, because "
        + "processing an image is not processing text. Their medians are under With Images."
    static let toolsSubtitle =
        "All models: a tool call is recorded without its model, so only the date range applies."
    static let toolNote =
        "Rejected is the share of the tool calls a model wrote that could not be accepted as written."
    /// The speed-over-time chart draws at most this many responses, evenly sampled.
    static let maxChartPoints = 1000

    @ObservationIgnored private let reader: any MetricsReader
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private let formatter: StatsFormatter
    @ObservationIgnored private(set) var exportTask: Task<Void, Never>?
    /// Every row, oldest first, and the part of it the filter shows.
    @ObservationIgnored private var records: [GenerationRecord] = []
    @ObservationIgnored private var filtered: [GenerationRecord] = []
    @ObservationIgnored private var summaries: [ModelSummary] = []
    @ObservationIgnored private var exportedCount = 0
    @ObservationIgnored private var exporting = AnalyticsExport.responses
    /// Every tool call's row, oldest first.
    @ObservationIgnored private var toolRuns: [ToolRunRecord] = []

    private var hasLoaded = false
    private var loadFailed = false
    private var hasRecords = false
    /// Whether any tool call was recorded at all, whatever the filters show.
    private(set) var hasToolRuns = false
    /// The Tools section: one row per kind of tool with calls in the date range.
    private(set) var toolRows: [ToolKindSummary] = []
    /// Where the rows were asked for, whatever the filters show: a window, and whichever of
    /// scheduled tasks and historical Quick Ask responses have rows.
    private(set) var originOptions: [GenerationOrigin] = [.window]
    /// Whether any row at all was asked somewhere other than a window. Only then is there
    /// a choice of origin to offer.
    var hasSeveralOrigins: Bool { originOptions.count > 1 }
    private var filter = AnalyticsFilter()
    private var preset = AnalyticsRangePreset.allTime
    private var customDays: (start: Date, end: Date)
    private var sorting = [ModelTableSort.initial(.generationSpeed)]
    private var chosenModelRef: String?
    @ObservationIgnored private var names: [String: String] = [:]

    /// Every model with a row, by name: the choices in the model menu.
    private(set) var modelOptions: [DashboardModelOption] = []
    /// The model table, in the chosen order.
    private(set) var rows: [ModelSummary] = []
    private(set) var totals = AnalyticsTotals()
    /// The model the speed-over-time chart is showing.
    private(set) var chartModel: ModelSummary?
    private(set) var speedPoints: [SpeedPoint] = []
    private(set) var trendPoints: [SpeedPoint] = []
    private(set) var versionChanges: [VersionChange] = []

    /// Where the pointer is over the speed-over-time chart, as a date on its axis.
    var hoveredDate: Date?

    /// The CSV waiting to be saved, while the save panel is up.
    private(set) var exportData: Data?
    private(set) var isPreparingExport = false
    /// The outcome of the last export, shown beside the button.
    private(set) var exportMessage: String?
    /// Whether the save panel is showing.
    var isExportPresented = false
    /// Takes out of preferences where the save panel was, once it has closed, so that the
    /// next panel does not open in the folder of the last export (docs/spec/ui.md).
    @ObservationIgnored private let forgetPanelFolder: @MainActor () -> Void

    init(
        reader: any MetricsReader,
        now: @escaping @Sendable () -> Date,
        calendar: Calendar,
        locale: Locale = .autoupdatingCurrent,
        forgetPanelFolder: @escaping @MainActor () -> Void = {}
    ) {
        self.reader = reader
        self.now = now
        self.calendar = calendar
        self.locale = locale
        self.forgetPanelFolder = forgetPanelFolder
        formatter = StatsFormatter(locale: locale)
        // Until changed, the custom range is the last seven days, today included.
        let today = now()
        customDays = (today.addingTimeInterval(-6 * 86_400), today)
    }

    // MARK: Reading

    /// Reads the rows, then reads them again whenever a response is recorded or analytics
    /// are deleted, until the surrounding task is cancelled.
    func run() async {
        // Subscribed before the first read, so a change during it is not missed.
        let changes = reader.changes()
        await reload()
        for await _ in changes {
            await reload()
        }
    }

    /// A failed read shows the failure instead of numbers that may be out of date.
    func reload() async {
        do {
            records = try await reader.allRecords()
            toolRuns = try await reader.allToolRuns()
            loadFailed = false
        } catch {
            records = []
            toolRuns = []
            loadFailed = true
        }
        hasToolRuns = !toolRuns.isEmpty
        hasLoaded = true
        hasRecords = !records.isEmpty
        names = GenerationAnalytics.displayNames(for: records.map(\.modelRef))
        modelOptions = names.map { DashboardModelOption(modelRef: $0.key, name: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // A model whose rows are all gone can no longer be filtered on.
        if let modelRef = filter.modelRef, names[modelRef] == nil {
            filter.modelRef = nil
        }
        // With no response left from anywhere but a window the choice is not offered, so
        // it must not stay in force unseen. Nor may a choice whose last response is gone.
        let asked = Set(records.map(\.metrics.origin))
        originOptions = GenerationOrigin.allCases.filter { $0 == .window || asked.contains($0) }
        if let origin = filter.origin, !hasSeveralOrigins || !originOptions.contains(origin) {
            filter.origin = nil
        }
        recompute()
    }

    /// The Tools section is governed by the date range only, so the window has content
    /// whenever either part has: a model or origin filter that matches no response does
    /// not hide the tool calls of the date range.
    var state: State {
        if !hasLoaded { return .loading }
        if loadFailed { return .failed }
        if !hasRecords && !hasToolRuns { return .empty }
        return showsResponses || showsTools ? .content : .noMatches
    }

    /// Whether the parts about responses are shown: the totals, the model table, the
    /// charts and the notes under them. They are when a response is in view.
    var showsResponses: Bool { !rows.isEmpty }

    /// What stands in for those parts when the window has only tool calls to show, or
    /// `nil` when responses are in view. It is confined to the responses: the Tools
    /// section is shown under it.
    var responsesNotice: ResponsesNotice? {
        if showsResponses { return nil }
        return hasRecords ? .noMatches : .noneRecorded
    }

    // MARK: Filters

    var rangePreset: AnalyticsRangePreset {
        get { preset }
        set {
            preset = newValue
            applyRange()
        }
    }

    /// The first day of the custom range. Only used while the preset is `.custom`.
    var customStart: Date {
        get { customDays.start }
        set {
            customDays.start = newValue
            applyRange()
        }
    }

    /// The last day of the custom range, included.
    var customEnd: Date {
        get { customDays.end }
        set {
            customDays.end = newValue
            applyRange()
        }
    }

    var isCustomRange: Bool { preset == .custom }

    /// The only model shown, or `nil` for all of them.
    var modelFilter: String? {
        get { filter.modelRef }
        set {
            filter.modelRef = newValue
            recompute()
        }
    }

    /// Where the responses shown were asked for: in a window, in the former panel, by a
    /// scheduled task, or `nil` for all of them. The choice is offered only when some
    /// response was asked somewhere other than a window (`hasSeveralOrigins`); without
    /// any, every response is a window's. The choices after "all" are `originOptions`.
    var originFilter: GenerationOrigin? {
        get { filter.origin }
        set {
            filter.origin = hasSeveralOrigins ? newValue : nil
            recompute()
        }
    }

    /// What the origin menu calls a choice. "All" is named for what it covers: "Windows
    /// and Quick Ask", or all three.
    func originLabel(_ origin: GenerationOrigin?) -> String {
        switch origin {
        case nil:
            let names = originOptions.map(originLabel)
            return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        case .window: return "Windows"
        case .quickAsk: return "Quick Ask"
        case .scheduledTask: return "Scheduled Tasks"
        }
    }

    var isFiltered: Bool { filter != AnalyticsFilter() }

    func resetFilters() {
        preset = .allTime
        filter = AnalyticsFilter()
        recompute()
    }

    private func applyRange() {
        filter.range =
            switch preset {
            case .last24Hours: .last24Hours
            case .last7Days: .last7Days
            case .last30Days: .last30Days
            case .allTime: .allTime
            case .custom: .custom(from: customDays.start, to: customDays.end)
            }
        recompute()
    }

    // MARK: Table

    /// The table's sort order. The table puts the column whose header was clicked first.
    var sortOrder: [ModelTableSort] {
        get { sorting }
        set {
            sorting = newValue
            rows = summaries.sorted(using: sorting)
        }
    }

    /// The selected row, which is the model the speed-over-time chart shows. With nothing
    /// chosen, or when the chosen model is not in the table, it is the most-used model.
    var selectedModelRef: String? {
        get { chartModel?.modelRef }
        set {
            chosenModelRef = newValue
            updateChart()
        }
    }

    /// The short name of a model, or nothing for a model with no rows.
    func modelName(_ modelRef: String?) -> String {
        modelRef.flatMap { names[$0] } ?? ""
    }

    func speedText(_ tokensPerSecond: Double?) -> String {
        formatter.speed(tokensPerSecond) ?? StatsFormatter.missing
    }

    func timeToFirstTokenText(_ milliseconds: Double?) -> String {
        milliseconds.map(formatter.duration(milliseconds:)) ?? StatsFormatter.missing
    }

    func countText(_ count: Int) -> String {
        count.formatted(.number.locale(locale))
    }

    /// A share as a percentage, or a dash when there is nothing to take a share of.
    func shareText(_ fraction: Double?) -> String {
        formatter.share(fraction) ?? StatsFormatter.missing
    }

    /// The counts behind a model's rejection rate, for its tooltip: `3 of 40 tool calls rejected`.
    func toolCallsHelp(for row: ModelSummary) -> String {
        let written = row.toolCalls + row.toolCallsRejected
        return
            "\(countText(row.toolCallsRejected)) of \(countText(written)) tool \(written == 1 ? "call" : "calls") rejected"
    }

    // The table stays readable by not showing a column that is empty for every row in view.

    /// Whether any model in view has responses to prompts with images, and so medians of
    /// prompt speed and time to first token for them.
    var showsImageColumn: Bool {
        rows.contains { $0.medianImagePromptTPS != nil || $0.medianImageTTFTMs != nil }
    }

    /// A model's two medians over its responses to prompts with images, in one cell:
    /// `154.6 tok/s · 3.8 s`. A dash for a model with no such response.
    func imageTurnsText(for row: ModelSummary) -> String {
        guard row.medianImagePromptTPS != nil || row.medianImageTTFTMs != nil else { return StatsFormatter.missing }
        return [speedText(row.medianImagePromptTPS), timeToFirstTokenText(row.medianImageTTFTMs)]
            .joined(separator: StatsFormatter.separator)
    }

    /// Whether any model in view wrote a tool call, and so has a rejection rate.
    var showsToolColumn: Bool {
        rows.contains { $0.toolRejectionRate != nil }
    }

    /// What is said under the charts about how the numbers are made: always the rule for
    /// medians, and a line for each optional column that is showing.
    var notes: [String] {
        [Self.medianNote]
            + (showsImageColumn ? [Self.imageNote] : [])
            + (showsToolColumn ? [Self.toolNote] : [])
    }

    /// A long duration in at most two units, for example `2h 14m` or `45s`.
    func totalTimeText(milliseconds: Double) -> String {
        guard milliseconds.isFinite, milliseconds >= 0 else { return StatsFormatter.missing }
        return Duration.seconds(milliseconds / 1000).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2).locale(locale)
        )
    }

    // MARK: Totals

    /// The tool tiles appear only when a response in view was offered tools. They count
    /// calls; which tools were called is not something a metrics row knows.
    var tiles: [DashboardTile] {
        var tiles = [
            DashboardTile(label: "Responses", value: countText(totals.responses)),
            DashboardTile(label: "Tokens generated", value: countText(totals.outputTokens)),
            DashboardTile(label: "Time generating", value: totalTimeText(milliseconds: totals.generationMs)),
            DashboardTile(label: "Models", value: countText(totals.models)),
        ]
        if totals.responsesOfferedTools > 0 {
            tiles.append(DashboardTile(label: "Tool calls", value: countText(totals.toolCalls)))
            tiles.append(DashboardTile(label: "Tool calls rejected", value: shareText(totals.toolRejectionRate)))
        }
        return tiles
    }

    // MARK: Speed over time

    /// The response nearest the pointer.
    var highlightedPoint: SpeedPoint? {
        guard let hoveredDate else { return nil }
        return speedPoints.min {
            abs($0.date.timeIntervalSince(hoveredDate)) < abs($1.date.timeIntervalSince(hoveredDate))
        }
    }

    /// What the chart says about one response: its speed, its length and when it was made.
    func detail(for point: SpeedPoint) -> String {
        let when = point.date.formatted(
            Date.FormatStyle(
                date: .abbreviated,
                time: .shortened,
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
        )
        return [speedText(point.tokensPerSecond), formatter.tokens(point.outputTokens), when]
            .joined(separator: StatsFormatter.separator)
    }

    // MARK: Tools

    /// Whether the Tools section is shown: only when a tool call falls in the date range.
    var showsTools: Bool { !toolRows.isEmpty }

    /// What a kind of tool is called in the Tools section.
    func toolLabel(_ kind: ToolRunKind) -> String {
        ToolRunAnalytics.label(kind)
    }

    /// A tool's median running time, or a dash for a kind none of whose calls ran.
    func toolDurationText(_ milliseconds: Double?) -> String {
        milliseconds.map(formatter.span(milliseconds:)) ?? StatsFormatter.missing
    }

    // MARK: Export

    /// Whether the export control is on: some table has rows, and no export is being
    /// prepared.
    var canExport: Bool { AnalyticsExport.allCases.contains(where: canExport) }

    /// Whether one table can be exported now. Each export goes by its own table's rows:
    /// the tool calls can be exported when no response is recorded, and the other way
    /// round. What the filters show does not matter: an export is the whole table.
    func canExport(_ export: AnalyticsExport) -> Bool {
        let hasRows =
            switch export {
            case .responses: hasRecords
            case .toolCalls: hasToolRuns
            }
        return hasRows && !isPreparingExport
    }

    /// What the export control offers: the responses always, and the tool calls once there
    /// are any. With both it is a menu, in which a table without rows is listed and off
    /// (`canExport(_:)`).
    var exportChoices: [AnalyticsExport] { hasToolRuns ? AnalyticsExport.allCases : [.responses] }

    /// `LocalAgent-generations-2026-11-21`, or `LocalAgent-tool-runs-2026-11-21` for the
    /// tool calls; the save panel adds the extension.
    var exportFilename: String {
        let today = now()
        let parts = [Calendar.Component.year, .month, .day].map { component in
            String(format: "%02d", calendar.component(component, from: today))
        }
        return "LocalAgent-\(exporting.table)-" + parts.joined(separator: "-")
    }

    /// Export CSV was chosen. The export is one whole table, whatever the filters show,
    /// read again at this moment: `generations`, or `tool_runs` when the tool calls were
    /// asked for.
    func exportCSV(_ export: AnalyticsExport = .responses) {
        guard canExport(export) else { return }
        isPreparingExport = true
        exportMessage = nil
        exporting = export
        exportTask = Task {
            await prepareExport(export)
            isPreparingExport = false
        }
    }

    private func prepareExport(_ export: AnalyticsExport) async {
        do {
            switch export {
            case .responses:
                let records = try await reader.allRecords()
                exportData = await Self.encode(records)
                exportedCount = records.count
            case .toolCalls:
                let runs = try await reader.allToolRuns()
                exportData = await Self.encode(runs)
                exportedCount = runs.count
            }
            isExportPresented = true
        } catch {
            exportMessage = Self.readFailure
        }
    }

    /// The save panel finished with a file or an error.
    func exportFinished(_ result: Result<URL, any Error>) {
        forgetPanelFolder()
        switch result {
        case .success:
            let noun =
                switch exporting {
                case .responses: exportedCount == 1 ? "response" : "responses"
                case .toolCalls: exportedCount == 1 ? "tool call" : "tool calls"
                }
            exportMessage = "Exported \(countText(exportedCount)) \(noun)."
        case .failure:
            exportMessage = Self.saveFailure
        }
        exportData = nil
    }

    /// The save panel was dismissed without saving.
    func exportCancelled() {
        forgetPanelFolder()
        exportData = nil
    }

    /// Building the text is off the main actor: the table can be large.
    @concurrent
    private nonisolated static func encode(_ records: [GenerationRecord]) async -> Data {
        Data(GenerationsCSV.text(for: records).utf8)
    }

    @concurrent
    private nonisolated static func encode(_ runs: [ToolRunRecord]) async -> Data {
        Data(ToolRunsCSV.text(for: runs).utf8)
    }

    // MARK: Private

    /// Summarizes the rows the filter shows. The presets end "now", which is read each time.
    private func recompute() {
        filtered = filter.apply(to: records, now: now(), calendar: calendar)
        summaries = GenerationAnalytics.summaries(of: filtered, names: names)
        totals = GenerationAnalytics.totals(of: filtered)
        rows = summaries.sorted(using: sorting)
        // A tool call's row has a time and no model or origin: only the date range applies.
        toolRows = ToolRunAnalytics.summaries(
            of: ToolRunAnalytics.runs(toolRuns, in: filter.range, now: now(), calendar: calendar)
        )
        updateChart()
    }

    private func updateChart() {
        chartModel =
            summaries.first { $0.modelRef == chosenModelRef }
            ?? summaries.sorted(using: ModelTableSort(column: .responses, order: .reverse)).first
        let series = chartModel.map { GenerationAnalytics.speedSeries(of: filtered, modelRef: $0.modelRef) } ?? []
        versionChanges = GenerationAnalytics.versionChanges(in: series)
        speedPoints = GenerationAnalytics.thinned(series, to: Self.maxChartPoints)
        trendPoints = GenerationAnalytics.thinned(GenerationAnalytics.trend(of: series), to: Self.maxChartPoints)
        hoveredDate = nil
    }
}

extension AppSession {
    /// The dashboard reads metrics only: it is given no chat library and no chat store.
    func makeDashboard() -> DashboardViewModel {
        let preferences = environment.preferences
        return DashboardViewModel(
            reader: environment.metricsReader,
            now: environment.now,
            calendar: environment.calendar,
            forgetPanelFolder: { preferences.forgetOpenPanelFolder() }
        )
    }
}
