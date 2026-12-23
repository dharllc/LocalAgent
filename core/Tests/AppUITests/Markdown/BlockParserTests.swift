import Foundation
import Testing

@testable import AppUI

/// Block parsing. Expected values use the notation described in `MarkdownTestSupport.swift`.
@Suite(.hangBackstop) struct BlockParserTests {
    @Test(arguments: [
        ("", ""),
        ("\n\n  \n", ""),
        ("one", "p(one)"),
        ("one\ntwo", "p(one\ntwo)"),
        ("one  \ntwo\\\nthree", "p(one\ntwo\nthree)"),
        ("  one\n    two  ", "p(one\ntwo)"),
        ("one\n\ntwo\n\n\nthree", "p(one) p(two) p(three)"),
        ("one\r\ntwo\r\n\r\nthree\r\n", "p(one\ntwo) p(three)"),
        ("a **b**\n*c*", "p(a [b:b]\n[i:c])"),
    ])
    func paragraphs(source: String, expected: String) {
        #expect(blocks(source) == expected)
    }

    @Test(arguments: [
        ("# One", "h1(One)"),
        ("###### Six", "h6(Six)"),
        ("####### Seven", "p(####### Seven)"),
        ("#hashtag", "p(#hashtag)"),
        ("#", "h1()"),
        ("## Title ##", "h2(Title)"),
        ("## C#", "h2(C#)"),
        ("# ##", "h1()"),
        ("  ## *Indented*  ", "h2([i:Indented])"),
        ("text\n# Heading\nmore", "p(text) h1(Heading) p(more)"),
        ("#\tTabbed", "h1(Tabbed)"),
    ])
    func headings(source: String, expected: String) {
        #expect(blocks(source) == expected)
    }

    @Test(arguments: [
        ("---", "hr"),
        ("***", "hr"),
        ("___", "hr"),
        ("- - -", "hr"),
        ("  * * * *  ", "hr"),
        ("--", "p(--)"),
        ("---x", "p(---x)"),
        ("text\n---\nmore", "p(text) hr p(more)"),
    ])
    func thematicBreaks(source: String, expected: String) {
        #expect(blocks(source) == expected)
    }

    @Test(arguments: [
        ("```swift\nlet a = 1\n```", "code:swift(let a = 1)"),
        ("```\nplain\n```", "code:(plain)"),
        ("~~~python\nx\n~~~", "code:python(x)"),
        ("``` Swift title=\"x\"\na\n```", "code:swift(a)"),
        ("```\n\n  indented\n\n```", "code:(\n  indented\n)"),
        ("```\n# not a heading\n- not a list\n```", "code:(# not a heading\n- not a list)"),
        // An unterminated fence is still a code block.
        ("```js\nlet a", "code:js(let a)"),
        ("```", "code:()"),
        // A longer fence holds shorter ones, and the closing fence must be as long.
        ("````md\n```\ninner\n```\n````", "code:md(```\ninner\n```)"),
        ("```\na\n``\n```", "code:(a\n``)"),
        ("```\na\n~~~\n```", "code:(a\n~~~)"),
        ("```\na\n``` not a close\n```", "code:(a\n``` not a close)"),
        ("```\na\n```  \nafter", "code:(a) p(after)"),
        // The fence's own indentation is removed from the code.
        ("  ```\n  a\n    b\n c\n  ```", "code:(a\n  b\nc)"),
        ("text\n```\ncode\n```\nmore", "p(text) code:(code) p(more)"),
        // Not fences.
        ("``\nx", "p(``\nx)"),
        ("```a`b```", "p([c:a`b])"),
    ])
    func fencedCode(source: String, expected: String) {
        #expect(blocks(source) == expected)
    }

    @Test(arguments: [
        ("> quote", "quote(p(quote))"),
        (">no space\n>   more", "quote(p(no space\nmore))"),
        ("> a\n>\n> b", "quote(p(a) p(b))"),
        ("> a\n\n> b", "quote(p(a)) quote(p(b))"),
        ("> # Title\n> - item\n> ```\n> code\n> ```", "quote(h1(Title) list(- p(item)) code:(code))"),
        ("> a\n> > b\n> > > c", "quote(p(a) quote(p(b) quote(p(c))))"),
        ("> a\nnot quoted", "quote(p(a)) p(not quoted)"),
        ("text\n> quote", "p(text) quote(p(quote))"),
        (">", "quote()"),
    ])
    func blockQuotes(source: String, expected: String) {
        #expect(blocks(source) == expected)
    }

    @Test(arguments: [
        ("- a\n- b", "list(- p(a) | - p(b))"),
        ("* a\n+ b", "list(- p(a) | - p(b))"),
        ("1. a\n2. b", "list(1. p(a) | 2. p(b))"),
        ("3) a\n3) b\n3) c", "list(3. p(a) | 4. p(b) | 5. p(c))"),
        ("- a\n\n- b\n\n\n- c", "list(- p(a) | - p(b) | - p(c))"),
        ("- a\n1. b", "list(- p(a)) list(1. p(b))"),
        ("- a\n  continued\n- b", "list(- p(a\ncontinued) | - p(b))"),
        ("- a\n\n  second paragraph\n- b", "list(- p(a) p(second paragraph) | - p(b))"),
        ("- a\n  - b\n    - c\n  - d\n- e", "list(- p(a) list(- p(b) list(- p(c)) | - p(d)) | - p(e))"),
        // Under-indented nesting, as models write it.
        ("1. a\n  - b\n  - c\n2. d", "list(1. p(a) list(- p(b) | - p(c)) | 2. p(d))"),
        ("1. a\n   ```py\n   x = 1\n\n   y = 2\n   ```\n2. b", "list(1. p(a) code:py(x = 1\n\ny = 2) | 2. p(b))"),
        ("- a\n\tb", "list(- p(a\nb))"),
        ("-\n  a", "list(- p(a))"),
        ("- ", "list(-)"),
        ("-   a\n    b", "list(- p(a\nb))"),
        ("    - indented list\n    - b", "list(- p(indented list) | - p(b))"),
        ("- a\nnot in the list", "list(- p(a)) p(not in the list)"),
        ("- a\n\nnot in the list", "list(- p(a)) p(not in the list)"),
        ("- # h\n- > q\n- ***", "list(- h1(h) | - quote(p(q)) | - hr)"),
        ("- a\n- ---\n- b", "list(- p(a)) hr list(- p(b))"),
        // Task lists.
        (
            "- [ ] todo\n- [x] done\n- [X] DONE\n1. [x] numbered",
            "list([ ] p(todo) | [x] p(done) | [x] p(DONE)) list([x] p(numbered))"
        ),
        ("- [ ]\n- [x]", "list([ ] | [x])"),
        ("- [y] no\n- [x]no\n- [x", "list(- p([y] no) | - p([x]no) | - p([x))"),
        // Not lists.
        ("-a\n1.5 liters\n*emphasis*\n1234567890. x\n2024", "p(-a\n1.5 liters\n[i:emphasis]\n1234567890. x\n2024)"),
        // Only a bullet or a list starting at 1 may interrupt a paragraph.
        ("text\n- a", "p(text) list(- p(a))"),
        ("text\n1. a", "p(text) list(1. p(a))"),
        ("in the year\n2024. That was\n-", "p(in the year\n2024. That was\n-)"),
        ("2024. starts a list", "list(2024. p(starts a list))"),
    ])
    func lists(source: String, expected: String) {
        #expect(blocks(source) == expected)
    }

    @Test(arguments: [
        ("| a | b |\n|---|---|\n| 1 | 2 |", "table[ll](a|b / 1|2)"),
        ("a | b\n--- | ---\n1 | 2", "table[ll](a|b / 1|2)"),
        ("| l | c | r |\n|:--|:-:|--:|\n| 1 | 2 | 3 |", "table[lcr](l|c|r / 1|2|3)"),
        ("| **a** | `b` |\n|-|-|\n| [l](u) | *i* |", "table[ll]([b:a]|[c:b] / [@u:l]|[i:i])"),
        ("| a | b |\n|---|---|", "table[ll](a|b)"),
        // Short rows are padded; extra cells stay in the last column.
        ("| a | b |\n|---|---|\n| 1 |\n| 1 | 2 | 3 | 4 |\n||", "table[ll](a|b / 1| / 1|2 | 3 | 4 / |)"),
        ("| a \\| b | c |\n|---|---|\n| `x \\| y` | z\\|", "table[ll](a | b|c / [c:x \\| y]|z|)"),
        ("| a |\n|---|\n| 1 |", "table[l](a / 1)"),
        ("text\n| a | b |\n|---|---|\n| 1 | 2 |\nafter", "p(text) table[ll](a|b / 1|2) p(after)"),
        ("| a | b |\n|---|---|\n| 1 | 2 |\n\n| not | a table |", "table[ll](a|b / 1|2) p(| not | a table |)"),
        ("- | a | b |\n  |---|---|\n  | 1 | 2 |", "list(- table[ll](a|b / 1|2))"),
        // Not tables.
        ("| a | b |\n| 1 | 2 |", "p(| a | b |\n| 1 | 2 |)"),
        ("| a | b |\n|---|", "p(| a | b |\n|---|)"),
        ("| a | b |\n|:|-|", "p(| a | b |\n|:|-|)"),
        ("| a | b |\n|-x-|---|", "p(| a | b |\n|-x-|---|)"),
        ("a|\n---", "p(a|) hr"),
        ("a | b", "p(a | b)"),
    ])
    func tables(source: String, expected: String) {
        #expect(blocks(source) == expected)
    }

    @Test(arguments: [
        ("$$\nx = a\n+ b\n$$", "p($$\nx = a\n+ b\n$$)"),
        ("\\[\nx_1 * y_2 * z\n- 3\n\\]\nafter *x*", "p(\\[\nx_1 * y_2 * z\n- 3\n\\]) p(after [i:x])"),
        ("$$ x*y*z $$", "p($$ x*y*z $$)"),
        ("text\n\\[ a_b_ \\]", "p(text) p(\\[ a_b_ \\])"),
        // Unclosed display math ends at the blank line.
        ("$$\n- a\n\n- b", "p($$\n- a) list(- p(b))"),
        ("$$", "p($$)"),
        ("- \\[\n  # x\n  \\]", "list(- p(\\[\n# x\n\\]))"),
    ])
    func displayMathIsShownAsWritten(source: String, expected: String) {
        #expect(blocks(source) == expected)
    }

    @Test func rawHTMLIsShownAsText() {
        let source = "<div align=\"center\">\n<img src=\"https://x.y/z.png\">\n</div>\n\n<script>alert(1)</script>"
        let expected = "p(<div align=\"center\">\n<img src=\"https://x.y/z.png\">\n</div>) p(<script>alert(1)</script>)"
        #expect(blocks(source) == expected)
    }

    // MARK: - While streaming

    @Test(arguments: [
        // A row starting with a pipe at the end of the text is a table from its first character.
        ("|", "table[l]()"),
        ("| a | b", "table[ll](a|b)"),
        ("| a | b |\n", "table[ll](a|b)"),
        ("text\n| a | b |", "p(text) table[ll](a|b)"),
        // It stays a table while the delimiter row arrives.
        ("| a | b |\n|", "table[ll](a|b)"),
        ("| a | b |\n|--", "table[ll](a|b)"),
        ("| a | b |\n|---|:-", "table[ll](a|b)"),
        ("| a | b |\n|---|--:|", "table[lr](a|b)"),
        ("| a | b |\n|---|---|\n| 1", "table[ll](a|b / 1|)"),
        ("- | a | b |\n  |--", "list(- table[ll](a|b))"),
        ("> | a | b", "quote(table[ll](a|b))"),
        // It stops being one as soon as the next line cannot be a delimiter row.
        ("| a | b |\nx", "p(| a | b |\nx)"),
        ("| a | b |\n| 1 | 2", "p(| a | b |\n| 1 | 2)"),
        ("| a | b |\n| 1 | 2 |\n|--", "p(| a | b |\n| 1 | 2 |\n|--)"),
        ("| a | b |\n|---|---|---|", "p(| a | b |\n|---|---|---|)"),
        ("| a | b |\n|--\n", "p(| a | b |\n|--)"),
        ("| a | b |\n|--\nmore", "p(| a | b |\n|--\nmore)"),
        ("a | b", "p(a | b)"),
        ("| a | b\n\nmore", "p(| a | b) p(more)"),
        ("- | a | b\n\nmore", "list(- p(| a | b)) p(more)"),
        // A closing fence that is still arriving is not shown as code.
        ("```\ncode\n`", "code:(code)"),
        ("```\ncode\n``", "code:(code)"),
        ("~~~~\ncode\n~~~", "code:(code)"),
        ("```\ncode\n``\n", "code:(code\n``)"),
        ("```\ncode\n``x", "code:(code\n``x)"),
        ("```\ncode\n~~", "code:(code\n~~)"),
    ])
    func streaming(source: String, expected: String) {
        #expect(blocks(source, isStreaming: true) == expected)
    }

    @Test(arguments: ["|", "| a | b", "| a | b |\n|--", "```\ncode\n``"])
    func nothingIsSpeculativeOnceStreamingEnds(source: String) {
        let finished = blocks(source)
        #expect(finished != blocks(source, isStreaming: true))
        #expect(!finished.contains("table"))
    }

    // MARK: - Structure

    @Test func blockIdentifiersArePositions() {
        var parser = BlockParser(bytes: Array("# a\n\nb\n\n- c\n- d\n\n| e |\n|---|\n| f |\n| g |".utf8))
        let parsed = parser.parseDocument(firstID: 10)
        #expect(parsed.blocks.map(\.id) == [10, 11, 12, 13])
        #expect(parsed.offsets == [0, 5, 8, 17])
        guard case .list(let list) = parsed.blocks[2].kind, case .table(let table) = parsed.blocks[3].kind else {
            Issue.record("expected a list and a table")
            return
        }
        #expect(list.items.map(\.id) == [0, 1])
        #expect(list.items[0].blocks.map(\.id) == [0])
        #expect(table.header.map(\.id) == [0])
        #expect(table.rows.map(\.id) == [0, 1])
        #expect(parsed.blocks[2].isList)
        #expect(!parsed.blocks[3].isList)
    }

    @Test func parserReportsOpenFencesAndTrailingBlankLines() {
        var open = BlockParser(bytes: Array("```\ncode\n\n".utf8))
        _ = open.parseDocument()
        #expect(open.unclosedFences == 1)
        #expect(open.endsWithBlankLine)

        var closed = BlockParser(bytes: Array("> ```\n> code\n\n```\ncode\n```".utf8))
        _ = closed.parseDocument()
        #expect(closed.unclosedFences == 1)
        #expect(!closed.endsWithBlankLine)
        _ = closed.parseDocument()
        #expect(closed.unclosedFences == 1)

        #expect(!BlockParser(bytes: []).endsWithBlankLine)
    }

    @Test func deepNestingIsBoundedAndKeepsItsText() {
        let depth = 5_000
        let quotes = String(repeating: ">", count: depth) + " deep"
        let parsedQuotes = BlockParser.parse(quotes)
        #expect(MarkdownPlainText.string(from: parsedQuotes).hasSuffix("> deep"))
        var nesting = 0
        var current = parsedQuotes
        while case .quote(let inner) = current.first?.kind {
            nesting += 1
            current = inner
        }
        #expect(nesting == BlockParser.maximumDepth)

        let lists = (0..<200).map { String(repeating: " ", count: $0 * 2) + "- item \($0)" }.joined(separator: "\n")
        let text = MarkdownPlainText.string(from: lists)
        #expect(text.contains("item 0") && text.contains("item 199"))
    }

    @Test func hugeInputStaysLinear() {
        let lines = 20_000
        for unit in ["- a\n", "> a\n", "| a | b |\n", "a\n", "```\n", "$$\n", "1. a\n   b\n", "| a |\n|---|\n", "\n"] {
            let source = String(repeating: unit, count: lines)
            var count = 0
            let seconds = fastest(of: 1) { count = BlockParser.parse(source).count }
            #expect(seconds < 10)
            #expect(count > 0 || unit == "\n")
        }
    }
}
