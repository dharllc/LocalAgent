import Foundation
import Testing

@testable import AppUI

/// Inline parsing. Expected values use the notation described in `MarkdownTestSupport.swift`.
@Suite(.hangBackstop) struct InlineParserTests {
    @Test(arguments: [
        ("", ""),
        ("plain text", "plain text"),
        ("*a*", "[i:a]"),
        ("_a_", "[i:a]"),
        ("**a**", "[b:a]"),
        ("__a__", "[b:a]"),
        ("***a***", "[ib:a]"),
        ("**bold *nested* text**", "[b:bold ][ib:nested][b: text]"),
        ("**bold**text", "[b:bold]text"),
        ("a*b*c", "a[i:b]c"),
        ("\"*a*\"", "\"[i:a]\""),
        ("*(a)*", "[i:(a)]"),
        ("**你好**，世界 🎉", "[b:你好]，世界 🎉"),
        // Not emphasis.
        ("snake_case_name", "snake_case_name"),
        ("_a_b", "_a_b"),
        ("2 * 3 * 4", "2 * 3 * 4"),
        ("a ** b", "a ** b"),
        ("**unclosed", "**unclosed"),
        ("*a", "*a"),
        ("a*", "a*"),
        // The rule of three keeps `**` from closing a single `*`.
        ("*foo**bar*", "[i:foo**bar]"),
        ("**a*b", "**a*b"),
        ("*a **b** c*", "[i:a ][ib:b][i: c]"),
        ("*a _b_ c* _d_", "[i:a b c] [i:d]"),
        ("*a _b* c_", "[i:a _b] c_"),
    ])
    func emphasis(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    @Test(arguments: [
        ("~~gone~~", "[s:gone]"),
        ("**~~both~~**", "[bs:both]"),
        ("~5 minutes~", "~5 minutes~"),
        ("~~~x~~~", "~~~x~~~"),
        ("~~unclosed", "~~unclosed"),
    ])
    func strikethrough(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    @Test(arguments: [
        ("`code`", "[c:code]"),
        ("a `b` c", "a [c:b] c"),
        ("`` a`b ``", "[c:a`b]"),
        ("` `", "[c: ]"),
        ("`  `", "[c:  ]"),
        ("`a\nb`", "[c:a b]"),
        ("`*a*`", "[c:*a*]"),
        ("**`a`**", "[bc:a]"),
        ("`unclosed", "`unclosed"),
        // No closer of the right length: every run stays text, and later runs still pair up.
        ("`a``b```c", "`a``b```c"),
        ("```x `a` ``b``", "```x [c:a] [c:b]"),
        ("``a `b", "``a `b"),
    ])
    func codeSpans(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    @Test func aVeryLongBacktickRunIsText() {
        let ticks = String(repeating: "`", count: InlineParser.maximumBacktickRun + 1)
        #expect(inline(ticks + "a" + ticks) == ticks + "a" + ticks)
    }

    @Test(arguments: [
        ("[text](https://a.b)", "[@https://a.b:text]"),
        ("see [text](https://a.b) now", "see [@https://a.b:text] now"),
        ("[t](https://a.b \"title\")", "[@https://a.b:t]"),
        ("[t](https://a.b 'title' )", "[@https://a.b:t]"),
        ("[t]( https://a.b )", "[@https://a.b:t]"),
        ("[t](https://a.b\n\"title (with parentheses)\")", "[@https://a.b:t]"),
        ("[t]()", "[@:t]"),
        ("[w](https://en.wikipedia.org/wiki/A_(b))", "[@https://en.wikipedia.org/wiki/A_(b):w]"),
        ("[t](<https://a.b>)", "[@https://a.b:t]"),
        ("[a](b\\)c)", "[@b\\)c:a]"),
        ("[](https://a.b)", "[@https://a.b:https://a.b]"),
        ("[**b** t](u)", "[b@u:b][@u: t]"),
        ("**[t](u)**", "[b@u:t]"),
        ("[`c`](u)", "[c@u:c]"),
        // Not links.
        ("[text]", "[text]"),
        ("[text] (u)", "[text] (u)"),
        ("[a](b c)", "[a](b c)"),
        ("[a](b", "[a](b"),
        ("[a](b \"c)", "[a](b \"c)"),
        ("[a](b \")", "[a](b \")"),
        ("[a](b \"c\" d)", "[a](b \"c\" d)"),
        ("[a]([b](x y))", "[a]([b](x y))"),
        ("[a](u \"t :)\")", "[a](u \"t :)\")"),
        ("]", "]"),
        ("a ] b [ c", "a ] b [ c"),
        // Links do not nest: the inner one wins and the outer brackets are text.
        ("[a [b](u) c](v)", "[a [@u:b] c](v)"),
        // Emphasis cannot cross a link boundary.
        ("*a [b*](u)", "*a [@u:b*]"),
        ("[*a*](u) *b*", "[i@u:a] [i:b]"),
    ])
    func links(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    @Test func aVeryLongDestinationIsStillALink() {
        let destination = "https://a.b/" + String(repeating: "x", count: 50_000)
        #expect(InlineParser.parse("[a](\(destination))") == [InlineRun(text: "a", link: destination)])
    }

    @Test(arguments: [
        ("![alt](https://x.y/z.png)", "[@https://x.y/z.png:alt]"),
        ("![](https://x.y/z.png)", "[@https://x.y/z.png:https://x.y/z.png]"),
        ("![alt *text*](https://x.y/z.png \"t\")", "[@https://x.y/z.png:alt ][i@https://x.y/z.png:text]"),
        // A linked image: the link is what a click would follow.
        ("[![alt](https://x.y/z.png)](https://a.b)", "[@https://a.b:alt]"),
        ("![a ![b](u) c](v)", "[@v:a b c]"),
        ("!not an image", "!not an image"),
        ("wow!", "wow!"),
        ("![unclosed", "![unclosed"),
    ])
    func imagesBecomeLinks(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    @Test(arguments: [
        ("<https://a.b/c>", "[@https://a.b/c:https://a.b/c]"),
        ("<mailto:x@y.z>", "[@mailto:x@y.z:mailto:x@y.z]"),
        ("see https://a.b/c.", "see [@https://a.b/c:https://a.b/c]."),
        ("(https://a.b/c)", "([@https://a.b/c:https://a.b/c])"),
        (
            "https://en.wikipedia.org/wiki/A_(b)",
            "[@https://en.wikipedia.org/wiki/A_(b):https://en.wikipedia.org/wiki/A_(b)]"
        ),
        ("http://a.b, then", "[@http://a.b:http://a.b], then"),
        ("**https://a.b**", "[b@https://a.b:https://a.b]"),
        ("[https://a.b](https://c.d)", "[@https://c.d:https://a.b]"),
        ("https://a.b`c`", "[@https://a.b:https://a.b][c:c]"),
        // Not links.
        ("xhttps://a.b", "xhttps://a.b"),
        ("http://", "http://"),
        ("http://?", "http://?"),
        ("hello there", "hello there"),
        ("<std::string>", "<std::string>"),
        ("<x:>", "<x:>"),
        ("<https://a b>", "<https://a b>"),
    ])
    func autolinks(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    @Test(arguments: [
        ("a<br>b", "a\nb"),
        ("a<br/>b", "a\nb"),
        ("a<BR />b", "a\nb"),
        ("<div class=\"a*b*\">x</div>", "<div class=\"a*b*\">x</div>"),
        ("<!-- *c* -->", "<!-- *c* -->"),
        ("<?xml *v*?>", "<?xml *v*?>"),
        ("a < b > c", "a < b > c"),
        ("1 <2> *3*", "1 <2> [i:3]"),
        ("<>", "<>"),
        ("<a", "<a"),
        ("a << b", "a << b"),
    ])
    func htmlIsShownAsText(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    @Test(arguments: [
        ("\\*not\\*", "*not*"),
        ("a\\\\b", "a\\b"),
        ("\\a", "\\a"),
        ("end\\", "end\\"),
        ("line\\\nnext", "line\nnext"),
        ("a\nb", "a\nb"),
        ("\\`a\\`", "`a`"),
    ])
    func escapes(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    @Test func entities() {
        let source = "a &amp; b &lt;c&gt; &quot;d&quot; &#39;e&apos; f&nbsp;g &unknown; &"
        #expect(inline(source) == "a & b <c> \"d\" 'e' f\u{00A0}g &unknown; &")
    }

    @Test(arguments: [
        ("\\(a*b*c\\)", "\\(a*b*c\\)"),
        ("so \\[x_1_ + y_2_\\] holds", "so \\[x_1_ + y_2_\\] holds"),
        ("\\(open *a*", "\\(open [i:a]"),
        ("\\(a \\(b *c*", "\\(a \\(b [i:c]"),
        ("\\[a \\[b *c*", "\\[a \\[b [i:c]"),
        ("a\\) b\\]", "a\\) b\\]"),
        ("$a*b*c$", "$a*b*c$"),
        ("$x$ and $y_1*z*$", "$x$ and $y_1*z*$"),
        ("$a\\$*b*$", "$a\\$*b*$"),
        ("$$a*b*$$", "$$a*b*$$"),
        ("$$ open *a*", "$$ open [i:a]"),
        ("$$a$$ $$ *b*", "$$a$$ $$ [i:b]"),
        // Prices are not math.
        ("$5 and *more* $10", "$5 and [i:more] $10"),
        ("between $5-$10 *each*", "between $5-$10 [i:each]"),
        ("$a $b $c *d*", "$a $b $c [i:d]"),
        ("cost: $ 5 *x*", "cost: $ 5 [i:x]"),
        ("$a\n*b*$", "$a\n[i:b]$"),
        ("ends with $", "ends with $"),
    ])
    func mathPassesThroughUntouched(source: String, expected: String) {
        #expect(inline(source) == expected)
    }

    // MARK: - Inline text

    @Test func inlineTextCarriesStylesAndLinks() {
        let text = InlineText(runs: InlineParser.parse("a *i* **b** ~~s~~ `c` [l](https://a.b)"))
        #expect(text.plainText == "a i b s c l")
        #expect(text.runs.filter { !$0.traits.isEmpty }.map(\.traits) == [.emphasis, .strong, .strikethrough, .code])
        #expect(text.runs.compactMap(\.link) == ["https://a.b"])
    }

    @Test(arguments: [
        ("https://a.b/c", true),
        ("http://a.b", true),
        ("HTTPS://A.B", true),
        ("mailto:x@y.z", true),
        ("file:///Applications/Calculator.app", false),
        ("javascript:alert(1)", false),
        ("x-apple.systempreferences:com.apple.preference", false),
        ("./relative.md", false),
        ("#anchor", false),
        ("", false),
    ])
    func onlyWebAndMailLinksAreClickable(destination: String, isClickable: Bool) {
        #expect((InlineText.clickableURL(destination) != nil) == isClickable)
    }

    @Test func inlineTextEqualityAndLiterals() {
        #expect(InlineText(literal: "").runs.isEmpty)
        #expect(InlineText(literal: "*a*").runs == [InlineRun(text: "*a*")])
        #expect(InlineText(literal: "a") == InlineText(runs: [InlineRun(text: "a")]))
        #expect(InlineText(literal: "a") != InlineText(literal: "b"))
    }

    // MARK: - Hostile input

    /// Each of these makes a naive parser quadratic. 50,000 repetitions would take minutes if
    /// any scan restarted from every opener; the bound is generous for a debug build.
    @Test(arguments: [
        "*a ", "_a ", "**a* ", "*a **b ", "~~a ", "a* ", "_", "*", "`", "`a``b ", "[", "[a](", "[a](b \"", "![", "]",
        "\\(", "\\[", "$a ", "$$", "<a ", "<", "&", "http://", "h", "\\", "[a](b) ", "*[a](b)* ", "![a](b",
    ])
    func repeatedOpenersStayLinear(unit: String) {
        let source = String(repeating: unit, count: 50_000)
        var runs: [InlineRun] = []
        let seconds = fastest(of: 1) { runs = InlineParser.parse(source) }
        #expect(seconds < 10)
        #expect(!runs.isEmpty)
    }

    @Test func deeplyNestedImagesAndEmphasisStayLinear() {
        let depth = 20_000
        let nestedImages = String(repeating: "![", count: depth) + "*a*" + String(repeating: "](u)", count: depth)
        let nestedEmphasis = String(repeating: "*a ", count: depth) + String(repeating: " a*", count: depth)
        let growingTicks = (1...600).map { String(repeating: "`", count: $0) + "a" }.joined()
        for source in [nestedImages, nestedEmphasis, growingTicks] {
            var runs: [InlineRun] = []
            let seconds = fastest(of: 1) { runs = InlineParser.parse(source) }
            #expect(seconds < 10)
            #expect(!runs.isEmpty)
        }
        #expect(InlineParser.parse(nestedImages) == [InlineRun(text: "a", traits: .emphasis, link: "u")])
    }

}
