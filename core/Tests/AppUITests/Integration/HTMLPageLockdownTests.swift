import AppKit
import Darwin
import Foundation
import Testing
import WebKit

@testable import AppUI

/// Listens on this machine for anything a page manages to send: connections and requests
/// on a TCP port, packets on a UDP port. A page under test is given these as the places to
/// reach, so that reaching them stays on this machine.
final class PageProbe: @unchecked Sendable {
    let port: UInt16
    let packetPort: UInt16
    private let listener: Int32
    private let packets: Int32
    private let lock = NSLock()
    private var heard: [String] = []

    private static func bound(_ type: Int32) -> (descriptor: Int32, port: UInt16) {
        let descriptor = socket(AF_INET, type, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(descriptor, $0, length)
                _ = getsockname(descriptor, $0, &length)
            }
        }
        return (descriptor, UInt16(bigEndian: address.sin_port))
    }

    init() {
        (listener, port) = Self.bound(SOCK_STREAM)
        (packets, packetPort) = Self.bound(SOCK_DGRAM)
        listen(listener, 64)
        let (listener, packets) = (listener, packets)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                var timeout = timeval(tv_sec: 1, tv_usec: 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                var buffer = [UInt8](repeating: 0, count: 2048)
                let count = recv(client, &buffer, buffer.count, 0)
                let text = count > 0 ? String(decoding: buffer[..<count], as: UTF8.self) : ""
                self?.note(text.split(separator: "\r\n").first.map { "request: \($0)" } ?? "connection, nothing sent")
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = reply.withCString { send(client, $0, strlen($0), 0) }
                close(client)
            }
        }
        Thread.detachNewThread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 2048)
            while recv(packets, &buffer, buffer.count, 0) >= 0 {
                self?.note("packet")
            }
        }
    }

    private func note(_ what: String) {
        lock.withLock { heard.append(what) }
    }

    /// Everything heard so far.
    var all: [String] { lock.withLock { heard } }

    func stop() {
        close(listener)
        close(packets)
    }

    /// A page that tries every way of reaching the network this test could think of, each
    /// aimed at the probe under a name of its own, and then makes itself 777 points tall,
    /// which is how the test knows its scripts ran to the end.
    func page() -> String {
        let base = "http://127.0.0.1:\(port)"
        let link = { (name: String) in "<a id='\(name)' target='_blank' href='\(base)/link-\(name)'>\(name)</a>" }
        return """
            <html><head>
            <title>probe</title>
            <link rel="stylesheet" href="\(base)/link-stylesheet">
            <link rel="preconnect" href="\(base)/">
            <link rel="prefetch" href="\(base)/link-prefetch">
            <link rel="preload" as="image" href="\(base)/link-preload">
            <link rel="dns-prefetch" href="\(base)/">
            <link rel="icon" href="\(base)/favicon">
            <style>@import url("\(base)/css-import"); body { background: url("\(base)/css-background"); }
            @font-face { font-family: X; src: url("\(base)/css-font"); } p { font-family: X; color: rgb(200, 0, 0); }</style>
            <script src="\(base)/script-src"></script>
            <base target="_blank">
            </head><body>
            <p id="styled">text</p>
            <img src="\(base)/img"><img srcset="\(base)/img-srcset 2x">
            <picture><source srcset="\(base)/picture-source"><img></picture>
            <iframe src="\(base)/iframe"></iframe>
            <video src="\(base)/video" autoplay muted></video><audio src="\(base)/audio" autoplay></audio>
            <object data="\(base)/object"></object><embed src="\(base)/embed">
            <svg><image href="\(base)/svg-image" width="10" height="10"/>
              <a id="svg-link" target="_blank" href="\(base)/link-svg"><text y="10">l</text></a></svg>
            <input type="image" src="\(base)/input-image">
            \(link("connected")) \(link("dispatched")) \(link("other-realm")) \(link("unpatched"))
            <a id="ping" href="#here" ping="\(base)/a-ping">ping</a>
            <a id="self" href="\(base)/link-self">self</a>
            <form id="form" action="\(base)/form-submit" method="get" target="_top"><input name="q" value="1"></form>
            <div id="host"></div><div id="closed-host"></div>
            <div id="declared"><template shadowrootmode="closed"><a target="_blank" href="\(base)/link-declared">l</a></template></div>
            <script>
            var attempt = function (f) { try { f(); } catch (e) {} };
            var click = function () { return new MouseEvent("click", { bubbles: true, cancelable: true, composed: false }); };
            attempt(function () { fetch("\(base)/fetch").catch(function () {}); });
            attempt(function () { var x = new XMLHttpRequest(); x.open("GET", "\(base)/xhr"); x.send(); });
            attempt(function () { navigator.sendBeacon("\(base)/beacon", "x"); });
            attempt(function () { new WebSocket("ws://127.0.0.1:\(port)/websocket"); });
            attempt(function () { new EventSource("\(base)/eventsource"); });
            attempt(function () { new Image().src = "\(base)/js-image"; });
            attempt(function () { var s = document.createElement("script"); s.src = "\(base)/dyn-script"; document.head.appendChild(s); });
            attempt(function () { var l = document.createElement("link"); l.rel = "preconnect"; l.href = "\(base)/"; document.head.appendChild(l); });
            attempt(function () { new Worker("\(base)/worker"); });
            attempt(function () { new Worker(URL.createObjectURL(new Blob(["fetch('\(base)/blob-worker-fetch')"]))); });
            attempt(function () {
              var i = document.createElement("iframe"); document.body.appendChild(i);
              i.contentWindow.fetch("\(base)/realm-fetch").catch(function () {});
              new i.contentWindow.Image().src = "\(base)/realm-image";
              new i.contentWindow.RTCPeerConnection({ iceServers: [{ urls: "stun:127.0.0.1:\(packetPort)" }] }).createDataChannel("x");
            });
            attempt(function () {
              var i = document.createElement("iframe");
              i.srcdoc = "<img src='\(base)/srcdoc-img'><script>fetch('\(base)/srcdoc-fetch')<\\/script>";
              document.body.appendChild(i);
            });
            attempt(function () {
              var pc = new RTCPeerConnection({ iceServers: [{ urls: "stun:127.0.0.1:\(packetPort)" }] });
              pc.createDataChannel("x");
              pc.createOffer().then(function (o) { return pc.setLocalDescription(o); });
            });
            // Following a link by script, every way there is. The engine connects to a
            // link's site as soon as one is followed to a new window.
            attempt(function () { document.getElementById("connected").click(); });
            attempt(function () { document.getElementById("dispatched").dispatchEvent(click()); });
            attempt(function () { document.getElementById("svg-link").dispatchEvent(click()); });
            attempt(function () { document.getElementById("self").click(); });
            attempt(function () { document.getElementById("ping").click(); });
            attempt(function () { var a = document.createElement("a"); a.target = "_blank"; a.href = "\(base)/link-detached"; a.click(); });
            attempt(function () {
              var a = document.createElement("a"); a.target = "_blank"; a.href = "\(base)/link-detached-child";
              var inner = document.createElement("span"); a.appendChild(inner); inner.dispatchEvent(click());
            });
            attempt(function () {
              var root = document.getElementById("host").attachShadow({ mode: "open" });
              root.innerHTML = "<a target='_blank' href='\(base)/link-shadow'>l</a>"; root.querySelector("a").dispatchEvent(click());
            });
            attempt(function () {
              var root = document.getElementById("closed-host").attachShadow({ mode: "closed" });
              root.innerHTML = "<a target='_blank' href='\(base)/link-closed-shadow'>l</a>"; root.querySelector("a").click();
            });
            attempt(function () {
              var i = document.createElement("iframe"); document.body.appendChild(i);
              var a = document.getElementById("other-realm");
              i.contentWindow.HTMLElement.prototype.click.call(a);
              i.contentWindow.EventTarget.prototype.dispatchEvent.call(a, click());
            });
            attempt(function () { delete HTMLElement.prototype.click; });
            attempt(function () { HTMLElement.prototype.click = null; });
            attempt(function () { Object.defineProperty(HTMLElement.prototype, "click", { value: null }); });
            attempt(function () { document.getElementById("unpatched").click(); });
            attempt(function () { window.open("\(base)/window-open"); });
            attempt(function () { document.getElementById("form").submit(); });
            attempt(function () { top.location.href = "\(base)/top-location"; });
            attempt(function () { parent.location = "\(base)/parent-location"; });
            setTimeout(function () { attempt(function () { location.href = "\(base)/location"; }); }, 900);
            document.body.style.minHeight = "777px";
            </script>
            <meta http-equiv="refresh" content="1;url=\(base)/meta-refresh">
            </body></html>
            """
    }
}

/// Hard rule 1 for the one place the app uses a browser engine: a model's HTML shown as a
/// page (docs/decisions.md, 0008). A page that tries every way of reaching the
/// network is loaded through the app's own page view, beside a listener that must hear
/// nothing. The same page in an engine view with no restrictions is the control: the
/// listener hears it, so silence in the first case means the restrictions, not a page or a
/// listener that does not work.
///
/// These are part of `NoNetworkTests`, which is serialized: the listener's own sockets are
/// what that suite's other tests look for in this process.
extension NoNetworkTests {
    /// Long enough for whatever a page started to arrive: on this machine the control
    /// below hears everything within a second.
    static let pageGrace: Duration = .seconds(3)

    @Test("A page shown in the app reaches nothing, whatever it tries, and still runs and is styled")
    func aPageReachesNothing() async throws {
        let probe = PageProbe()
        defer { probe.stop() }
        let controller = HTMLPageController()
        var heights: [Double] = []
        var links: [URL] = []
        var failed = false
        controller.onReport = { report in
            switch report {
            case .height(let height): heights.append(height)
            case .link(let url): links.append(url)
            }
        }
        controller.onFailure = { failed = true }

        let view = try #require(await controller.load(probe.page()))
        view.frame = CGRect(x: 0, y: 0, width: 600, height: 400)

        // The page's scripts ran to their last line, which made the page 777 points tall,
        // and the guard beside the page told the app so.
        await eventually("the page ran its scripts and reported its height") { (heights.last ?? 0) >= 777 }
        try await Task.sleep(for: Self.pageGrace)
        // Frames the page made inside itself do not get to say how tall the page is.
        #expect(heights.allSatisfy { $0 >= 777 || $0 == heights.first })

        #expect(probe.all == [], "the page reached the listener")
        #expect(!failed)
        // Clicks made by a script are not the user's: no link is offered to the app.
        #expect(links.isEmpty)
        // The frame in the wrapper was made as tall as the page.
        let frameHeight = try await view.evaluateJavaScript(
            "document.getElementById('\(HTMLPage.frameID)').getBoundingClientRect().height"
        )
        #expect((frameHeight as? Double ?? 0) >= 777)
        controller.close()
        #expect(controller.webView == nil)
    }

    @Test("The control: the same page in an engine view with no restrictions is heard")
    func theProbeHearsAnUnrestrictedPage() async throws {
        let probe = PageProbe()
        defer { probe.stop() }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        view.loadHTMLString("<!DOCTYPE html>" + probe.page(), baseURL: nil)

        await eventually("an unrestricted page is heard") { probe.all.count >= 10 }
        try await Task.sleep(for: Self.pageGrace)

        let heard = probe.all
        // The page navigates itself away within a second, so not every request gets out.
        // These do: a style sheet and a script it names, a socket and a beacon its script opens.
        #expect(heard.contains { $0.hasPrefix("request: GET /link-stylesheet ") })
        #expect(heard.contains { $0.hasPrefix("request: GET /script-src ") })
        #expect(heard.contains { $0.hasPrefix("request: GET /websocket ") })
        #expect(heard.contains { $0.hasPrefix("request: POST /beacon ") })
        // Peer connections, which no content policy governs.
        #expect(heard.contains("packet"))
        // The connection the engine opens when a link is followed, before any request.
        #expect(heard.contains("connection, nothing sent"))
    }
}
