import Foundation

/// Parses the inline content of one paragraph, heading, or table cell into styled runs.
///
/// In-house rather than Foundation's `AttributedString(markdown:)` for three reasons:
/// LaTeX-style math (`\( … \)`, `\[ … \]`, `$ … $`) must pass through untouched, half-written
/// syntax arrives on every streamed frame and must never throw, and an image must never
/// become anything loadable. Every scan that can fail has a guard that keeps the whole parse
/// linear in the length of the text.
struct InlineParser {
    /// Longest backtick run that can open a code span.
    static let maximumBacktickRun = 64

    private struct Piece {
        var text: String
        var isCode = false
        var link: String?
    }

    private struct Delimiter {
        let piece: Int
        let character: UInt8
        let originalCount: Int
        var count: Int
        let canOpen: Bool
        let canClose: Bool
    }

    private struct Bracket {
        let piece: Int
        let isImage: Bool
    }

    private struct LinkSpan {
        let start: Int
        var end: Int
        let destination: String
    }

    private static let entities: [(name: [UInt8], text: String)] = [
        (Array("&amp;".utf8), "&"),
        (Array("&lt;".utf8), "<"),
        (Array("&gt;".utf8), ">"),
        (Array("&quot;".utf8), "\""),
        (Array("&apos;".utf8), "'"),
        (Array("&#39;".utf8), "'"),
        (Array("&nbsp;".utf8), "\u{00A0}"),
    ]
    private static let urlPrefixes: [[UInt8]] = [Array("https://".utf8), Array("http://".utf8)]
    private static let autolinkSchemes: Set<String> = ["http", "https", "mailto", "ftp"]
    private static let trailingURLPunctuation = Set("?!.,:;*_~'\"".utf8)

    private let bytes: [UInt8]
    private var position = 0
    private var textStart = 0
    private var pieces: [Piece] = []
    private var delimiters: [Delimiter] = []
    private var brackets: [Bracket] = []
    private var inactiveBracketsBelow = 0
    private var linkSpans: [LinkSpan] = []

    // Guards against repeated failing scans.
    private var scannedAllBackticks = false
    private var lastBacktickRun: [Int: Int] = [:]
    private var noCloserForInlineMath = false
    private var noCloserForDisplayMath = false
    private var noCloserForDoubleDollar = false
    private var noDollarCloserBefore = 0
    private var matchingParenthesis: [Int] = []
    private var whitespaceAtOrAfter: [Int] = []
    private var whitespaceRun = (start: -1, end: -1)

    private init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    static func parse(_ text: String) -> [InlineRun] {
        parse(Array(text.utf8))
    }

    static func parse(_ bytes: [UInt8]) -> [InlineRun] {
        var parser = InlineParser(bytes)
        parser.scan()
        return parser.resolve()
    }

    // MARK: - Scanning

    private mutating func scan() {
        while position < bytes.count {
            switch bytes[position] {
            case Ascii.backslash: scanBackslash()
            case Ascii.backtick: scanBackticks()
            case Ascii.star, Ascii.underscore, Ascii.tilde: scanDelimiterRun()
            case Ascii.leftBracket: openBracket(isImage: false, length: 1)
            case Ascii.bang: scanBang()
            case Ascii.rightBracket: closeBracket()
            case Ascii.lessThan: scanAngle()
            case Ascii.ampersand: scanEntity()
            case Ascii.dollar: scanDollar()
            case Ascii.lowerH: scanBareURL()
            default: position += 1
            }
        }
        flushText(upTo: position)
    }

    /// Emits the literal text collected since the last construct.
    private mutating func flushText(upTo end: Int) {
        if end > textStart { pieces.append(Piece(text: MarkdownBytes.string(bytes[textStart..<end]))) }
        textStart = end
    }

    /// Emits `piece` in place of the bytes from `position` up to `end`.
    private mutating func emit(_ piece: Piece, resumingAt end: Int) {
        flushText(upTo: position)
        pieces.append(piece)
        position = end
        textStart = end
    }

    private func byte(at index: Int) -> UInt8 {
        index >= 0 && index < bytes.count ? bytes[index] : Ascii.newline
    }

    private func find(_ needle: [UInt8], from start: Int) -> Int? {
        var index = start
        while index + needle.count <= bytes.count {
            if MarkdownBytes.matches(bytes, at: index, needle) { return index }
            index += 1
        }
        return nil
    }

    private mutating func scanBackslash() {
        // A backslash at the very end is text; while streaming, its other half has not arrived.
        guard position + 1 < bytes.count else {
            position += 1
            return
        }
        let next = bytes[position + 1]
        switch next {
        case Ascii.leftParen:
            skipMath(closer: [Ascii.backslash, Ascii.rightParen], exhausted: \.noCloserForInlineMath)
        case Ascii.leftBracket:
            skipMath(closer: [Ascii.backslash, Ascii.rightBracket], exhausted: \.noCloserForDisplayMath)
        case Ascii.rightParen, Ascii.rightBracket:
            // A stray math closer: keep the backslash.
            position += 2
        case Ascii.newline:
            // A hard line break. Every line break is kept, so only the marker goes.
            flushText(upTo: position)
            position += 1
            textStart = position
        case _ where Ascii.isPunctuation(next):
            flushText(upTo: position)
            textStart = position + 1
            position += 2
        default:
            position += 1
        }
    }

    /// Passes `\( … \)` or `\[ … \]` through as literal text, delimiters included.
    private mutating func skipMath(closer: [UInt8], exhausted: WritableKeyPath<InlineParser, Bool>) {
        if !self[keyPath: exhausted], let close = find(closer, from: position + 2) {
            position = close + 2
        } else {
            self[keyPath: exhausted] = true
            position += 2
        }
    }

    private func runLength(of character: UInt8, at start: Int) -> Int {
        var end = start
        while end < bytes.count, bytes[end] == character { end += 1 }
        return end - start
    }

    private mutating func scanBackticks() {
        let length = runLength(of: Ascii.backtick, at: position)
        let contentStart = position + length
        guard length <= Self.maximumBacktickRun, let close = backtickCloser(length: length, from: contentStart) else {
            position = contentStart
            return
        }
        var content = bytes[contentStart..<close].map { $0 == Ascii.newline ? Ascii.space : $0 }
        let isPadded = content.count > 1 && content.first == Ascii.space && content.last == Ascii.space
        if isPadded && content.contains(where: { $0 != Ascii.space }) {
            content.removeFirst()
            content.removeLast()
        }
        emit(Piece(text: MarkdownBytes.string(content), isCode: true), resumingAt: close + length)
    }

    /// Finds the next backtick run of exactly `length`. The first scan that reaches the end
    /// records where the last run of every length is, so no later scan can fail slowly.
    private mutating func backtickCloser(length: Int, from start: Int) -> Int? {
        if scannedAllBackticks, lastBacktickRun[length, default: -1] < start { return nil }
        var index = start
        while index < bytes.count {
            guard bytes[index] == Ascii.backtick else {
                index += 1
                continue
            }
            let run = runLength(of: Ascii.backtick, at: index)
            if run == length { return index }
            lastBacktickRun[run] = index
            index += run
        }
        scannedAllBackticks = true
        return nil
    }

    private mutating func scanDelimiterRun() {
        let character = bytes[position]
        let length = runLength(of: character, at: position)
        let before = byte(at: position - 1)
        let after = byte(at: position + length)
        let beforeIsSpace = Ascii.isWhitespace(before)
        let afterIsSpace = Ascii.isWhitespace(after)
        let beforeIsPunctuation = Ascii.isPunctuation(before)
        let afterIsPunctuation = Ascii.isPunctuation(after)
        let leftFlanking = !afterIsSpace && (!afterIsPunctuation || beforeIsSpace || beforeIsPunctuation)
        let rightFlanking = !beforeIsSpace && (!beforeIsPunctuation || afterIsSpace || afterIsPunctuation)
        var canOpen = leftFlanking
        var canClose = rightFlanking
        if character == Ascii.underscore {
            canOpen = leftFlanking && (!rightFlanking || beforeIsPunctuation)
            canClose = rightFlanking && (!leftFlanking || afterIsPunctuation)
        }
        // Strikethrough is exactly two tildes; a single tilde usually means "about".
        let isUsable = character != Ascii.tilde || length == 2
        guard isUsable, canOpen || canClose else {
            position += length
            return
        }
        delimiters.append(
            Delimiter(
                piece: pieces.count + (position > textStart ? 1 : 0),
                character: character,
                originalCount: length,
                count: length,
                canOpen: canOpen,
                canClose: canClose
            )
        )
        emit(Piece(text: ""), resumingAt: position + length)
    }

    private mutating func scanBang() {
        if byte(at: position + 1) == Ascii.leftBracket {
            openBracket(isImage: true, length: 2)
        } else {
            position += 1
        }
    }

    private mutating func openBracket(isImage: Bool, length: Int) {
        flushText(upTo: position)
        brackets.append(Bracket(piece: pieces.count, isImage: isImage))
        emit(Piece(text: isImage ? "![" : "["), resumingAt: position + length)
    }

    private mutating func closeBracket() {
        guard let opener = brackets.popLast() else {
            position += 1
            return
        }
        let isActive = brackets.count >= inactiveBracketsBelow
        inactiveBracketsBelow = min(inactiveBracketsBelow, brackets.count)
        guard isActive, let tail = linkTail(at: position + 1) else {
            position += 1
            return
        }
        flushText(upTo: position)
        pieces[opener.piece].text = ""
        // A link or image with no text shows its destination, so nothing is lost.
        if pieces.count == opener.piece + 1 { pieces.append(Piece(text: tail.destination)) }
        linkSpans.append(LinkSpan(start: opener.piece, end: pieces.count, destination: tail.destination))
        // Links do not nest: once one is made, the brackets still open around it are text.
        if !opener.isImage { inactiveBracketsBelow = brackets.count }
        position = tail.end
        textStart = tail.end
    }

    /// Reads `(destination)` or `(destination "title")` at `start`. The title is dropped.
    ///
    /// The tail ends at the parenthesis matching the one at `start`, which comes from a
    /// table built once for the whole text. Scanning forward from every `](` instead would
    /// be quadratic on text with many unterminated tails.
    private mutating func linkTail(at start: Int) -> (destination: String, end: Int)? {
        guard byte(at: start) == Ascii.leftParen else { return nil }
        if matchingParenthesis.isEmpty { buildLinkTables() }
        let close = matchingParenthesis[start]
        guard close > start else { return nil }
        var destinationStart = start + 1
        while destinationStart < close, Ascii.isWhitespace(bytes[destinationStart]) { destinationStart += 1 }
        let destinationEnd = min(whitespaceAtOrAfter[destinationStart], close)
        // Anything between the destination and the closing parenthesis must be a quoted title.
        let afterDestination = endOfWhitespace(from: destinationEnd, limit: close)
        if afterDestination < close {
            let quote = bytes[afterDestination]
            var last = close - 1
            while last > afterDestination, Ascii.isWhitespace(bytes[last]) { last -= 1 }
            let isQuote = quote == Ascii.doubleQuote || quote == Ascii.singleQuote
            guard isQuote, last > afterDestination, bytes[last] == quote else { return nil }
        }
        var destination = bytes[destinationStart..<destinationEnd]
        if destination.count > 1, destination.first == Ascii.lessThan, destination.last == Ascii.greaterThan {
            destination = destination.dropFirst().dropLast()
        }
        return (MarkdownBytes.string(destination), close + 1)
    }

    /// One pass over the text: where each `(` closes, and where the next whitespace is.
    private mutating func buildLinkTables() {
        matchingParenthesis = [Int](repeating: -1, count: bytes.count)
        whitespaceAtOrAfter = [Int](repeating: bytes.count, count: bytes.count + 1)
        var open: [Int] = []
        var index = bytes.count - 1
        while index >= 0 {
            whitespaceAtOrAfter[index] = Ascii.isWhitespace(bytes[index]) ? index : whitespaceAtOrAfter[index + 1]
            index -= 1
        }
        index = 0
        while index < bytes.count {
            if bytes[index] == Ascii.backslash {
                index += 1
            } else if bytes[index] == Ascii.leftParen {
                open.append(index)
            } else if bytes[index] == Ascii.rightParen, let start = open.popLast() {
                matchingParenthesis[start] = index
            }
            index += 1
        }
    }

    /// The end of the whitespace run at `start`. Nested link tails share the run after their
    /// destination, so the last answer is remembered rather than scanned for again.
    private mutating func endOfWhitespace(from start: Int, limit: Int) -> Int {
        if start != whitespaceRun.start {
            var end = start
            while end < bytes.count, Ascii.isWhitespace(bytes[end]) { end += 1 }
            whitespaceRun = (start, end)
        }
        return min(whitespaceRun.end, limit)
    }

    /// `<…>`: an autolink, a line-break tag, or raw HTML shown as written.
    private mutating func scanAngle() {
        var end = position + 1
        while end < bytes.count, bytes[end] != Ascii.greaterThan, bytes[end] != Ascii.lessThan { end += 1 }
        let inner = bytes[(position + 1)..<end]
        guard byte(at: end) == Ascii.greaterThan, let first = inner.first else {
            position += 1
            return
        }
        if Self.isAutolink(inner) {
            let url = MarkdownBytes.string(inner)
            emit(Piece(text: url, link: url), resumingAt: end + 1)
        } else if Self.isLineBreakTag(inner) {
            emit(Piece(text: "\n"), resumingAt: end + 1)
        } else if Ascii.isLetter(first) || first == Ascii.slash || first == Ascii.bang || first == Ascii.question {
            // An HTML tag. It stays text, and nothing inside it is read as Markdown.
            position = end + 1
        } else {
            position += 1
        }
    }

    private static func isAutolink(_ inner: ArraySlice<UInt8>) -> Bool {
        guard let colon = inner.firstIndex(of: Ascii.colon), colon + 1 < inner.endIndex else { return false }
        guard !inner.contains(where: Ascii.isWhitespace) else { return false }
        return autolinkSchemes.contains(MarkdownBytes.string(inner[..<colon]).lowercased())
    }

    private static func isLineBreakTag(_ inner: ArraySlice<UInt8>) -> Bool {
        let name = inner.filter { !Ascii.isWhitespace($0) && $0 != Ascii.slash }.map(Ascii.lowercased)
        return name == [0x62, 0x72] && Ascii.isLetter(inner[inner.startIndex])
    }

    private mutating func scanEntity() {
        for entity in Self.entities where MarkdownBytes.matches(bytes, at: position, entity.name) {
            emit(Piece(text: entity.text), resumingAt: position + entity.name.count)
            return
        }
        position += 1
    }

    /// `$ … $` and `$$ … $$` pass through as literal text. A single dollar opens math only
    /// before a non-space, and closes it only after a non-space and not before a digit, so
    /// prices are left alone.
    private mutating func scanDollar() {
        if byte(at: position + 1) == Ascii.dollar {
            if !noCloserForDoubleDollar, let close = find([Ascii.dollar, Ascii.dollar], from: position + 2) {
                position = close + 2
            } else {
                noCloserForDoubleDollar = true
                position += 2
            }
            return
        }
        guard position >= noDollarCloserBefore, !Ascii.isWhitespace(byte(at: position + 1)) else {
            position += 1
            return
        }
        var index = position + 2
        while index < bytes.count, bytes[index] != Ascii.newline {
            let closes = bytes[index] == Ascii.dollar && !Ascii.isWhitespace(bytes[index - 1])
            if closes && !Ascii.isDigit(byte(at: index + 1)) {
                position = index + 1
                return
            }
            index += bytes[index] == Ascii.backslash ? 2 : 1
        }
        noDollarCloserBefore = index
        position += 1
    }

    /// A bare `http://` or `https://` URL.
    private mutating func scanBareURL() {
        let prefix = Self.urlPrefixes.first { MarkdownBytes.matches(bytes, at: position, $0) }
        guard let prefix, !Ascii.isAlphanumeric(byte(at: position - 1)) else {
            position += 1
            return
        }
        var end = position + prefix.count
        var openParens = 0
        var closeParens = 0
        while end < bytes.count, !Self.endsBareURL(bytes[end]) {
            if bytes[end] == Ascii.leftParen { openParens += 1 }
            if bytes[end] == Ascii.rightParen { closeParens += 1 }
            end += 1
        }
        while end > position + prefix.count {
            let last = bytes[end - 1]
            if last == Ascii.rightParen && closeParens > openParens {
                closeParens -= 1
            } else if !Self.trailingURLPunctuation.contains(last) {
                break
            }
            end -= 1
        }
        guard end > position + prefix.count else {
            position += 1
            return
        }
        let url = MarkdownBytes.string(bytes[position..<end])
        emit(Piece(text: url, link: url), resumingAt: end)
    }

    private static func endsBareURL(_ byte: UInt8) -> Bool {
        Ascii.isWhitespace(byte) || byte == Ascii.lessThan || byte == Ascii.rightBracket || byte == Ascii.backtick
    }

    // MARK: - Resolving emphasis and links

    private static let traitKinds: [InlineTraits] = [.emphasis, .strong, .strikethrough]

    /// Turns the scanned pieces into runs: finds which link each piece is in, pairs up the
    /// emphasis delimiters, and merges neighbours that end up styled the same.
    private mutating func resolve() -> [InlineRun] {
        // Link spans are disjoint or nested, so one sweep with a stack places every piece.
        // The outermost span is the piece's link; the innermost is the group its emphasis
        // delimiters are paired within, because emphasis cannot cross a link boundary.
        let spans = linkSpans.sorted { $0.start < $1.start }
        var links = [String?](repeating: nil, count: pieces.count)
        var groups = [Int](repeating: 0, count: pieces.count)
        var open: [Int] = []
        var nextSpan = 0
        for index in pieces.indices {
            while let innermost = open.last, spans[innermost].end <= index { open.removeLast() }
            while nextSpan < spans.count, spans[nextSpan].start == index {
                open.append(nextSpan)
                nextSpan += 1
            }
            links[index] = open.first.map { spans[$0].destination } ?? pieces[index].link
            groups[index] = open.last.map { $0 + 1 } ?? 0
        }

        var grouped = [[Int]](repeating: [], count: spans.count + 1)
        for index in delimiters.indices { grouped[groups[delimiters[index].piece]].append(index) }
        // changes[kind][piece]: how many spans of that style start (+) or end (-) there.
        var changes = [[Int]](repeating: [Int](repeating: 0, count: pieces.count + 1), count: Self.traitKinds.count)
        for group in grouped where !group.isEmpty { pairDelimiters(group, changes: &changes) }
        for delimiter in delimiters {
            let leftover = [UInt8](repeating: delimiter.character, count: delimiter.count)
            pieces[delimiter.piece].text = MarkdownBytes.string(leftover)
        }

        var runs: [InlineRun] = []
        var depth = [Int](repeating: 0, count: Self.traitKinds.count)
        for index in pieces.indices {
            var traits: InlineTraits = pieces[index].isCode ? .code : []
            for kind in Self.traitKinds.indices {
                depth[kind] += changes[kind][index]
                if depth[kind] > 0 { traits.insert(Self.traitKinds[kind]) }
            }
            if pieces[index].text.isEmpty { continue }
            if let last = runs.last, last.traits == traits, last.link == links[index] {
                runs[runs.count - 1].text += pieces[index].text
            } else {
                runs.append(InlineRun(text: pieces[index].text, traits: traits, link: links[index]))
            }
        }
        return runs
    }

    /// The CommonMark emphasis algorithm over one group of delimiter runs. `floors` records,
    /// per kind of closer, how far down the opener stack a search has already failed, which
    /// keeps the pairing linear.
    private mutating func pairDelimiters(_ group: [Int], changes: inout [[Int]]) {
        var openers: [Int] = []
        var floors = [Int](repeating: 0, count: 18)
        for closer in group {
            let floorKey = Self.floorKey(delimiters[closer])
            while delimiters[closer].canClose, delimiters[closer].count > 0 {
                var found = openers.count - 1
                while found >= floors[floorKey], !Self.pairs(delimiters[openers[found]], delimiters[closer]) {
                    found -= 1
                }
                guard found >= floors[floorKey] else {
                    floors[floorKey] = openers.count
                    break
                }
                let opener = openers[found]
                let used = delimiters[opener].count >= 2 && delimiters[closer].count >= 2 ? 2 : 1
                let kind = delimiters[closer].character == Ascii.tilde ? 2 : used - 1
                changes[kind][delimiters[opener].piece + 1] += 1
                changes[kind][delimiters[closer].piece] -= 1
                delimiters[opener].count -= used
                delimiters[closer].count -= used
                // Runs between the pair can no longer open anything.
                openers.removeSubrange((found + (delimiters[opener].count > 0 ? 1 : 0))...)
                for key in floors.indices { floors[key] = min(floors[key], openers.count) }
            }
            if delimiters[closer].canOpen, delimiters[closer].count > 0 { openers.append(closer) }
        }
    }

    private static func floorKey(_ closer: Delimiter) -> Int {
        let character = closer.character == Ascii.star ? 0 : closer.character == Ascii.underscore ? 1 : 2
        return character * 6 + (closer.canOpen ? 3 : 0) + closer.originalCount % 3
    }

    private static func pairs(_ opener: Delimiter, _ closer: Delimiter) -> Bool {
        guard opener.character == closer.character else { return false }
        // The "rule of three": `*a**b*` style runs must not pair across each other.
        let mixed = opener.canClose || closer.canOpen
        let sum = opener.originalCount + closer.originalCount
        let bothMultiples = opener.originalCount % 3 == 0 && closer.originalCount % 3 == 0
        return !(mixed && sum % 3 == 0 && !bothMultiples)
    }
}
