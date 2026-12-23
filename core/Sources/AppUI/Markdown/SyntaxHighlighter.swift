import Foundation

enum SyntaxKind: Equatable, Sendable, CaseIterable {
    case plain
    case comment
    case string
    case number
    case keyword
    case property
}

/// A stretch of code with one highlighting kind. A token never crosses a line: each line's
/// tokens depend only on that line and the state carried into it, which is what lets a
/// streaming code block be highlighted one new line at a time.
struct SyntaxToken: Equatable, Sendable {
    let kind: SyntaxKind
    let text: String
}

/// A small tokenizer: one pass, a few bytes of state, no backtracking. Each byte is looked
/// at a bounded number of times, so the cost is linear whatever the input.
struct SyntaxHighlighter: Sendable {
    /// Identifiers longer than this are never keywords, so they are not looked up.
    static let maximumKeywordLength = 24

    private enum Mode: Equatable {
        case code
        case blockComment
        case string(quote: UInt8, tripled: Bool)
    }

    private let grammar: SyntaxGrammar?
    private var mode = Mode.code
    private var isInsideTag = false
    private var pendingKind = SyntaxKind.plain
    private var pendingStart = 0
    private var pendingEnd = 0

    /// Tokens for the lines consumed so far.
    private(set) var tokens: [SyntaxToken] = []
    /// Bytes tokenized so far, for the performance tests.
    private(set) var consumedBytes = 0

    init(language: String) {
        grammar = SyntaxGrammar.named(language)
    }

    /// Hands over the tokens of the lines consumed so far, all of them terminated, without
    /// the last line's ending, and starts a fresh list. The tokenizer's state (an open
    /// comment or string) carries on.
    mutating func takeLines() -> [SyntaxToken] {
        var taken = tokens
        tokens = []
        if let last = taken.popLast(), last.text != "\n" {
            taken.append(SyntaxToken(kind: last.kind, text: String(last.text.dropLast())))
        }
        return taken
    }

    /// Tokenizes the next line. `line` excludes its line ending; `isTerminated` says whether
    /// one follows, in which case it is attached to the line's last token.
    mutating func consume(_ line: ArraySlice<UInt8>, isTerminated: Bool) {
        consumedBytes += line.count + 1
        pendingKind = .plain
        pendingStart = line.startIndex
        pendingEnd = line.startIndex
        if let grammar {
            var index = line.startIndex
            while index < line.endIndex {
                switch mode {
                case .code: index = scanCode(line, at: index, grammar)
                case .blockComment: index = scanBlockComment(line, at: index, grammar)
                case .string(let quote, let tripled): index = scanString(line, at: index, quote, tripled, grammar)
                }
            }
            if case .string(let quote, let tripled) = mode, !tripled, !grammar.multilineQuotes.contains(quote) {
                mode = .code
            }
        } else {
            pendingEnd = line.endIndex
        }
        let text = MarkdownBytes.string(line[pendingStart..<pendingEnd]) + (isTerminated ? "\n" : "")
        if !text.isEmpty { tokens.append(SyntaxToken(kind: pendingKind, text: text)) }
    }

    /// Extends the pending token over `line[..<end]`, starting a new one if the kind changes.
    private mutating func mark(_ kind: SyntaxKind, upTo end: Int, in line: ArraySlice<UInt8>) {
        if kind != pendingKind {
            if pendingEnd > pendingStart {
                tokens.append(
                    SyntaxToken(kind: pendingKind, text: MarkdownBytes.string(line[pendingStart..<pendingEnd]))
                )
            }
            pendingKind = kind
            pendingStart = pendingEnd
        }
        pendingEnd = end
    }

    private mutating func scanBlockComment(_ line: ArraySlice<UInt8>, at start: Int, _ grammar: SyntaxGrammar) -> Int {
        let close = grammar.blockComment.close
        var index = start
        while index < line.endIndex, !MarkdownBytes.matches(line, at: index, close) { index += 1 }
        if index < line.endIndex {
            index += close.count
            mode = .code
        }
        mark(.comment, upTo: index, in: line)
        return index
    }

    private mutating func scanString(
        _ line: ArraySlice<UInt8>,
        at start: Int,
        _ quote: UInt8,
        _ tripled: Bool,
        _ grammar: SyntaxGrammar
    ) -> Int {
        let closerLength = tripled ? 3 : 1
        var index = start
        while index < line.endIndex {
            if line[index] == Ascii.backslash {
                index += 2
            } else if Self.isRun(of: quote, count: closerLength, in: line, at: index) {
                index += closerLength
                mode = .code
                break
            } else {
                index += 1
            }
        }
        index = min(index, line.endIndex)
        mark(.string, upTo: index, in: line)
        return index
    }

    private mutating func scanCode(_ line: ArraySlice<UInt8>, at index: Int, _ grammar: SyntaxGrammar) -> Int {
        let byte = line[index]
        let comment = grammar.blockComment
        if !comment.open.isEmpty, MarkdownBytes.matches(line, at: index, comment.open) {
            mode = .blockComment
            mark(.comment, upTo: index + comment.open.count, in: line)
            return index + comment.open.count
        }
        if startsLineComment(line, at: index, grammar) {
            mark(.comment, upTo: line.endIndex, in: line)
            return line.endIndex
        }
        if grammar.isMarkup, let next = scanMarkup(line, at: index) { return next }
        if grammar.quotes.contains(byte) { return openString(line, at: index, grammar) }
        if Ascii.isDigit(byte) {
            var end = index + 1
            while end < line.endIndex, Self.isNumberByte(line[end]) { end += 1 }
            mark(.number, upTo: end, in: line)
            return end
        }
        if Self.startsIdentifier(byte) { return scanIdentifier(line, at: index, grammar) }
        mark(.plain, upTo: index + 1, in: line)
        return index + 1
    }

    private func startsLineComment(_ line: ArraySlice<UInt8>, at index: Int, _ grammar: SyntaxGrammar) -> Bool {
        for marker in grammar.lineComments where MarkdownBytes.matches(line, at: index, marker) {
            // A lone `#` only starts a comment at the start of a word: `$#` and `a#b` do not.
            return marker.count > 1 || index == line.startIndex || Ascii.isWhitespace(line[index - 1])
        }
        return false
    }

    /// Markup handling outside comments. Returns nil when the byte should be tokenized the
    /// ordinary way (inside a tag), or the index to continue from.
    private mutating func scanMarkup(_ line: ArraySlice<UInt8>, at index: Int) -> Int? {
        let byte = line[index]
        if byte == Ascii.lessThan {
            isInsideTag = true
            var end = index + 1
            if end < line.endIndex, line[end] == Ascii.slash { end += 1 }
            mark(.plain, upTo: end, in: line)
            let nameStart = end
            while end < line.endIndex, Self.isTagNameByte(line[end]) { end += 1 }
            if end > nameStart { mark(.keyword, upTo: end, in: line) }
            return end
        }
        if byte == Ascii.greaterThan { isInsideTag = false }
        if isInsideTag && byte != Ascii.greaterThan { return nil }
        mark(.plain, upTo: index + 1, in: line)
        return index + 1
    }

    private mutating func openString(_ line: ArraySlice<UInt8>, at index: Int, _ grammar: SyntaxGrammar) -> Int {
        let quote = line[index]
        if grammar.propertyBeforeColon, let end = Self.propertyStringEnd(line, at: index) {
            mark(.property, upTo: end, in: line)
            return end
        }
        let tripled = grammar.tripleQuotes && Self.isRun(of: quote, count: 3, in: line, at: index)
        let length = tripled ? 3 : 1
        mode = .string(quote: quote, tripled: tripled)
        mark(.string, upTo: index + length, in: line)
        return index + length
    }

    /// If the string opening at `index` closes on this line and a colon follows it, the
    /// index just past its closing quote: it is a JSON or YAML key.
    private static func propertyStringEnd(_ line: ArraySlice<UInt8>, at index: Int) -> Int? {
        var end = index + 1
        while end < line.endIndex, line[end] != line[index] { end += line[end] == Ascii.backslash ? 2 : 1 }
        guard end < line.endIndex else { return nil }
        var after = end + 1
        while after < line.endIndex, line[after] == Ascii.space { after += 1 }
        return after < line.endIndex && line[after] == Ascii.colon ? end + 1 : nil
    }

    private mutating func scanIdentifier(_ line: ArraySlice<UInt8>, at index: Int, _ grammar: SyntaxGrammar) -> Int {
        var end = index + 1
        while end < line.endIndex,
            Self.startsIdentifier(line[end]) || Ascii.isDigit(line[end])
                || grammar.identifierExtras.contains(line[end])
        {
            end += 1
        }
        mark(identifierKind(line, index..<end, grammar), upTo: end, in: line)
        return end
    }

    private func identifierKind(_ line: ArraySlice<UInt8>, _ word: Range<Int>, _ grammar: SyntaxGrammar) -> SyntaxKind {
        if isInsideTag { return .property }
        if grammar.propertyBeforeColon, word.upperBound < line.endIndex, line[word.upperBound] == Ascii.colon {
            // `key: value` or `key:` at the end of a line, but not `a:hover` or `10:30`.
            let after = word.upperBound + 1
            if after >= line.endIndex || Ascii.isWhitespace(line[after]) { return .property }
        }
        guard word.count <= Self.maximumKeywordLength else { return .plain }
        let name = MarkdownBytes.string(line[word])
        return grammar.keywords.contains(grammar.caseInsensitiveKeywords ? name.lowercased() : name) ? .keyword : .plain
    }

    private static func isRun(of byte: UInt8, count: Int, in line: ArraySlice<UInt8>, at index: Int) -> Bool {
        guard index + count <= line.endIndex else { return false }
        for offset in 0..<count where line[index + offset] != byte { return false }
        return true
    }

    private static func startsIdentifier(_ byte: UInt8) -> Bool {
        Ascii.isLetter(byte) || byte == Ascii.underscore || byte >= 0x80
    }

    private static func isNumberByte(_ byte: UInt8) -> Bool {
        Ascii.isAlphanumeric(byte) || byte == Ascii.dot || byte == Ascii.underscore
    }

    private static func isTagNameByte(_ byte: UInt8) -> Bool {
        Ascii.isAlphanumeric(byte) || byte == Ascii.minus || byte == Ascii.colon || byte == Ascii.bang
            || byte == Ascii.question
    }
}
