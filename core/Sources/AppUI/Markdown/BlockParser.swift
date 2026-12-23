import Foundation

/// Parses Markdown source into blocks.
///
/// This is not a complete CommonMark implementation. It covers what language models emit,
/// and it is deliberately forgiving about indentation. Two properties matter more than
/// conformance:
///
/// - **Nothing is lost.** Text that is not recognized as syntax comes out as text.
/// - **Blocks are decided looking backwards only.** Where a block starts never depends on a
///   later line, so once a second block has started, everything before it is final. That is
///   what lets `MarkdownDocument` freeze finished blocks while a response streams.
///
/// Departures from CommonMark, all on purpose: a line break inside a paragraph is kept as a
/// line break (models rarely hard-wrap, and often rely on single newlines); there are no
/// indented code blocks, setext headings, or lazy continuation lines; and display math
/// (`$$ … $$`, `\[ … \]`) passes through as literal text.
struct BlockParser {
    /// Containers nested deeper than this are shown as text. Bounds recursion on input such
    /// as ten thousand `>` characters.
    static let maximumDepth = 24

    /// A line of the source, as a byte range without its line ending. `start` moves right as
    /// containers strip their markers and indentation.
    struct SourceLine: Equatable {
        var start: Int
        var end: Int
    }

    private struct Fence {
        let character: UInt8
        let count: Int
        let language: String
    }

    private struct ListMarker {
        let isOrdered: Bool
        let number: Int
        let task: Bool?
        /// Columns before the marker.
        let indent: Int
        /// Column where the item's content starts.
        let contentIndent: Int
        /// The rest of the marker's line.
        let content: SourceLine
        /// Whether a line starting with this marker may end a paragraph.
        let interruptsParagraph: Bool
    }

    private struct TableStart {
        let header: [SourceLine]
        let alignments: [TableAlignment]
        let bodyStart: Int
    }

    private typealias Started = (kind: MarkdownBlock.Kind, next: Int)

    private let bytes: [UInt8]
    private let baseOffset: Int
    private let isStreaming: Bool
    private let lines: [SourceLine]
    private let endsWithPartialLine: Bool

    /// Reused across parses of a streaming document's tail. See `ParseMemo`.
    var memo: ParseMemo

    /// Fences the last `parseDocument()` found without a closing fence, at any depth.
    private(set) var unclosedFences = 0

    /// Whether the source ends with a blank line.
    var endsWithBlankLine: Bool {
        lines.last.map { trimmedLeading($0).start == $0.end } ?? false
    }

    /// - Parameters:
    ///   - bytes: UTF-8 source, or the tail of one.
    ///   - baseOffset: Where `bytes` starts in the whole document. Keys the memo.
    ///   - isStreaming: Whether more text may follow. Enables showing a table as soon as its
    ///     header row starts, and hides a half-typed closing fence.
    init(bytes: [UInt8], baseOffset: Int = 0, isStreaming: Bool = false, memo: ParseMemo = ParseMemo()) {
        self.bytes = bytes
        self.baseOffset = baseOffset
        self.isStreaming = isStreaming
        self.memo = memo
        var lines: [SourceLine] = []
        var start = 0
        for index in bytes.indices where bytes[index] == Ascii.newline {
            lines.append(Self.line(in: bytes, from: start, to: index))
            start = index + 1
        }
        endsWithPartialLine = start < bytes.count
        if endsWithPartialLine { lines.append(Self.line(in: bytes, from: start, to: bytes.count)) }
        self.lines = lines
    }

    /// Parses a whole document in one go.
    static func parse(_ source: String, isStreaming: Bool = false) -> [MarkdownBlock] {
        var parser = BlockParser(bytes: Array(source.utf8), isStreaming: isStreaming)
        return parser.parseDocument().blocks
    }

    /// Parses the top-level blocks. `offsets[i]` is where `blocks[i]` starts in `bytes`.
    mutating func parseDocument(firstID: Int = 0) -> (blocks: [MarkdownBlock], offsets: [Int]) {
        memo.beginPass()
        unclosedFences = 0
        let parsed = parseBlocks(lines, atEnd: true, depth: 0, firstID: firstID)
        return (parsed.blocks, parsed.firstLines.map { lines[$0].start })
    }

    private static func line(in bytes: [UInt8], from start: Int, to end: Int) -> SourceLine {
        let hasCarriageReturn = end > start && bytes[end - 1] == Ascii.carriageReturn
        return SourceLine(start: start, end: hasCarriageReturn ? end - 1 : end)
    }

    // MARK: - Blocks

    private mutating func parseBlocks(
        _ lines: [SourceLine],
        atEnd: Bool,
        depth: Int,
        firstID: Int = 0
    ) -> (blocks: [MarkdownBlock], firstLines: [Int]) {
        var blocks: [MarkdownBlock] = []
        var firstLines: [Int] = []
        var paragraphStart: Int?
        var index = 0
        while index <= lines.count {
            var started: Started?
            let isBlank = index < lines.count && trimmedLeading(lines[index]).start == lines[index].end
            if index < lines.count && !isBlank {
                started = startBlock(lines, at: index, inParagraph: paragraphStart != nil, atEnd: atEnd, depth: depth)
                if started == nil {
                    paragraphStart = paragraphStart ?? index
                    index += 1
                    continue
                }
            }
            // A blank line, the start of another block, or the end: the paragraph is over.
            if let start = paragraphStart {
                blocks.append(MarkdownBlock(id: firstID + blocks.count, kind: .paragraph(inline(lines[start..<index]))))
                firstLines.append(start)
                paragraphStart = nil
            }
            if let started {
                blocks.append(MarkdownBlock(id: firstID + blocks.count, kind: started.kind))
                firstLines.append(index)
            }
            index = started?.next ?? index + 1
        }
        return (blocks, firstLines)
    }

    /// The block that starts at `lines[index]`, or nil if the line is paragraph text.
    private mutating func startBlock(
        _ lines: [SourceLine],
        at index: Int,
        inParagraph: Bool,
        atEnd: Bool,
        depth: Int
    ) -> Started? {
        let line = lines[index]
        let content = trimmedLeading(line)
        if let fence = fenceOpening(content) { return parseFence(lines, at: index, fence, atEnd: atEnd) }
        if let block = heading(content) { return (block, index + 1) }
        if let closer = mathCloser(content) { return parseMath(lines, at: index, closer: closer) }
        if isThematicBreak(content) { return (.thematicBreak, index + 1) }
        if depth < Self.maximumDepth {
            if bytes[content.start] == Ascii.greaterThan {
                return parseQuote(lines, at: index, atEnd: atEnd, depth: depth)
            }
            if let marker = listMarker(line), !inParagraph || marker.interruptsParagraph {
                return parseList(lines, at: index, marker, atEnd: atEnd, depth: depth)
            }
        }
        if let table = tableStart(lines, at: index, inParagraph: inParagraph, atEnd: atEnd) {
            return parseTable(lines, table)
        }
        return nil
    }

    // MARK: - Lines

    private func leadingColumns(_ line: SourceLine) -> (columns: Int, contentStart: Int) {
        var columns = 0
        var index = line.start
        while index < line.end, bytes[index] == Ascii.space || bytes[index] == Ascii.tab {
            columns += bytes[index] == Ascii.tab ? 4 : 1
            index += 1
        }
        return (columns, index)
    }

    private func trimmedLeading(_ line: SourceLine) -> SourceLine {
        SourceLine(start: leadingColumns(line).contentStart, end: line.end)
    }

    private func trimmed(_ line: SourceLine) -> SourceLine {
        var result = trimmedLeading(line)
        while result.end > result.start, Ascii.isWhitespace(bytes[result.end - 1]) { result.end -= 1 }
        return result
    }

    /// Removes up to `columns` columns of leading whitespace.
    private func stripped(_ line: SourceLine, columns: Int) -> SourceLine {
        var remaining = columns
        var result = line
        while remaining > 0, result.start < result.end,
            bytes[result.start] == Ascii.space || bytes[result.start] == Ascii.tab
        {
            remaining -= bytes[result.start] == Ascii.tab ? 4 : 1
            result.start += 1
        }
        return result
    }

    private func runEnd(of character: UInt8, in line: SourceLine) -> Int {
        var end = line.start
        while end < line.end, bytes[end] == character { end += 1 }
        return end
    }

    private func joined(_ lines: ArraySlice<SourceLine>) -> [UInt8] {
        var result: [UInt8] = []
        for (offset, line) in lines.enumerated() {
            if offset > 0 { result.append(Ascii.newline) }
            result.append(contentsOf: bytes[line.start..<line.end])
        }
        return result
    }

    /// Inline content of the given lines, each trimmed, joined by line breaks.
    private mutating func inline(_ lines: ArraySlice<SourceLine>) -> InlineText {
        let text = joined(ArraySlice(lines.map(trimmed)))
        return memo.inlineText(key: baseOffset + trimmedLeading(lines[lines.startIndex]).start, bytes: text)
    }

    // MARK: - Headings, breaks, math

    private mutating func heading(_ content: SourceLine) -> MarkdownBlock.Kind? {
        let markerEnd = runEnd(of: Ascii.hash, in: content)
        let level = markerEnd - content.start
        guard (1...6).contains(level), markerEnd == content.end || Ascii.isWhitespace(bytes[markerEnd]) else {
            return nil
        }
        var text = trimmed(SourceLine(start: markerEnd, end: content.end))
        // A closing run of `#` is syntax when it stands apart from the text: `## Title ##`.
        var close = text.end
        while close > text.start, bytes[close - 1] == Ascii.hash { close -= 1 }
        if close == text.start || Ascii.isWhitespace(bytes[close - 1]) { text.end = close }
        return .heading(level: level, text: inline([text]))
    }

    private func isThematicBreak(_ content: SourceLine) -> Bool {
        let character = bytes[content.start]
        guard character == Ascii.minus || character == Ascii.star || character == Ascii.underscore else { return false }
        var count = 0
        for index in content.start..<content.end {
            if bytes[index] == character {
                count += 1
            } else if !Ascii.isWhitespace(bytes[index]) {
                return false
            }
        }
        return count >= 3
    }

    /// The closing delimiter if the line opens display math: `$$` or `\[`.
    private func mathCloser(_ content: SourceLine) -> [UInt8]? {
        guard content.end - content.start >= 2 else { return nil }
        let first = bytes[content.start]
        let second = bytes[content.start + 1]
        if first == Ascii.dollar && second == Ascii.dollar { return [Ascii.dollar, Ascii.dollar] }
        if first == Ascii.backslash && second == Ascii.leftBracket { return [Ascii.backslash, Ascii.rightBracket] }
        return nil
    }

    /// Display math runs to its closing delimiter, or to a blank line if there is none, and
    /// is shown exactly as written.
    private func parseMath(_ lines: [SourceLine], at index: Int, closer: [UInt8]) -> Started {
        var next = index
        var searchStart = trimmedLeading(lines[index]).start + 2
        var isClosed = false
        while next < lines.count, !isClosed, trimmedLeading(lines[next]).start < lines[next].end {
            var position = max(searchStart, lines[next].start)
            while position + closer.count <= lines[next].end, !isClosed {
                isClosed = MarkdownBytes.matches(bytes, at: position, closer)
                position += 1
            }
            next += 1
            searchStart = 0
        }
        let text = MarkdownBytes.string(joined(ArraySlice(lines[index..<next].map(trimmed))))
        return (.paragraph(InlineText(literal: text)), next)
    }

    // MARK: - Fenced code

    private func fenceOpening(_ content: SourceLine) -> Fence? {
        let character = bytes[content.start]
        guard character == Ascii.backtick || character == Ascii.tilde else { return nil }
        let markerEnd = runEnd(of: character, in: content)
        let info = trimmed(SourceLine(start: markerEnd, end: content.end))
        guard markerEnd - content.start >= 3 else { return nil }
        // An info string with a backtick means this is inline code, not a fence.
        if character == Ascii.backtick, bytes[info.start..<info.end].contains(Ascii.backtick) { return nil }
        let word = bytes[info.start..<info.end].prefix { !Ascii.isWhitespace($0) }
        return Fence(
            character: character,
            count: markerEnd - content.start,
            language: MarkdownBytes.string(word).lowercased()
        )
    }

    /// How many fence characters the line consists of, or nil if it has anything else.
    private func fenceRun(_ line: SourceLine, _ fence: Fence) -> Int? {
        let content = trimmed(line)
        let end = runEnd(of: fence.character, in: content)
        return end == content.end && end > content.start ? end - content.start : nil
    }

    private mutating func parseFence(_ lines: [SourceLine], at index: Int, _ fence: Fence, atEnd: Bool) -> Started {
        let indent = leadingColumns(lines[index]).columns
        var code: [SourceLine] = []
        var next = index + 1
        var isClosed = false
        while next < lines.count, !isClosed {
            if let run = fenceRun(lines[next], fence), run >= fence.count {
                isClosed = true
            } else {
                code.append(stripped(lines[next], columns: indent))
            }
            next += 1
        }
        // While streaming, a last line of one or two fence characters is almost certainly the
        // closing fence arriving. Showing it as code would make it flash.
        if !isClosed, isStreaming, atEnd, endsWithPartialLine, let last = code.last, fenceRun(last, fence) != nil {
            code.removeLast()
        }
        if !isClosed { unclosedFences += 1 }
        let text = joined(ArraySlice(code))
        let chunks = memo.chunks(key: baseOffset + lines[index].start, language: fence.language, code: text)
        let block = CodeBlock(
            language: fence.language,
            text: MarkdownBytes.string(text),
            chunks: chunks,
            // Still being written only if more lines could yet join it: the response is
            // arriving, no closing fence has come, and nothing has ended it from outside
            // (a fence inside a quote ends with the quote).
            isOpen: !isClosed && isStreaming && atEnd
        )
        return (.code(block), next)
    }

    // MARK: - Quotes and lists

    private mutating func parseQuote(_ lines: [SourceLine], at index: Int, atEnd: Bool, depth: Int) -> Started {
        var inner: [SourceLine] = []
        var next = index
        while next < lines.count {
            var content = trimmedLeading(lines[next])
            guard content.start < content.end, bytes[content.start] == Ascii.greaterThan else { break }
            content.start += 1
            if content.start < content.end, bytes[content.start] == Ascii.space { content.start += 1 }
            inner.append(content)
            next += 1
        }
        let blocks = parseBlocks(inner, atEnd: atEnd && next == lines.count, depth: depth + 1).blocks
        return (.quote(blocks), next)
    }

    private func listMarker(_ line: SourceLine) -> ListMarker? {
        let (indent, start) = leadingColumns(line)
        var cursor = start
        var number = 0
        while cursor < line.end, cursor - start < 9, Ascii.isDigit(bytes[cursor]) {
            number = number * 10 + Int(bytes[cursor] - Ascii.zero)
            cursor += 1
        }
        let isOrdered = cursor > start
        guard cursor < line.end else { return nil }
        let marker = bytes[cursor]
        if isOrdered {
            guard marker == Ascii.dot || marker == Ascii.rightParen else { return nil }
        } else {
            guard marker == Ascii.minus || marker == Ascii.star || marker == Ascii.plus else { return nil }
            guard !isThematicBreak(SourceLine(start: start, end: line.end)) else { return nil }
        }
        cursor += 1
        guard cursor == line.end || Ascii.isWhitespace(bytes[cursor]) else { return nil }
        let markerEnd = cursor
        var content = trimmedLeading(SourceLine(start: markerEnd, end: line.end))
        let isEmpty = content.start == content.end
        let gap = leadingColumns(SourceLine(start: markerEnd, end: line.end)).columns
        let task = taskState(content)
        if task != nil { content = trimmedLeading(SourceLine(start: content.start + 3, end: content.end)) }
        return ListMarker(
            isOrdered: isOrdered,
            number: number,
            task: task,
            indent: indent,
            contentIndent: indent + (markerEnd - start) + (isEmpty ? 1 : gap),
            content: content,
            interruptsParagraph: !isEmpty && (!isOrdered || number == 1)
        )
    }

    /// `[ ]` or `[x]` at the start of a list item.
    private func taskState(_ content: SourceLine) -> Bool? {
        guard content.end - content.start >= 3, bytes[content.start] == Ascii.leftBracket else { return nil }
        guard bytes[content.start + 2] == Ascii.rightBracket else { return nil }
        guard content.end - content.start == 3 || Ascii.isWhitespace(bytes[content.start + 3]) else { return nil }
        let mark = Ascii.lowercased(bytes[content.start + 1])
        return mark == Ascii.lowerX ? true : mark == Ascii.space ? false : nil
    }

    private mutating func parseList(
        _ lines: [SourceLine],
        at index: Int,
        _ first: ListMarker,
        atEnd: Bool,
        depth: Int
    ) -> Started {
        var items: [ListItem] = []
        var marker = first
        var next = index
        var hasSibling = true
        while hasSibling {
            // Forgiving about indentation: two columns past the marker is enough to belong
            // to the item, because models often under-indent nested lists.
            let threshold = min(marker.contentIndent, marker.indent + 2)
            var itemLines = [marker.content]
            var itemEnd = next + 1
            var cursor = itemEnd
            while cursor < lines.count {
                let (columns, contentStart) = leadingColumns(lines[cursor])
                if contentStart < lines[cursor].end {
                    guard columns >= threshold else { break }
                    // Blank lines skipped on the way here turn out to be inside the item.
                    itemLines.append(contentsOf: lines[itemEnd..<cursor].map { SourceLine(start: $0.end, end: $0.end) })
                    itemLines.append(stripped(lines[cursor], columns: marker.contentIndent))
                    itemEnd = cursor + 1
                }
                cursor += 1
            }
            let blocks = parseBlocks(itemLines, atEnd: atEnd && itemEnd == lines.count, depth: depth + 1).blocks
            let numbered: ListItem.Marker = first.isOrdered ? .ordered(first.number + items.count) : .bullet
            items.append(
                ListItem(id: items.count, marker: marker.task.map { .task(checked: $0) } ?? numbered, blocks: blocks)
            )
            next = itemEnd
            // The list goes on if the line that ended the item is a marker of the same kind.
            hasSibling = false
            if cursor < lines.count, let sibling = listMarker(lines[cursor]), sibling.isOrdered == first.isOrdered {
                marker = sibling
                next = cursor
                hasSibling = true
            }
        }
        return (.list(ListBlock(items: items)), next)
    }

    // MARK: - Tables

    private func containsPipe(_ line: SourceLine) -> Bool {
        bytes[line.start..<line.end].contains(Ascii.pipe)
    }

    /// Splits a table row into trimmed cells. An escaped pipe (`\|`) does not split.
    private func cells(of line: SourceLine) -> [SourceLine] {
        var row = trimmed(line)
        if row.start < row.end, bytes[row.start] == Ascii.pipe { row.start += 1 }
        let endsWithPipe = row.start < row.end && bytes[row.end - 1] == Ascii.pipe
        if endsWithPipe, row.end - 1 == row.start || bytes[row.end - 2] != Ascii.backslash { row.end -= 1 }
        var cells: [SourceLine] = []
        var cellStart = row.start
        var index = row.start
        while index < row.end {
            if bytes[index] == Ascii.backslash {
                index += 1
            } else if bytes[index] == Ascii.pipe {
                cells.append(trimmed(SourceLine(start: cellStart, end: index)))
                cellStart = index + 1
            }
            index += 1
        }
        cells.append(trimmed(SourceLine(start: cellStart, end: row.end)))
        return cells
    }

    /// Column alignments if the line is a delimiter row (`| --- | :-: |`) with `columns` cells.
    private func delimiterRow(_ line: SourceLine, columns: Int) -> [TableAlignment]? {
        let delimiters = cells(of: line)
        guard delimiters.count == columns, columns > 1 || containsPipe(line) else { return nil }
        var alignments: [TableAlignment] = []
        for cell in delimiters {
            let startsWithColon = cell.start < cell.end && bytes[cell.start] == Ascii.colon
            let endsWithColon = cell.end - cell.start > 1 && bytes[cell.end - 1] == Ascii.colon
            let dashes = SourceLine(
                start: cell.start + (startsWithColon ? 1 : 0),
                end: cell.end - (endsWithColon ? 1 : 0)
            )
            guard dashes.start < dashes.end, runEnd(of: Ascii.minus, in: dashes) == dashes.end else { return nil }
            alignments.append(endsWithColon ? (startsWithColon ? .center : .trailing) : .leading)
        }
        return alignments
    }

    /// Whether a partly streamed line could still become a delimiter row.
    private func isDelimiterPrefix(_ line: SourceLine, columns: Int) -> Bool {
        let allowed = [Ascii.pipe, Ascii.minus, Ascii.colon, Ascii.space, Ascii.tab]
        return bytes[line.start..<line.end].allSatisfy(allowed.contains) && cells(of: line).count <= columns
    }

    private func startsWithPipe(_ line: SourceLine) -> Bool {
        bytes[trimmedLeading(line).start] == Ascii.pipe
    }

    private func tableStart(_ lines: [SourceLine], at index: Int, inParagraph: Bool, atEnd: Bool) -> TableStart? {
        guard containsPipe(lines[index]) else { return nil }
        let header = cells(of: lines[index])
        if index + 1 < lines.count, let alignments = delimiterRow(lines[index + 1], columns: header.count) {
            return TableStart(header: header, alignments: alignments, bodyStart: index + 2)
        }
        // While streaming, a row that starts with a pipe at the very end of the text is
        // shown as a table straight away, and stays one while its delimiter row arrives.
        // Waiting for the delimiter row would show the header as text first, then jump.
        guard isStreaming, atEnd, startsWithPipe(lines[index]) else { return nil }
        // Not under another pipe row, though: that is a table whose delimiter row never came,
        // and guessing again on each of its rows would make it flicker.
        if inParagraph, startsWithPipe(lines[index - 1]) { return nil }
        let isLastLine = index == lines.count - 1
        let isBeforePartialDelimiter =
            index == lines.count - 2 && endsWithPartialLine
            && isDelimiterPrefix(lines[index + 1], columns: header.count)
        guard isLastLine || isBeforePartialDelimiter else { return nil }
        let alignments = [TableAlignment](repeating: .leading, count: header.count)
        return TableStart(header: header, alignments: alignments, bodyStart: lines.count)
    }

    private mutating func parseTable(_ lines: [SourceLine], _ table: TableStart) -> Started {
        var rows: [TableRow] = []
        var next = table.bodyStart
        while next < lines.count, containsPipe(lines[next]) {
            rows.append(TableRow(id: rows.count, cells: tableCells(cells(of: lines[next]), table.alignments)))
            next += 1
        }
        return (.table(TableBlock(header: tableCells(table.header, table.alignments), rows: rows)), next)
    }

    /// One cell per column: missing cells are empty, and extra cells stay in the last one so
    /// their text is not dropped.
    private mutating func tableCells(_ cells: [SourceLine], _ alignments: [TableAlignment]) -> [TableCell] {
        var result: [TableCell] = []
        for (column, alignment) in alignments.enumerated() {
            var text = InlineText(runs: [])
            if column < cells.count {
                let isLastColumn = column == alignments.count - 1
                let end = isLastColumn ? cells[cells.count - 1].end : cells[column].end
                let cell = SourceLine(start: cells[column].start, end: end)
                if cell.start < cell.end { text = inline([cell]) }
            }
            result.append(TableCell(id: column, text: text, alignment: alignment))
        }
        return result
    }
}
