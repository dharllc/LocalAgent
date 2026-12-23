import AppCore
import Foundation

/// The only path from a chat to the `generations` and `tool_runs` tables, and for an
/// anonymous chat the only path to disk at all. Its two input types have no field that
/// could carry conversation text: a response's row is numbers, fixed words and identifiers
/// of the model and of software, and a tool call's row is two fixed words, a number and the
/// app's version. See docs/spec/analytics.md.
public protocol MetricsRecorder: Sendable {
    /// Writes one response's row.
    func record(_ record: GenerationRecord) async throws

    /// Writes one tool call's row: what kind of tool, how it ended, how long it ran.
    func record(_ run: ToolRunRecord) async throws
}

/// Read access to stored metrics.
public protocol MetricsReader: Sendable {
    /// Median generation tokens per second per model, keyed by `ModelRef.analyticsKey`.
    /// Responses with fewer than `GenerationMetrics.minimumTokensForAverages` output tokens,
    /// and responses with no rate, are left out; a model with nothing left has no entry.
    func medianGenerationSpeeds() async throws -> [String: Double]

    /// Every row, oldest first.
    func allRecords() async throws -> [GenerationRecord]

    /// Every tool call's row, oldest first.
    func allToolRuns() async throws -> [ToolRunRecord]

    /// Signals when the stored metrics have changed: after a response or a tool call is
    /// recorded and after analytics are deleted. It carries no data; read again to see what changed.
    /// Each subscription buffers at most one pending signal.
    func changes() -> AsyncStream<Void>
}

/// The deletion commands offered in Settings. Each removes rows and then compacts the
/// database so the data is not left in free pages.
public protocol DataEraser: Sendable {
    func deleteAllChats() async throws
    func deleteAllAnalytics() async throws
    func deleteEverything() async throws
}
