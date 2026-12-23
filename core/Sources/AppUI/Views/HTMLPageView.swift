import AppKit
import WebKit

/// Owns one page's engine view: makes it with every restriction in place, loads the page,
/// refuses whatever the page then asks the engine for, and passes on what the guard beside
/// the page reports.
@MainActor
final class HTMLPageController: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    /// The rule list that blocks every load, compiled once for the app. `nil` if the
    /// engine would not compile it, in which case no page is shown.
    static let blockEverything = Task { @MainActor () -> WKContentRuleList? in
        try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: HTMLPage.rulesIdentifier,
            encodedContentRuleList: HTMLPage.blockEverythingRules
        )
    }

    var onReport: (HTMLPage.Report) -> Void = { _ in }
    var onFailure: () -> Void = {}
    private(set) var webView: WKWebView?
    private var gate = HTMLPage.NavigationGate()
    private var shown: String?
    private var loading: Task<Void, Never>?

    /// Shows `html` in `container`. Does nothing if that is what is showing already.
    func show(_ html: String, in container: NSView) {
        guard html != shown else { return }
        shown = html
        loading?.cancel()
        loading = Task {
            guard let view = await load(html), !Task.isCancelled else { return }
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.subviews.forEach { $0.removeFromSuperview() }
            container.addSubview(view)
        }
    }

    /// Makes the engine view, if there is none yet, and loads `html` into it as a page.
    ///
    /// - Returns: The view, or `nil` when the rule list is not available: a page is never
    ///   loaded into an engine that has not been told to block every load.
    @discardableResult
    func load(_ html: String) async -> WKWebView? {
        guard let rules = await Self.blockEverything.value else {
            onFailure()
            return nil
        }
        let view = webView ?? makeWebView(rules: rules)
        webView = view
        gate = HTMLPage.NavigationGate()
        view.loadHTMLString(HTMLPage.wrapperDocument(for: html), baseURL: nil)
        return view
    }

    func close() {
        loading?.cancel()
        webView?.stopLoading()
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        webView?.removeFromSuperview()
        webView = nil
    }

    private func makeWebView(rules: WKContentRuleList) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // In memory only: nothing about a page is written to disk, in either privacy mode.
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let content = configuration.userContentController
        content.add(rules)
        let beside = WKContentWorld.world(name: HTMLPage.messageName)
        content.addUserScript(
            WKUserScript(
                source: HTMLPage.pageScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            )
        )
        content.addUserScript(
            WKUserScript(
                source: HTMLPage.guardScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: beside
            )
        )
        // Only the guard's world can reach the app. The page's own scripts cannot.
        content.add(WeakMessageHandler(self), contentWorld: beside, name: HTMLPage.messageName)

        let view = PageWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsLinkPreview = false
        view.allowsBackForwardNavigationGestures = false
        view.allowsMagnification = false
        return view
    }

    // MARK: What the page asks the engine for

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // A navigation with no frame to go to is one to a new window: not the main frame.
        let isMainFrame = action.targetFrame?.isMainFrame ?? false
        return gate.allows(url: action.request.url?.absoluteString, isMainFrame: isMainFrame) ? .allow : .cancel
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    /// A page never gets the camera or the microphone, and the user is not asked.
    func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .deny
    }

    // MARK: What the guard reports

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let report = HTMLPage.report(from: message.body, isMainFrame: message.frameInfo.isMainFrame) else {
            return
        }
        if case .height(let height) = report {
            webView?.evaluateJavaScript(HTMLPage.resizeScript(height: height), completionHandler: nil)
        }
        onReport(report)
    }
}

/// Passes the guard's messages on without keeping the controller alive: the engine holds
/// on to its message handlers.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// The engine's view, as part of the transcript: the page is as tall as its content, so
/// scrolling over it scrolls the transcript, and it has no menu of things to do with what
/// is under the pointer (several of which fetch).
private final class PageWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        menu.removeAllItems()
    }
}
