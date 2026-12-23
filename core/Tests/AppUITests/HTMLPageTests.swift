import Foundation
import Testing

@testable import AppUI

/// The parts of showing HTML as a page that are plain values and decisions
/// (docs/decisions.md, 0008). That a page really reaches nothing is
/// `NoNetworkTests.aPageReachesNothing`.
@Suite("HTML as a page", .hangBackstop)
struct HTMLPageTests {
    // MARK: The documents

    @Test("The content policy lets nothing be loaded, and lets what is written in the page run")
    func contentPolicy() {
        let directives = HTMLPage.contentPolicy.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(directives.contains("default-src 'none'"))
        #expect(directives.contains("script-src 'unsafe-inline'"))
        #expect(directives.contains("style-src 'unsafe-inline'"))
        #expect(directives.contains("img-src data:"))
        #expect(directives.contains("base-uri 'none'"))
        #expect(directives.contains("form-action 'none'"))
        // No source list names a host, a scheme that fetches, or everything.
        for forbidden in ["http", "ws:", "*", "blob:", "'self'", "'unsafe-eval'"] {
            #expect(!HTMLPage.contentPolicy.contains(forbidden), "\(forbidden)")
        }
        #expect(HTMLPage.sandbox == "allow-scripts")
    }

    @Test("The model's HTML is the frame's document, under the policy, with nothing else changed")
    func frameDocument() {
        let source = "<h1 style=\"color: red\">Tom & Jerry</h1><script>if (a < b && c > d) { go(\"now\") }</script>"
        let document = HTMLPage.frameDocument(for: source)
        #expect(
            document.hasPrefix(
                "<!DOCTYPE html><meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none';"
            )
        )
        #expect(document.hasSuffix(source))
        #expect(document.contains("<meta name=\"color-scheme\" content=\"light\">"))
        // The policy comes before anything the model wrote.
        let policy = try? #require(document.range(of: "Content-Security-Policy"))
        let written = try? #require(document.range(of: "<h1"))
        #expect(
            policy.map { $0.lowerBound } ?? document.endIndex < written.map { $0.lowerBound } ?? document.startIndex
        )
    }

    @Test("A shadow tree cannot be declared closed: the attribute that would do it is taken out of use")
    func declaredShadowTrees() {
        let source = "<div><template shadowrootmode=\"closed\"><a href=x>l</a></template></div><p ShadowRootMode=open>"
        let document = HTMLPage.frameDocument(for: source)
        #expect(document.contains("<template data-shadowrootmode=\"closed\">"))
        #expect(document.contains("<p data-shadowrootmode=open>"))
        #expect(
            !document.replacingOccurrences(of: "data-shadowrootmode", with: "").lowercased().contains("shadowrootmode")
        )
    }

    @Test("The wrapper holds the page in one sandboxed frame, written so the page cannot break out of the attribute")
    func wrapperDocument() throws {
        let source = "<p title=\"a &quot;b&quot;\">x & y</p>\"><script>alert(1)</script><iframe srcdoc=\"z\">"
        let wrapper = HTMLPage.wrapperDocument(for: source)
        #expect(wrapper.hasPrefix("<!DOCTYPE html><meta http-equiv=\"Content-Security-Policy\""))
        #expect(wrapper.contains("<iframe id=\"page\" sandbox=\"allow-scripts\" srcdoc=\""))
        #expect(wrapper.hasSuffix("px\"></iframe></body></html>"))

        // Between the quotes of the attribute there is no quote, and no bare ampersand.
        let start = try #require(wrapper.range(of: "srcdoc=\"")).upperBound
        let end = try #require(wrapper.range(of: "\" style=\"border:0", range: start..<wrapper.endIndex)).lowerBound
        let attribute = String(wrapper[start..<end])
        #expect(!attribute.contains("\""))
        #expect(!attribute.contains("<iframe srcdoc=\"z\">"))
        // Read back the way an HTML parser reads an attribute, it is the frame's document.
        let read = attribute.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&amp;", with: "&")
        #expect(read == HTMLPage.frameDocument(for: source))
        // The wrapper itself, without what is in the attribute, has exactly one frame and no script.
        let own = wrapper.replacingOccurrences(of: attribute, with: "")
        #expect(own.components(separatedBy: "<iframe").count == 2)
        #expect(!own.contains("<script"))
    }

    // MARK: The engine's rules

    @Test("The rule list blocks every load")
    func rules() throws {
        let rules = try #require(
            try JSONSerialization.jsonObject(with: Data(HTMLPage.blockEverythingRules.utf8))
                as? [[String: [String: String]]]
        )
        #expect(rules == [["trigger": ["url-filter": ".*"], "action": ["type": "block"]]])
        #expect(!HTMLPage.rulesIdentifier.isEmpty)
    }

    @Test("Only the wrapper and its one frame are ever loaded; whatever a page asks for after is refused")
    func navigationGate() {
        var gate = HTMLPage.NavigationGate()
        var answers: [Bool] = []
        func ask(_ url: String?, mainFrame: Bool) {
            answers.append(gate.allows(url: url, isMainFrame: mainFrame))
        }
        // Before the wrapper there is nothing a frame could be in.
        ask("about:srcdoc", mainFrame: false)
        ask("https://example.com/", mainFrame: true)
        ask(nil, mainFrame: true)
        #expect(answers == [false, false, false])
        // The wrapper, once. Then its frame, once.
        answers = []
        ask("about:blank", mainFrame: true)
        ask("about:blank", mainFrame: true)
        ask("about:blank", mainFrame: false)
        ask("about:srcdoc", mainFrame: false)
        ask("about:srcdoc", mainFrame: false)
        #expect(answers == [true, false, false, true, false])
        // And then nothing: not the window, not a frame, not a new window (no frame at all).
        answers = []
        let asked = [
            "https://example.com/", "http://127.0.0.1:1/", "about:blank", "about:srcdoc", "file:///etc/passwd",
            "data:text/html,x",
        ]
        for url in asked {
            ask(url, mainFrame: true)
            ask(url, mainFrame: false)
        }
        #expect(answers == Array(repeating: false, count: asked.count * 2))
        #expect(gate != HTMLPage.NavigationGate())
    }

    // MARK: Guards

    @Test("The guards say what they must: no peer connections, no followed links, open shadow trees")
    func guardScripts() {
        for name in ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel"] {
            #expect(HTMLPage.pageScript.contains("\"\(name)\""))
        }
        #expect(HTMLPage.pageScript.contains("fix(HTMLElement.prototype, \"click\""))
        #expect(HTMLPage.pageScript.contains("fix(EventTarget.prototype, \"dispatchEvent\""))
        #expect(HTMLPage.pageScript.contains("open.mode = \"open\""))
        #expect(HTMLPage.pageScript.contains("writable: false, configurable: false"))
        #expect(HTMLPage.pageScript.contains("take(Document, \"parseHTMLUnsafe\")"))

        #expect(HTMLPage.guardScript.contains("window.webkit.messageHandlers.localAgentPage.postMessage"))
        #expect(HTMLPage.guardScript.contains("event.preventDefault()"))
        // Only a click the user made is offered to the app, and only the page's own frame reports a height.
        #expect(HTMLPage.guardScript.contains("if (event.isTrusted) tell({ link:"))
        #expect(HTMLPage.guardScript.contains("window.parent !== window.top"))
        #expect(HTMLPage.messageName == "localAgentPage")
    }

    // MARK: What the guard reports

    @Test("A height is taken from the page's frame only, and kept within bounds")
    func heights() {
        #expect(HTMLPage.report(from: ["height": 480], isMainFrame: false) == .height(480))
        #expect(HTMLPage.report(from: ["height": 480.5], isMainFrame: false) == .height(480.5))
        #expect(HTMLPage.report(from: ["height": 3], isMainFrame: false) == .height(HTMLPage.heightRange.lowerBound))
        #expect(
            HTMLPage.report(from: ["height": 9_999_999], isMainFrame: false) == .height(HTMLPage.heightRange.upperBound)
        )
        #expect(HTMLPage.report(from: ["height": -50], isMainFrame: false) == .height(HTMLPage.heightRange.lowerBound))
        // Not from the wrapper, and not when it is not a number.
        #expect(HTMLPage.report(from: ["height": 480], isMainFrame: true) == nil)
        #expect(HTMLPage.report(from: ["height": "480"], isMainFrame: false) == nil)
        #expect(HTMLPage.report(from: ["height": Double.nan], isMainFrame: false) == nil)
        #expect(HTMLPage.report(from: ["height": Double.infinity], isMainFrame: false) == nil)
        #expect(HTMLPage.heightRange.contains(HTMLPage.defaultHeight))
    }

    @Test("A link is offered only if it is a kind the transcript lets a user open")
    func links() throws {
        let page = try #require(URL(string: "https://example.com/a?b=1"))
        #expect(HTMLPage.report(from: ["link": "https://example.com/a?b=1"], isMainFrame: false) == .link(page))
        #expect(HTMLPage.report(from: ["link": "https://example.com/a?b=1"], isMainFrame: true) == .link(page))
        #expect(HTMLPage.report(from: ["link": "mailto:a@example.com"], isMainFrame: false) != nil)
        for refused in [
            "javascript:alert(1)", "file:///etc/passwd", "about:blank", "data:text/html,x", "x-app://open", "",
            "not a url",
        ] {
            #expect(HTMLPage.report(from: ["link": refused], isMainFrame: false) == nil, "\(refused)")
        }
        // A link that is not text, and anything that is not a message at all.
        #expect(HTMLPage.report(from: ["link": 7], isMainFrame: false) == nil)
        #expect(HTMLPage.report(from: "height", isMainFrame: false) == nil)
        #expect(HTMLPage.report(from: ["other": 1], isMainFrame: false) == nil)
        #expect(HTMLPage.report(from: [1, 2], isMainFrame: false) == nil)
    }

    @Test("The frame is resized by the wrapper, to a whole number of points")
    func resize() {
        #expect(HTMLPage.resizeScript(height: 480) == "document.getElementById('page').style.height = '480px';")
        #expect(HTMLPage.resizeScript(height: 480.2) == "document.getElementById('page').style.height = '481px';")
        #expect(HTMLPage.frameID == "page")
    }
}
