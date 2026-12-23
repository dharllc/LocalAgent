import AppKit
import Combine

/// AppKit surfaces used from a Chromium chat window. All of them share the AppSession
/// that owns that window's conversation, database, inference service and permissions.
@MainActor
final class ElectronAux: NSObject {
    typealias Emit = (String, [String: Any]) -> Void

    private let session: AppSession
    private let chats: ElectronChats
    private let emit: Emit
    private var hosts: [String: ElectronChatHost] = [:]
    private var statusItem: NSStatusItem?
    private var statusObservation: NSKeyValueObservation?
    private var subscription: AnyCancellable?
    /// The other windows the renderer draws.
    private lazy var surfaces = ElectronSurfaces(session: session, emit: emit) { [chats, emit] id in
        // A chat is only ever live in one window: the one that shows it comes forward.
        if let window = chats.window(showing: id) {
            emit("focus", ["window": window])
        } else {
            emit("openWindow", ["anonymous": false, "chatID": id.uuidString])
        }
    }

    init(session: AppSession, chats: ElectronChats, showWindows: Bool, emit: @escaping Emit) {
        self.session = session
        self.chats = chats
        self.emit = emit
        super.init()
        NSApplication.shared.appearance = session.environment.preferences.appearance.nsAppearance
        // A hidden test run still exercises the preference without changing the Mac's menu bar.
        guard showWindows else { return }
        subscription = session.menuBar.$showsIcon.sink { [weak self] shown in
            self?.updateStatusItem(shown: shown)
        }
    }

    /// The native view comes exclusively from Electron's main process.
    func attach(window: String, view: NSView) {
        close(window: window)
        // The main process restores only saved chat IDs. AppKit must never preserve a
        // screenshot of a Chromium transcript or of an in-memory anonymous draft.
        if chats.chat(for: window)?.isAnonymous == true {
            view.window?.appearance = NSAppearance(named: .darkAqua)
        }
        view.window?.isRestorable = false
        view.window?.disableSnapshotRestoration()
        hosts[window] = ElectronChatHost(view: view)
    }

    /// Resolve the actual macOS tab groups, including tabs the user dragged or merged.
    /// Only the main process sees these ephemeral window keys.
    func windowGroups() -> [[String]] {
        var keys: [ObjectIdentifier: String] = [:]
        for (key, host) in hosts {
            if let window = host.nativeWindow { keys[ObjectIdentifier(window)] = key }
        }
        var seen: Set<String> = []
        return NSApplication.shared.orderedWindows.compactMap { window in
            guard let key = keys[ObjectIdentifier(window)], !seen.contains(key) else { return nil }
            let group = (window.tabbedWindows ?? [window]).compactMap { keys[ObjectIdentifier($0)] }
            seen.formUnion(group)
            return group
        }
    }

    func close(window: String) {
        hosts.removeValue(forKey: window)?.close()
    }

    func handle(_ command: String, _ args: [String: Any], window: String) async throws -> Any {
        if ElectronSurfaces.handles(command) { return try await surfaces.handle(command, args) }
        switch command {
        case "aux.pages":
            guard let host = hosts[window], chats.chat(for: window) != nil else {
                throw AuxError.noWindow
            }
            return host.layout(args) { [emit] name, payload in
                var message = payload
                message["window"] = window
                emit(name, message)
            }
        case "aux.openLink":
            guard let host = hosts[window], let text = args["url"] as? String,
                let url = InlineText.clickableURL(text)
            else { throw AuxError.invalidLink }
            host.confirmLink(url)
        default:
            throw AuxError.unknownCommand
        }
        return NSNull()
    }

    private func updateStatusItem(shown: Bool) {
        guard shown else {
            statusObservation?.invalidate()
            statusObservation = nil
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            return
        }

        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            statusItem = item
            item.button?.image = NSImage(
                systemSymbolName: "text.bubble",
                accessibilityDescription: "LocalAgent"
            )
            item.button?.setAccessibilityLabel("LocalAgent")
            item.button?.toolTip = "LocalAgent"
            item.behavior = .removalAllowed
            statusObservation = item.observe(\.isVisible, options: [.new]) { [weak self] _, change in
                guard change.newValue == false else { return }
                Task { @MainActor in
                    guard let self, self.statusItem?.isVisible == false else { return }
                    self.session.menuBar.iconWasInserted(false)
                }
            }
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "New Chat", action: #selector(newChat), keyEquivalent: "").target = self
        menu.addItem(
            withTitle: "New Zero Retention Chat",
            action: #selector(newAnonymousChat),
            keyEquivalent: ""
        ).target = self
        menu.addItem(withTitle: "Analytics", action: #selector(openAnalytics), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit LocalAgent", action: #selector(quit), keyEquivalent: "").target =
            self
        statusItem?.menu = menu
    }

    @objc private func newChat() { emit("openWindow", ["anonymous": false]) }
    @objc private func newAnonymousChat() { emit("openWindow", ["anonymous": true]) }
    // Settings and Analytics are windows the renderer draws: the main process opens them.
    @objc private func openAnalytics() { emit("openSurface", ["surface": "analytics"]) }
    @objc private func openSettings() { emit("openSurface", ["surface": "settings"]) }
    @objc private func quit() { emit("quit", [:]) }
}

private enum AuxError: Error {
    case noWindow, invalidLink, unknownCommand
}
