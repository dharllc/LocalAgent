import Foundation

@testable import AppUI

/// A compact, readable rendering of parsed Markdown, so a test can state a whole expected
/// structure on one line.
///
/// Inline runs: plain text is written as is; a styled run is `[traits:text]` where traits
/// are letters (`i` emphasis, `b` strong, `s` strikethrough, `c` code) followed by `@url`
/// for a link. Blocks: `p(…)`, `h2(…)`, `code:swift(…)`, `quote(…)`, `list(- … | 1. … | [x] …)`,
/// `table[lcr](a|b / 1|2)`, `hr`.
func describe(_ runs: [InlineRun]) -> String {
    runs.map { run in
        var tag = ""
        if run.traits.contains(.emphasis) { tag += "i" }
        if run.traits.contains(.strong) { tag += "b" }
        if run.traits.contains(.strikethrough) { tag += "s" }
        if run.traits.contains(.code) { tag += "c" }
        if let link = run.link { tag += "@" + link }
        return tag.isEmpty ? run.text : "[\(tag):\(run.text)]"
    }.joined()
}

func describe(_ text: InlineText) -> String {
    describe(text.runs)
}

func describe(_ blocks: [MarkdownBlock]) -> String {
    blocks.map(describe).joined(separator: " ")
}

func describe(_ block: MarkdownBlock) -> String {
    switch block.kind {
    case .paragraph(let text):
        return "p(\(describe(text)))"
    case .heading(let level, let text):
        return "h\(level)(\(describe(text)))"
    case .code(let code):
        return "code:\(code.language)(\(code.text))"
    case .quote(let blocks):
        return "quote(\(describe(blocks)))"
    case .list(let list):
        let items = list.items.map { item in
            let marker =
                switch item.marker {
                case .bullet: "-"
                case .ordered(let number): "\(number)."
                case .task(let checked): checked ? "[x]" : "[ ]"
                }
            return item.blocks.isEmpty ? marker : marker + " " + describe(item.blocks)
        }
        return "list(\(items.joined(separator: " | ")))"
    case .table(let table):
        let alignments = table.header.map { cell in
            switch cell.alignment {
            case .leading: "l"
            case .center: "c"
            case .trailing: "r"
            }
        }.joined()
        let rows = ([table.header] + table.rows.map(\.cells)).map { cells in
            cells.map { describe($0.text) }.joined(separator: "|")
        }
        return "table[\(alignments)](\(rows.joined(separator: " / ")))"
    case .thematicBreak:
        return "hr"
    }
}

/// Parses inline Markdown and describes the result.
func inline(_ source: String) -> String {
    describe(InlineParser.parse(source))
}

/// Parses a document and describes the result.
func blocks(_ source: String, isStreaming: Bool = false) -> String {
    describe(BlockParser.parse(source, isStreaming: isStreaming))
}

/// The highlighting tokens of `text`, across its chunks.
func highlightedTokens(of text: String, language: String) -> [SyntaxToken] {
    HighlightedCode.chunks(of: text, language: language).flatMap(\.tokens)
}

/// A small deterministic random number generator, so fuzz tests are repeatable.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// Seconds of processor time the calling thread spends in `body`.
///
/// Processor time rather than wall-clock time: a test machine is often busy (other test
/// processes, a build), and time spent waiting for a core says nothing about the code.
func processorSeconds(_ body: () -> Void) -> Double {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    body()
    return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
}

/// Runs `body` a few times and returns the processor time of the fastest run, in seconds.
func fastest(of runs: Int = 3, _ body: () -> Void) -> Double {
    (0..<runs).map { _ in processorSeconds(body) }.min() ?? 0
}
