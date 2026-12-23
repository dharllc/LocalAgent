import AppCore
import Foundation

/// One line of the full stats popover.
struct StatsRow: Identifiable, Hashable {
    var label: String
    var value: String

    var id: String { label }
}

/// Turns a response's metrics into the text shown in the transcript. Pure formatting; see
/// docs/spec/analytics.md, "Live display".
struct StatsFormatter {
    static let separator = " · "
    static let missing = "—"

    var locale: Locale

    // MARK: Compact line

    /// The line under a finished response, for example
    /// `48.2 tok/s · 0.4 s to first token · 512 tokens`.
    ///
    /// Values that were not measured are left out. A response the user stopped, or one that
    /// failed part-way, ends with a marker saying so; the marker is shown even when the
    /// numbers are hidden by the "show stats line" preference. Returns `nil` when there is
    /// nothing to show.
    func compactLine(metrics: GenerationMetrics?, status: MessageStatus, showStats: Bool) -> String? {
        var parts: [String] = []
        if showStats, let metrics {
            if let speed = speed(metrics.generationTPS) {
                parts.append(speed)
            }
            if let ttft = metrics.ttftMs {
                parts.append("\(duration(milliseconds: ttft)) to first token")
            }
            parts.append(tokens(metrics.outputTokens))
        }
        if let marker = marker(for: status) {
            parts.append(parts.isEmpty ? marker.capitalized : marker)
        }
        return parts.isEmpty ? nil : parts.joined(separator: Self.separator)
    }

    private func marker(for status: MessageStatus) -> String? {
        switch status {
        case .complete: nil
        case .cancelled: "stopped"
        case .interrupted: "interrupted"
        }
    }

    // MARK: Full row

    /// Every field of the metrics, with units, for the popover behind the compact line.
    /// Load time appears only when this response triggered a load, the tool counts only for
    /// a response that was offered tools (or made a call anyway), and the image count only
    /// when the prompt had images. Where it was asked for is always shown.
    func detailRows(for metrics: GenerationMetrics) -> [StatsRow] {
        var rows = [
            StatsRow(label: "Generation speed", value: speed(metrics.generationTPS) ?? Self.missing),
            StatsRow(label: "Time to first token", value: optionalDuration(metrics.ttftMs)),
            StatsRow(label: "Output tokens", value: integer(metrics.outputTokens)),
            StatsRow(label: "Generation time", value: duration(milliseconds: metrics.generationMs)),
            StatsRow(label: "Prompt tokens", value: integer(metrics.promptTokens)),
            StatsRow(label: "Prompt tokens from cache", value: integer(metrics.promptTokensCached)),
            StatsRow(label: "Prompt time", value: optionalDuration(metrics.promptMs)),
            StatsRow(label: "Prompt speed", value: speed(metrics.promptTPS) ?? Self.missing),
        ]
        if let loadMs = metrics.loadMs {
            rows.append(StatsRow(label: "Model load time", value: duration(milliseconds: loadMs)))
        }
        rows.append(StatsRow(label: "Peak memory", value: metrics.peakMemoryBytes.map(memory) ?? Self.missing))
        rows.append(StatsRow(label: "Context window", value: metrics.contextWindow.map(tokens) ?? Self.missing))
        if metrics.toolsOffered + metrics.toolCalls + metrics.toolCallsRejected > 0 {
            rows.append(StatsRow(label: "Tools offered", value: integer(metrics.toolsOffered)))
            rows.append(StatsRow(label: "Tool calls", value: integer(metrics.toolCalls)))
            rows.append(StatsRow(label: "Tool calls rejected", value: integer(metrics.toolCallsRejected)))
        }
        if metrics.images > 0 {
            rows.append(StatsRow(label: "Images", value: integer(metrics.images)))
        }
        rows.append(StatsRow(label: "Asked from", value: origin(metrics.origin)))
        rows.append(StatsRow(label: "Stop reason", value: stopReason(metrics.stopReason)))
        return rows
    }

    // MARK: Pieces

    /// `48.2 tok/s`, or `nil` when the speed is unknown or not a real number.
    func speed(_ tokensPerSecond: Double?) -> String? {
        guard let tokensPerSecond, tokensPerSecond.isFinite, tokensPerSecond >= 0 else { return nil }
        return "\(decimal(tokensPerSecond)) tok/s"
    }

    /// `512 tokens`, `1 token`.
    func tokens(_ count: Int) -> String {
        "\(integer(count)) \(count == 1 ? "token" : "tokens")"
    }

    /// Milliseconds below a tenth of a second (`45 ms`), seconds above (`0.4 s`).
    func duration(milliseconds: Double) -> String {
        if milliseconds < 100 {
            return "\(integer(Int(milliseconds.rounded()))) ms"
        }
        return "\(decimal(milliseconds / 1000)) s"
    }

    /// A span of time, compactly and in at most two units: `45 ms`, `0.4 s`, `12 s`,
    /// `1 min 5 s`, `2 h 14 min`. Below ten seconds it is `duration(milliseconds:)`; from
    /// there on whole seconds. A dash for a span that is not a real, non-negative number.
    func span(milliseconds: Double) -> String {
        guard milliseconds.isFinite, milliseconds >= 0 else { return Self.missing }
        if milliseconds < 9_950 { return duration(milliseconds: milliseconds) }
        let seconds = Int((milliseconds / 1000).rounded())
        if seconds < 60 { return "\(seconds) s" }
        if seconds < 3600 {
            return seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds / 60) min \(seconds % 60) s"
        }
        let (hours, minutes) = (seconds / 3600, seconds % 3600 / 60)
        return minutes == 0 ? "\(integer(hours)) h" : "\(integer(hours)) h \(minutes) min"
    }

    /// Bytes of memory, for example `7.2 GB`.
    func memory(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    /// Bytes on disk, for example `7.2 GB`.
    func fileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func stopReason(_ reason: StopReason) -> String {
        switch reason {
        case .end: "Finished"
        case .maxTokens: "Reached the token limit"
        case .cancelled: "Stopped"
        case .error: "Error"
        }
    }

    /// Where a response was asked for, as the app names its own parts.
    func origin(_ origin: GenerationOrigin) -> String {
        switch origin {
        case .window: "Window"
        case .quickAsk: "Quick Ask"
        case .scheduledTask: "Scheduled Task"
        }
    }

    /// A share between 0 and 1 as a percentage with one decimal, for example `2.5%`. `nil`
    /// when there is no share to show.
    func share(_ fraction: Double?) -> String? {
        guard let fraction, fraction.isFinite, fraction >= 0 else { return nil }
        return fraction.formatted(.percent.precision(.fractionLength(0...1)).locale(locale))
    }

    private func optionalDuration(_ milliseconds: Double?) -> String {
        milliseconds.map(duration(milliseconds:)) ?? Self.missing
    }

    func integer(_ value: Int) -> String {
        value.formatted(.number.locale(locale))
    }

    private func decimal(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }
}
