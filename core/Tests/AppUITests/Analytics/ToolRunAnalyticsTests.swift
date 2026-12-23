import AppCore
import Foundation
import Synchronization
import Testing

@testable import AppUI

extension ToolRunRecord {
    /// A `tool_runs` row.
    static func sample(
        _ kind: ToolRunKind = .readFile,
        _ outcome: ToolRunOutcome = .done,
        ms: Double? = 100,
        at date: Date = Harness.now,
        anonymous: Bool = false,
        id: UUID = UUID()
    ) -> ToolRunRecord {
        ToolRunRecord(
            id: id,
            createdAt: date,
            run: ToolRun(kind: kind, outcome: outcome, durationMs: ms),
            anonymous: anonymous,
            appVersion: "0.1.0"
        )
    }
}

@Suite("ToolRunAnalytics", .hangBackstop)
struct ToolRunAnalyticsTests {
    private static let day: TimeInterval = 86_400
    private func ago(_ seconds: TimeInterval) -> Date { Harness.now.addingTimeInterval(-seconds) }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    @Test("One row per kind: calls, the median time of the calls that ran, and how the calls ended")
    func summaries() throws {
        let runs: [ToolRunRecord] = [
            .sample(.readFile, .done, ms: 10),
            .sample(.readFile, .done, ms: 30),
            .sample(.readFile, .error, ms: 500),
            // Not run: counted as calls, and in no median.
            .sample(.readFile, .malformed, ms: nil),
            .sample(.readFile, .stopped, ms: nil),
            .sample(.runCommand, .done, ms: 4_000),
            .sample(.runCommand, .denied, ms: nil),
            .sample(.runCommand, .denied, ms: nil, anonymous: true),
            .sample(.runCommand, .error, ms: 60_000),
            .sample(.mcp, .denied, ms: nil),
        ]
        let rows = ToolRunAnalytics.summaries(of: runs)
        #expect(rows.map(\.kind) == [.readFile, .runCommand, .mcp], "The most calls first")
        #expect(rows.map(\.id) == ["read_file", "run_command", "mcp"])

        let read = rows[0]
        #expect(read.calls == 5)
        #expect(read.medianDurationMs == 30)
        #expect(read.errors == 1)
        #expect(read.denied == 0)
        #expect(read.malformed == 1)
        #expect(read.errorShare == 0.2)
        #expect(read.deniedShare == 0)
        #expect(read.malformedShare == 0.2)

        let command = rows[1]
        #expect(command.calls == 4)
        #expect(command.medianDurationMs == 32_000, "Half-way between the two that ran")
        #expect(command.deniedShare == 0.5)
        #expect(command.errorShare == 0.25)

        // A kind none of whose calls ran has no time to give.
        #expect(rows[2].medianDurationMs == nil)
        #expect(rows[2].deniedShare == 1)
        #expect(ToolRunAnalytics.summaries(of: []).isEmpty)
    }

    @Test("Kinds with as many calls are in the order the app lists its tools")
    func order() {
        let runs: [ToolRunRecord] = [.sample(.unknown), .sample(.mcp), .sample(.search), .sample(.listFiles)]
        #expect(ToolRunAnalytics.summaries(of: runs).map(\.kind) == [.listFiles, .search, .mcp, .unknown])
    }

    @Test("The date range is the one filter a tool call's row can be put to")
    func dateRange() {
        let runs: [ToolRunRecord] = [
            .sample(at: ago(40 * Self.day)), .sample(at: ago(3 * Self.day)), .sample(at: ago(Self.day)),
            .sample(at: ago(60)),
        ]
        func ids(_ range: AnalyticsDateRange) -> [UUID] {
            ToolRunAnalytics.runs(runs, in: range, now: Harness.now, calendar: utc).map(\.id)
        }
        #expect(ids(.allTime) == runs.map(\.id))
        #expect(ids(.last30Days) == runs.dropFirst().map(\.id))
        #expect(ids(.last24Hours) == runs.suffix(2).map(\.id), "The lower edge is in")
        #expect(ids(.custom(from: ago(3 * Self.day), to: ago(2 * Self.day))) == [runs[1].id])
    }

    @Test("A built-in tool and a skill tool are called by their own names; the two other kinds have words")
    func labels() {
        #expect(
            ToolRunKind.allCases.map(ToolRunAnalytics.label) == [
                "list_files", "read_file", "search", "write_file", "edit_file", "run_command", "use_skill",
                "save_skill", "remove_skill", "generate_image", "generate_video",
                "MCP server tools", "No such tool",
            ]
        )
    }

    // MARK: CSV

    @Test("The tool calls as CSV: the spec's columns, one line per row, the same format as the responses' file")
    func csv() throws {
        let ran = ToolRunRecord.sample(
            .runCommand,
            .error,
            ms: 1_250.5,
            at: Date(timeIntervalSince1970: 1_795_000_000.25),
            anonymous: true,
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        )
        let denied = ToolRunRecord.sample(
            .mcp,
            .denied,
            ms: nil,
            at: Date(timeIntervalSince1970: 1_795_000_060),
            id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        )
        let text = ToolRunsCSV.text(for: [ran, denied])
        #expect(
            text
                == [
                    "id,created_at,kind,duration_ms,outcome,anonymous,app_version",
                    "11111111-2222-3333-4444-555555555555,2026-11-18T11:06:40.250Z,run_command,1250.5,error,true,0.1.0",
                    "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE,2026-11-18T11:07:40.000Z,mcp,,denied,false,0.1.0",
                ].map { $0 + "\r\n" }.joined()
        )
        #expect(ToolRunsCSV.text(for: []) == ToolRunsCSV.columns.joined(separator: ",") + "\r\n")
        #expect(ToolRunsCSV.fields(for: ran).count == ToolRunsCSV.columns.count)
        // The header is the spec's column table, in order.
        let spec = try String(
            contentsOf: SourceScan.packageRoot.deletingLastPathComponent().appending(path: "docs/spec/analytics.md"),
            encoding: .utf8
        )
        let section = try #require(spec.components(separatedBy: "### Tools").dropFirst().first)
        let table = try #require(section.components(separatedBy: "\n#").first)
        let documented = table.split(separator: "\n")
            .filter { $0.hasPrefix("| `") }
            .flatMap { row in
                row.split(separator: "|")[0].split(separator: ",").map {
                    $0.trimmingCharacters(in: CharacterSet(charactersIn: " `"))
                }
            }
        #expect(documented == ToolRunsCSV.columns)
        // No column for a server, a tool's name, an argument or a chat.
        for word in ["name", "server", "tool", "argument", "result", "chat", "message", "generation", "path"] {
            #expect(!ToolRunsCSV.columns.contains { $0.contains(word) }, "\(word)")
        }
    }
}

/// The dashboard's Tools section and its second export.
@MainActor
@Suite("Dashboard: tools", .hangBackstop)
struct DashboardToolsTests {
    private static let day: TimeInterval = 86_400
    let harness = Harness()

    private func ago(_ seconds: TimeInterval) -> Date { Harness.now.addingTimeInterval(-seconds) }

    private func makeModel(
        _ records: [GenerationRecord],
        runs: [ToolRunRecord]
    ) async -> DashboardViewModel {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let model = DashboardViewModel(
            reader: harness.reader,
            now: { Harness.now },
            calendar: calendar,
            locale: Locale(identifier: "en_US")
        )
        harness.reader.setRecords(records)
        harness.reader.setToolRuns(runs)
        await model.reload()
        return model
    }

    private var responses: [GenerationRecord] {
        [
            .sample("org/a@r1", at: ago(10 * Self.day), toolsOffered: 6, toolCalls: 2),
            .sample("org/b@r1", at: ago(3600), toolsOffered: 6, toolCalls: 1, origin: .quickAsk),
        ]
    }

    private var runs: [ToolRunRecord] {
        [
            .sample(.readFile, .done, ms: 40, at: ago(10 * Self.day)),
            .sample(.runCommand, .error, ms: 75_000, at: ago(10 * Self.day)),
            .sample(.readFile, .malformed, ms: nil, at: ago(3600)),
            .sample(.mcp, .done, ms: 900, at: ago(3000), anonymous: true),
        ]
    }

    @Test("With no tool calls recorded there is no Tools section and one thing to export")
    func noToolRuns() async {
        let model = await makeModel(responses, runs: [])
        #expect(!model.showsTools)
        #expect(!model.hasToolRuns)
        #expect(model.toolRows.isEmpty)
        #expect(model.exportChoices == [.responses])
    }

    @Test("The Tools section has a row per kind of tool, and follows the date range and no other filter")
    func toolsSection() async throws {
        let model = await makeModel(responses, runs: runs)
        #expect(model.showsTools)
        #expect(model.hasToolRuns)
        #expect(model.toolRows.map(\.kind) == [.readFile, .runCommand, .mcp])
        let read = try #require(model.toolRows.first)
        #expect(read.calls == 2)
        #expect(model.toolLabel(read.kind) == "read_file")
        #expect(model.toolDurationText(read.medianDurationMs) == "40 ms")
        #expect(model.shareText(read.malformedShare) == "50%")
        #expect(model.toolDurationText(model.toolRows[1].medianDurationMs) == "1 min 15 s")
        #expect(model.shareText(model.toolRows[1].errorShare) == "100%")
        #expect(model.toolLabel(.mcp) == "MCP server tools")
        #expect(model.toolDurationText(nil) == "—")

        // A tool call's row has no model and no origin, so those two filters leave the
        // section as it is, and the window says so.
        model.modelFilter = "org/a@r1"
        #expect(model.rows.count == 1)
        #expect(model.toolRows.map(\.calls) == [2, 1, 1])
        model.modelFilter = nil
        model.originFilter = .quickAsk
        #expect(model.totals.responses == 1)
        #expect(model.toolRows.map(\.calls) == [2, 1, 1])
        #expect(DashboardViewModel.toolsSubtitle.contains("only the date range applies"))
        model.resetFilters()

        // The date range applies to it as to everything else.
        model.rangePreset = .last24Hours
        #expect(model.toolRows.map(\.kind) == [.readFile, .mcp])
        #expect(model.toolRows.map(\.calls) == [1, 1])
        #expect(model.toolRows.first?.medianDurationMs == nil)
        model.rangePreset = .custom
        model.customStart = ago(12 * Self.day)
        model.customEnd = ago(9 * Self.day)
        #expect(model.toolRows.map(\.kind) == [.readFile, .runCommand])
        // A range with responses and no tool call: the section goes, the export stays.
        harness.reader.setToolRuns([runs[0]])
        await model.reload()
        model.rangePreset = .last24Hours
        #expect(model.state == .content)
        #expect(!model.showsTools)
        #expect(model.hasToolRuns)
        #expect(model.exportChoices == [.responses, .toolCalls])
    }

    @Test("A model or origin filter that matches no response leaves the Tools section of the date range in view")
    func toolsOutliveResponseFilters() async {
        let model = await makeModel(responses, runs: runs)

        // `org/a` answered ten days ago and not since; tools were called in the last day.
        #expect(model.showsResponses)
        #expect(model.responsesNotice == nil)
        model.rangePreset = .last24Hours
        model.modelFilter = "org/a@r1"
        #expect(model.rows.isEmpty)
        #expect(model.state == .content, "The window still has something to show: the tool calls")
        #expect(model.showsTools)
        #expect(model.toolRows.map(\.calls) == [1, 1])
        // "No responses match" is said of the responses only, where they would be.
        #expect(!model.showsResponses)
        #expect(model.responsesNotice == .noMatches)

        // The same with the origin filter: nothing was asked from a window in the last day.
        model.modelFilter = nil
        model.originFilter = .window
        #expect(model.rows.isEmpty)
        #expect(model.state == .content)
        #expect(model.showsTools)
        #expect(model.toolRows.map(\.calls) == [1, 1])
        #expect(model.responsesNotice == .noMatches)

        // A response in view again: the notice goes.
        model.originFilter = .quickAsk
        #expect(model.state == .content)
        #expect(model.showsResponses)
        #expect(model.responsesNotice == nil)
        #expect(model.showsTools)

        // A date range with neither a response nor a tool call is the whole window's
        // "nothing matches", as before.
        model.resetFilters()
        model.rangePreset = .custom
        model.customStart = ago(6 * Self.day)
        model.customEnd = ago(4 * Self.day)
        #expect(model.state == .noMatches)
        #expect(!model.showsTools)
        #expect(!model.showsResponses)
        model.resetFilters()
        #expect(model.state == .content)
        #expect(model.responsesNotice == nil)
    }

    @Test("The notice says what is missing, and offers to reset the filters only when they are the cause")
    func responsesNotices() {
        #expect(ResponsesNotice.noMatches.title == "No Matching Responses")
        #expect(ResponsesNotice.noMatches.message.contains("only the date range applies"))
        #expect(ResponsesNotice.noMatches.offersReset)
        #expect(ResponsesNotice.noneRecorded.title == "No Responses Yet")
        #expect(ResponsesNotice.noneRecorded.message.contains("tool calls"))
        #expect(!ResponsesNotice.noneRecorded.offersReset)
    }

    @Test("Tool calls with no response recorded are shown and can be exported: each export goes by its own table")
    func onlyToolRuns() async throws {
        let runs = runs
        let model = await makeModel([], runs: runs)
        // The window is not "empty": it has the Tools section, under a notice.
        #expect(model.state == .content)
        #expect(model.showsTools)
        #expect(!model.showsResponses)
        #expect(model.responsesNotice == .noneRecorded)

        #expect(model.canExport, "There is a table with rows to export")
        #expect(model.exportChoices == [.responses, .toolCalls])
        #expect(!model.canExport(.responses), "The responses table has no rows")
        #expect(model.canExport(.toolCalls))

        // An export that is off does nothing.
        model.exportCSV(.responses)
        #expect(!model.isPreparingExport)
        #expect(model.exportTask == nil)

        model.exportCSV(.toolCalls)
        #expect(!model.canExport(.toolCalls), "Not while one is being prepared")
        #expect(!model.canExport)
        await model.exportTask?.value
        #expect(model.isExportPresented)
        #expect(String(decoding: try #require(model.exportData), as: UTF8.self) == ToolRunsCSV.text(for: runs))
        model.exportFinished(.success(URL(fileURLWithPath: "/tmp/tools.csv")))
        #expect(model.exportMessage == "Exported 4 tool calls.")

        // The tool calls are all outside the date range: nothing matches, and the export
        // is still on, because it is the whole table.
        model.rangePreset = .custom
        model.customStart = ago(6 * Self.day)
        model.customEnd = ago(4 * Self.day)
        #expect(model.state == .noMatches)
        #expect(model.canExport(.toolCalls))
    }

    @Test("With responses and no tool call, only the responses can be exported")
    func onlyResponses() async {
        let model = await makeModel(responses, runs: [])
        #expect(model.canExport)
        #expect(model.canExport(.responses))
        #expect(!model.canExport(.toolCalls))
        model.exportCSV(.toolCalls)
        #expect(!model.isPreparingExport)
    }

    @Test("The section follows the tool calls as they are recorded and deleted")
    func follows() async {
        let model = await makeModel(responses, runs: [])
        let following = Task { await model.run() }
        await eventually { harness.reader.subscriberCount == 1 }

        harness.reader.setToolRuns(runs)
        harness.reader.signalChange()
        await eventually { model.toolRows.count == 3 }

        // "Delete all analytics" removes both tables' rows.
        harness.reader.setRecords([])
        harness.reader.setToolRuns([])
        harness.reader.signalChange()
        await eventually { model.state == .empty }
        #expect(!model.showsTools)
        #expect(!model.hasToolRuns)

        harness.reader.finishChanges()
        await following.value
    }

    @Test("If the tool calls cannot be read the dashboard says so, as for the responses")
    func readFailure() async {
        let model = await makeModel(responses, runs: runs)
        harness.reader.setFailingToolRuns(true)
        await model.reload()
        #expect(model.state == .failed)
        #expect(model.toolRows.isEmpty)
        #expect(!model.hasToolRuns)
    }

    @Test("The tool calls are a second export: the whole table, in a file named for it")
    func exportToolCalls() async throws {
        let (responses, runs) = (responses, runs)
        let model = await makeModel(responses, runs: runs)
        #expect(model.exportChoices == [.responses, .toolCalls])
        #expect(AnalyticsExport.allCases.map(\.title) == ["Responses…", "Tool Calls…"])
        model.rangePreset = .last24Hours

        model.exportCSV(.toolCalls)
        #expect(model.isPreparingExport)
        model.exportCSV(.responses)
        await model.exportTask?.value
        #expect(model.isExportPresented)
        #expect(model.exportFilename == "LocalAgent-tool-runs-2026-11-18")
        let csv = String(decoding: try #require(model.exportData), as: UTF8.self)
        #expect(csv == ToolRunsCSV.text(for: runs), "Every row, whatever the filters show")
        #expect(csv.components(separatedBy: "\r\n").count == 6)
        model.exportFinished(.success(URL(fileURLWithPath: "/tmp/tools.csv")))
        #expect(model.exportMessage == "Exported 4 tool calls.")
        #expect(model.exportData == nil)

        // One row is one tool call.
        harness.reader.setToolRuns([runs[0]])
        model.exportCSV(.toolCalls)
        await model.exportTask?.value
        model.exportFinished(.success(URL(fileURLWithPath: "/tmp/tools.csv")))
        #expect(model.exportMessage == "Exported 1 tool call.")

        // The responses are exported as before.
        model.exportCSV()
        await model.exportTask?.value
        #expect(model.exportFilename == "LocalAgent-generations-2026-11-18")
        #expect(String(decoding: try #require(model.exportData), as: UTF8.self) == GenerationsCSV.text(for: responses))
        model.exportFinished(.success(URL(fileURLWithPath: "/tmp/responses.csv")))
        #expect(model.exportMessage == "Exported 2 responses.")

        // A read that fails opens no panel.
        harness.reader.setFailingToolRuns(true)
        model.isExportPresented = false
        model.exportCSV(.toolCalls)
        await model.exportTask?.value
        #expect(!model.isExportPresented)
        #expect(model.exportMessage == DashboardViewModel.readFailure)
    }
}
