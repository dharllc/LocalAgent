import Foundation
import Testing

@testable import AppUI

/// The renderer must never load anything. `![alt](url)` becomes a link, and the code under
/// `Sources/AppUI/Markdown` has no API that could fetch.
@Suite(.hangBackstop) struct MarkdownNoNetworkTests {
    @Test func anImageIsOnlyEverALink() {
        let parsed = BlockParser.parse(
            "![a diagram](https://example.com/diagram.png)\n\n<img src=\"https://example.com/x.png\">"
        )
        #expect(
            parsed.map(\.kind) == [
                .paragraph(InlineText(runs: [InlineRun(text: "a diagram", link: "https://example.com/diagram.png")])),
                .paragraph(InlineText(literal: "<img src=\"https://example.com/x.png\">")),
            ]
        )
        // The model has no block or inline node that holds an image: a block is one of
        // these seven kinds, and inline content is text with styles and an optional link.
        let kinds = BlockParser.parse(MarkdownFixtures.everything).map {
            String(describing: $0.kind).prefix { $0 != "(" }
        }
        let known: Set<Substring> = ["paragraph", "heading", "code", "quote", "list", "table", "thematicBreak"]
        #expect(Set(kinds) == known)
        #expect(Mirror(reflecting: InlineRun(text: "")).children.compactMap(\.label) == ["text", "traits", "link"])
    }

    @Test func theRendererSourceHasNoLoadingAPIs() throws {
        let forbidden = [
            "AsyncImage", "URLSession", "WKWebView", "WebKit", "URLRequest", "Data(contentsOf", "String(contentsOf",
            "NSImage(",
            "Image(nsImage",
            "NWConnection", "import Network", "CFNetwork", "NSURLConnection", "openURL", "NSWorkspace", "print(",
            "Logger",
            "os_log", "NSLog",
        ]
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let directory = repository.appendingPathComponent("Sources/AppUI/Markdown")
        let enumerator = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
        var checked = 0
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            for name in forbidden {
                #expect(!source.contains(name), "\(file.lastPathComponent) mentions \(name)")
            }
            checked += 1
        }
        #expect(checked >= 10)
    }
}
