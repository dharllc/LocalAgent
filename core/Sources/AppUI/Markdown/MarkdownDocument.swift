import Foundation

/// The parsed form of one message, kept up to date as the message streams.
///
/// Frozen blocks keep their inline runs and highlighting. Each update parses the
/// open tail and reuses unchanged paragraphs and code lines within it. A source
/// that no longer extends the previous text starts a new document.
///
/// ElectronMarkdown holds one document for a streaming response.
final class MarkdownDocument {
    /// Counters for the performance tests. They count work done, never content.
    struct Statistics: Equatable {
        /// Updates that parsed something.
        var updates = 0
        /// Updates answered from the cache because nothing changed.
        var cacheHits = 0
        /// Times the source stopped being an extension of the previous source.
        var resets = 0
        /// Bytes handed to the block parser, counting every re-parse.
        var parsedBytes = 0
        /// Top-level blocks produced by the block parser, counting every re-parse.
        var parsedBlocks = 0
        /// Inline texts parsed rather than reused.
        var inlineParses = 0
        /// Bytes of code tokenized rather than reused.
        var highlightedBytes = 0
    }

    private(set) var blocks: [MarkdownBlock] = []
    private(set) var statistics = Statistics()
    /// How many leading blocks are frozen.
    private(set) var frozenBlockCount = 0

    private var bytes: [UInt8] = []
    private var isStreaming = false
    private var hasParsed = false
    /// Where the open tail starts: the byte after the last frozen block.
    private var tailStart = 0
    /// End of the complete lines already examined for blocks to freeze.
    private var examinedEnd = 0
    private var memo = ParseMemo()

    init() {}

    /// Brings the document up to date with `source` and returns its blocks.
    ///
    /// - Parameters:
    ///   - source: The whole message so far.
    ///   - isStreaming: True while more text may follow.
    @discardableResult
    func update(_ source: String, isStreaming: Bool) -> [MarkdownBlock] {
        let newBytes = Array(source.utf8)
        let extendsPrevious = hasParsed && MarkdownBytes.hasPrefix(newBytes, bytes)
        if extendsPrevious && newBytes.count == bytes.count && isStreaming == self.isStreaming {
            statistics.cacheHits += 1
            return blocks
        }
        if hasParsed && !extendsPrevious {
            statistics.resets += 1
            frozenBlockCount = 0
            tailStart = 0
            examinedEnd = 0
            memo.removeAll()
        }
        bytes = newBytes
        self.isStreaming = isStreaming
        hasParsed = true
        statistics.updates += 1

        let completeEnd = (bytes.lastIndex(of: Ascii.newline) ?? -1) + 1
        if completeEnd > examinedEnd {
            freeze(through: completeEnd)
        }
        let tail = parse(tailStart..<bytes.count, isStreaming: isStreaming)
        blocks.replaceSubrange(frozenBlockCount..., with: tail.blocks)

        if !isStreaming { memo.removeAll() }
        statistics.inlineParses = memo.inlineParses
        statistics.highlightedBytes = memo.highlightedBytes
        return blocks
    }

    /// Freezes the blocks that the complete lines up to `completeEnd` have finished.
    ///
    /// Only complete lines count, and the parse is not speculative, so what it finds cannot
    /// be changed by text that arrives later: the parser decides where a block starts
    /// looking backwards only. Every block but the last is therefore final. The last one is
    /// final too when the text ends with a blank line and nothing is left open: a list can
    /// continue after a blank line, and so can an unclosed fence.
    private func freeze(through completeEnd: Int) {
        let parsed = parse(tailStart..<completeEnd, isStreaming: false)
        var finished = max(parsed.blocks.count - 1, 0)
        if let last = parsed.blocks.last, parsed.endsWithBlankLine, parsed.unclosedFences == 0, !last.isList {
            finished = parsed.blocks.count
        }
        blocks.replaceSubrange(frozenBlockCount..., with: parsed.blocks.prefix(finished))
        frozenBlockCount += finished
        tailStart = finished == parsed.blocks.count ? completeEnd : tailStart + parsed.offsets[finished]
        examinedEnd = completeEnd
    }

    private struct Parsed {
        let blocks: [MarkdownBlock]
        let offsets: [Int]
        let endsWithBlankLine: Bool
        let unclosedFences: Int
    }

    private func parse(_ range: Range<Int>, isStreaming: Bool) -> Parsed {
        var parser = BlockParser(
            bytes: Array(bytes[range]),
            baseOffset: range.lowerBound,
            isStreaming: isStreaming,
            memo: memo
        )
        let parsed = parser.parseDocument(firstID: frozenBlockCount)
        memo = parser.memo
        statistics.parsedBytes += range.count
        statistics.parsedBlocks += parsed.blocks.count
        return Parsed(
            blocks: parsed.blocks,
            offsets: parsed.offsets,
            endsWithBlankLine: parser.endsWithBlankLine,
            unclosedFences: parser.unclosedFences
        )
    }
}

extension MarkdownBlock {
    var isList: Bool {
        if case .list = kind { return true }
        return false
    }
}
