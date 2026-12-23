import Foundation
import Testing

@testable import AppUI

/// Tokens written as text: plain tokens as they are, others as `[kind:text]` with `m` for
/// comment, `s` string, `n` number, `k` keyword, `p` property. A token ends with its line.
private func highlight(_ text: String, _ language: String) -> String {
    highlightedTokens(of: text, language: language).map { token in
        let letter =
            switch token.kind {
            case .plain: ""
            case .comment: "m"
            case .string: "s"
            case .number: "n"
            case .keyword: "k"
            case .property: "p"
            }
        return letter.isEmpty ? token.text : "[\(letter):\(token.text)]"
    }.joined()
}

@Suite(.hangBackstop) struct SyntaxHighlighterTests {
    @Test func swift() {
        let source = "let a = 1 // c\n/* b\nc */ var s = \"x\\\"y\" \"\"\"\nmulti\n\"\"\" nil"
        let expected =
            "[k:let] a = [n:1] [m:// c\n][m:/* b\n][m:c */] [k:var] s = [s:\"x\\\"y\"] [s:\"\"\"\n][s:multi\n][s:\"\"\"] [k:nil]"
        #expect(highlight(source, "swift") == expected)
    }

    @Test func python() {
        let source =
            "def f(x):  # c\n    return 'a' + \"\"\"doc\"\"\" + x1 + 0x1F + 1.5e3\nclass A: pass\nx = 'open\\\ny = 2"
        let expected =
            "[k:def] f(x):  [m:# c\n]    [k:return] [s:'a'] + [s:\"\"\"doc\"\"\"] + x1 + [n:0x1F] + [n:1.5e3\n][k:class] A: [k:pass\n]x = [s:'open\\\n]y = [n:2]"
        #expect(highlight(source, "python") == expected)
        #expect(highlight(source, "py") == expected)
    }

    @Test func javascriptAndTypeScript() {
        let source = "const s = `a\nb ${x}`; // t\nlet r: string = 'q'"
        let expected = "[k:const] s = [s:`a\n][s:b ${x}`]; [m:// t\n][k:let] r: [k:string] = [s:'q']"
        for language in ["javascript", "js", "typescript", "ts", "tsx"] {
            #expect(highlight(source, language) == expected)
        }
    }

    @Test func json() {
        let source = "{\"key\": \"value\", \"n\" : -1.5, \"b\": true, \"s\": \"a\\\"b\"}\n[\"x\", null, \"open"
        let expected =
            "{[p:\"key\"]: [s:\"value\"], [p:\"n\"] : -[n:1.5], [p:\"b\"]: [k:true], [p:\"s\"]: [s:\"a\\\"b\"]}\n[[s:\"x\"], [k:null], [s:\"open]"
        #expect(highlight(source, "json") == expected)
    }

    @Test func shell() {
        let source = "echo $# # count\na#b \"q\" 'r'\n#!/bin/sh"
        let expected = "[k:echo] $# [m:# count\n]a#b [s:\"q\"] [s:'r'\n][m:#!/bin/sh]"
        #expect(highlight(source, "bash") == expected)
        #expect(highlight(source, "sh") == expected)
    }

    @Test func cFamily() {
        let source = "#include <stdio.h>\nint main(void) { return 0; } /* c */"
        let expected = "#[k:include] <stdio.h>\n[k:int] main([k:void]) { [k:return] [n:0]; } [m:/* c */]"
        #expect(highlight(source, "c") == expected)
        #expect(highlight(source, "cpp") == expected)
        #expect(highlight("auto p = nullptr;", "c++") == "[k:auto] p = [k:nullptr];")
    }

    @Test func rust() {
        let source = "fn f<'a>(x: &'a str) -> u8 { b\"s\"; 1 }"
        #expect(highlight(source, "rust") == "[k:fn] f<'a>(x: &'a str) -> u8 { b[s:\"s\"]; [n:1] }")
    }

    @Test func go() {
        let source = "func main() { s := `raw\nline` }"
        #expect(highlight(source, "go") == "[k:func] main() { s := [s:`raw\n][s:line`] }")
    }

    @Test func java() {
        let source = "public class A { int x = 10; }"
        #expect(highlight(source, "java") == "[k:public] [k:class] A { [k:int] x = [n:10]; }")
    }

    @Test func htmlAndXML() {
        let source = "<!-- c -->\n<div class=\"a\" id='b'>text 'quoted' 123</div>\n<br/>\n<a\n  href=\"x\ny\" width=10>"
        let expected =
            "[m:<!-- c -->\n]<[k:div] [p:class]=[s:\"a\"] [p:id]=[s:'b']>text 'quoted' 123</[k:div]>\n<[k:br]/>\n<[k:a\n]  [p:href]=[s:\"x\n][s:y\"] [p:width]=[n:10]>"
        #expect(highlight(source, "html") == expected)
        #expect(highlight(source, "xml") == expected)
    }

    @Test func css() {
        let source = "a:hover { color: red; margin-top: 10px; } /* c */\n@media print"
        let expected = "a:hover { [p:color]: red; [p:margin-top]: [n:10px]; } [m:/* c */\n]@[k:media] print"
        #expect(highlight(source, "css") == expected)
    }

    @Test func sql() {
        let source = "SELECT id FROM t WHERE n = 'x' -- c\nselect 1"
        let expected = "[k:SELECT] id [k:FROM] t [k:WHERE] n = [s:'x'] [m:-- c\n][k:select] [n:1]"
        #expect(highlight(source, "sql") == expected)
    }

    @Test func yaml() {
        let source = "name: app # c\nlist:\n  - item-1: true\n  - \"q\": 'v'\nurl: http://a.b/#frag\ntime: 10:30"
        let expected =
            "[p:name]: app [m:# c\n][p:list]:\n  - [p:item-1]: [k:true\n]  - [p:\"q\"]: [s:'v'\n][p:url]: http://a.b/#frag\n[p:time]: [n:10]:[n:30]"
        #expect(highlight(source, "yaml") == expected)
        #expect(highlight(source, "yml") == expected)
    }

    @Test func lean() {
        let source = "theorem foo' (h : a ∧ b) : b := by\n  /- block\n  comment -/ exact h.2 -- done\n  ∀ x, \"str\""
        let expected =
            "[k:theorem] foo' (h : a ∧ b) : b := [k:by\n]  [m:/- block\n][m:  comment -/] [k:exact] h.[n:2] [m:-- done\n]  [k:∀] x, [s:\"str\"]"
        #expect(highlight(source, "lean") == expected)
        #expect(highlight(source, "lean4") == expected)
    }

    @Test func unknownLanguagesArePlainText() {
        let tokens = highlightedTokens(of: "let x = 1\n// c", language: "brainfuck")
        #expect(tokens == [SyntaxToken(kind: .plain, text: "let x = 1\n"), SyntaxToken(kind: .plain, text: "// c")])
        #expect(highlightedTokens(of: "x", language: "") == [SyntaxToken(kind: .plain, text: "x")])
    }

    @Test func emptyAndBlankInput() {
        #expect(highlightedTokens(of: "", language: "swift").isEmpty)
        #expect(highlight("\n\nlet", "swift") == "\n\n[k:let]")
        #expect(highlight("/*\n\n*/", "swift") == "[m:/*\n]\n[m:*/]")
    }

    @Test func aVeryLongIdentifierIsNotLookedUp() {
        let long = String(repeating: "a", count: SyntaxHighlighter.maximumKeywordLength + 1)
        #expect(highlight("let \(long)", "swift") == "[k:let] \(long)")
    }

    @Test func everyRequiredLanguageHasAGrammar() {
        let required = [
            "swift", "python", "javascript", "typescript", "json", "bash", "sh", "c", "c++", "cpp", "rust", "go",
            "java",
            "html", "xml", "css", "sql", "yaml", "lean",
        ]
        for language in required + SyntaxGrammar.knownLanguages {
            #expect(SyntaxGrammar.named(language) != nil, "\(language)")
        }
        #expect(SyntaxGrammar.named("klingon") == nil)
        #expect(SyntaxGrammar.named("") == nil)
        #expect(Set(SyntaxKind.allCases).count == 6)
    }

    /// The text of highlighted code: each chunk's tokens joined, chunks separated by the line
    /// ending the chunk boundary stands for.
    private func text(of chunks: [CodeChunk]) -> String {
        chunks.map { $0.tokens.map(\.text).joined() }.joined(separator: "\n")
    }

    /// Whatever the input, the tokens' texts concatenate back to it: highlighting never
    /// changes or drops a character.
    @Test func tokensAlwaysConcatenateToTheInput() {
        var generator = SeededGenerator(seed: 7)
        let alphabet = Array("ab1 \n\n\n\"'`\\/*#-<>!:={}$_.é∀")
        for language in SyntaxGrammar.knownLanguages + ["unknown"] {
            for _ in 0..<60 {
                let length = Int.random(in: 0...400, using: &generator)
                let source = String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
                let chunks = HighlightedCode.chunks(of: source, language: language)
                #expect(text(of: chunks) == source, "\(language): \(source.debugDescription)")
                #expect(!chunks.contains { chunk in chunk.tokens.contains { $0.text.isEmpty } })
            }
        }
        for language in SyntaxGrammar.knownLanguages {
            #expect(
                text(of: HighlightedCode.chunks(of: MarkdownFixtures.everything, language: language))
                    == MarkdownFixtures.everything
            )
        }
    }

    @Test func longCodeIsCutIntoChunksOfLines() {
        let size = CodeChunk.lineCount
        let lines = (1...(size * 2 + 5)).map { "let line\($0) = \($0)" }
        let chunks = HighlightedCode.chunks(of: lines.joined(separator: "\n"), language: "swift")
        #expect(chunks.map(\.id) == [0, 1, 2])
        #expect(chunks.map { $0.tokens.map(\.text).joined().split(separator: "\n").count } == [size, size, 5])
        #expect(text(of: chunks) == lines.joined(separator: "\n"))
        // A chunk's last token does not end with a line ending; the stacking provides it.
        #expect(chunks[0].tokens.last?.text.hasSuffix("\n") == false)

        // Exactly one chunk's worth, with and without a final line ending, and one line more.
        let exact = lines.prefix(size).joined(separator: "\n")
        #expect(HighlightedCode.chunks(of: exact, language: "swift").count == 1)
        #expect(HighlightedCode.chunks(of: exact + "\n", language: "swift").count == 1)
        #expect(HighlightedCode.chunks(of: exact + "\nx", language: "swift").count == 2)
        #expect(HighlightedCode.chunks(of: "", language: "swift").isEmpty)

        // A comment left open at the end of one chunk is still open in the next.
        let comment = "/*\n" + String(repeating: "x\n", count: size) + "*/ let a"
        let commented = HighlightedCode.chunks(of: comment, language: "swift")
        #expect(commented.count == 2)
        #expect(commented[1].tokens.map(\.kind) == [.comment, .comment, .plain, .keyword, .plain])
    }

    /// 100 KB of each construct that could make a tokenizer back up, on one line. A quadratic
    /// tokenizer would need minutes; the bound is generous for a debug build.
    @Test(arguments: [
        "\"", "'", "/*", "*/", "<", "<!--", "`", "\\", "#", "--", "a", "1", "\"\"\"", "/* \n", "<a b=\"\n",
    ])
    func hostileInputStaysLinear(unit: String) {
        let source = String(repeating: unit, count: 100_000 / unit.utf8.count)
        for language in ["swift", "python", "html", "lean"] {
            var highlighter = SyntaxHighlighter(language: language)
            let bytes = Array(source.utf8)
            let seconds = fastest(of: 1) { highlighter.consume(bytes[...], isTerminated: false) }
            #expect(seconds < 10)
            #expect(highlighter.consumedBytes == bytes.count + 1)
            #expect(!highlighter.tokens.isEmpty)
        }
    }

    // MARK: - Incremental highlighting

    @Test func aGrowingCodeBlockIsHighlightedOneLineAtATime() {
        let code = (1...200).map { "let value\($0) = \"\($0)\" /* open\nstill open */ // line \($0)" }.joined(
            separator: "\n"
        )
        let bytes = Array(code.utf8)
        var memo = ParseMemo()
        var step = 0
        var length = 0
        while length < bytes.count {
            length = min(length + 7, bytes.count)
            memo.beginPass()
            let prefix = Array(bytes[..<length])
            let chunks = memo.chunks(key: 0, language: "swift", code: prefix)
            if step % 50 == 0 || length == bytes.count {
                #expect(chunks == HighlightedCode.chunks(of: MarkdownBytes.string(prefix), language: "swift"))
            }
            step += 1
        }
        // Every finished line is tokenized once; the open last line once per step. Starting
        // over on each step instead would tokenize about a hundred times more.
        let longestLine = 60
        #expect(memo.highlightedBytes <= bytes.count + step * longestLine)
        #expect(memo.highlightedBytes >= bytes.count)
        #expect(memo.inlineParses == 0)
    }

    @Test func theMemoStartsOverWhenTheCodeOrLanguageChanges() {
        var memo = ParseMemo()
        memo.beginPass()
        let first = memo.chunks(key: 0, language: "swift", code: Array("let a = 1\nlet b".utf8))
        #expect(first == HighlightedCode.chunks(of: "let a = 1\nlet b", language: "swift"))
        let afterFirst = memo.highlightedBytes

        // Same key, different text: not a continuation.
        memo.beginPass()
        let changed = memo.chunks(key: 0, language: "swift", code: Array("var a = 1\nlet b\nlet c".utf8))
        #expect(changed == HighlightedCode.chunks(of: "var a = 1\nlet b\nlet c", language: "swift"))
        #expect(memo.highlightedBytes - afterFirst == "var a = 1\nlet b\nlet c".utf8.count + 1)

        // Same text, different language.
        memo.beginPass()
        let python = memo.chunks(key: 0, language: "python", code: Array("var a = 1\nlet b\nlet c".utf8))
        #expect(python == HighlightedCode.chunks(of: "var a = 1\nlet b\nlet c", language: "python"))

        // Shorter than what was remembered.
        memo.beginPass()
        let shorter = memo.chunks(key: 0, language: "python", code: Array("var a".utf8))
        #expect(shorter == HighlightedCode.chunks(of: "var a", language: "python"))

        // A key the previous pass did not use is gone.
        memo.beginPass()
        memo.beginPass()
        let before = memo.highlightedBytes
        _ = memo.chunks(key: 0, language: "python", code: Array("var a\nb".utf8))
        #expect(memo.highlightedBytes - before == "var a\nb".utf8.count + 1)
    }

    @Test func theMemoReusesUnchangedInlineText() {
        var memo = ParseMemo()
        memo.beginPass()
        let first = memo.inlineText(key: 4, bytes: Array("some *text*".utf8))
        #expect(describe(first) == "some [i:text]")
        #expect(memo.inlineParses == 1)

        memo.beginPass()
        #expect(memo.inlineText(key: 4, bytes: Array("some *text*".utf8)) == first)
        #expect(memo.inlineParses == 1)

        memo.beginPass()
        #expect(describe(memo.inlineText(key: 4, bytes: Array("some *text* more".utf8))) == "some [i:text] more")
        #expect(describe(memo.inlineText(key: 9, bytes: Array("some *text* more".utf8))) == "some [i:text] more")
        #expect(memo.inlineParses == 3)

        // Same length, different bytes.
        memo.beginPass()
        #expect(describe(memo.inlineText(key: 4, bytes: Array("some *text* less".utf8))) == "some [i:text] less")
        #expect(memo.inlineParses == 4)

        memo.removeAll()
        memo.beginPass()
        _ = memo.inlineText(key: 4, bytes: Array("some *text* less".utf8))
        #expect(memo.inlineParses == 5)
    }
}
