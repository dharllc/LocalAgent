import Foundation

/// What a model's HTML is wrapped in, and held to, when it is shown as a page: laid out and
/// styled by a browser engine, with its scripts running.
///
/// A browser engine can fetch. Hard rule 1 says the app makes no network requests, and a
/// model's output is untrusted, so the page is shut in on every side
/// (docs/decisions.md, 0008). This type holds the parts of that which are plain
/// values and decisions; `HTMLPageController` applies them to the engine. A test loads a page
/// that tries every way of reaching the network it could think of, beside a listener that
/// must hear nothing.
///
/// - **A frame inside a wrapper.** The model's HTML is the document of a sandboxed frame
///   in a page the app wrote. The sandbox allows scripts and nothing else, so the page has
///   no origin, cannot navigate the window, open another, or submit a form.
/// - **A content policy** on both documents: nothing may be loaded from anywhere. Scripts
///   and styles written in the page run; images, fonts and media must be in the page as
///   data.
/// - **A rule list** in the engine that blocks every load, whatever asks for it.
/// - **No navigation.** The only loads allowed are the wrapper and its one frame.
/// - **Guards in the page** (`pageScript`): no peer connections, and a link is never
///   followed by a click a script made. The engine opens a connection to a link's site
///   the moment a link is followed to a new window, before anything can refuse it.
/// - **Guards beside the page** (`guardScript`), out of the page's reach: a link the user
///   clicks is not followed either. The app is told, and asks the user.
/// - **Nothing kept.** The engine's store is in memory only.
enum HTMLPage {
    // MARK: The documents

    /// Nothing may be loaded. What is written in the page itself may run and be shown.
    static let contentPolicy =
        "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; media-src data:;"
        + " font-src data:; base-uri 'none'; form-action 'none'"

    /// What the frame's sandbox allows: scripts. Not the same origin as anything, not
    /// navigating the window, not opening windows, not forms, not dialogs.
    static let sandbox = "allow-scripts"

    /// The identifier of the frame in the wrapper, which the view resizes to its content.
    static let frameID = "page"

    private static var policyTag: String {
        "<meta http-equiv=\"Content-Security-Policy\" content=\"\(contentPolicy)\">"
    }

    /// The document shown in the frame: the model's HTML under the content policy.
    ///
    /// A shadow tree written in the markup as closed would hide a link from the guard that
    /// watches the user's clicks, so the attribute that makes one is taken out of use. A
    /// shadow tree a script makes is made open by `pageScript`.
    static func frameDocument(for source: String) -> String {
        let visible = source.replacingOccurrences(
            of: "shadowrootmode",
            with: "data-shadowrootmode",
            options: .caseInsensitive
        )
        return "<!DOCTYPE html>" + policyTag + "<meta name=\"color-scheme\" content=\"light\">" + visible
    }

    /// The page the app writes around the model's: one frame, as wide as the view.
    static func wrapperDocument(for source: String) -> String {
        let frame = frameDocument(for: source)
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return "<!DOCTYPE html>" + policyTag
            + "<html><body style=\"margin:0\"><iframe id=\"\(frameID)\" sandbox=\"\(sandbox)\" srcdoc=\"\(frame)\""
            + " style=\"border:0;display:block;width:100%;height:\(Int(defaultHeight))px\"></iframe></body></html>"
    }

    // MARK: The engine's rules

    /// A content rule list that blocks every load.
    static let blockEverythingRules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
    static let rulesIdentifier = "localagent-html-page-block-everything"

    /// Whether the engine may carry out a navigation. Only two ever are: the wrapper, which
    /// the app loads into the main frame first, and the frame's own document, once.
    /// Anything a page asks for after that is refused, whatever it is.
    struct NavigationGate: Equatable {
        private(set) var hasLoadedWrapper = false
        private(set) var hasLoadedFrame = false

        mutating func allows(url: String?, isMainFrame: Bool) -> Bool {
            if isMainFrame, !hasLoadedWrapper, url == "about:blank" {
                hasLoadedWrapper = true
                return true
            }
            if !isMainFrame, hasLoadedWrapper, !hasLoadedFrame, url == "about:srcdoc" {
                hasLoadedFrame = true
                return true
            }
            return false
        }
    }

    // MARK: Guards

    /// Runs in the page, in every frame, before any of the page's own scripts.
    ///
    /// - Peer connections are taken away: they send packets that no content policy governs.
    /// - A click made by a script, on a link or inside one, has its effect prevented, by a
    ///   listener put on the clicked node itself, so it holds for a link that is not in the
    ///   document or is inside a shadow tree. The originals of the patched functions are
    ///   out of the page's reach, and a new frame is patched before the page can use it.
    /// - Shadow trees are always open, so the guard beside the page sees a link in one.
    /// - The functions that parse markup with shadow trees in it are taken away.
    static let pageScript = """
        (function () {
          var take = function (owner, name) {
            try { Object.defineProperty(owner, name, { value: undefined, writable: false, configurable: false }); } catch (e) {}
          };
          ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel", "RTCSessionDescription", "RTCIceCandidate"]
            .forEach(function (name) { take(window, name); });
          var stop = function (event) { event.preventDefault(); };
          var isInLink = function (node) {
            for (var n = node, i = 0; n && i < 1000; i++) {
              if (n.localName === "a" || n.localName === "area") return true;
              n = n.parentNode || n.host || null;
            }
            return false;
          };
          var guard = function (node) {
            try { if (isInLink(node)) node.addEventListener("click", stop, { capture: true, once: true }); } catch (e) {}
          };
          var fix = function (owner, name, value) {
            try { Object.defineProperty(owner, name, { value: value, writable: false, configurable: false }); } catch (e) {}
          };
          var click = HTMLElement.prototype.click;
          var dispatch = EventTarget.prototype.dispatchEvent;
          var attach = Element.prototype.attachShadow;
          fix(HTMLElement.prototype, "click", function () { guard(this); return click.call(this); });
          fix(EventTarget.prototype, "dispatchEvent", function (event) {
            if (event && event.type === "click") guard(this);
            return dispatch.call(this, event);
          });
          fix(Element.prototype, "attachShadow", function (init) {
            var open = Object.assign({}, init);
            open.mode = "open";
            return attach.call(this, open);
          });
          take(Element.prototype, "setHTMLUnsafe");
          take(ShadowRoot.prototype, "setHTMLUnsafe");
          take(Document, "parseHTMLUnsafe");
        })();
        """

    /// The name the guard beside the page reports under.
    static let messageName = "localAgentPage"

    /// Runs beside the page, in every frame, in a world of its own: the page's scripts
    /// cannot see it, change it or call what it calls.
    ///
    /// - A click on a link is not followed, unless the link only moves within the page. If
    ///   it was the user who clicked, the app is told where the link leads.
    /// - The frame's document reports its height whenever it changes, so the view can be
    ///   as tall as the page.
    static let guardScript = """
        (function () {
          var tell = function (message) {
            try { window.webkit.messageHandlers.\(messageName).postMessage(message); } catch (e) {}
          };
          window.addEventListener("click", function (event) {
            var path = event.composedPath ? event.composedPath() : [];
            for (var i = 0; i < path.length; i++) {
              var node = path[i];
              if (node && (node.localName === "a" || node.localName === "area")) {
                var written = (node.getAttribute && (node.getAttribute("href") || node.getAttribute("xlink:href"))) || "";
                if (written.charAt(0) === "#") return;
                event.preventDefault();
                if (event.isTrusted) tell({ link: String(node.href && node.href.baseVal !== undefined ? node.href.baseVal : node.href || written) });
                return;
              }
            }
          }, true);
          // Only the page's own frame says how tall it is: not the wrapper, and not a frame
          // the page made inside itself.
          if (window.top === window || window.parent !== window.top) return;
          var report = function () {
            var root = document.documentElement;
            if (root) tell({ height: Math.ceil(root.getBoundingClientRect().height) });
          };
          var watch = function () {
            if (!document.documentElement) return;
            try { new ResizeObserver(report).observe(document.documentElement); } catch (e) {}
            report();
          };
          document.addEventListener("DOMContentLoaded", watch);
          window.addEventListener("load", report);
        })();
        """

    // MARK: What the guard reports

    /// How tall the view is before the page has said how tall it is.
    static let defaultHeight = 240.0
    /// The page is shown at its full height, within these bounds. Past the upper one a
    /// page is cut off; it is there so a page that grows without end cannot.
    static let heightRange = 24.0...12_000.0

    /// Something the guard beside the page told the app.
    enum Report: Equatable {
        /// The frame's document is this tall, in points, within `heightRange`.
        case height(Double)
        /// The user clicked a link that leads here. Only the kinds of link the transcript
        /// lets a user open anywhere are reported (`InlineText.clickableSchemes`).
        case link(URL)
    }

    /// Reads a message from the guard. A message from anywhere but the page's frame, or of
    /// any other shape, is nothing.
    static func report(from body: Any, isMainFrame: Bool) -> Report? {
        guard let message = body as? [String: Any] else { return nil }
        if let link = message["link"] as? String {
            return InlineText.clickableURL(link).map(Report.link)
        }
        guard !isMainFrame, let height = (message["height"] as? NSNumber)?.doubleValue, height.isFinite else {
            return nil
        }
        return .height(min(max(height, heightRange.lowerBound), heightRange.upperBound))
    }

    /// The script that makes the wrapper's frame as tall as the page. Run in the wrapper,
    /// which is the app's own document.
    static func resizeScript(height: Double) -> String {
        "document.getElementById('\(frameID)').style.height = '\(Int(height.rounded(.up)))px';"
    }
}
