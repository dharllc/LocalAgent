import AppCore
import Foundation
import Testing

@testable import AppUI

@Suite("StatsFormatter", .hangBackstop)
struct StatsFormatterTests {
    let formatter = StatsFormatter(locale: Locale(identifier: "en_US"))

    @Test("The compact line matches the spec's example")
    func compactLine() {
        let line = formatter.compactLine(metrics: .fixture(), status: .complete, showStats: true)
        #expect(line == "48.2 tok/s · 0.4 s to first token · 512 tokens")
    }

    @Test("Missing values are left out")
    func missingValues() {
        let metrics = GenerationMetrics(outputTokens: 1)
        #expect(formatter.compactLine(metrics: metrics, status: .complete, showStats: true) == "1 token")

        let noSpeed = GenerationMetrics(outputTokens: 1234, ttftMs: 45.4, generationTPS: .infinity)
        #expect(
            formatter.compactLine(metrics: noSpeed, status: .complete, showStats: true)
                == "45 ms to first token · 1,234 tokens"
        )
        #expect(formatter.compactLine(metrics: nil, status: .complete, showStats: true) == nil)
    }

    @Test("Stopped and interrupted responses are marked")
    func markers() {
        let metrics = GenerationMetrics.fixture(outputTokens: 20, stopReason: .cancelled)
        #expect(
            formatter.compactLine(metrics: metrics, status: .cancelled, showStats: true)
                == "48.2 tok/s · 0.4 s to first token · 20 tokens · stopped"
        )
        #expect(
            formatter.compactLine(metrics: metrics, status: .interrupted, showStats: true)
                == "48.2 tok/s · 0.4 s to first token · 20 tokens · interrupted"
        )
        #expect(formatter.compactLine(metrics: nil, status: .cancelled, showStats: true) == "Stopped")
        #expect(formatter.compactLine(metrics: nil, status: .interrupted, showStats: true) == "Interrupted")
    }

    @Test("Hiding the stats line keeps the marker")
    func hidden() {
        #expect(formatter.compactLine(metrics: .fixture(), status: .complete, showStats: false) == nil)
        #expect(formatter.compactLine(metrics: .fixture(), status: .cancelled, showStats: false) == "Stopped")
    }

    @Test("The full row lists every field with units")
    func detailRows() {
        let rows = formatter.detailRows(for: .fixture(loadMs: 2100))
        let values = Dictionary(uniqueKeysWithValues: rows.map { ($0.label, $0.value) })
        #expect(values["Generation speed"] == "48.2 tok/s")
        #expect(values["Time to first token"] == "0.4 s")
        #expect(values["Output tokens"] == "512")
        #expect(values["Generation time"] == "10.6 s")
        #expect(values["Prompt tokens"] == "1,024")
        #expect(values["Prompt tokens from cache"] == "256")
        #expect(values["Prompt time"] == "0.4 s")
        #expect(values["Prompt speed"] == "2,194.3 tok/s")
        #expect(values["Model load time"] == "2.1 s")
        #expect(values["Peak memory"]?.contains("GB") == true)
        #expect(values["Context window"] == "8,192 tokens")
        #expect(values["Stop reason"] == "Finished")
        #expect(values["Asked from"] == "Window")
        #expect(rows.count == 13)
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test("The full row shows the tool counts for a response that was offered tools")
    func detailRowsWithTools() {
        var metrics = GenerationMetrics.fixture()
        metrics.toolsOffered = 6
        metrics.toolCalls = 2
        metrics.toolCallsRejected = 1
        let rows = formatter.detailRows(for: metrics)
        let values = Dictionary(uniqueKeysWithValues: rows.map { ($0.label, $0.value) })
        #expect(values["Tools offered"] == "6")
        #expect(values["Tool calls"] == "2")
        #expect(values["Tool calls rejected"] == "1")
        #expect(values["Images"] == nil)
        #expect(rows.count == 15)
        // After the context window, before where it was asked and how it ended.
        #expect(
            rows.suffix(6).map(\.label)
                == [
                    "Context window", "Tools offered", "Tool calls", "Tool calls rejected", "Asked from", "Stop reason",
                ]
        )

        // Offered and not called: the three rows are there, with zeros that were measured.
        var offered = GenerationMetrics.fixture()
        offered.toolsOffered = 14
        let offeredValues = Dictionary(
            uniqueKeysWithValues: formatter.detailRows(for: offered).map { ($0.label, $0.value) }
        )
        #expect(offeredValues["Tools offered"] == "14")
        #expect(offeredValues["Tool calls"] == "0")
        #expect(offeredValues["Tool calls rejected"] == "0")

        // A plain chat in which the model wrote a call anyway: what the engine reported.
        var stray = GenerationMetrics.fixture()
        stray.toolCallsRejected = 1
        #expect(formatter.detailRows(for: stray).contains(StatsRow(label: "Tool calls rejected", value: "1")))
    }

    @Test("The full row shows the image count for a prompt that had images, and where it was asked")
    func detailRowsWithImagesAndOrigin() {
        var metrics = GenerationMetrics.fixture()
        metrics.images = 1234
        metrics.origin = .quickAsk
        let rows = formatter.detailRows(for: metrics)
        let values = Dictionary(uniqueKeysWithValues: rows.map { ($0.label, $0.value) })
        #expect(values["Images"] == "1,234")
        #expect(values["Asked from"] == "Quick Ask")
        #expect(values["Tools offered"] == nil)
        #expect(rows.count == 13)
        #expect(rows.suffix(3).map(\.label) == ["Images", "Asked from", "Stop reason"])
    }

    @Test("Load time appears only when the response triggered a load; unknown values show a dash")
    func detailRowsMissing() {
        let rows = formatter.detailRows(for: GenerationMetrics(stopReason: .maxTokens))
        let values = Dictionary(uniqueKeysWithValues: rows.map { ($0.label, $0.value) })
        #expect(values["Model load time"] == nil)
        #expect(values["Tools offered"] == nil)
        #expect(values["Tool calls"] == nil)
        #expect(values["Images"] == nil)
        #expect(values["Asked from"] == "Window")
        #expect(rows.count == 12)
        #expect(values["Generation speed"] == "—")
        #expect(values["Time to first token"] == "—")
        #expect(values["Prompt time"] == "—")
        #expect(values["Prompt speed"] == "—")
        #expect(values["Peak memory"] == "—")
        #expect(values["Context window"] == "—")
        #expect(values["Generation time"] == "0 ms")
        #expect(values["Stop reason"] == "Reached the token limit")
    }

    @Test("Pieces")
    func pieces() {
        #expect(formatter.speed(nil) == nil)
        #expect(formatter.speed(.nan) == nil)
        #expect(formatter.speed(-1) == nil)
        #expect(formatter.speed(0) == "0.0 tok/s")
        #expect(formatter.speed(120.04) == "120.0 tok/s")
        #expect(formatter.tokens(0) == "0 tokens")
        #expect(formatter.duration(milliseconds: 99.4) == "99 ms")
        #expect(formatter.duration(milliseconds: 100) == "0.1 s")
        #expect(formatter.duration(milliseconds: 75_300) == "75.3 s")
        #expect(formatter.stopReason(.cancelled) == "Stopped")
        #expect(formatter.stopReason(.error) == "Error")
        #expect(formatter.origin(.window) == "Window")
        #expect(formatter.origin(.quickAsk) == "Quick Ask")
        #expect(formatter.origin(.scheduledTask) == "Scheduled Task")
        #expect(formatter.integer(1_234_567) == "1,234,567")
        #expect(formatter.share(nil) == nil)
        #expect(formatter.share(.infinity) == nil)
        #expect(formatter.share(-0.1) == nil)
        #expect(formatter.share(0) == "0%")
        #expect(formatter.share(0.025) == "2.5%")
        #expect(formatter.share(0.5) == "50%")
        #expect(formatter.fileSize(7_100_000_000).contains("GB"))
        #expect(formatter.memory(1 << 30).contains("GB"))
    }

    @Test("Numbers follow the locale")
    func locale() {
        let german = StatsFormatter(locale: Locale(identifier: "de_DE"))
        #expect(german.speed(48.2) == "48,2 tok/s")
        #expect(german.share(0.025)?.hasPrefix("2,5") == true)
    }
}
