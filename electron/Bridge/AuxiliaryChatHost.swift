import AppKit

/// Places isolated WebKit pages over the rectangles reserved for them by the trusted
/// renderer. Model HTML never becomes part of the privileged chat document. Everything
/// else in a chat window, the inspector and the generation settings included, is drawn by
/// the renderer from the chat's snapshot.
@MainActor
final class ElectronChatHost {
    private weak var view: NSView?
    private var pages: [String: ElectronHTMLPage] = [:]

    var nativeWindow: NSWindow? { view?.window }

    init(view: NSView) {
        self.view = view
    }

    func close() {
        pages.values.forEach { $0.close() }
        pages.removeAll()
    }

    func layout(_ values: [String: Any], emit: @escaping ElectronAux.Emit) -> [String: Any] {
        guard let view else { return [:] }
        let specifications = values["pages"] as? [[String: Any]] ?? []
        var visible = Set<String>()
        var heights: [String: Double] = [:]
        var failed: [String] = []

        for spec in specifications {
            guard let id = spec["id"] as? String, !id.isEmpty,
                let area = Self.rect(spec),
                let clipY = Self.number("clipY", spec), let clipHeight = Self.number("clipHeight", spec),
                clipHeight > 0
            else { continue }
            let transcript = CGRect(x: area.minX, y: clipY, width: area.width, height: clipHeight)
            let clipped = area.intersection(transcript).intersection(
                CGRect(origin: .zero, size: view.bounds.size)
            )
            guard !clipped.isEmpty, !clipped.isNull else { continue }
            let page: ElectronHTMLPage
            if let existing = pages[id] {
                page = existing
            } else {
                guard spec["html"] is String else { continue }
                page = ElectronHTMLPage(id: id, emit: emit) { [weak self] url in self?.confirmLink(url) }
                pages[id] = page
                view.addSubview(page.clip, positioned: .above, relativeTo: nil)
            }
            visible.insert(id)
            page.clip.frame = localFrame(clipped, in: view)
            // clip is flipped: a partly scrolled page has a negative offset within it.
            page.canvas.frame = CGRect(
                x: area.minX - clipped.minX,
                y: area.minY - clipped.minY,
                width: area.width,
                height: area.height
            )
            if let html = spec["html"] as? String { page.show(html) }
            heights[id] = page.height
            if page.failed { failed.append(id) }
        }

        for id in Set(pages.keys).subtracting(visible) { pages.removeValue(forKey: id)?.close() }
        return ["heights": heights, "failed": failed]
    }

    func confirmLink(_ url: URL) {
        guard let window = view?.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Open this link in your browser?"
        alert.informativeText = url.absoluteString
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
        }
    }

    private static func number(_ name: String, _ values: [String: Any]) -> CGFloat? {
        guard let value = values[name] as? Double, value.isFinite else { return nil }
        return value
    }

    private static func rect(_ values: [String: Any]) -> CGRect? {
        guard let x = number("x", values), let y = number("y", values),
            let width = number("width", values), let height = number("height", values),
            width > 0, height > 0
        else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// DOM coordinates are in CSS pixels with top-left origin. The window uses the
    /// default zoom factor of one, so they correspond to AppKit points on every display.
    private func localFrame(_ rect: CGRect, in view: NSView) -> CGRect {
        let bounds = view.bounds
        return CGRect(
            x: bounds.minX + rect.minX,
            y: view.isFlipped ? bounds.minY + rect.minY : bounds.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }
}

@MainActor
private final class ElectronHTMLPage {
    let clip = PageClip()
    let canvas = NSView()
    private let controller = HTMLPageController()
    private(set) var height = HTMLPage.defaultHeight
    private(set) var failed = false

    init(id: String, emit: @escaping ElectronAux.Emit, openLink: @escaping (URL) -> Void) {
        clip.clipsToBounds = true
        clip.addSubview(canvas)
        clip.scroll = { left, top in emit("pageScroll", ["id": id, "left": left, "top": top]) }
        controller.onReport = { [weak self] report in
            guard let self else { return }
            switch report {
            case .height(let points):
                guard points != height else { return }
                height = points
                emit("pageLayout", ["id": id, "height": points])
            case .link(let url): openLink(url)
            }
        }
        controller.onFailure = { [weak self] in
            self?.failed = true
            emit("pageLayout", ["id": id, "failed": true])
        }
    }

    func show(_ html: String) {
        controller.show(html, in: canvas)
    }

    func close() {
        controller.onReport = { _ in }
        controller.onFailure = {}
        controller.close()
        clip.removeFromSuperview()
    }

    /// The page's own WKWebView passes scrolling to its container. Give the movement
    /// back to the DOM transcript, which owns the scroll position of the conversation.
    final class PageClip: NSView {
        var scroll: ((CGFloat, CGFloat) -> Void)?
        override var isFlipped: Bool { true }
        override func scrollWheel(with event: NSEvent) {
            let line: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            scroll?(-event.scrollingDeltaX * line, -event.scrollingDeltaY * line)
        }
    }
}
