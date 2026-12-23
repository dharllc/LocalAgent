import Foundation
import Testing

@testable import AppUI

/// The incremental document must always show exactly what parsing the whole text would.
@Suite(.hangBackstop) struct MarkdownDocumentTests {
    /// Streams `source` in the given chunks, checking after every chunk that the document
    /// equals a from-scratch parse of the text so far, then finishes and checks again.
    private func expectStreamingMatchesFullParse(
        _ source: String,
        chunkSizes: () -> Int,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let document = MarkdownDocument()
        var text = ""
        var rest = Substring(source)
        while !rest.isEmpty {
            let chunk = rest.prefix(chunkSizes())
            rest = rest.dropFirst(chunk.count)
            text += chunk
            let expected = BlockParser.parse(text, isStreaming: true)
            let blocks = document.update(text, isStreaming: true)
            if blocks != expected {
                Issue.record(
                    "streaming mismatch after \(text.debugDescription): \(describe(document.blocks))",
                    sourceLocation: sourceLocation
                )
                return
            }
        }
        let expected = BlockParser.parse(source)
        let blocks = document.update(source, isStreaming: false)
        #expect(
            blocks == expected,
            "finished mismatch for \(source.debugDescription)",
            sourceLocation: sourceLocation
        )
    }

    @Test func aChangingBlockFreezesWithItsFinalContent() {
        let document = MarkdownDocument()
        let partial = document.update("--", isStreaming: true)
        #expect(describe(partial) == "p(--)")
        let finished = document.update("---\n\nnext", isStreaming: true)
        #expect(describe(finished[0]) == "hr")
        #expect(document.frozenBlockCount == 1)
    }

    @Test(arguments: [1, 2, 3, 7, 16, 61, 5_000])
    func streamingEveryBlockTypeMatchesAFullParse(chunkSize: Int) {
        expectStreamingMatchesFullParse(MarkdownFixtures.everything) { chunkSize }
        let windowsLineEndings = MarkdownFixtures.everything.replacingOccurrences(of: "\n", with: "\r\n")
        expectStreamingMatchesFullParse(windowsLineEndings) { chunkSize }
    }

    /// Documents assembled at random from lines that start, continue, and end every kind of
    /// block, streamed in random chunks. This is the test that keeps the freezing rule honest.
    @Test(arguments: 0..<8)
    func streamingRandomDocumentsMatchesAFullParse(seed: UInt64) {
        let lines = [
            "", "", "", "text", "more *text* here", "# heading", "## two", "- item", "- [x] task", "  - nested",
            "  continued",
            "    deeper", "1. one", "2. two", "   in ordered", "> quote", "> - quoted item", ">", "> > deep", "```",
            "```swift",
            "``", "~~~", "let a = 1 // c", "| a | b |", "|---|---|", "|:-|-:|", "| 1 | 2 |", "|", "|--", "a | b", "$$",
            "\\[",
            "\\]", "x = y $$", "---", "***", "<div>", "[link](https://a.b)", "  ```", "  | c | d |", "  |---|---|",
            "\t- tab",
            "- ", "1.", "#", "-", "> ```", "> | q | r |", "> |--",
        ]
        var generator = SeededGenerator(seed: seed)
        for _ in 0..<60 {
            let count = Int.random(in: 1...24, using: &generator)
            let separator = Int.random(in: 0..<8, using: &generator) == 0 ? "\r\n" : "\n"
            var source = (0..<count).map { _ in lines.randomElement(using: &generator)! }.joined(separator: separator)
            if Bool.random(using: &generator) { source += separator }
            expectStreamingMatchesFullParse(source) { Int.random(in: 1...9, using: &generator) }
        }
    }

    /// The same, one character at a time, over strings of raw syntax characters.
    @Test(arguments: 100..<104)
    func streamingRandomCharactersMatchesAFullParse(seed: UInt64) {
        let alphabet = Array("ab  \n\n\n-*>#|`~$\\[]()1.:_x\t")
        var generator = SeededGenerator(seed: seed)
        for _ in 0..<150 {
            let length = Int.random(in: 0...50, using: &generator)
            let source = String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
            expectStreamingMatchesFullParse(source) { 1 }
        }
    }

    @Test func finishedBlocksAreFrozenAndKeepTheirIdentity() {
        let source = MarkdownFixtures.longDocument(bytes: 20_000)
        let document = MarkdownDocument()
        var text = ""
        var previous: [MarkdownBlock] = []
        var previousFrozen = 0
        for chunk in MarkdownFixtures.chunks(of: source, size: 9) {
            text += chunk
            let blocks = document.update(text, isStreaming: true)
            let frozen = document.frozenBlockCount
            // Frozen blocks only accumulate, and each is the very block shown last time.
            #expect(frozen >= previousFrozen)
            #expect(Array(blocks.prefix(previousFrozen)) == Array(previous.prefix(previousFrozen)))
            #expect(blocks.map(\.id) == Array(blocks.indices))
            previous = blocks
            previousFrozen = frozen
        }
        // Everything but the open tail is frozen: at most the last block or two.
        #expect(previous.count > 100)
        #expect(previousFrozen >= previous.count - 2)

        let finished = document.update(source, isStreaming: false)
        #expect(Array(finished.prefix(previousFrozen)) == Array(previous.prefix(previousFrozen)))
        #expect(finished == BlockParser.parse(source))
    }

    @Test(arguments: [
        ("para\n\n", 1),
        ("para\n", 0),
        ("para\n\nnext", 1),
        ("a\n\nb\n", 1),
        ("a\nb\n# h\n", 1),
        ("# h\n\n", 1),
        ("\n\n\n", 0),
        ("\n\npara\n\n", 1),
        // A list can continue after a blank line, so it is not finished by one.
        ("- a\n\n", 0),
        ("- a\n\ntext\n", 1),
        // Nor is an open fence, whose blank lines are code.
        ("```\ncode\n\n", 0),
        ("```\ncode\n```\n\n", 1),
        ("```\ncode\n```\n", 0),
        ("> a\n\n", 1),
        ("> ```\n> code\n\n", 0),
        ("| a |\n|---|\n| 1 |\n\n", 1),
        ("$$\nx\n\n", 1),
        ("a\n\nb\n\nc\n\nd", 3),
    ])
    func blocksAreFrozenAsSoonAsTheyCannotChange(source: String, frozen: Int) {
        let document = MarkdownDocument()
        document.update(source, isStreaming: true)
        #expect(document.frozenBlockCount == frozen)
        #expect(document.blocks == BlockParser.parse(source, isStreaming: true))
    }

    @Test func anUnchangedSourceIsAnsweredFromTheCache() {
        let document = MarkdownDocument()
        let first = document.update(MarkdownFixtures.everything, isStreaming: false)
        let work = document.statistics
        #expect(work.updates == 1)
        #expect(work.cacheHits == 0)
        #expect(work.parsedBytes >= MarkdownFixtures.everything.utf8.count)

        let second = document.update(MarkdownFixtures.everything, isStreaming: false)
        #expect(second == first)
        var expected = work
        expected.cacheHits = 1
        #expect(document.statistics == expected)
        #expect(document.blocks == first)
    }

    @Test func anEmptyDocumentHasNoBlocks() {
        let document = MarkdownDocument()
        #expect(document.blocks.isEmpty)
        #expect(document.update("", isStreaming: true).isEmpty)
        #expect(document.update("", isStreaming: true).isEmpty)
        #expect(document.update("", isStreaming: false).isEmpty)
        #expect(document.statistics.updates == 2)
        #expect(document.statistics.cacheHits == 1)
        #expect(document.statistics.resets == 0)
        #expect(document.frozenBlockCount == 0)
    }

    @Test func endingTheStreamDropsWhatWasSpeculative() {
        let document = MarkdownDocument()
        #expect(describe(document.update("text\n\n| a | b", isStreaming: true)) == "p(text) table[ll](a|b)")
        #expect(describe(document.update("text\n\n| a | b", isStreaming: false)) == "p(text) p(| a | b)")
        #expect(document.statistics.updates == 2)
        #expect(document.statistics.resets == 0)
        // And a stream may pick up again where it left off.
        let resumed = document.update("text\n\n| a | b |\n|--", isStreaming: true)
        #expect(describe(resumed) == "p(text) table[ll](a|b)")
        #expect(document.statistics.resets == 0)
    }

    @Test func aSourceThatIsNotAnExtensionStartsOver() {
        let document = MarkdownDocument()
        document.update("# One\n\nfirst paragraph\n\nsecond", isStreaming: true)
        #expect(document.frozenBlockCount == 2)

        // Different text of the same length, a shorter text, and a longer unrelated one.
        for source in ["# Two\n\nfirst paragraph\n\nsecond", "# Two", "- a\n- b\n\n```swift\nlet a = 1\n```\n\nend"] {
            let before = document.statistics.resets
            #expect(document.update(source, isStreaming: true) == BlockParser.parse(source, isStreaming: true))
            #expect(document.statistics.resets == before + 1)
        }
        #expect(document.update("", isStreaming: false).isEmpty)
        #expect(document.frozenBlockCount == 0)
    }

    @Test func onlyTheChangedLeavesOfTheTailAreParsedAgain() {
        // A long list is one open block. Appending to its last item must not re-parse the
        // inline text of the other items, or re-highlight its finished code.
        var source = "Intro\n\n"
        for index in 1...40 { source += "- item \(index) with **bold** text\n" }
        source += "- code:\n  ```swift\n"
        for index in 1...40 { source += "  let value\(index) = \(index)\n" }
        source += "  let last = 0"
        let document = MarkdownDocument()
        document.update(source, isStreaming: true)
        let before = document.statistics

        var text = source
        let steps = 50
        for index in 0..<steps {
            text += index % 10 == 9 ? "\n  let x = 1" : "y"
            document.update(text, isStreaming: true)
        }
        #expect(document.blocks == BlockParser.parse(text, isStreaming: true))
        let after = document.statistics
        // No list item is parsed again: only the code block grows.
        #expect(after.inlineParses == before.inlineParses)
        // Only the open last line of the code is tokenized again, plus each new line once.
        #expect(after.highlightedBytes - before.highlightedBytes < steps * 40)
        #expect(after.updates - before.updates == steps)
    }
}
