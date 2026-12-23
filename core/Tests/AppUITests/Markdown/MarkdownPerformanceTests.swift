import Foundation
import Testing

@testable import AppUI

/// The renderer's reason for existing: a streaming update must cost the same whether the
/// message is one paragraph or a hundred kilobytes.
///
/// The main assertions count work (bytes parsed, texts parsed, bytes highlighted) through
/// `MarkdownDocument.statistics`, which is deterministic. The timing assertions are a
/// backstop with wide margins. They measure processor time, not wall-clock time, so a busy
/// machine does not fail them; and tests run in a debug build, where the parser is about
/// five times slower than in a release build.
@Suite(.serialized, .hangBackstop) struct MarkdownPerformanceTests {
    /// Streams `source` a few characters at a time, as tokens arrive from a model.
    private func stream(_ source: String, chunkSize: Int = 12) -> MarkdownDocument {
        let document = MarkdownDocument()
        var text = ""
        for chunk in MarkdownFixtures.chunks(of: source, size: chunkSize) {
            text += chunk
            document.update(text, isStreaming: true)
        }
        return document
    }

    @Test func streamingWorkIsLinearInTheLengthOfTheMessage() {
        let half = MarkdownFixtures.longDocument(bytes: 50_000)
        let whole = MarkdownFixtures.longDocument(bytes: 100_000)
        let halfWork = stream(half).statistics
        let wholeWork = stream(whole).statistics

        // Twice the message, twice the work. Re-parsing the whole message on every update
        // would make it four times: 420 MB parsed for the 100 KB message instead of 1.3 MB.
        let growth = Double(whole.utf8.count) / Double(half.utf8.count)
        #expect(growth > 1.9 && growth < 2.1)
        #expect(Double(wholeWork.parsedBytes) < Double(halfWork.parsedBytes) * growth * 1.15)
        #expect(Double(wholeWork.parsedBlocks) < Double(halfWork.parsedBlocks) * growth * 1.15)
        #expect(Double(wholeWork.inlineParses) < Double(halfWork.inlineParses) * growth * 1.15)
        #expect(Double(wholeWork.highlightedBytes) < Double(halfWork.highlightedBytes) * growth * 1.15)

        // In absolute terms: each update parses about one block's worth of text (157 bytes on
        // average), the code tokenized adds up to one and a half times the message, and
        // nothing ever starts over.
        #expect(wholeWork.updates == MarkdownFixtures.chunks(of: whole, size: 12).count)
        #expect(wholeWork.parsedBytes / wholeWork.updates < 400)
        #expect(wholeWork.parsedBytes < whole.utf8.count * 20)
        #expect(wholeWork.inlineParses < wholeWork.updates)
        #expect(wholeWork.highlightedBytes < whole.utf8.count * 2)
        #expect(wholeWork.resets == 0)
    }

    @Test func theCostOfAnUpdateDoesNotDependOnWhereInTheMessageItIs() {
        // Work done by the first thousand updates of a 100 KB stream and by the last thousand.
        let source = MarkdownFixtures.longDocument(bytes: 100_000)
        let chunks = MarkdownFixtures.chunks(of: source, size: 12)
        let document = MarkdownDocument()
        var text = ""
        var checkpoints: [MarkdownDocument.Statistics] = []
        for (index, chunk) in chunks.enumerated() {
            if index == 1_000 || index == chunks.count - 1_000 { checkpoints.append(document.statistics) }
            text += chunk
            document.update(text, isStreaming: true)
        }
        let early = checkpoints[0].parsedBytes
        let late = document.statistics.parsedBytes - checkpoints[1].parsedBytes
        #expect(Double(late) < Double(early) * 1.3)
        #expect(document.frozenBlockCount >= document.blocks.count - 2)
    }

    @Test func anAppendToALongMessageIsFarInsideAFrame() {
        let source = MarkdownFixtures.longDocument(bytes: 100_000)
        let chunks = MarkdownFixtures.chunks(of: source, size: 12)
        let measured = 1_000
        var prefix = ""
        for chunk in chunks.dropLast(measured) { prefix += chunk }

        var slowest = 0.0
        let total = fastest {
            let document = MarkdownDocument()
            document.update(prefix, isStreaming: true)
            var text = prefix
            slowest = 0
            for chunk in chunks.suffix(measured) {
                text += chunk
                slowest = max(slowest, fastest(of: 1) { document.update(text, isStreaming: true) })
            }
        }
        // A frame at 60 fps is 16.7 ms. Measured: about 11 µs per update in a release build
        // and 55 µs in a debug build, with no update over 0.3 ms. The bound on the mean
        // leaves a debug build nearly twenty times that.
        #expect(total / Double(measured) < 0.001)
        #expect(slowest < 0.016)
    }

    @Test func parsingALongMessageInOneGoIsFast() {
        let source = MarkdownFixtures.longDocument(bytes: 100_000)
        var count = 0
        let seconds = fastest { count = MarkdownDocument().update(source, isStreaming: false).count }
        // Measured: about 10 ms in a release build, 55 ms in a debug build.
        #expect(seconds < 1)
        #expect(count > 500)
    }

    @Test func aLongOpenCodeBlockIsNotHighlightedAgainOnEveryUpdate() {
        // The worst case for the open tail: one block that keeps growing.
        var source = "```swift\n"
        for index in 0..<400 { source += "let value\(index) = compute(\(index), \"label\") // comment \(index)\n" }
        let work = stream(source).statistics
        // Each line is tokenized once when it completes, and the open line once per update:
        // a few times the source in all. Starting over each time would be 900 times the source.
        #expect(work.highlightedBytes < source.utf8.count * 8)
        #expect(work.inlineParses == 0)
    }
}
