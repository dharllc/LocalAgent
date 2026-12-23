import Foundation

/// Remembers the expensive leaves of the previous parse of a document's open tail, so that
/// re-parsing the tail after a few more streamed characters only redoes what changed.
///
/// Entries are keyed by the leaf's byte offset in the document. A streamed document only
/// grows, so the same offset is the same leaf; the bytes are compared anyway, which makes a
/// stale entry a miss rather than a wrong answer. Entries a parse does not touch are dropped
/// at the next `beginPass()`, so the memo never holds more than one tail's worth.
struct ParseMemo {
    private struct InlineEntry {
        let bytes: [UInt8]
        let text: InlineText
    }

    private struct CodeEntry {
        let language: String
        /// The code's finished lines: everything up to and including its last line ending.
        let stable: [UInt8]
        /// The chunks and highlighter state after consuming `stable`.
        let code: HighlightedCode
    }

    private var previousInline: [Int: InlineEntry] = [:]
    private var currentInline: [Int: InlineEntry] = [:]
    private var previousCode: [Int: CodeEntry] = [:]
    private var currentCode: [Int: CodeEntry] = [:]

    /// Inline texts parsed (not reused) since the memo was created.
    private(set) var inlineParses = 0
    /// Bytes of code tokenized (not reused) since the memo was created.
    private(set) var highlightedBytes = 0

    /// Starts a parse: what the last parse used becomes what this one may reuse.
    mutating func beginPass() {
        previousInline = currentInline
        currentInline = [:]
        previousCode = currentCode
        currentCode = [:]
    }

    /// Forgets everything except the counters.
    mutating func removeAll() {
        beginPass()
        beginPass()
    }

    mutating func inlineText(key: Int, bytes: [UInt8]) -> InlineText {
        if let entry = previousInline[key], entry.bytes.count == bytes.count,
            MarkdownBytes.hasPrefix(bytes, entry.bytes)
        {
            currentInline[key] = entry
            return entry.text
        }
        inlineParses += 1
        let text = InlineText(runs: InlineParser.parse(bytes))
        currentInline[key] = InlineEntry(bytes: bytes, text: text)
        return text
    }

    /// The highlighted chunks of a code block. A block that grew since the last parse is
    /// highlighted from where its finished lines ended: only its last line is tokenized
    /// again, and its finished chunks are the very arrays returned last time.
    mutating func chunks(key: Int, language: String, code: [UInt8]) -> [CodeChunk] {
        let stableEnd = (code.lastIndex(of: Ascii.newline) ?? -1) + 1
        var highlighted = HighlightedCode(language: language)
        var lineStart = 0
        if let entry = previousCode[key], entry.language == language, entry.stable.count <= stableEnd,
            MarkdownBytes.hasPrefix(code, entry.stable)
        {
            highlighted = entry.code
            lineStart = entry.stable.count
        }
        let consumedBefore = highlighted.consumedBytes
        for index in lineStart..<stableEnd where code[index] == Ascii.newline {
            highlighted.consume(code[lineStart..<index], isTerminated: true)
            lineStart = index + 1
        }
        currentCode[key] = CodeEntry(language: language, stable: Array(code[..<stableEnd]), code: highlighted)
        highlighted.consume(code[stableEnd...], isTerminated: false)
        highlightedBytes += highlighted.consumedBytes - consumedBefore
        return highlighted.chunks
    }
}

/// A code block being highlighted line by line and cut into chunks.
struct HighlightedCode: Sendable {
    private var highlighter: SyntaxHighlighter
    private var finished: [CodeChunk] = []
    private var linesInOpenChunk = 0

    init(language: String) {
        highlighter = SyntaxHighlighter(language: language)
    }

    var consumedBytes: Int { highlighter.consumedBytes }

    /// Every chunk so far: the finished ones, then the open one if it has any text.
    var chunks: [CodeChunk] {
        let open = highlighter.tokens
        return open.isEmpty ? finished : finished + [CodeChunk(id: finished.count, tokens: open)]
    }

    /// Highlights a whole text at once.
    static func chunks(of text: String, language: String) -> [CodeChunk] {
        var memo = ParseMemo()
        return memo.chunks(key: 0, language: language, code: Array(text.utf8))
    }

    mutating func consume(_ line: ArraySlice<UInt8>, isTerminated: Bool) {
        // A full chunk is finished when the next line starts. An empty last line is not a
        // start: it stays with the chunk as a trailing line ending, so it is still shown.
        if linesInOpenChunk == CodeChunk.lineCount, isTerminated || !line.isEmpty {
            finished.append(CodeChunk(id: finished.count, tokens: highlighter.takeLines()))
            linesInOpenChunk = 0
        }
        highlighter.consume(line, isTerminated: isTerminated)
        linesInOpenChunk += 1
    }
}
