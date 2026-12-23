import Foundation
import Testing

@testable import AppUI

/// Properties that must hold for any input: the parser never crashes and never loses text.
@Suite(.hangBackstop) struct MarkdownPropertyTests {
    /// Every `InlineText` in a document, in reading order.
    private func inlineTexts(in blocks: [MarkdownBlock]) -> [InlineText] {
        blocks.flatMap { block -> [InlineText] in
            switch block.kind {
            case .paragraph(let text), .heading(_, let text): [text]
            case .quote(let blocks): inlineTexts(in: blocks)
            case .list(let list): list.items.flatMap { inlineTexts(in: $0.blocks) }
            case .table(let table): (table.header + table.rows.flatMap(\.cells)).map(\.text)
            case .code, .thematicBreak: []
            }
        }
    }

    /// Random text over letters and every syntax character except `(`, so no link can hide
    /// text in a destination, and with no fence carrying an info string. Every letter must
    /// then come out in the rendered text, in order, in both modes and when streamed.
    @Test(arguments: 0..<6)
    func everyLetterOfTheSourceIsRendered(seed: UInt64) {
        let alphabet = Array("qz qz  **__~~``[]!<>&$\\#-+>|:.)1 \t")
        let fences = ["```", "~~~", "````", "  ```", "> ```", "- ```"]
        var generator = SeededGenerator(seed: seed)
        for _ in 0..<120 {
            var lines: [String] = []
            for _ in 0..<Int.random(in: 1...12, using: &generator) {
                if Int.random(in: 0..<6, using: &generator) == 0 {
                    lines.append(fences.randomElement(using: &generator)!)
                    continue
                }
                let length = Int.random(in: 0...24, using: &generator)
                let line = String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
                // A random line must not turn into a fence with an info string.
                lines.append(line.contains("```") || line.contains("~~~") ? "q" : line)
            }
            let source = lines.joined(separator: "\n")
            let letters = source.filter(\.isLetter)

            #expect(MarkdownPlainText.string(from: source).filter(\.isLetter) == letters, "\(source.debugDescription)")
            let streaming = BlockParser.parse(source, isStreaming: true)
            #expect(
                MarkdownPlainText.string(from: streaming).filter(\.isLetter) == letters,
                "\(source.debugDescription)"
            )
        }
    }

    /// Random text over everything, links included. A link's destination is not shown, so
    /// here the letters must be found in the text or in a link destination.
    @Test(arguments: 50..<54)
    func textWithLinksIsRenderedOrKeptAsADestination(seed: UInt64) {
        let alphabet = Array("ab ab **_`[]()!<>\"' :/\\\n")
        var generator = SeededGenerator(seed: seed)
        for _ in 0..<200 {
            let length = Int.random(in: 0...40, using: &generator)
            let source = String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
            let texts = inlineTexts(in: BlockParser.parse(source))
            let shown = texts.map(\.plainText).joined()
            let destinations = texts.flatMap(\.runs).compactMap(\.link).joined()
            // Titles are dropped and an image inside a link loses its own destination, so
            // this is a bound, not an equality: at least the text outside link tails shows.
            let outsideTails = source.split(separator: "(", omittingEmptySubsequences: false)[0]
            #expect((shown + destinations).filter(\.isLetter).count >= outsideTails.filter(\.isLetter).count)
        }
    }

    @Test(arguments: [
        "\u{0}\u{1}\u{7F}", "\r", "\r\r\n\r", "a\rb", "\u{2028}line\u{2029}", "👩‍👩‍👧‍👦 **👍🏽** `🇯🇵`",
        "e\u{301}\u{301}*e\u{301}*",
        "**مرحبا** _עברית_", "\u{FEFF}# bom", "\t\t\t", "    ", "\\", "`", "*", "_", "~", "[", "]", "!", "<", ">", "&",
        "$", "#",
        "|", "-", "+", "1.", ">", "\n", "```", "~~~", "$$", "\\[", "![", "](", "](x", "[](", "[]()", "![]()", "<>",
        "<<>>",
        "&&&", "****", "____", "~~~~", "||||", "| |\n|-|", "|\n|", "- - - -", "> > > >", "1. 1. 1. 1.", "- [ ] - [x]",
        "#######", "# # # #", "$$$$", "\\(\\)\\[\\]", "a\n\n\n\n\nb", "- \n- \n- ", ">\n>\n>", "```\n```\n```\n```",
    ])
    func oddInputIsHandled(source: String) {
        for isStreaming in [false, true] {
            let parsed = BlockParser.parse(source, isStreaming: isStreaming)
            _ = MarkdownPlainText.string(from: parsed)
            let document = MarkdownDocument()
            var text = ""
            for character in source {
                text.append(character)
                document.update(text, isStreaming: true)
            }
            #expect(document.update(source, isStreaming: isStreaming) == parsed)
        }
    }

    @Test func aStringThatIsNotContiguousUTF8IsHandled() {
        // A string bridged from NSString is stored as UTF-16.
        let bridged = NSString(string: "# Tïtle\n\n- ünïcode *ïtem*") as String
        #expect(blocks(bridged) == "h1(Tïtle) list(- p(ünïcode [i:ïtem]))")
        #expect(describe(MarkdownDocument().update(bridged, isStreaming: true)) == blocks(bridged))
    }
}
