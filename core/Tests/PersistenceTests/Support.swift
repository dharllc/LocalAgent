import AppCore
import Foundation
import Persistence
import SQLite3
import Testing

/// A scratch directory for one test's on-disk database, removed when released.
final class TemporaryDirectory: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "PersistenceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var databaseURL: URL {
        url.appending(path: "localagent.sqlite", directoryHint: .notDirectory)
    }

    /// Every file in the directory: the database and any journal, `-wal` or `-shm` file.
    func fileNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false)).sorted()
    }

    /// Names of the files whose raw bytes contain `text`, as UTF-8 or UTF-16.
    func filesContaining(_ text: String) throws -> [String] {
        let needles = [
            Data(text.utf8),
            try #require(text.data(using: .utf16LittleEndian)),
            try #require(text.data(using: .utf16BigEndian)),
        ]
        return try fileNames().filter { name in
            let bytes = try Data(contentsOf: url.appending(path: name, directoryHint: .notDirectory))
            return needles.contains { bytes.range(of: $0) != nil }
        }
    }

    func databaseFileSize() throws -> Int {
        try Data(contentsOf: databaseURL).count
    }
}

/// Reads a database file through SQLite's C API on its own read-only connection, so the
/// privacy assertions do not depend on the code under test.
enum RawDatabase {
    struct Failure: Error {
        var code: Int32
    }

    /// Runs `sql` and returns each row's columns as text (`nil` for NULL).
    static func rows(_ url: URL, _ sql: String) throws -> [[String?]] {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        var code = sqlite3_open_v2(url.path(percentEncoded: false), &connection, SQLITE_OPEN_READONLY, nil)
        guard code == SQLITE_OK else { throw Failure(code: code) }

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        code = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
        guard code == SQLITE_OK else { throw Failure(code: code) }

        var rows: [[String?]] = []
        while true {
            code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw Failure(code: code) }
            rows.append(
                (0..<sqlite3_column_count(statement)).map { index in
                    sqlite3_column_text(statement, index).map { String(cString: $0) }
                }
            )
        }
    }

    static func count(_ url: URL, table: String) throws -> Int {
        let value = try #require(try rows(url, "SELECT COUNT(*) FROM \(table)").first?.first ?? nil)
        return try #require(Int(value))
    }

    /// Column names of `table`, in declaration order.
    static func columns(_ url: URL, table: String) throws -> [String] {
        try rows(url, "SELECT name FROM pragma_table_info('\(table)')").map { try #require($0[0]) }
    }

    /// The tables that `table`'s foreign keys point at.
    static func foreignKeyTargets(_ url: URL, table: String) throws -> [String] {
        try rows(url, "SELECT \"table\" FROM pragma_foreign_key_list('\(table)')").map { try #require($0[0]) }
    }

    /// Runs statements that change a database file, creating the file if there is none: to
    /// build a database as an earlier version left it, or to put something in a column
    /// that the code under test would never write.
    static func execute(_ url: URL, _ sql: String) throws {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        var code = sqlite3_open_v2(url.path(percentEncoded: false), &connection, flags, nil)
        guard code == SQLITE_OK else { throw Failure(code: code) }
        code = sqlite3_exec(connection, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw Failure(code: code) }
    }

    /// Everything the schema defines (tables and indexes, with the SQL that made them),
    /// sorted by name. Two databases with the same schema give the same value.
    static func schema(_ url: URL) throws -> [[String?]] {
        try rows(url, "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY name")
    }
}

/// An on-disk database in its own scratch directory.
struct DiskDatabase {
    let directory: TemporaryDirectory
    let database: AppDatabase

    init() async throws {
        directory = try TemporaryDirectory()
        database = try await AppDatabase.open(at: directory.databaseURL)
    }

    var url: URL { directory.databaseURL }

    func count(_ table: String) throws -> Int {
        try RawDatabase.count(url, table: table)
    }
}

/// A date in 2023 with sub-millisecond digits, to catch storage that rounds.
func preciseDate(_ offset: Double = 0) -> Date {
    Date(timeIntervalSinceReferenceDate: 700_000_000.123_456_7 + offset)
}

func sampleRecord(
    id: UUID = UUID(),
    createdAt: Date = preciseDate(),
    modelRef: String = "mlx-community/Example-7B-8bit@abc123",
    anonymous: Bool = false,
    outputTokens: Int = 64,
    generationTPS: Double? = 40,
    toolsOffered: Int = 0,
    toolCalls: Int = 0,
    toolCallsRejected: Int = 0,
    images: Int = 0,
    origin: GenerationOrigin = .window
) -> GenerationRecord {
    GenerationRecord(
        id: id,
        createdAt: createdAt,
        modelRef: modelRef,
        engineVersion: "0.32.3",
        quantization: "8bit",
        anonymous: anonymous,
        metrics: GenerationMetrics(
            promptTokens: 120,
            promptTokensCached: 100,
            outputTokens: outputTokens,
            loadMs: 1234.5,
            ttftMs: 87.25,
            promptMs: 60.5,
            generationMs: 1600.125,
            promptTPS: 330.5,
            generationTPS: generationTPS,
            peakMemoryBytes: 9_876_543_210,
            stopReason: .maxTokens,
            contextWindow: 8192,
            toolsOffered: toolsOffered,
            toolCalls: toolCalls,
            toolCallsRejected: toolCallsRejected,
            images: images,
            origin: origin
        ),
        appVersion: "0.1.0"
    )
}

/// The `generations` table, as docs/spec/analytics.md documents it and as the tests that
/// guard hard rule 4 pin it.
enum GenerationsTable {
    /// Every column, in order. The last five were added by `generations-counts-and-origin`.
    static let columns = [
        "id", "created_at", "model_ref", "engine_version", "quantization", "anonymous", "prompt_tokens",
        "prompt_tokens_cached", "output_tokens", "load_ms", "ttft_ms", "prompt_ms", "generation_ms", "prompt_tps",
        "generation_tps", "peak_memory_bytes", "stop_reason", "context_window", "app_version",
        "tools_offered", "tool_calls", "tool_calls_rejected", "images", "origin",
    ]

    /// The only columns that hold text: identifiers of the model and of software, and two
    /// words from fixed lists. Nothing typed, read or generated in a chat.
    static let textColumns: Set<String> = [
        "model_ref", "engine_version", "quantization", "stop_reason", "app_version", "origin",
    ]

    /// Checks that the table holds exactly `records` and that each stored row is nothing
    /// but the documented values: the reader gives back what was recorded, there is no
    /// column beyond the documented ones, a value is text only where the spec says a column
    /// is, and the only binary value is the row's own id.
    static func expectOnly(
        _ records: [GenerationRecord],
        in disk: DiskDatabase,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        #expect(try await disk.database.metrics.allRecords() == records, sourceLocation: sourceLocation)
        #expect(try RawDatabase.columns(disk.url, table: "generations") == columns, sourceLocation: sourceLocation)
        let kinds = try RawDatabase.rows(
            disk.url,
            "SELECT \(columns.map { "typeof(\($0))" }.joined(separator: ", ")) FROM generations"
        )
        #expect(kinds.count == records.count, sourceLocation: sourceLocation)
        for row in kinds {
            for (column, kind) in zip(columns, row) {
                let allowed: Set<String?> =
                    if column == "id" {
                        ["blob"]
                    } else if textColumns.contains(column) {
                        ["text", "null"]
                    } else {
                        ["integer", "real", "null"]
                    }
                #expect(allowed.contains(kind), "\(column) holds a \(kind ?? "")", sourceLocation: sourceLocation)
            }
        }
        // The counts and the origin, as stored.
        let stored = try RawDatabase.rows(
            disk.url,
            "SELECT tools_offered, tool_calls, tool_calls_rejected, images, origin FROM generations ORDER BY created_at, id"
        )
        let expected = records.map { record -> [String?] in
            let metrics = record.metrics
            return [
                String(metrics.toolsOffered), String(metrics.toolCalls), String(metrics.toolCallsRejected),
                String(metrics.images), metrics.origin.rawValue,
            ]
        }
        #expect(stored == expected, sourceLocation: sourceLocation)
    }
}

/// Waits for the next signal on a `changes()` subscription. A missing signal shows up as
/// the suite's time limit expiring.
func expectSignal(
    _ iterator: inout AsyncStream<Void>.AsyncIterator,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let received = await iterator.next() != nil
    #expect(received, "the subscription ended instead of signalling", sourceLocation: sourceLocation)
}

/// Collects what a `changes()` stream delivers until it ends.
func drain(_ stream: AsyncStream<Void>) async -> Int {
    var count = 0
    for await _ in stream { count += 1 }
    return count
}
