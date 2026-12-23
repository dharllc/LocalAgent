import AppCore
import AppKit
import Foundation
import UniformTypeIdentifiers

/// The Analytics window, for a renderer that draws it itself.
///
/// It holds a `DashboardViewModel` for as long as the renderer's window is open. Every number
/// and every formatted value in the snapshot is the view model's own: nothing is computed
/// again here or in the renderer.
///
/// Like the dashboard it describes, the payload holds numbers from the `generations` and
/// `tool_runs` rows and nothing else: no chat, no text, no server and no tool of one.
@MainActor
final class ElectronAnalytics {
    typealias Object = [String: Any]

    private let session: AppSession
    private let snapshots: SurfaceSnapshots
    private var model: DashboardViewModel?
    /// The model following the stored metrics while the window is open.
    private var watch: Task<Void, Never>?
    private var panel: NSSavePanel?

    init(session: AppSession, emit: @escaping ElectronSurfaces.Emit) {
        self.session = session
        snapshots = SurfaceSnapshots(surface: "analytics", emit: emit)
    }

    private var calendar: Calendar { session.environment.calendar }

    // MARK: The window

    private func open() {
        guard model == nil else { return }
        let model = session.makeDashboard()
        self.model = model
        watch = Task { await model.run() }
    }

    private func close() {
        guard model != nil else { return }
        watch?.cancel()
        watch = nil
        panel?.cancel(nil)
        model = nil
        snapshots.forget()
    }

    // MARK: Commands

    func handle(_ command: String, _ args: SurfaceArguments) async throws -> Any {
        switch command {
        case "analytics.open":
            open()
            return NSNull()
        case "analytics.close":
            close()
            return NSNull()
        default:
            break
        }
        guard let model else { throw SurfaceError.closed }
        switch command {
        case "analytics.snapshot":
            return snapshots.read { makeSnapshot(model) }
        case "analytics.refresh":
            await model.reload()
        case "analytics.setRange":
            guard let preset = AnalyticsRangePreset(rawValue: try args.string("preset")) else {
                throw SurfaceError.badArguments
            }
            model.rangePreset = preset
        case "analytics.setCustomRange":
            // Whole days in the user's calendar, as the date pickers give them.
            if let start = try day(args, "start") { model.customStart = start }
            if let end = try day(args, "end") { model.customEnd = end }
        case "analytics.setModel":
            let modelRef = try args.optionalString("modelRef")
            guard modelRef == nil || model.modelOptions.contains(where: { $0.modelRef == modelRef }) else {
                throw SurfaceError.badArguments
            }
            model.modelFilter = modelRef
        case "analytics.setOrigin":
            let origin = try args.optionalString("origin").map { name -> GenerationOrigin in
                guard let origin = GenerationOrigin(rawValue: name) else { throw SurfaceError.badArguments }
                return origin
            }
            model.originFilter = origin
        case "analytics.resetFilters":
            model.resetFilters()
        case "analytics.sort":
            try sort(args, model)
        case "analytics.selectModel":
            model.selectedModelRef = try args.optionalString("modelRef")
        case "analytics.export":
            await export(try exportKind(args), from: model, to: nil)
        case "analytics.exportTo":
            // Only the main process sends this, with a path it chose itself.
            await export(try exportKind(args), from: model, to: try args.path("path"))
        default:
            throw SurfaceError.unknownCommand
        }
        return NSNull()
    }

    private func exportKind(_ args: SurfaceArguments) throws -> AnalyticsExport {
        guard
            let kind = AnalyticsExport(rawValue: try args.optionalString("kind") ?? AnalyticsExport.responses.rawValue)
        else { throw SurfaceError.badArguments }
        return kind
    }

    /// A header was clicked, as in the native table: the column goes first, in the order a
    /// first click gives it, and a second click on the leading column turns it round.
    private func sort(_ args: SurfaceArguments, _ model: DashboardViewModel) throws {
        guard let column = ModelTableSort.Column(rawValue: try args.string("column")) else {
            throw SurfaceError.badArguments
        }
        var sort = ModelTableSort.initial(column)
        if let ascending = args.values["ascending"] as? Bool {
            sort.order = ascending ? .forward : .reverse
        } else if let leading = model.sortOrder.first, leading.column == column {
            sort.order = leading.order == .forward ? .reverse : .forward
        }
        model.sortOrder = [sort] + model.sortOrder.filter { $0.column != column }
    }

    // MARK: Days

    /// `2026-11-21` as that day in the user's calendar.
    private func day(_ args: SurfaceArguments, _ key: String) throws -> Date? {
        guard let text = try args.optionalString(key) else { return nil }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [4, 2, 2], let year = Int(parts[0]), let month = Int(parts[1]),
            let day = Int(parts[2]),
            let date = calendar.date(from: DateComponents(year: year, month: month, day: day))
        else { throw SurfaceError.badArguments }
        return date
    }

    private func day(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: Export

    /// Export CSV: the view model reads the whole table again and builds the file, and the
    /// system's save panel says where it goes.
    /// The command returns when the panel is up; the snapshot says how the export ended.
    private func export(_ kind: AnalyticsExport, from model: DashboardViewModel, to destination: URL?) async {
        guard panel == nil, !model.isExportPresented, model.canExport(kind) else { return }
        model.exportCSV(kind)
        await model.exportTask?.value
        // A read that failed is reported by the model, and there is nothing to save.
        guard model.isExportPresented, let data = model.exportData else { return }
        guard self.model === model else {
            model.isExportPresented = false
            model.exportCancelled()
            return
        }
        if let destination {
            finish(model, writing: data, to: destination)
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = model.exportFilename
        panel.canCreateDirectories = true
        self.panel = panel
        snapshots.changed()
        panel.begin { [weak self] response in
            self?.panel = nil
            // Finishing takes where the panel was out of preferences (`exportFinished`,
            // `exportCancelled`).
            self?.finish(model, writing: data, to: response == .OK ? panel.url : nil)
            self?.snapshots.changed()
        }
    }

    private func finish(_ model: DashboardViewModel, writing data: Data, to destination: URL?) {
        model.isExportPresented = false
        guard let destination else {
            model.exportCancelled()
            return
        }
        model.exportFinished(Result { try data.write(to: destination, options: .atomic) }.map { destination })
    }

    // MARK: Snapshot

    private func makeSnapshot(_ model: DashboardViewModel) -> Object {
        var state: Object = [
            "surface": "analytics",
            "version": session.environment.appVersion,
            "appearance": session.environment.preferences.appearance.rawValue,
            "state": Self.name(of: model.state),
            "filters": filters(model),
            "export": exportState(model),
            "showsResponses": model.showsResponses,
            "showsTools": model.showsTools,
            "readFailure": DashboardViewModel.readFailure,
        ]
        if model.showsResponses {
            state["tiles"] = model.tiles.map { ["label": $0.label, "value": $0.value] }
            state["table"] = table(model)
            state["speedOverTime"] = speedOverTime(model)
            state["notes"] = model.notes
        }
        // Stands where the responses would be, over the Tools section: only when the window
        // has tool calls to show and no response. The states without content have words of
        // their own.
        if model.state == .content {
            state["responsesNotice"] = model.responsesNotice.map {
                [
                    "title": $0.title, "message": $0.message, "systemImage": $0.systemImage,
                    "offersReset": $0.offersReset,
                ] as Object
            }
        }
        if model.showsTools {
            state["tools"] =
                [
                    "subtitle": DashboardViewModel.toolsSubtitle,
                    "rows": model.toolRows.map { tool(model, $0) },
                ] as Object
        }
        return state
    }

    private static func name(of state: DashboardViewModel.State) -> String {
        switch state {
        case .loading: "loading"
        case .failed: "failed"
        case .empty: "empty"
        case .noMatches: "noMatches"
        case .content: "content"
        }
    }

    private func filters(_ model: DashboardViewModel) -> Object {
        var state: Object = [
            "range": model.rangePreset.rawValue,
            "rangeOptions": AnalyticsRangePreset.allCases.map { ["id": $0.rawValue, "label": $0.label] },
            "isCustomRange": model.isCustomRange,
            "customStart": day(model.customStart),
            "customEnd": day(model.customEnd),
            "modelOptions": model.modelOptions.map { ["modelRef": $0.modelRef, "name": $0.name] },
            "isFiltered": model.isFiltered,
        ]
        state["model"] = model.modelFilter
        // Offered when there are scheduled or historical panel responses.
        if model.hasSeveralOrigins {
            var origin: Object = [
                "allLabel": model.originLabel(nil),
                "options": model.originOptions.map { ["id": $0.rawValue, "label": model.originLabel($0)] },
            ]
            origin["value"] = model.originFilter?.rawValue
            state["origin"] = origin
        }
        return state
    }

    private func exportState(_ model: DashboardViewModel) -> Object {
        var state: Object = [
            "canExport": model.canExport,
            "preparing": model.isPreparingExport,
            "saving": panel != nil,
            // One choice is a button; two are a menu.
            "choices": model.exportChoices.map {
                ["id": $0.rawValue, "title": $0.title, "enabled": model.canExport($0)] as Object
            },
        ]
        state["message"] = model.exportMessage
        return state
    }

    /// The model table: the columns that are showing, in their order, and for each row the
    /// text of every cell with the number behind it.
    private func table(_ model: DashboardViewModel) -> Object {
        var columns: [ModelTableSort.Column] = [.name, .generationSpeed, .promptSpeed, .timeToFirstToken]
        // The table does not show a column that is empty for every row in view.
        if model.showsImageColumn { columns.append(.imageTimeToFirstToken) }
        if model.showsToolColumn { columns.append(.toolRejectionRate) }
        columns += [.responses, .outputTokens, .generationTime]
        var state: Object = [
            "columns": columns.map(\.rawValue),
            "rows": model.rows.map { row -> Object in
                var cells: [String: String] = [
                    "name": row.name,
                    "generationSpeed": model.speedText(row.medianGenerationTPS),
                    "promptSpeed": model.speedText(row.medianPromptTPS),
                    "timeToFirstToken": model.timeToFirstTokenText(row.medianTTFTMs),
                    "responses": model.countText(row.responses),
                    "outputTokens": model.countText(row.outputTokens),
                    "generationTime": model.totalTimeText(milliseconds: row.generationMs),
                ]
                var values: Object = ["responses": row.responses, "outputTokens": row.outputTokens]
                values["generationSpeed"] = surfaceNumber(row.medianGenerationTPS)
                values["promptSpeed"] = surfaceNumber(row.medianPromptTPS)
                values["timeToFirstToken"] = surfaceNumber(row.medianTTFTMs)
                values["generationTime"] = surfaceNumber(row.generationMs)
                var item: Object = [
                    "modelRef": row.modelRef, "selected": row.modelRef == model.selectedModelRef,
                ]
                if model.showsImageColumn {
                    cells["imageTimeToFirstToken"] = model.imageTurnsText(for: row)
                    values["imageTimeToFirstToken"] = surfaceNumber(row.medianImageTTFTMs)
                    values["imagePromptSpeed"] = surfaceNumber(row.medianImagePromptTPS)
                }
                if model.showsToolColumn {
                    cells["toolRejectionRate"] = model.shareText(row.toolRejectionRate)
                    values["toolRejectionRate"] = surfaceNumber(row.toolRejectionRate)
                    item["toolCallsHelp"] = model.toolCallsHelp(for: row)
                }
                item["cells"] = cells
                item["values"] = values
                return item
            },
        ]
        if let sort = model.sortOrder.first {
            state["sort"] = ["column": sort.column.rawValue, "ascending": sort.order == .forward] as Object
        }
        state["selected"] = model.selectedModelRef
        return state
    }

    /// The speed of each response of one model, with the rolling median through them and
    /// the places the app's version changed. Times are milliseconds since 1970.
    private func speedOverTime(_ model: DashboardViewModel) -> Object {
        var state: Object = [
            "modelOptions": model.rows.map { ["modelRef": $0.modelRef, "name": $0.name] },
            "points": model.speedPoints.compactMap { point -> Object? in
                guard let speed = surfaceNumber(point.tokensPerSecond) else { return nil }
                return [
                    "id": point.id.uuidString, "time": Self.milliseconds(point.date), "tokensPerSecond": speed,
                    "outputTokens": point.outputTokens, "appVersion": point.appVersion,
                    // What the native chart says about the response under the pointer.
                    "detail": model.detail(for: point),
                ]
            },
            "trend": model.trendPoints.compactMap { point -> Object? in
                guard let speed = surfaceNumber(point.tokensPerSecond) else { return nil }
                return ["time": Self.milliseconds(point.date), "tokensPerSecond": speed]
            },
            "versionChanges": model.versionChanges.map {
                ["time": Self.milliseconds($0.date), "appVersion": $0.appVersion] as Object
            },
        ]
        state["model"] = model.chartModel.map { ["modelRef": $0.modelRef, "name": $0.name] }
        return state
    }

    private static func milliseconds(_ date: Date) -> Double {
        (date.timeIntervalSince1970 * 1000).rounded()
    }

    private func tool(_ model: DashboardViewModel, _ row: ToolKindSummary) -> Object {
        var item: Object = [
            "kind": row.kind.rawValue, "label": model.toolLabel(row.kind),
            "calls": row.calls, "callsText": model.countText(row.calls),
            "medianText": model.toolDurationText(row.medianDurationMs),
            "errors": row.errors, "errorsText": model.shareText(row.errorShare),
            "denied": row.denied, "deniedText": model.shareText(row.deniedShare),
            "malformed": row.malformed, "malformedText": model.shareText(row.malformedShare),
        ]
        item["medianDurationMs"] = surfaceNumber(row.medianDurationMs)
        return item
    }
}
