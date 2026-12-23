import AppCore
import Foundation

/// The `generations` table as CSV, for "Export CSV" in the dashboard.
///
/// The format follows RFC 4180: comma-separated, lines ending in CR LF, and a field quoted
/// when it contains a comma, a quote or a line break, with quotes doubled. The first line
/// names the columns exactly as docs/spec/analytics.md does, in the same order. The text is
/// UTF-8 without a byte-order mark.
///
/// Values are written so that another program reads back what was stored:
/// - `created_at` is ISO 8601 in UTC with milliseconds, for example `2026-11-21T09:30:00.250Z`;
/// - numbers use a period for the decimal point and no grouping, whatever the user's locale;
/// - `anonymous` is `true` or `false`;
/// - `origin` is `window`, `quick_ask` or `scheduled_task`;
/// - a value that was not measured is an empty field.
///
/// The five columns after `app_version` were added later and come last, so a program that
/// reads the earlier columns by position still finds them where they were. In a row from
/// before they existed the counts are 0 and `origin` is `window`: not measured, and stored
/// that way.
///
/// Like the table itself, the file holds no conversation text and no reference to a chat.
enum GenerationsCSV {
    /// The column names of docs/spec/analytics.md, in order.
    static let columns = [
        "id", "created_at", "model_ref", "engine_version", "quantization", "anonymous", "prompt_tokens",
        "prompt_tokens_cached", "output_tokens", "load_ms", "ttft_ms", "prompt_ms", "generation_ms", "prompt_tps",
        "generation_tps", "peak_memory_bytes", "stop_reason", "context_window", "app_version",
        "tools_offered", "tool_calls", "tool_calls_rejected", "images", "origin",
    ]

    static let lineEnding = "\r\n"

    /// The header line and one line per record, in the order given.
    static func text(for records: [GenerationRecord]) -> String {
        ([columns] + records.map(fields))
            .map { $0.map(quoted).joined(separator: ",") + lineEnding }
            .joined()
    }

    /// One record's values, in column order.
    static func fields(for record: GenerationRecord) -> [String] {
        let metrics = record.metrics
        return [
            record.id.uuidString,
            timestamp(record.createdAt),
            record.modelRef,
            record.engineVersion,
            record.quantization ?? "",
            record.anonymous ? "true" : "false",
            String(metrics.promptTokens),
            String(metrics.promptTokensCached),
            String(metrics.outputTokens),
            number(metrics.loadMs),
            number(metrics.ttftMs),
            number(metrics.promptMs),
            number(metrics.generationMs),
            number(metrics.promptTPS),
            number(metrics.generationTPS),
            metrics.peakMemoryBytes.map { String($0) } ?? "",
            metrics.stopReason.rawValue,
            metrics.contextWindow.map { String($0) } ?? "",
            record.appVersion,
            String(metrics.toolsOffered),
            String(metrics.toolCalls),
            String(metrics.toolCallsRejected),
            String(metrics.images),
            metrics.origin.rawValue,
        ]
    }

    /// Quotes a field if it needs it.
    static func quoted(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return field }
        return "\"" + field.replacing("\"", with: "\"\"") + "\""
    }

    static func timestamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// The shortest text that reads back as the same number. Empty for a missing value and
    /// for one that is not a finite number.
    static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "" }
        return String(value)
    }
}
