import Foundation

/// One block of a parsed Markdown document.
///
/// `id` is the block's position among its siblings. Blocks only ever get appended while a
/// response streams, so a block's position, and therefore its identity, never changes.
/// Equality is cheap for unchanged blocks: every payload bottoms out in arrays and strings,
/// which compare by storage identity first.
struct MarkdownBlock: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case paragraph(InlineText)
        case heading(level: Int, text: InlineText)
        case code(CodeBlock)
        case quote([MarkdownBlock])
        case list(ListBlock)
        case table(TableBlock)
        case thematicBreak
    }

    let id: Int
    let kind: Kind
}

/// A fenced code block. There is deliberately no image or embed block: nothing in the model
/// can cause a fetch.
struct CodeBlock: Equatable, Sendable {
    /// First word of the fence's info string, lowercased. Empty when the fence has none.
    let language: String
    /// The code, lines joined with `\n`, without the fences.
    let text: String
    /// The highlighted code in runs of lines. Their texts, joined with `\n`, are `text`.
    let chunks: [CodeChunk]
    /// Whether the block is still being written: the response is arriving and its closing
    /// fence has not come. False for every block of a finished response, closed or not,
    /// and for a block whose fence has closed while the response goes on below it.
    var isOpen = false
}

/// A run of lines of a code block, shown as one text.
///
/// A long code block is split so that, while it streams, only its last chunk changes: the
/// cost of showing one more token is bounded by the chunk, not by the block. The price is
/// that a selection cannot cross a chunk boundary (the copy button copies the whole block).
struct CodeChunk: Identifiable, Equatable, Sendable {
    /// Lines per chunk. About a screenful.
    static let lineCount = 24

    let id: Int
    /// Highlighting tokens. Their texts concatenate to the chunk's lines.
    let tokens: [SyntaxToken]
}

struct ListBlock: Equatable, Sendable {
    let items: [ListItem]
}

struct ListItem: Identifiable, Equatable, Sendable {
    enum Marker: Equatable, Sendable {
        case bullet
        case ordered(Int)
        case task(checked: Bool)
    }

    let id: Int
    let marker: Marker
    let blocks: [MarkdownBlock]
}

enum TableAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
}

struct TableCell: Identifiable, Equatable, Sendable {
    let id: Int
    let text: InlineText
    let alignment: TableAlignment
}

struct TableRow: Identifiable, Equatable, Sendable {
    let id: Int
    let cells: [TableCell]
}

struct TableBlock: Equatable, Sendable {
    let header: [TableCell]
    let rows: [TableRow]
}

/// Character styles of an inline run.
struct InlineTraits: OptionSet, Hashable, Sendable {
    let rawValue: UInt8

    static let emphasis = InlineTraits(rawValue: 1 << 0)
    static let strong = InlineTraits(rawValue: 1 << 1)
    static let strikethrough = InlineTraits(rawValue: 1 << 2)
    static let code = InlineTraits(rawValue: 1 << 3)
}

/// A stretch of inline text with one set of styles.
///
/// An image (`![alt](url)`) is a run whose text is the alt text and whose link is the URL.
/// It is never loaded.
struct InlineRun: Equatable, Sendable {
    var text: String
    var traits: InlineTraits = []
    /// Link destination exactly as written. Only some schemes become clickable; see
    /// `InlineText.clickableURL(_:)`.
    var link: String?
}

/// The renderer draws these runs as text, with their styles and optional links.
struct InlineText: Equatable, Sendable {
    let runs: [InlineRun]

    init(runs: [InlineRun]) {
        self.runs = runs
    }

    /// Text shown exactly as written, with no inline syntax applied.
    init(literal text: String) {
        self.init(runs: text.isEmpty ? [] : [InlineRun(text: text)])
    }

    var plainText: String {
        runs.reduce(into: "") { $0 += $1.text }
    }

    /// Schemes a link may have to be clickable. Model output is untrusted, so a link cannot
    /// open a local file or launch another app's URL scheme.
    static let clickableSchemes: Set<String> = ["http", "https", "mailto"]

    static func clickableURL(_ destination: String) -> URL? {
        guard let url = URL(string: destination), let scheme = url.scheme?.lowercased() else { return nil }
        return clickableSchemes.contains(scheme) ? url : nil
    }
}
