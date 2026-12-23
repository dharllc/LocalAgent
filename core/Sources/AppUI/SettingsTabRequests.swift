import Observation

/// Asks for Settings to show one section: what a chat's **Defaults…** (Generation) and
/// **Model Folders…** (Models) buttons do (docs/spec/ui.md, "Settings"). The view that asks
/// opens the window; this says which section it should show. MCP Servers and Skills have
/// requests of their own, which also name what to select there (`ServerDirectory`,
/// `SkillDirectory`).
@MainActor
@Observable
public final class SettingsTabRequests {
    /// A request, counted so that asking twice is seen twice.
    struct Request: Hashable {
        var count = 0
        var tab: SettingsTab?
    }

    private(set) var latest = Request()
    @ObservationIgnored private var handled = 0

    public nonisolated init() {}

    /// Asks for Settings to show this section.
    func request(_ tab: SettingsTab) {
        latest = Request(count: latest.count + 1, tab: tab)
    }

    /// The section a request asks for, the first time Settings sees it. A request already
    /// acted on gives nothing, so opening Settings again later does not go back to it.
    func take(_ request: Request) -> SettingsTab? {
        guard request.count != handled else { return nil }
        handled = request.count
        return request.tab
    }
}
