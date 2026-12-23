import AppCore
import Foundation
import Testing

@testable import AppUI

@Suite("GenerationsCSV", .hangBackstop)
struct GenerationsCSVTests {
    private static let full = GenerationRecord(
        id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        createdAt: Date(timeIntervalSince1970: 1_795_000_000.25),
        modelRef: "mlx-community/Example-7B-8bit@abc123",
        engineVersion: "0.32.3",
        quantization: "8bit",
        anonymous: true,
        metrics: GenerationMetrics(
            promptTokens: 1024,
            promptTokensCached: 256,
            outputTokens: 512,
            loadMs: 2100,
            ttftMs: 400.5,
            promptMs: 350,
            generationMs: 10_622,
            promptTPS: 2194.3,
            generationTPS: 48.2,
            peakMemoryBytes: 7_730_941_132,
            stopReason: .maxTokens,
            contextWindow: 8192,
            toolsOffered: 6,
            toolCalls: 3,
            toolCallsRejected: 1,
            images: 2,
            origin: .quickAsk
        ),
        appVersion: "0.1.0"
    )

    private static let sparse = GenerationRecord(
        id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
        createdAt: Date(timeIntervalSince1970: 1_795_000_060),
        modelRef: "local/NoRevision",
        engineVersion: "0.32.3",
        quantization: nil,
        anonymous: false,
        metrics: GenerationMetrics(stopReason: .cancelled),
        appVersion: "0.1.0"
    )

    @Test("The header is the spec's column table, in order")
    func headerMatchesTheSpec() throws {
        // docs/spec/analytics.md, "What is measured": the first cell of each table row.
        let spec = try String(
            contentsOf: SourceScan.packageRoot.deletingLastPathComponent().appending(path: "docs/spec/analytics.md"),
            encoding: .utf8
        )
        let section = try #require(spec.components(separatedBy: "## What is measured").last)
        // The table for `generations` is the one before the first subsection.
        let table = try #require(section.components(separatedBy: "\n#").first)
        let documented = table.split(separator: "\n")
            .filter { $0.hasPrefix("| `") }
            .flatMap { row in
                row.split(separator: "|")[0].split(separator: ",").map {
                    $0.trimmingCharacters(in: CharacterSet(charactersIn: " `"))
                }
            }
        #expect(documented.count == 24)
        #expect(GenerationsCSV.columns == documented)
    }

    @Test("The columns added later come after the ones that were there, which keep their positions")
    func addedColumnsComeLast() {
        let original = [
            "id", "created_at", "model_ref", "engine_version", "quantization", "anonymous", "prompt_tokens",
            "prompt_tokens_cached", "output_tokens", "load_ms", "ttft_ms", "prompt_ms", "generation_ms", "prompt_tps",
            "generation_tps", "peak_memory_bytes", "stop_reason", "context_window", "app_version",
        ]
        #expect(Array(GenerationsCSV.columns.prefix(19)) == original)
        #expect(
            Array(GenerationsCSV.columns.dropFirst(19))
                == ["tools_offered", "tool_calls", "tool_calls_rejected", "images", "origin"]
        )
        // So a reader that takes fields by position finds the old ones where they were.
        let fields = GenerationsCSV.fields(for: Self.full)
        #expect(fields[8] == "512")
        #expect(fields[16] == "max_tokens")
        #expect(fields[18] == "0.1.0")
        #expect(Array(fields[19...]) == ["6", "3", "1", "2", "quick_ask"])
    }

    @Test("A row from before the counts existed is written with the defaults it reads as")
    func anOldRow() {
        // What the reader gives for a row written before the migration: nothing in the
        // five fields but their defaults.
        let old = GenerationRecord(
            id: UUID(uuidString: "99999999-8888-7777-6666-555555555555")!,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            modelRef: "mlx-community/Example-7B-8bit@abc123",
            engineVersion: "0.32.3",
            quantization: "8bit",
            anonymous: false,
            metrics: GenerationMetrics(promptTokens: 120, outputTokens: 64, generationMs: 1600, stopReason: .end),
            appVersion: "0.1.0"
        )
        let fields = GenerationsCSV.fields(for: old)
        #expect(fields.count == 24)
        #expect(Array(fields[19...]) == ["0", "0", "0", "0", "window"])
        #expect(
            GenerationsCSV.text(for: [old]).components(separatedBy: "\r\n")[1]
                == "99999999-8888-7777-6666-555555555555,2023-11-14T22:13:20.000Z,mlx-community/Example-7B-8bit@abc123,"
                + "0.32.3,8bit,false,120,0,64,,,,1600.0,,,,end,,0.1.0,0,0,0,0,window"
        )
    }

    @Test("Every origin is written as its stored value")
    func origins() {
        for origin in GenerationOrigin.allCases {
            var record = Self.sparse
            record.metrics.origin = origin
            #expect(GenerationsCSV.fields(for: record)[23] == origin.rawValue)
        }
        #expect(GenerationOrigin.allCases.map(\.rawValue) == ["window", "quick_ask", "scheduled_task"])
    }

    @Test("One header line and one line per record, in the order given, ending in CR LF")
    func wholeFile() {
        let text = GenerationsCSV.text(for: [Self.full, Self.sparse])
        let expected = [
            "id,created_at,model_ref,engine_version,quantization,anonymous,prompt_tokens,prompt_tokens_cached,"
                + "output_tokens,load_ms,ttft_ms,prompt_ms,generation_ms,prompt_tps,generation_tps,"
                + "peak_memory_bytes,stop_reason,context_window,app_version,tools_offered,tool_calls,"
                + "tool_calls_rejected,images,origin",
            "11111111-2222-3333-4444-555555555555,2026-11-18T11:06:40.250Z,mlx-community/Example-7B-8bit@abc123,"
                + "0.32.3,8bit,true,1024,256,512,2100.0,400.5,350.0,10622.0,2194.3,48.2,7730941132,max_tokens,8192,0.1.0,"
                + "6,3,1,2,quick_ask",
            "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE,2026-11-18T11:07:40.000Z,local/NoRevision,0.32.3,,false,0,0,0,,,,"
                + "0.0,,,,cancelled,,0.1.0,0,0,0,0,window",
        ]
        #expect(text == expected.map { $0 + "\r\n" }.joined())
    }

    @Test("With no records the file is the header alone")
    func headerOnly() {
        let text = GenerationsCSV.text(for: [])
        #expect(text == GenerationsCSV.columns.joined(separator: ",") + "\r\n")
    }

    @Test("Every line has one field per column")
    func fieldCounts() {
        #expect(GenerationsCSV.fields(for: Self.full).count == GenerationsCSV.columns.count)
        #expect(GenerationsCSV.fields(for: Self.sparse).count == GenerationsCSV.columns.count)
    }

    @Test("Every stop reason is written as its stored value")
    func stopReasons() {
        for reason in StopReason.allCases {
            var record = Self.sparse
            record.metrics.stopReason = reason
            #expect(GenerationsCSV.fields(for: record)[16] == reason.rawValue)
        }
    }

    @Test("RFC 4180 quoting: commas, quotes and line breaks are quoted, quotes doubled")
    func quoting() {
        #expect(GenerationsCSV.quoted("plain") == "plain")
        #expect(GenerationsCSV.quoted("") == "")
        #expect(GenerationsCSV.quoted("two words; and a semicolon") == "two words; and a semicolon")
        #expect(GenerationsCSV.quoted("a,b") == "\"a,b\"")
        #expect(GenerationsCSV.quoted("say \"hi\"") == "\"say \"\"hi\"\"\"")
        #expect(GenerationsCSV.quoted("line\nbreak") == "\"line\nbreak\"")
        #expect(GenerationsCSV.quoted("line\r\nbreak") == "\"line\r\nbreak\"")
        #expect(GenerationsCSV.quoted("carriage\rreturn") == "\"carriage\rreturn\"")
        #expect(GenerationsCSV.quoted("\"") == "\"\"\"\"")
    }

    @Test("A model reference with a comma or a quote survives a round trip through a CSV reader")
    func awkwardFieldsRoundTrip() throws {
        var record = Self.full
        record.modelRef = "local/odd, \"quoted\" name@r1"
        record.engineVersion = "line\nbreak"
        let text = GenerationsCSV.text(for: [record, Self.sparse])
        let rows = Self.parse(text)
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.count == GenerationsCSV.columns.count })
        #expect(rows[0] == GenerationsCSV.columns)
        #expect(rows[1][2] == "local/odd, \"quoted\" name@r1")
        #expect(rows[1][3] == "line\nbreak")
        #expect(rows[2] == GenerationsCSV.fields(for: Self.sparse))
    }

    @Test("Timestamps are ISO 8601 in UTC with milliseconds, and read back as the same instant")
    func timestamps() throws {
        let date = Date(timeIntervalSince1970: 1_795_000_000.25)
        let text = GenerationsCSV.timestamp(date)
        #expect(text == "2026-11-18T11:06:40.250Z")
        let parsed = try Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        #expect(parsed == date)
    }

    @Test("Numbers use a period and no grouping; missing and non-finite values are empty")
    func numbers() {
        #expect(GenerationsCSV.number(48.2) == "48.2")
        #expect(GenerationsCSV.number(1_234_567.5) == "1234567.5")
        #expect(GenerationsCSV.number(0) == "0.0")
        #expect(GenerationsCSV.number(nil) == "")
        #expect(GenerationsCSV.number(.nan) == "")
        #expect(GenerationsCSV.number(.infinity) == "")
        #expect(Double(GenerationsCSV.number(0.1 + 0.2)) == 0.1 + 0.2, "The text reads back as the same number")
    }

    @Test("The file has no column for a chat and nothing but the row's own values")
    func noContent() {
        let columns = GenerationsCSV.columns
        #expect(!columns.contains { $0.contains("chat") || $0.contains("message") || $0.contains("content") })
        #expect(Set(columns).count == columns.count)
        // What it says about tools and images is how many: whole numbers, whatever a
        // record holds, and one of two words for where it was asked.
        for word in ["name", "server", "argument", "result", "file", "folder", "path"] {
            #expect(!columns.contains { $0.contains(word) }, "\(word)")
        }
        let fields = GenerationsCSV.fields(for: Self.full)
        #expect(fields[19...22].allSatisfy { Int($0) != nil })
        #expect(GenerationOrigin(rawValue: fields[23]) != nil)
    }

    /// A small RFC 4180 reader, written separately from the writer under test.
    private static func parse(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var isQuoted = false
        var scalars = text.unicodeScalars.makeIterator()
        var pending = scalars.next()
        while let scalar = pending {
            pending = scalars.next()
            if isQuoted {
                if scalar == "\"" {
                    if pending == "\"" {
                        field.unicodeScalars.append("\"")
                        pending = scalars.next()
                    } else {
                        isQuoted = false
                    }
                } else {
                    field.unicodeScalars.append(scalar)
                }
            } else if scalar == "\"" {
                isQuoted = true
            } else if scalar == "," {
                row.append(field)
                field = ""
            } else if scalar == "\r", pending == "\n" {
                pending = scalars.next()
                row.append(field)
                rows.append(row)
                row = []
                field = ""
            } else {
                field.unicodeScalars.append(scalar)
            }
        }
        return rows
    }
}
