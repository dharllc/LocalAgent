import Foundation

/// Turns HTML into the blocks the Markdown views draw, so that a model's HTML is shown as
/// the document it describes and not as its source.
///
/// This is not a browser. It reads the structure of the HTML (headings, paragraphs, lists,
/// tables, quotes, code, emphasis, links) and maps it onto the same block model as
/// Markdown, which the same native views draw. Style sheets and scripts are left out
/// unread, nothing is laid out the way a page would be, and nothing is loaded: an image is
/// its alternative text as a link, exactly as in Markdown. See
/// docs/decisions.md, 0007, for why it is done this way.
///
/// The parser is forgiving in the ways real HTML needs: unclosed `<p>` and `<li>`, stray
/// closing tags, a tag cut off at the end of a response that is still streaming.
enum HTMLBlocks {
    /// The languages of a fenced code block that is HTML.
    static let languages: Set<String> = ["html", "htm", "xhtml"]

    /// A block that is still arriving is rendered as it grows only up to this size, in
    /// bytes, and ``streamingTagLimit`` tags. Every new token means reading the whole block
    /// again and, which costs more, laying out every view it makes again (each table cell,
    /// list item and paragraph). Past either limit that no longer fits in a frame, so the
    /// source is shown until the block's fence has closed.
    static let streamingLimit = 8_000

    /// How many tags a block that is still arriving may have and be rendered as it grows.
    /// Tags stand for the views a document makes: a four-column table row is five.
    static let streamingTagLimit = 250

    /// Said in place of the document when the HTML has nothing this renderer shows.
    static let emptyNote =
        "Nothing to show: this HTML has no text of its own. Styles and scripts are not run. Choose Code to see it."

    static func isHTML(_ code: CodeBlock) -> Bool {
        languages.contains(code.language)
    }

    /// How deep elements may be nested. One opened deeper is treated as empty, and what it
    /// held stays at the level above. The same limit as Markdown's quotes and lists, for
    /// the same reason: a response that repeats `<blockquote>` or `<ul><li>` until it runs
    /// out of tokens must not make a document too deep to read or to draw.
    static let maximumDepth = BlockParser.maximumDepth

    /// Whether a block is too large to be rendered yet: it is still being written and is
    /// past ``streamingLimit`` or ``streamingTagLimit``. Its switch does nothing until its
    /// fence closes, whether or not the response goes on after it.
    static func waitsForTheEnd(_ code: CodeBlock) -> Bool {
        code.isOpen && (code.text.utf8.count > streamingLimit || hasMoreTags(code.text, than: streamingTagLimit))
    }

    /// Whether `source` has more than `limit` start tags: a `<` followed by a letter.
    /// Counted without parsing, so it is cheap to ask on every update; a tag in a comment
    /// or a script counts too, which only errs towards showing the source.
    static func hasMoreTags(_ source: String, than limit: Int) -> Bool {
        var count = 0
        var afterLessThan = false
        for byte in source.utf8 {
            if afterLessThan, Ascii.isLetter(byte) {
                count += 1
                if count > limit { return true }
            }
            afterLessThan = byte == Ascii.lessThan
        }
        return false
    }

    /// The ways a block of HTML can be shown.
    enum Display: Hashable, CaseIterable {
        /// As a page: laid out and styled by a browser engine, with its scripts running,
        /// shut off from everything outside it (`HTMLPage`).
        case page
        /// As the document it describes, drawn with the Markdown views. No styles, no scripts.
        case text
        /// As its source.
        case code

        /// The name on the block's switch.
        var label: String {
            switch self {
            case .page: "Page"
            case .text: "Text"
            case .code: "Code"
            }
        }
    }

    /// How a code block is shown.
    ///
    /// A page is a whole document, so it is shown once the block's fence has closed. While
    /// the block is still being written its text is shown instead, growing as it arrives,
    /// and past the limits that keep that inside a frame, its code.
    ///
    /// - Parameters:
    ///   - choice: What the user chose for this block with its switch, if they have; it
    ///     comes before the setting.
    ///   - byDefault: The "Render HTML" setting: a page when on, code when off.
    static func display(of code: CodeBlock, choice: Display?, byDefault: Bool) -> Display {
        guard isHTML(code) else { return .code }
        let wanted = choice ?? (byDefault ? .page : .code)
        if wanted == .code || waitsForTheEnd(code) { return .code }
        return code.isOpen ? .text : wanted
    }

    /// The blocks of an HTML document or fragment.
    static func parse(_ source: String) -> [MarkdownBlock] {
        numbered(kinds(of: nodes(of: source), Style()))
    }

    // MARK: - The tree

    private indirect enum Node {
        case text(String)
        case element(Element)
    }

    private struct Element {
        /// Lowercased.
        let name: String
        /// Names lowercased, values with their entities decoded.
        var attributes: [String: String] = [:]
        var children: [Node] = []
    }

    /// Elements that never have content.
    private static let voidNames: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr",
    ]

    /// Elements whose content is not markup. It is dropped unread.
    private static let rawTextNames: Set<String> = ["script", "style"]

    /// An element whose content is not markup but is shown: a text field shows the tags
    /// written in it as they are written, with only character references replaced.
    private static let textFieldName = "textarea"

    /// Elements left out together with everything inside them: nothing in them is text of
    /// the document, or they are things this renderer does not draw.
    private static let skippedNames: Set<String> = [
        "head", "title", "template", "noscript", "svg", "math", "canvas", "iframe", "object", "audio", "video",
        "select", "datalist", "map", "dialog",
    ]

    /// The elements that belong in a `<head>`. Any other ends it. (`<script>` and `<style>`
    /// belong there too, and never get this far.)
    private static let headContentNames: Set<String> = ["title", "meta", "link", "base", "noscript", "template"]

    /// Elements that start a new block. Anything else is part of the text around it.
    private static let blockNames: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "caption", "center", "dd", "details", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup",
        "hr", "html", "li", "main", "menu", "nav", "ol", "p", "pre", "section", "summary", "table", "tbody", "td",
        "tfoot", "th", "thead", "tr", "ul",
    ]

    /// Builds the tree as tags arrive, closing what HTML lets an author leave open.
    private struct Builder {
        private var open = [Element(name: "")]

        mutating func text(_ text: String) {
            // Text in the head, other than white space, is where the body begins.
            if isInHead, !text.unicodeScalars.allSatisfy(isWhiteSpace) { end("head") }
            open[open.count - 1].children.append(.text(text))
        }

        /// - Parameter isEmpty: Whether the tag closed itself (`<svg/>`): the element has
        ///   no content and nothing after it is inside it.
        mutating func start(_ element: Element, isEmpty: Bool) {
            closeImplied(by: element.name)
            open.append(element)
            // `open` holds the root as well, so its count is one more than the depth.
            if isEmpty || voidNames.contains(element.name) || open.count > maximumDepth + 1 { pop() }
        }

        /// A closing tag closes the nearest open element of that name and everything opened
        /// inside it. One that matches nothing is ignored.
        mutating func end(_ name: String) {
            guard let index = open.lastIndex(where: { $0.name == name }), index > 0 else { return }
            while open.count > index { pop() }
        }

        mutating func finish() -> [Node] {
            while open.count > 1 { pop() }
            return open[0].children
        }

        private mutating func pop() {
            let element = open.removeLast()
            open[open.count - 1].children.append(.element(element))
        }

        /// The end tags HTML takes as read: a new list item ends the one before, a new
        /// cell ends the cell before, and any block ends an open paragraph.
        private mutating func closeImplied(by name: String) {
            switch name {
            case "li": close(["li"], within: ["ul", "ol", "menu"])
            case "dt", "dd": close(["dt", "dd"], within: ["dl"])
            case "td", "th": close(["td", "th"], within: ["tr", "table"])
            case "tr": close(["tr"], within: ["table"])
            case "thead", "tbody", "tfoot": close(["thead", "tbody", "tfoot"], within: ["table"])
            default: break
            }
            // HTML lets both `</head>` and `<body>` be left out: the head ends at the
            // first thing that cannot be in one. Left open, it would take the whole
            // document with it, because nothing in a head is shown.
            if isInHead, !headContentNames.contains(name) { end("head") }
            if blockNames.contains(name) { close(["p"], within: ["table", "ul", "ol", "blockquote"]) }
        }

        /// Whether what comes next would go straight into an open `<head>`.
        private var isInHead: Bool { open[open.count - 1].name == "head" }

        /// Closes the nearest open element with one of `names`, unless one of `boundary`
        /// was opened after it. An element left out with its content (a `<template>`) is a
        /// boundary too: what is inside it never ends what is around it.
        private mutating func close(_ names: Set<String>, within boundary: Set<String>) {
            for element in open.dropFirst().reversed() {
                if names.contains(element.name) { return end(element.name) }
                if boundary.contains(element.name) || skippedNames.contains(element.name) { return }
            }
        }
    }

    private static func nodes(of source: String) -> [Node] {
        let bytes = Array(source.utf8)
        var builder = Builder()
        var index = 0
        var textStart = 0

        func flushText(upTo end: Int) {
            if end > textStart { builder.text(decoded(bytes[textStart..<end])) }
        }

        while index < bytes.count {
            guard bytes[index] == Ascii.lessThan, index + 1 < bytes.count else {
                index += 1
                continue
            }
            let next = bytes[index + 1]
            if next == Ascii.bang || next == Ascii.question {
                // A comment, a doctype or a processing instruction: not part of the document.
                flushText(upTo: index)
                index = endOfDeclaration(in: bytes, at: index)
                textStart = index
                continue
            }
            let isClosing = next == Ascii.slash
            let nameStart = index + (isClosing ? 2 : 1)
            guard nameStart < bytes.count, Ascii.isLetter(bytes[nameStart]) else {
                // A "<" that begins no tag is just a character.
                index += 1
                continue
            }
            flushText(upTo: index)
            guard let tagEnd = endOfTag(in: bytes, from: nameStart) else {
                // A tag that never ends: the response was cut off inside it, or is still arriving.
                textStart = bytes.count
                break
            }
            var nameEnd = nameStart
            while nameEnd < tagEnd, isNameByte(bytes[nameEnd]) { nameEnd += 1 }
            let name = MarkdownBytes.string(bytes[nameStart..<nameEnd].map(Ascii.lowercased))
            index = tagEnd + 1
            let isEmpty = closesItself(bytes[nameEnd..<tagEnd])
            if isClosing {
                builder.end(name)
            } else if rawTextNames.contains(name) {
                // `<script src="…"/>`, as XHTML writes it, has no content to skip.
                if !isEmpty { index = endOfRawText(in: bytes, from: index, closing: name).next }
            } else {
                let attributes = attributes(in: bytes[nameEnd..<tagEnd])
                builder.start(Element(name: name, attributes: attributes), isEmpty: isEmpty)
                if name == textFieldName, !isEmpty {
                    // What a text field holds is its text, tags and all, up to its own end tag.
                    let end = endOfRawText(in: bytes, from: index, closing: name)
                    builder.text(decoded(bytes[index..<end.content]))
                    builder.end(name)
                    index = end.next
                }
            }
            textStart = index
        }
        flushText(upTo: bytes.count)
        return builder.finish()
    }

    /// Whether a tag ends in a slash that closes it (`<svg/>`, `<br />`, `<script src="a"/>`).
    /// A slash at the end of an unquoted attribute value (`<a href=/docs/>`) is part of the
    /// value, as HTML has it. A self-closed element is taken to be empty whatever it is:
    /// that is what XHTML means by it, and what an author who writes it in HTML meant.
    private static func closesItself(_ afterName: ArraySlice<UInt8>) -> Bool {
        guard afterName.last == Ascii.slash else { return false }
        guard let before = afterName.dropLast().last else { return true }
        return isSpace(before) || before == Ascii.doubleQuote || before == Ascii.singleQuote
    }

    private static func isWhiteSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\n" || scalar == "\t" || scalar == "\r" || scalar == "\u{0C}"
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        Ascii.isAlphanumeric(byte) || byte == Ascii.minus || byte == Ascii.colon
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        Ascii.isWhitespace(byte) || byte == Ascii.carriageReturn || byte == 0x0C
    }

    /// The index after a `<!...>` or `<?...>` that starts at `start`. A comment ends at
    /// `-->`; one that never ends takes the rest of the text.
    private static func endOfDeclaration(in bytes: [UInt8], at start: Int) -> Int {
        let isComment = MarkdownBytes.matches(bytes, at: start, Array("<!--".utf8))
        var index = start + 2
        while index < bytes.count {
            if bytes[index] == Ascii.greaterThan,
                !isComment || (index >= start + 6 && bytes[index - 1] == Ascii.minus && bytes[index - 2] == Ascii.minus)
            {
                return index + 1
            }
            index += 1
        }
        return bytes.count
    }

    /// The index of the `>` that ends the tag whose name starts at `start`. A `>` inside a
    /// quoted attribute value does not end it, unless the quote is never closed.
    private static func endOfTag(in bytes: [UInt8], from start: Int) -> Int? {
        var quote: UInt8 = 0
        for index in start..<bytes.count {
            let byte = bytes[index]
            if quote != 0 {
                if byte == quote { quote = 0 }
            } else if byte == Ascii.doubleQuote || byte == Ascii.singleQuote {
                quote = byte
            } else if byte == Ascii.greaterThan {
                return index
            }
        }
        return bytes[start...].firstIndex(of: Ascii.greaterThan)
    }

    /// Where the content of a `<script>`, `<style>` or `<textarea>` that starts at `start`
    /// ends, and the index after its closing tag. Without one, the content runs to the end.
    /// The closing tag is the element's exact name followed by white space, `/` or `>`:
    /// `</script-template>` in a script is part of the script.
    private static func endOfRawText(
        in bytes: [UInt8],
        from start: Int,
        closing name: String
    ) -> (content: Int, next: Int) {
        let closer = Array("</\(name)".utf8)
        var index = start
        while index + closer.count < bytes.count {
            let after = bytes[index + closer.count]
            if bytes[index] == Ascii.lessThan,
                isSpace(after) || after == Ascii.slash || after == Ascii.greaterThan,
                MarkdownBytes.matches(bytes[index..<index + closer.count].map(Ascii.lowercased), at: 0, closer)
            {
                return (index, (bytes[index...].firstIndex(of: Ascii.greaterThan) ?? bytes.count - 1) + 1)
            }
            index += 1
        }
        return (bytes.count, bytes.count)
    }

    /// The attributes written between a tag's name and its `>`.
    private static func attributes(in bytes: ArraySlice<UInt8>) -> [String: String] {
        var result: [String: String] = [:]
        var index = bytes.startIndex
        while index < bytes.endIndex {
            guard !isSpace(bytes[index]), bytes[index] != Ascii.slash else {
                index += 1
                continue
            }
            let nameStart = index
            // A slash ends a name (`<input checked/>`); one in an unquoted value is part of it.
            while index < bytes.endIndex, !isSpace(bytes[index]), bytes[index] != 0x3D, bytes[index] != Ascii.slash {
                index += 1
            }
            let name = MarkdownBytes.string(bytes[nameStart..<index].map(Ascii.lowercased))
            while index < bytes.endIndex, isSpace(bytes[index]) { index += 1 }
            var value = ""
            if index < bytes.endIndex, bytes[index] == 0x3D {
                index += 1
                while index < bytes.endIndex, isSpace(bytes[index]) { index += 1 }
                let quote = index < bytes.endIndex ? bytes[index] : 0
                let isQuoted = quote == Ascii.doubleQuote || quote == Ascii.singleQuote
                if isQuoted { index += 1 }
                let valueStart = index
                while index < bytes.endIndex, isQuoted ? bytes[index] != quote : !isSpace(bytes[index]) { index += 1 }
                value = decoded(bytes[valueStart..<index])
                if isQuoted { index += 1 }
            }
            // The first time an attribute is written is the one that counts.
            if result[name] == nil { result[name] = value }
        }
        return result
    }

    // MARK: - Character references

    /// The named character references models actually write. Any other is left as written.
    private static let namedCharacters: [String: Character] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}", "copy": "©", "reg": "®",
        "trade": "™", "mdash": "—", "ndash": "–", "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“",
        "rdquo": "”", "laquo": "«", "raquo": "»", "bull": "•", "middot": "·", "times": "×", "divide": "÷",
        "plusmn": "±", "deg": "°", "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "harr": "↔", "check": "✓",
        "cross": "✗", "euro": "€", "pound": "£", "yen": "¥", "cent": "¢", "sect": "§", "para": "¶", "frac12": "½",
        "le": "≤", "ge": "≥", "ne": "≠", "infin": "∞",
    ]

    /// Text with its character references (`&amp;`, `&#8212;`, `&#x2014;`) replaced.
    static func decoded<Bytes: Collection<UInt8>>(_ bytes: Bytes) -> String {
        let text = MarkdownBytes.string(bytes)
        guard bytes.contains(Ascii.ampersand) else { return text }
        var result = ""
        var rest = Substring(text)
        while let ampersand = rest.firstIndex(of: "&") {
            result += rest[..<ampersand]
            let after = rest[rest.index(after: ampersand)...]
            if let semicolon = after.prefix(12).firstIndex(of: ";"),
                let character = character(named: after[..<semicolon])
            {
                result.append(character)
                rest = after[after.index(after: semicolon)...]
            } else {
                result.append("&")
                rest = after
            }
        }
        return result + rest
    }

    private static func character(named name: Substring) -> Character? {
        guard name.hasPrefix("#") else { return namedCharacters[String(name)] }
        let digits = name.dropFirst()
        let isHex = digits.hasPrefix("x") || digits.hasPrefix("X")
        let value = isHex ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
        guard let value, value != 0, let scalar = Unicode.Scalar(value) else { return nil }
        return Character(scalar)
    }

    // MARK: - Blocks

    /// How a stretch of text is styled by the elements around it.
    private struct Style: Equatable {
        var traits: InlineTraits = []
        var link: String?
    }

    /// Inline content before white space is collapsed.
    private enum Piece {
        case text(String, Style)
        /// A `<br>`: a line break the author wrote.
        case lineBreak
        /// The edge of a block met where only text can go (a paragraph inside a table cell):
        /// what follows starts on a new line.
        case boundary
    }

    private static func numbered(_ kinds: [MarkdownBlock.Kind]) -> [MarkdownBlock] {
        kinds.enumerated().map { MarkdownBlock(id: $0.offset, kind: $0.element) }
    }

    /// The blocks a run of sibling nodes makes: each block element its own, and the text
    /// between them gathered into paragraphs.
    private static func kinds(of nodes: [Node], _ style: Style) -> [MarkdownBlock.Kind] {
        var result: [MarkdownBlock.Kind] = []
        var pieces: [Piece] = []

        func flushParagraph() {
            let runs = collapsed(pieces)
            pieces = []
            if !runs.isEmpty { result.append(.paragraph(InlineText(runs: runs))) }
        }

        for node in nodes {
            if case .element(let element) = node, blockNames.contains(element.name) {
                flushParagraph()
                result += kinds(of: element, style)
            } else {
                gather(node, style, into: &pieces)
            }
        }
        flushParagraph()
        return result
    }

    private static func kinds(of element: Element, _ style: Style) -> [MarkdownBlock.Kind] {
        switch element.name {
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let text = inlineText(of: element.children, style)
            // The digit after the "h".
            let level = Int(element.name.utf8.reduce(0) { $1 }) - Int(Ascii.zero)
            return text.runs.isEmpty ? [] : [.heading(level: level, text: text)]
        case "ul", "ol", "menu":
            return list(element, style)
        case "blockquote":
            let blocks = numbered(kinds(of: element.children, style))
            return blocks.isEmpty ? [] : [.quote(blocks)]
        case "pre":
            return [.code(codeBlock(element))]
        case "table":
            return table(element, style)
        case "hr":
            return [.thematicBreak]
        case "dt", "summary", "caption", "th":
            // Terms, summaries and stray header cells stand out from what they introduce.
            var strong = style
            strong.traits.insert(.strong)
            return kinds(of: element.children, strong)
        default:
            return kinds(of: element.children, style)
        }
    }

    private static func list(_ element: Element, _ style: Style) -> [MarkdownBlock.Kind] {
        let first = Int(element.attributes["start"] ?? "") ?? 1
        var items: [ListItem] = []
        for case .element(let child) in element.children where !skippedNames.contains(child.name) {
            // A list item, or something put straight into the list, which browsers show too.
            let content = child.name == "li" ? child.children : [.element(child)]
            // A list can be told to start at a number so large that counting on from it
            // overflows. Such an item gets a bullet.
            let (number, isTooLarge) = first.addingReportingOverflow(items.count)
            let marker: ListItem.Marker = element.name == "ol" && !isTooLarge ? .ordered(number) : .bullet
            items.append(ListItem(id: items.count, marker: marker, blocks: numbered(kinds(of: content, style))))
        }
        return items.isEmpty ? [] : [.list(ListBlock(items: items))]
    }

    /// A `<pre>`: its text exactly as written. The language is taken from a
    /// `class="language-…"` on it or on the `<code>` inside it, as highlighters write it.
    private static func codeBlock(_ element: Element) -> CodeBlock {
        var text = ""
        var classes = element.attributes["class"] ?? ""
        func collect(_ nodes: [Node]) {
            for node in nodes {
                switch node {
                case .text(let string):
                    text += string
                case .element(let child):
                    // What is never shown is not copied either.
                    if skippedNames.contains(child.name) { continue }
                    if child.name == "br" { text += "\n" }
                    if child.name == "code", let named = child.attributes["class"] { classes += " " + named }
                    collect(child.children)
                }
            }
        }
        collect(element.children)
        // The line break right after <pre> is not part of the text; nor are the ones at the end.
        if text.hasPrefix("\n") { text.removeFirst() }
        while text.hasSuffix("\n") { text.removeLast() }
        let language =
            classes.split(separator: " ")
            .compactMap { name in ["language-", "lang-"].first(where: name.hasPrefix).map { name.dropFirst($0.count) } }
            .first.map { $0.lowercased() } ?? ""
        return CodeBlock(language: language, text: text, chunks: HighlightedCode.chunks(of: text, language: language))
    }

    private static func table(_ element: Element, _ style: Style) -> [MarkdownBlock.Kind] {
        /// A row's cells, and whether they are all header cells.
        struct Row {
            var cells: [(text: InlineText, alignment: TableAlignment)]
            var isHeader: Bool
        }
        var rows: [Row] = []
        var captions: [MarkdownBlock.Kind] = []
        func collect(_ nodes: [Node], inHead: Bool) {
            for case .element(let child) in nodes where !skippedNames.contains(child.name) {
                switch child.name {
                case "caption":
                    // Shown above the table, in bold.
                    captions += kinds(of: child, style)
                case "tr":
                    let cells = child.children.compactMap { node -> Element? in
                        if case .element(let cell) = node, cell.name == "td" || cell.name == "th" { return cell }
                        return nil
                    }
                    guard !cells.isEmpty else { continue }
                    rows.append(
                        Row(
                            cells: cells.map { (inlineText(of: $0.children, style), alignment(of: $0)) },
                            isHeader: inHead || cells.allSatisfy { $0.name == "th" }
                        )
                    )
                case "table":
                    // A table inside a table is not unpicked.
                    continue
                default:
                    collect(child.children, inHead: inHead || child.name == "thead")
                }
            }
        }
        collect(element.children, inHead: false)
        guard !rows.isEmpty else { return captions }

        // A row has the cells it was written with. Short rows are not filled out to the
        // widest: one very wide row would then cost a cell for every column of every row.
        func cells(of row: Row) -> [TableCell] {
            row.cells.enumerated().map {
                TableCell(id: $0.offset, text: $0.element.text, alignment: $0.element.alignment)
            }
        }
        // Only a first row of header cells is the table's header. Without one there is none.
        let header = rows[0].isHeader ? cells(of: rows.removeFirst()) : []
        let body = rows.enumerated().map { TableRow(id: $0.offset, cells: cells(of: $0.element)) }
        return captions + [.table(TableBlock(header: header, rows: body))]
    }

    /// How a cell's text is aligned: its `text-align` style if it has one, or else its
    /// `align` attribute. Nothing else in a style counts, whatever it mentions.
    private static func alignment(of cell: Element) -> TableAlignment {
        var written = cell.attributes["align"] ?? ""
        for declaration in (cell.attributes["style"] ?? "").split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "text-align" {
                written = String(parts[1])
            }
        }
        switch written.split(separator: " ").first?.lowercased() {
        case "center": return .center
        case "right", "end": return .trailing
        default: return .leading
        }
    }

    // MARK: - Inline content

    private static func inlineText(of nodes: [Node], _ style: Style) -> InlineText {
        var pieces: [Piece] = []
        for node in nodes { gather(node, style, into: &pieces) }
        return InlineText(runs: collapsed(pieces))
    }

    /// Adds a node's text to `pieces`, styled by the elements it is inside.
    private static func gather(_ node: Node, _ style: Style, into pieces: inout [Piece]) {
        guard case .element(let element) = node else {
            if case .text(let text) = node { pieces.append(.text(text, style)) }
            return
        }
        guard !skippedNames.contains(element.name) else { return }
        var style = style
        switch element.name {
        case "br":
            pieces.append(.lineBreak)
            return
        case "img":
            // Never loaded: its alternative text, as a link to where the image is.
            style.link = element.attributes["src"]
            let alternative = element.attributes["alt"] ?? ""
            pieces.append(.text(alternative.isEmpty ? "image" : alternative, style))
            return
        case "input":
            pieces.append(.text(inputText(element), style))
            return
        case "strong", "b":
            style.traits.insert(.strong)
        case "em", "i", "cite", "var", "dfn":
            style.traits.insert(.emphasis)
        case "code", "kbd", "samp", "tt":
            style.traits.insert(.code)
        case "del", "s", "strike":
            style.traits.insert(.strikethrough)
        case "a":
            if let destination = element.attributes["href"], !destination.isEmpty { style.link = destination }
        default:
            break
        }
        let isBlock = blockNames.contains(element.name)
        if isBlock { pieces.append(.boundary) }
        for child in element.children { gather(child, style, into: &pieces) }
        if isBlock { pieces.append(.boundary) }
    }

    /// A form control stands in the text as what it shows: a box, ticked or not, or the
    /// text in a field. Nothing can be typed into it.
    private static func inputText(_ element: Element) -> String {
        let type = (element.attributes["type"] ?? "").lowercased()
        // A hidden field shows nothing, here as on a page.
        if type == "hidden" { return "" }
        if type == "checkbox" || type == "radio" {
            return element.attributes["checked"] == nil ? "☐ " : "☑ "
        }
        if type == "password", let secret = element.attributes["value"], !secret.isEmpty {
            // What is typed in a password field is shown as dots, here as on a page.
            return "[" + String(repeating: "•", count: min(secret.count, 32)) + "]"
        }
        let shown = element.attributes["value"] ?? element.attributes["placeholder"] ?? ""
        return shown.isEmpty ? "" : "[\(shown)]"
    }

    /// The runs of a paragraph, with white space treated as HTML treats it: any run of
    /// spaces and line breaks in the source is one space, and none at the start or end.
    ///
    /// The one space keeps the style of the text it was written in, so the space between
    /// a link and the next word is not part of the link, nor is one beside `code` code.
    private static func collapsed(_ pieces: [Piece]) -> [InlineRun] {
        var runs: [InlineRun] = []
        /// The style of the white space waiting to be written as one space, if any is.
        var space: Style?
        var needsBreak = false
        var isAtLineStart = true

        for piece in pieces {
            switch piece {
            case .lineBreak:
                // A break before any text is nothing to break.
                if !runs.isEmpty { runs[runs.count - 1].text += "\n" }
                (space, needsBreak, isAtLineStart) = (nil, false, true)
            case .boundary:
                needsBreak = !runs.isEmpty
            case .text(let text, let style):
                var shown = String.UnicodeScalarView()
                for scalar in text.unicodeScalars {
                    if isWhiteSpace(scalar) {
                        space = space ?? style
                        continue
                    }
                    if needsBreak, !isAtLineStart {
                        runs[runs.count - 1].text += "\n"
                    } else if let written = space, !isAtLineStart {
                        if !shown.isEmpty || written == style {
                            shown.append(" ")
                        } else if runs[runs.count - 1].traits == written.traits,
                            runs[runs.count - 1].link == written.link
                        {
                            runs[runs.count - 1].text += " "
                        } else {
                            runs.append(InlineRun(text: " ", traits: written.traits, link: written.link))
                        }
                    }
                    shown.append(scalar)
                    (space, needsBreak, isAtLineStart) = (nil, false, false)
                }
                if !shown.isEmpty {
                    runs.append(InlineRun(text: String(shown), traits: style.traits, link: style.link))
                }
            }
        }
        // Breaks after the last of the text are nothing to break either. They were added
        // to text that was there already, so no run is left empty.
        while let last = runs.last, last.text.hasSuffix("\n") {
            runs[runs.count - 1].text.removeLast()
        }
        return runs
    }
}
