import Foundation
import Testing

@testable import AppUI

/// Parses HTML and describes the blocks it becomes, in the notation of `describe(_:)`.
private func html(_ source: String) -> String {
    describe(HTMLBlocks.parse(source))
}

/// HTML shown as the document it describes, with the Markdown views' own block model
/// (docs/decisions.md, 0007).
@Suite("HTML as blocks", .hangBackstop)
struct HTMLBlocksTests {
    // MARK: Documents

    @Test("The kind of HTML a model writes when asked to explain something in HTML")
    func anExplanation() {
        let source = """
            <div class="scene">
              <h3>Sensory feel</h3>
              <ul>
                <li><strong>Front:</strong> focused rhythm&mdash;steady strokes.</li>
                <li><strong>Body:</strong> breath slows, awareness widens.</li>
              </ul>

              <h3>Emotional tone</h3>
              <p>Intimate, <em>vulnerable</em>, excited.</p>
            </div>
            """
        #expect(
            html(source)
                == "h3(Sensory feel) "
                + "list(- p([b:Front:] focused rhythm—steady strokes.) | - p([b:Body:] breath slows, awareness widens.)) "
                + "h3(Emotional tone) p(Intimate, [i:vulnerable], excited.)"
        )
    }

    @Test("A whole page: the head, its styles and its scripts are left out")
    func aWholePage() {
        let source = """
            <!DOCTYPE html>
            <html lang="en">
            <head>
              <meta charset="utf-8">
              <title>Not shown</title>
              <style>body { color: red; } p > a { x: "<p>not text</p>" }</style>
              <script>if (a < b && c > d) { document.write("<p>never</p>") }</script>
            </head>
            <body>
              <!-- a comment with a > in it -->
              <h1>Title</h1>
              <p>Body text.</p>
              <SCRIPT type="text/javascript">alert("</p>")</SCRIPT>
              <?php echo "ignored" ?>
              <p>After.</p>
            </body>
            </html>
            """
        #expect(html(source) == "h1(Title) p(Body text.) p(After.)")
    }

    @Test("A head that is never closed does not take the document with it")
    func unclosedHead() {
        #expect(
            html("<html><head><title>T</title><meta charset=utf-8><body><h1>Title</h1><p>Text.</p>")
                == "h1(Title) p(Text.)"
        )
        #expect(html("<head><style>p{}</style><body>Shown</body>") == "p(Shown)")
        // Both `</head>` and `<body>` may be left out: the head ends where the content begins.
        #expect(
            html("<html><head><title>T</title><meta charset=utf-8><h1>Title</h1><p>Text.</p>") == "h1(Title) p(Text.)"
        )
        #expect(
            html("<head><title>T</title><link rel=stylesheet href=a.css>\n  Bare text <b>first</b></html>")
                == "p(Bare text [b:first])"
        )
        #expect(
            html(
                "<head>\n  <meta name=a content=b>\n  <base href='/'>\n"
                    + "  <template><p>kept for later</p></template>\n</head><p>Body</p>"
            ) == "p(Body)"
        )
        // What belongs in a head stays there, and a title's text is not the document's.
        #expect(html("<head><title>Only a title</title><noscript>none</noscript></head>") == "")
    }

    @Test("Nesting is followed to a limit, so a runaway response cannot make a document too deep")
    func nestingLimit() throws {
        func depth(_ blocks: [MarkdownBlock]) -> Int {
            blocks.map { block -> Int in
                switch block.kind {
                case .quote(let inner): 1 + depth(inner)
                case .list(let list): 1 + (list.items.map { depth($0.blocks) }.max() ?? 0)
                default: 0
                }
            }.max() ?? 0
        }
        #expect(HTMLBlocks.maximumDepth == 24)

        // A model stuck repeating an opening tag until it runs out of tokens.
        let quotes = HTMLBlocks.parse(String(repeating: "<blockquote>", count: 20_000) + "the end")
        #expect(depth(quotes) == HTMLBlocks.maximumDepth)
        #expect(describe(quotes).contains("p(the end)"))
        let lists = HTMLBlocks.parse(String(repeating: "<ul><li>item ", count: 5_000))
        #expect(depth(lists) <= HTMLBlocks.maximumDepth)
        #expect(describe(lists).contains("item"))
        let inline = HTMLBlocks.parse("<p>" + String(repeating: "<b><i>", count: 10_000) + "deep</p>")
        #expect(describe(inline) == "p([ib:deep])")

        // Up to the limit nothing changes, and closing tags still match.
        let nested =
            String(repeating: "<blockquote>", count: 3) + "<p>in</p>" + String(repeating: "</blockquote>", count: 3)
        #expect(html(nested + "<p>out</p>") == "quote(quote(quote(p(in)))) p(out)")
    }

    @Test("Nothing in, nothing out; bare text is a paragraph")
    func trivialInputs() {
        #expect(HTMLBlocks.parse("").isEmpty)
        #expect(HTMLBlocks.parse("  \n ").isEmpty)
        #expect(html("Just words.") == "p(Just words.)")
        #expect(html("<style>p{}</style><script>x()</script>").isEmpty)
        #expect(HTMLBlocks.parse("<p>a</p><p>b</p>").map(\.id) == [0, 1])
    }

    // MARK: Text

    @Test("White space is one space, and none at the ends, across elements")
    func whiteSpace() {
        #expect(html("<p>  Hello\n   <b>big</b>\n\t world  </p>") == "p(Hello [b:big] world)")
        #expect(html("<p>a<b> b </b>c</p>") == "p(a[b: b ]c)")
        // A space keeps the style it was written in: it is not drawn as part of a link or of code.
        #expect(html("<p><a href='/x'>link</a> then <code>code</code> end</p>") == "p([@/x:link] then [c:code] end)")
        #expect(html("<p><code>a</code>\n<code>b</code> <a href='/y'>c</a></p>") == "p([c:a] [c:b] [@/y:c])")
        #expect(html("<p><b>x</b>   </p>") == "p([b:x])")
        #expect(html("<div>one</div>\r\n<div>two</div>") == "p(one) p(two)")
        // A space that cannot be broken is kept as it is.
        #expect(html("<p>a&nbsp;&nbsp;b</p>") == "p(a\u{A0}\u{A0}b)")
    }

    @Test("Emphasis, code, strikethrough and links, nested as written")
    func inlineStyles() {
        #expect(html("<p><em>a</em><i>b</i><cite>c</cite></p>") == "p([i:a][i:b][i:c])")
        #expect(html("<p><strong>a <em>b</em></strong></p>") == "p([b:a ][ib:b])")
        #expect(html("<p><code>x</code> <kbd>K</kbd> <samp>s</samp></p>") == "p([c:x] [c:K] [c:s])")
        #expect(html("<p><del>a</del><s>b</s><strike>c</strike></p>") == "p([s:a][s:b][s:c])")
        #expect(html("<p><span>plain</span> <u>u</u> <mark>m</mark></p>") == "p(plain u m)")
        #expect(
            html(#"<p><a href="https://example.com/a?x=1&amp;y=2">site</a></p>"#)
                == "p([@https://example.com/a?x=1&y=2:site])"
        )
        #expect(
            html("<p><a>no destination</a> <a href=''>empty</a> <a href=>none</a></p>")
                == "p(no destination empty none)"
        )
        #expect(html("<p><a href='/local'><b>bold link</b></a></p>") == "p([b@/local:bold link])")
        #expect(html("<my-widget>custom</my-widget> <o:p>office</o:p>") == "p(custom office)")
    }

    @Test("A line break is a line break; one before or after the text is nothing")
    func lineBreaks() {
        #expect(html("<p>one<br>two<br/><br />three</p>") == "p(one\ntwo\n\nthree)")
        #expect(html("<p><br>a<br></p>") == "p(a)")
        #expect(html("<p>a <br> b</p>") == "p(a\nb)")
        #expect(html("<p><b>a</b><br><br></p>") == "p([b:a])")
        #expect(html("<br><br>") == "")
        #expect(html("<p>a<wbr>b</p>") == "p(ab)")
    }

    @Test("Character references are replaced; what is not one is left as written")
    func characterReferences() {
        #expect(html("<p>&lt;p&gt; &amp; &quot;q&quot; &apos;a&apos;</p>") == "p(<p> & \"q\" 'a')")
        #expect(html("<p>&#8212; &#x2014; &#X2014; &copy; &rarr; &hellip;</p>") == "p(— — — © → …)")
        #expect(
            html("<p>R&D, AT&T; &unknown; &#0; &#xZZ; &#xD800; &</p>")
                == "p(R&D, AT&T; &unknown; &#0; &#xZZ; &#xD800; &)"
        )
        #expect(html("<p>&thisisnotareferenceatall; x</p>") == "p(&thisisnotareferenceatall; x)")
        #expect(HTMLBlocks.decoded(Array("plain".utf8)) == "plain")
        #expect(HTMLBlocks.decoded(Array("a &amp;&amp; b".utf8)) == "a && b")
    }

    @Test("A < that starts no tag is a character")
    func bareAngleBrackets() {
        #expect(html("<p>a < b, 2<3, x <= y</p>") == "p(a < b, 2<3, x <= y)")
        #expect(html("ends with <") == "p(ends with <)")
        #expect(html("</ p>stray") == "p(</ p>stray)")
    }

    // MARK: Blocks

    @Test("Headings by level; an empty one is nothing")
    func headings() {
        #expect(
            html("<h1>a</h1><h2>b</h2><h3>c</h3><h4>d</h4><h5>e</h5><h6>f</h6>")
                == "h1(a) h2(b) h3(c) h4(d) h5(e) h6(f)"
        )
        #expect(html("<h2><a href='#top'>Linked</a> <code>code</code></h2>") == "h2([@#top:Linked] [c:code])")
        #expect(html("<h2></h2><h3>  </h3><p>x</p>") == "p(x)")
        // Blocks inside a heading are its lines.
        #expect(html("<h2><div>one</div><div>two</div></h2>") == "h2(one\ntwo)")
    }

    @Test("Paragraphs and list items need no closing tag")
    func impliedEndTags() {
        #expect(html("<p>one<p>two<div>three</div>four") == "p(one) p(two) p(three) p(four)")
        #expect(html("<ul><li>a<li>b<li>c</ul>") == "list(- p(a) | - p(b) | - p(c))")
        #expect(html("<p>before<hr>after") == "p(before) hr p(after)")
        #expect(
            html("<dl><dt>Term<dd>Meaning<dt>Other<dd>Second</dl>") == "p([b:Term]) p(Meaning) p([b:Other]) p(Second)"
        )
        #expect(html("<P>Upper</P><UL><LI>case</UL>") == "p(Upper) list(- p(case))")
    }

    @Test("Closing tags close what is open inside them, and stray ones are ignored")
    func closingTags() {
        #expect(html("</div><p>a</p></span></p>") == "p(a)")
        #expect(html("<div><b>bold</div>after") == "p([b:bold]) p(after)")
        #expect(html("<p><b><i>deep</p>plain") == "p([ib:deep]) p(plain)")
    }

    @Test("Lists: bullets, numbers from where they start, and lists inside lists")
    func lists() {
        #expect(html("<ol><li>a</li><li>b</li></ol>") == "list(1. p(a) | 2. p(b))")
        #expect(html("<ol start='3'><li>c</li><li>d</li></ol>") == "list(3. p(c) | 4. p(d))")
        #expect(html("<ol start='x'><li>a</li></ol>") == "list(1. p(a))")
        #expect(html("<menu><li>m</li></menu>") == "list(- p(m))")
        #expect(
            html("<ul><li>a<ul><li>b<li>c</ul></li><li>d</li></ul>") == "list(- p(a) list(- p(b) | - p(c)) | - p(d))"
        )
        #expect(html("<ul><li><p>one</p><p>two</p></li></ul>") == "list(- p(one) p(two))")
        // Something put straight into a list is shown as an item; text and what is never shown are not.
        #expect(
            html("<ul>loose text<li>a</li><p>stray</p><template><li>hidden</li></template></ul>")
                == "list(- p(a) | - p(stray))"
        )
        #expect(html("<ul><li></li></ul>") == "list(-)")
        #expect(html("<ul></ul><ol>  </ol>") == "")
    }

    @Test("Quotes, rules, and the elements that only group")
    func containers() {
        #expect(html("<blockquote><p>a</p><p>b</p></blockquote>") == "quote(p(a) p(b))")
        #expect(html("<blockquote>bare</blockquote>") == "quote(p(bare))")
        #expect(html("<blockquote>  </blockquote>") == "")
        #expect(html("<hr><hr/>") == "hr hr")
        #expect(
            html("<main><section><article><header>h</header>text<footer>f</footer></article></section></main>")
                == "p(h) p(text) p(f)"
        )
        #expect(html("<details><summary>More</summary>Hidden text</details>") == "p([b:More]) p(Hidden text)")
        #expect(html("<th>stray header</th>") == "p([b:stray header])")
    }

    @Test("Preformatted text is kept exactly, with the language a highlighter would name")
    func preformatted() throws {
        let source = "<pre><code class=\"hljs language-swift\">\nlet a = 1\n  if a &lt; 2 { }\n</code></pre>"
        #expect(html(source) == "code:swift(let a = 1\n  if a < 2 { })")
        #expect(html("<pre class='lang-JS'>x  =  1</pre>") == "code:js(x  =  1)")
        #expect(html("<pre>line one<br>line <b>two</b>\n\n</pre>") == "code:(line one\nline two)")
        #expect(html("<pre><code class='plain'>text</code></pre>") == "code:(text)")
        #expect(html("<pre></pre>") == "code:()")

        guard case .code(let code) = try #require(HTMLBlocks.parse(source).first).kind else {
            Issue.record("not a code block")
            return
        }
        // Highlighted like any other code block.
        #expect(code.chunks.flatMap(\.tokens).map(\.text).joined() == code.text)
        #expect(code.chunks.flatMap(\.tokens).contains { $0.kind == .keyword })
    }

    @Test("Tables: a header only when the first row is one, and each row with the cells it has")
    func tables() {
        let full = """
            <table>
              <caption>Stock on hand</caption>
              <thead><tr><th>Name</th><th align="right">Qty</th><th style="text-align: center">Note</th></tr></thead>
              <tbody>
                <tr><td>Apples</td><td>3</td><td><em>fresh</em></td></tr>
                <tr><td>Pears</td></tr>
                <tr></tr>
              </tbody>
            </table>
            """
        // A short row has the cells it was written with.
        #expect(html(full) == "p([b:Stock on hand]) table[lrc](Name|Qty|Note / Apples|3|[i:fresh] / Pears)")
        // A caption with no rows under it is still shown.
        #expect(html("<table><caption>Only a caption</caption></table>") == "p([b:Only a caption])")
        // Header cells in a first row count without a <thead>; a first row of plain cells is no header.
        #expect(
            html("<table><tr><th>a</th><th>b</th></tr><tr><td>1</td><td>2</td></tr></table>") == "table[ll](a|b / 1|2)"
        )
        #expect(
            html("<table><tr><td>1</td><td>2</td></tr><tr><td>3</td><td>4</td></tr></table>") == "table[]( / 1|2 / 3|4)"
        )
        // Cells and rows need no closing tags.
        #expect(html("<table><thead><tr><th>h<tbody><tr><td>a<td>b<tr><td>c</table>") == "table[l](h / a|b / c)")
        // Blocks in a cell are its lines; a table in a table is not unpicked.
        #expect(
            html("<table><tr><td><p>one</p><p>two</p></td></tr><table><tr><td>inner</td></tr></table></table>")
                == "table[]( / one\ntwo)"
        )
        #expect(html("<table></table><table><tr></tr></table>") == "")
        // What is in a row and is not a cell is not shown.
        #expect(
            html("<table>\n<tr>\n  <td>a</td> stray <b>bold</b>\n  <td>b</td>\n</tr>\n</table>") == "table[]( / a|b)"
        )
        #expect(
            html("<table><tr><td align=CENTER>c</td><td style='text-align:RIGHT'>r</td></tr></table>").hasSuffix("c|r)")
        )
        // Rows a template holds for later are not rows of the table.
        #expect(
            html("<table><tbody><template><tr><td>{{name}}</td></tr></template><tr><td>Ada</td></tr></tbody></table>")
                == "table[]( / Ada)"
        )
    }

    @Test("A cell is aligned by its text-align or its align attribute, and by nothing else in its style")
    func cellAlignment() throws {
        func alignments(_ cells: String) throws -> [TableAlignment] {
            guard case .table(let table) = try #require(HTMLBlocks.parse("<table><tr>\(cells)</tr></table>").first).kind
            else { throw CancellationError() }
            return table.rows[0].cells.map(\.alignment)
        }
        #expect(
            try alignments("<td align=right>a</td><td align=Center>b</td><td align=left>c</td><td>d</td>")
                == [.trailing, .center, .leading, .leading]
        )
        #expect(
            try alignments(
                "<td style='text-align: right'>a</td><td style='color:red; TEXT-ALIGN:center !important;'>b</td>"
                    + "<td style='text-align:end'>c</td><td style='text-align:justify'>d</td>"
            ) == [.trailing, .center, .trailing, .leading]
        )
        // A border on the right, a centred background, a margin: none of them is an alignment.
        #expect(
            try alignments(
                "<td style='border-right: 1px solid'>a</td><td style='background-position: center'>b</td>"
                    + "<td style='margin-right:4px; vertical-align: center'>c</td><td style='center'>d</td>"
            ) == [.leading, .leading, .leading, .leading]
        )
        // The style says more than the attribute.
        #expect(try alignments("<td align=right style='text-align:center'>a</td>") == [.center])
    }

    @Test("One wide row does not make every other row as wide")
    func wideRowsAreNotPaddedOut() throws {
        let wide = "<tr>" + String(repeating: "<td>x</td>", count: 2_000) + "</tr>"
        let narrow = String(repeating: "<tr><td>a</td><td>b</td></tr>", count: 2_000)
        guard case .table(let table) = try #require(HTMLBlocks.parse("<table>\(narrow)\(wide)</table>").first).kind
        else {
            Issue.record("not a table")
            return
        }
        #expect(table.rows.count == 2_001)
        // Six thousand cells as written, not four million.
        #expect(table.rows.reduce(0) { $0 + $1.cells.count } == 2_000 * 2 + 2_000)
        #expect(table.rows[0].cells.map(\.id) == [0, 1])
    }

    @Test("A list that starts near the largest number there is does not overflow")
    func listNumbersDoNotOverflow() {
        let source = "<ol start='\(Int.max - 1)'><li>a</li><li>b</li><li>c</li></ol>"
        #expect(html(source) == "list(\(Int.max - 1). p(a) | \(Int.max). p(b) | - p(c))")
        #expect(html("<ol start='99999999999999999999999'><li>a</li></ol>") == "list(1. p(a))")
        #expect(html("<ol start='-2'><li>a</li><li>b</li></ol>") == "list(-2. p(a) | -1. p(b))")
    }

    // MARK: Things that are not text

    @Test("An image is never loaded: it is its description, as a link to where it is")
    func images() {
        #expect(
            html(#"<p>See <img src="https://example.com/cat.png" alt="A cat"/>.</p>"#)
                == "p(See [@https://example.com/cat.png:A cat].)"
        )
        #expect(html("<img src=pic.png>") == "p([@pic.png:image])")
        #expect(html("<img alt=''>") == "p(image)")
        #expect(html("<a href='big.png'><img src='small.png' alt='thumb'></a>") == "p([@small.png:thumb])")
    }

    @Test("Form controls stand in the text as what they show")
    func formControls() {
        #expect(html("<input type=checkbox checked> Done <input type='CHECKBOX'> Not done") == "p(☑ Done ☐ Not done)")
        #expect(html("<input type=radio checked=checked>yes") == "p(☑ yes)")
        #expect(html("<label>Name <input type=text value='Ada'></label>") == "p(Name [Ada])")
        #expect(html("<input placeholder='Search…'><input>") == "p([Search…])")
        // A hidden field shows nothing and a password shows dots, as on a page.
        #expect(html("<form><input type=hidden name=token value='SECRET-TOKEN'>Sign in</form>") == "p(Sign in)")
        #expect(html("<input type='Password' value='hunter2'>") == "p([•••••••])")
        let long = String(repeating: "x", count: 500)
        #expect(html("<input type=password value='\(long)'>") == "p([\(String(repeating: "•", count: 32))])")
        #expect(html("<input type=password placeholder='Password'><input type=password value=''>") == "p([Password])")
        #expect(html("<button>Send</button> <textarea>notes</textarea>") == "p(Send notes)")
        // A box ticked in a tag that closes itself is ticked.
        #expect(html("<input type=\"checkbox\" checked/> Done <input type='checkbox'/> Not") == "p(☑ Done ☐ Not)")
        // An unquoted value keeps its slash, as in a browser: this one is not a checkbox.
        #expect(html("<input type=checkbox/>") == "")
        #expect(html("<input type=radio checked /><input type=radio disabled/checked>") == "p(☑ ☑)")
    }

    @Test("A text field shows the tags written in it as text, up to its own end tag")
    func textFields() {
        #expect(html("<textarea><b>example</b></textarea>") == "p(<b>example</b>)")
        #expect(
            html("<p>Code: <textarea>&lt;p&gt; &amp; <p>x</p></TEXTAREA >after</p>") == "p(Code: <p> & <p>x</p>after)"
        )
        // An end tag with a longer name is part of the text; a field never closed takes the rest.
        #expect(html("<textarea></textarea-x></textarea>") == "p(</textarea-x>)")
        #expect(html("<p>a</p><textarea><h1>b</h1>") == "p(a) p(<h1>b</h1>)")
        #expect(html("<textarea></textarea><p>after</p>") == "p(after)")
        #expect(html("<textarea/><p>after</p>") == "p(after)")
    }

    @Test("What this renderer does not draw is left out with everything inside it")
    func skippedElements() {
        #expect(html("<p>a<svg><text>drawn</text><circle r=1 /></svg>b</p>") == "p(ab)")
        #expect(html("<select><option>one</option></select><p>after</p>") == "p(after)")
        #expect(
            html("<iframe src='x'>fallback</iframe><canvas>fallback</canvas><noscript>no script</noscript>ok")
                == "p(ok)"
        )
        #expect(html("<video controls><source src=a.mp4>Your browser…</video>") == "")
        // Preformatted text does not show or copy what is left out.
        #expect(html("<pre>shown<template>hidden</template></pre>") == "code:(shown)")
        #expect(html("<pre><code>a<svg><text>b</text></svg>\nc</code></pre>") == "code:(a\nc)")
    }

    @Test("What is left out never ends what is around it")
    func skippedElementsKeepTheirBounds() {
        #expect(html("<p>a<template><div>x</div></template>b</p>") == "p(ab)")
        #expect(html("<ul><li>a<template><li>x</template>b</ul>") == "list(- p(ab))")
        #expect(html("<dl><dt>a<template><dd>x</template>b</dl>") == "p([b:a][b:b])")
        #expect(
            html("<table><tr><td>a<template><td>x<tr><td>y</template>b</td><td>c</td></tr></table>")
                == "table[]( / ab|c)"
        )
        // Outside one, the same tags close what they close.
        #expect(html("<p>a<div>x</div>b</p>") == "p(a) p(x) p(b)")
    }

    @Test("A tag that closes itself is empty: what follows is not inside it")
    func selfClosingTags() {
        // A self-closed drawing does not take the text after it with it.
        #expect(html("<p>before</p><svg width='10' height='10'/><p>after</p>") == "p(before) p(after)")
        #expect(html("<p>a <svg/> b</p>") == "p(a b)")
        // A script that names its source, as XHTML writes it, has no content to skip.
        #expect(html("<script src=\"app.js\"/><p>shown</p>") == "p(shown)")
        #expect(
            html("<script type='module' src='a.js' /><h1>Title</h1><style media=print /><p>Text</p>")
                == "h1(Title) p(Text)"
        )
        #expect(html("<script/><p>shown</p></script>") == "p(shown)")
        // A closing tag is the exact name and then white space, a slash or `>`.
        #expect(html("<script>let t = '</script-template>'; f()</script><p>shown</p>") == "p(shown)")
        #expect(html("<style>a::after { content: '</styles>' }</style\n><p>shown</p>") == "p(shown)")
        #expect(html("<script>x()</SCRIPT/><p>shown</p>") == "p(shown)")
        // Any element may close itself; then it is empty.
        #expect(html("<div class='spacer' /><p>one</p><b/>plain<span />text") == "p(one) p(plaintext)")
        #expect(html("<br/>a<hr />b") == "p(a) hr p(b)")
        // A slash that ends an unquoted value is part of the value, not the end of the tag.
        #expect(html("<a href=/docs/>the docs</a>") == "p([@/docs/:the docs])")
        #expect(html("<script src=/app.js></script><p>shown</p>") == "p(shown)")
    }

    // MARK: Text that is cut off or malformed

    @Test("A tag cut off at the end, as while a response arrives, is not shown as text")
    func cutOffTags() {
        #expect(html("<p>Hello <stro") == "p(Hello)")
        #expect(html("<p>Hello <a href=\"https://exam") == "p(Hello)")
        #expect(html("<p>Hello</p") == "p(Hello)")
        #expect(html("<ul><li>one</li><li>tw") == "list(- p(one) | - p(tw))")
        #expect(html("<p>shown</p><style>p { color:") == "p(shown)")
        #expect(html("<p>shown</p><script>x()</script") == "p(shown)")
        #expect(html("<p>shown</p><script>x()</script ") == "p(shown)")
        #expect(html("<p>shown</p><!-- never closed <p>hidden</p>") == "p(shown)")
        #expect(html("<p>shown</p><!DOCTYPE never closed") == "p(shown)")
    }

    @Test("Attributes: quoted either way or not at all, with no value, written twice")
    func attributes() {
        #expect(html("<a HREF = 'one' href=\"two\">x</a>") == "p([@one:x])")
        #expect(html("<a\r\n  href=unquoted\r\n  target=_blank>x</a>") == "p([@unquoted:x])")
        #expect(html("<a href=\"a>b\">gt in value</a>") == "p([@a>b:gt in value])")
        #expect(html("<a title=\"it's\" href='q\"q'>mixed quotes</a>") == "p([@q\"q:mixed quotes])")
        // A quote that is never closed does not swallow the rest of the document.
        #expect(html("<p title=\"oops>still shown</p><p>and this</p>") == "p(still shown) p(and this)")
        #expect(html("<img alt=\"R&amp;D\" src=x>") == "p([@x:R&D])")
    }

    // MARK: When HTML is rendered

    @Test("Which code blocks are HTML, and how one is shown: as a page, as its text, or as code")
    func whenRendered() {
        func block(_ language: String, bytes: Int = 10, isOpen: Bool = false) -> CodeBlock {
            CodeBlock(language: language, text: String(repeating: "x", count: bytes), chunks: [], isOpen: isOpen)
        }
        #expect(HTMLBlocks.languages == ["html", "htm", "xhtml"])
        #expect(HTMLBlocks.isHTML(block("html")))
        #expect(HTMLBlocks.isHTML(block("xhtml")))
        #expect(!HTMLBlocks.isHTML(block("xml")))
        #expect(!HTMLBlocks.isHTML(block("")))

        func display(_ code: CodeBlock, _ choice: HTMLBlocks.Display?, byDefault: Bool = true) -> HTMLBlocks.Display {
            HTMLBlocks.display(of: code, choice: choice, byDefault: byDefault)
        }
        #expect(HTMLBlocks.Display.allCases.map(\.label) == ["Page", "Text", "Code"])

        // The setting decides, until the user chooses for that block: a page, or code.
        #expect(display(block("html"), nil) == .page)
        #expect(display(block("html"), nil, byDefault: false) == .code)
        #expect(display(block("html"), .code) == .code)
        #expect(display(block("html"), .text) == .text)
        #expect(display(block("html"), .page, byDefault: false) == .page)
        #expect(display(block("html"), .text, byDefault: false) == .text)
        // Never anything that is not HTML.
        #expect(display(block("swift"), .page) == .code)
        #expect(display(block("swift"), .text) == .code)

        // A page is a whole document. While the block is being written its text is shown,
        // growing as it arrives, up to a size; past that, its code.
        let limit = HTMLBlocks.streamingLimit
        #expect(display(block("html", bytes: limit, isOpen: true), nil) == .text)
        #expect(display(block("html", bytes: limit, isOpen: true), .page) == .text)
        #expect(display(block("html", bytes: limit, isOpen: true), .code) == .code)
        #expect(display(block("html", bytes: limit, isOpen: true), nil, byDefault: false) == .code)
        #expect(display(block("html", bytes: limit + 1, isOpen: true), nil) == .code)
        #expect(display(block("html", bytes: limit + 1, isOpen: true), .page) == .code)
        #expect(display(block("html", bytes: limit + 1, isOpen: true), .text) == .code)
        // Until its fence closes its switch has nothing to switch; after that it does.
        #expect(HTMLBlocks.waitsForTheEnd(block("html", bytes: limit + 1, isOpen: true)))
        #expect(!HTMLBlocks.waitsForTheEnd(block("html", bytes: limit, isOpen: true)))
        #expect(!HTMLBlocks.waitsForTheEnd(block("html", bytes: limit + 1)))
        #expect(display(block("html", bytes: limit + 1), nil) == .page)
        #expect(display(block("html", bytes: limit + 1), .text) == .text)
        #expect(HTMLBlocks.emptyNote.contains("Code"))
    }

    @Test("While it is being written, a dense block is shown as code: each update must fit in a frame")
    func denseOpenBlocks() {
        func table(rows: Int) -> String {
            "<table>\n" + (0..<rows).map { "<tr><td>\($0)</td><td>x</td><td>y</td><td>z</td></tr>\n" }.joined()
        }
        func block(_ text: String, isOpen: Bool) -> CodeBlock {
            CodeBlock(language: "html", text: text, chunks: [], isOpen: isOpen)
        }
        // The review's case: a 31 KB, 450-row table, under the old 32,000-byte limit,
        // took 32 ms an update to lay out. Fifty rows is the most that is drawn live.
        let small = table(rows: 49)
        let dense = table(rows: 50)
        #expect(small.utf8.count < 3_000 && dense.utf8.count < HTMLBlocks.streamingLimit)
        #expect(!HTMLBlocks.waitsForTheEnd(block(small, isOpen: true)))
        #expect(HTMLBlocks.waitsForTheEnd(block(dense, isOpen: true)))
        #expect(HTMLBlocks.display(of: block(dense, isOpen: true), choice: .text, byDefault: true) == .code)
        #expect(HTMLBlocks.display(of: block(small, isOpen: true), choice: nil, byDefault: true) == .text)
        #expect(HTMLBlocks.waitsForTheEnd(block(table(rows: 450), isOpen: true)))
        // Once its fence has closed it is rendered, whatever its size.
        #expect(HTMLBlocks.display(of: block(table(rows: 450), isOpen: false), choice: nil, byDefault: true) == .page)

        // Tags are counted exactly: a `<` that starts no tag is not one.
        let limit = HTMLBlocks.streamingTagLimit
        #expect(!HTMLBlocks.hasMoreTags(String(repeating: "<b", count: limit) + "< 1 <2 <", than: limit))
        #expect(HTMLBlocks.hasMoreTags(String(repeating: "<b", count: limit + 1), than: limit))
        #expect(!HTMLBlocks.hasMoreTags("", than: 0))
        #expect(HTMLBlocks.hasMoreTags("</p><P>", than: 0))
    }

    @Test("A code block is open only while its own fence is still being written")
    func whenAFenceIsOpen() throws {
        func code(_ source: String, isStreaming: Bool) throws -> CodeBlock {
            guard case .code(let block) = try #require(BlockParser.parse(source, isStreaming: isStreaming).first).kind
            else { throw CancellationError() }
            return block
        }
        // Still arriving, no closing fence yet.
        #expect(try code("```html\n<p>Hel", isStreaming: true).isOpen)
        // The fence has closed and the response goes on below it: this block is done.
        #expect(try !code("```html\n<p>Hello</p>\n```\n\nAnd here is what it", isStreaming: true).isOpen)
        #expect(try !code("```html\n<p>Hello</p>\n```", isStreaming: true).isOpen)
        // A finished response has no open blocks, even one whose fence was never closed.
        #expect(try !code("```html\n<p>Hel", isStreaming: false).isOpen)

        // So a large block is rendered as soon as its fence closes, whatever follows.
        let large = "```html\n<p>" + String(repeating: "word ", count: HTMLBlocks.streamingLimit / 5 + 10) + "</p>\n"
        #expect(HTMLBlocks.waitsForTheEnd(try code(large, isStreaming: true)))
        #expect(!HTMLBlocks.waitsForTheEnd(try code(large + "```\n\nThe page above", isStreaming: true)))
    }

    @Test("Reading a long page is quick: a closed block is read once each time it appears")
    func speed() {
        let row = "<tr><td>Cell &amp; more</td><td><b>bold</b> and <a href='/x'>a link</a></td></tr>\n"
        let section =
            "<h2>Section</h2>\n<p>Some <em>text</em> in a paragraph, with a few words in it.</p>\n<ul><li>one</li><li>two</li></ul>\n"
        let page = String(repeating: section + "<table>" + row + row + "</table>\n", count: 80)
        #expect(page.utf8.count > 20_000)
        let clock = ContinuousClock()
        var blocks = 0
        let elapsed = clock.measure { blocks = HTMLBlocks.parse(page).count }
        #expect(blocks == 80 * 4)
        // Loose: a debug build on a busy machine. In a release build this is about a millisecond.
        #expect(elapsed < .milliseconds(250))
    }
}
