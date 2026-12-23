import AppCore
import Foundation

/// One row of the dashboard's Tools section: one kind of tool.
struct ToolKindSummary: Identifiable, Hashable, Sendable {
    var kind: ToolRunKind
    /// Every call of this kind, whether or not it was run.
    var calls: Int
    /// The median time the tool ran, over the calls that have a duration: the ones that
    /// ran. `nil` when none did.
    var medianDurationMs: Double?
    /// Calls that ended in an error, were denied by the user, or were not valid.
    var errors: Int
    var denied: Int
    var malformed: Int

    var id: String { kind.rawValue }

    var errorShare: Double { share(errors) }
    var deniedShare: Double { share(denied) }
    var malformedShare: Double { share(malformed) }

    private func share(_ count: Int) -> Double {
        Double(count) / Double(calls)
    }
}

/// The Tools section's numbers, computed from `tool_runs` rows. Pure functions. A row says
/// what kind of tool was called, how the call ended and how long the tool ran, so that is
/// all there is to summarize: nothing here knows which tool of which server, with what
/// arguments, in which chat or by which model. Definitions are in docs/spec/analytics.md.
enum ToolRunAnalytics {
    /// One summary per kind that has calls: the kind with the most calls first, and kinds
    /// with as many in the order the app lists its tools.
    static func summaries(of runs: [ToolRunRecord]) -> [ToolKindSummary] {
        let grouped = Dictionary(grouping: runs, by: \.run.kind)
        // Each kind that has calls, with its place in the app's list of tools.
        let listed = ToolRunKind.allCases.enumerated().compactMap { place, kind in
            grouped[kind].map { rows in
                (
                    place: place,
                    summary: ToolKindSummary(
                        kind: kind,
                        calls: rows.count,
                        medianDurationMs: Statistics.median(rows.compactMap(\.run.durationMs)),
                        errors: rows.count { $0.run.outcome == .error },
                        denied: rows.count { $0.run.outcome == .denied },
                        malformed: rows.count { $0.run.outcome == .malformed }
                    )
                )
            }
        }
        return listed.sorted { lhs, rhs in
            lhs.summary.calls != rhs.summary.calls ? lhs.summary.calls > rhs.summary.calls : lhs.place < rhs.place
        }
        .map(\.summary)
    }

    /// The rows whose time is in `range`, in the order given. The date range is the only
    /// filter a tool call's row can be put to: it has no model and no origin.
    static func runs(
        _ runs: [ToolRunRecord],
        in range: AnalyticsDateRange,
        now: Date,
        calendar: Calendar
    ) -> [ToolRunRecord] {
        let (lower, upper) = range.bounds(now: now, calendar: calendar)
        return runs.filter { run in
            if let lower, run.createdAt < lower { return false }
            if let upper, run.createdAt >= upper { return false }
            return true
        }
    }

    /// What a kind is called in the table: a built-in tool by its own name, and words for
    /// the two kinds that are not one tool.
    static func label(_ kind: ToolRunKind) -> String {
        switch kind {
        case .mcp: "MCP server tools"
        case .unknown: "No such tool"
        case .listFiles, .readFile, .search, .writeFile, .editFile, .runCommand, .useSkill, .saveSkill, .removeSkill,
            .generateImage, .generateVideo:
            kind.rawValue
        }
    }
}

/// The `tool_runs` table as CSV, for the dashboard's second export. The format is that of
/// `GenerationsCSV`: RFC 4180, CR LF, UTF-8 without a byte-order mark, the header naming the
/// columns as docs/spec/analytics.md does, `created_at` as ISO 8601 in UTC with
/// milliseconds, numbers with a period and no grouping, `anonymous` as `true` or `false`,
/// and an empty field for a duration that was not measured because nothing ran.
///
/// Like the table, the file names no server and no server's tool, and holds no argument, no
/// output and no reference to a chat.
enum ToolRunsCSV {
    /// The column names of docs/spec/analytics.md, "Tools", in order.
    static let columns = ["id", "created_at", "kind", "duration_ms", "outcome", "anonymous", "app_version"]

    /// The header line and one line per row, in the order given.
    static func text(for runs: [ToolRunRecord]) -> String {
        ([columns] + runs.map(fields))
            .map { $0.map(GenerationsCSV.quoted).joined(separator: ",") + GenerationsCSV.lineEnding }
            .joined()
    }

    /// One row's values, in column order.
    static func fields(for record: ToolRunRecord) -> [String] {
        [
            record.id.uuidString,
            GenerationsCSV.timestamp(record.createdAt),
            record.run.kind.rawValue,
            GenerationsCSV.number(record.run.durationMs),
            record.run.outcome.rawValue,
            record.anonymous ? "true" : "false",
            record.appVersion,
        ]
    }
}
