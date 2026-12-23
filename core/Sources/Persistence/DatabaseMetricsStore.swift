import AppCore
import Foundation
import GRDB

/// The `generations` and `tool_runs` tables. Get it from `AppDatabase.metrics`.
///
/// This is the only path from an anonymous chat to disk. It writes what a
/// `GenerationRecord` or a `ToolRunRecord` holds and nothing else, and it does not signal the chat library:
/// `changes()` is a separate signal that only says the metrics have changed.
public struct DatabaseMetricsStore: MetricsRecorder, MetricsReader {
    let database: AppDatabase

    /// Inserts one row. Completes even if the calling task is cancelled, so a stopped
    /// response is still counted. Recording the same `id` twice is an error.
    public func record(_ record: GenerationRecord) async throws {
        try await database.write { db in
            try GenerationRow(record).insert(db)
        }
        database.metricsChanges.notify()
    }

    /// Inserts one tool call's row. Like a response's row it is written even if the
    /// calling task is cancelled, so a call that was stopped is still counted.
    public func record(_ run: ToolRunRecord) async throws {
        try await database.write { db in
            try ToolRunRow(run).insert(db)
        }
        database.metricsChanges.notify()
    }

    public func medianGenerationSpeeds() async throws -> [String: Double] {
        let rates = try await database.cancellableRead { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT model_ref, generation_tps FROM generations
                    WHERE output_tokens >= ? AND generation_tps IS NOT NULL
                    """,
                arguments: [GenerationMetrics.minimumTokensForAverages]
            ).map { row in (model: row["model_ref"] as String, rate: row["generation_tps"] as Double) }
        }
        // SQLite has no median. The grouping is done here with the same function the
        // dashboard uses, so the picker and the dashboard always show the same number.
        return Dictionary(grouping: rates, by: \.model).compactMapValues { Statistics.median($0.map(\.rate)) }
    }

    public func allRecords() async throws -> [GenerationRecord] {
        try await database.cancellableRead { db in
            try GenerationRow.fetchAll(db, sql: "SELECT * FROM generations ORDER BY created_at, id").map(\.record)
        }
    }

    public func allToolRuns() async throws -> [ToolRunRecord] {
        try await database.cancellableRead { db in
            try ToolRunRow.fetchAll(db, sql: "SELECT * FROM tool_runs ORDER BY created_at, id").map(\.record)
        }
    }

    public func changes() -> AsyncStream<Void> {
        database.metricsChanges.stream()
    }
}
