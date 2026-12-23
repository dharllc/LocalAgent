import AgentTools
import AppCore
import Foundation
import Observation

/// The skills as the whole app sees them: what the skills folder holds, read again whenever
/// it changes, in the app or outside it. One for the app, shared by every chat and by
/// Settings. See docs/spec/skills.md.
///
/// Which skills are switched on is not here: that is a preference (`Preferences.skillChoice`).
/// Nothing is saved by this object and nothing is logged. A skill is saved by the store.
@MainActor
@Observable
public final class SkillDirectory {
    /// A request to show Settings > Skills, counted so that asking twice is seen twice.
    struct SettingsRequest: Hashable {
        var count = 0
        /// The skill to select there, if one is meant.
        var skillName: String?
    }

    static let noStoreMessage = "This copy of LocalAgent has no skills folder."

    /// Where the skills are kept. `nil` for an environment that has none, as most tests
    /// have: no skill is then offered, and neither of the skill tools.
    public nonisolated let store: (any SkillStore)?

    /// Every folder of the skills folder, usable or not, sorted by name.
    private(set) var entries: [SkillEntry] = []
    private(set) var hasLoaded = false
    private(set) var settingsRequest = SettingsRequest()
    /// The last request Settings acted on, kept here for the reason
    /// `ServerDirectory` keeps its own: the window's view model may be made anew.
    @ObservationIgnored private var handledSettingsRequest = 0
    @ObservationIgnored private var firstLoad: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?

    public nonisolated init(store: (any SkillStore)?) {
        self.store = store
    }

    /// A directory with no skills and nowhere to keep one.
    public nonisolated static func empty() -> SkillDirectory {
        SkillDirectory(store: nil)
    }

    // MARK: Following

    /// Reads the skills, and from then on reads them again whenever the store says they
    /// may have changed. Does nothing the second time.
    public func start() {
        guard firstLoad == nil else { return }
        // Subscribed before the first read, so a change made in between is not missed.
        let changes = store?.changes()
        let first = Task { await reload() }
        firstLoad = first
        following = Task { [weak self] in
            await first.value
            guard let changes else { return }
            for await _ in changes { await self?.reload() }
        }
    }

    /// Waits until the skills have been read once, starting to follow if need be.
    public func loaded() async {
        start()
        await firstLoad?.value
    }

    isolated deinit {
        following?.cancel()
    }

    func reload() async {
        entries = await store?.skills() ?? []
        hasLoaded = true
    }

    // MARK: Reading

    /// The skills folder, for showing in the Finder. `nil` when there is none.
    nonisolated var folder: URL? { store?.folder }

    /// Whether this copy of the app has skills at all. The app has. An environment that was
    /// given no skills folder (most tests) shows nothing of them: no page in Settings and
    /// nothing in a chat's Tools menu.
    nonisolated var isAvailable: Bool { store != nil }

    func entry(_ name: String) -> SkillEntry? {
        entries.first { $0.name == name }
    }

    /// The skills an agent chat's next turn offers under `choice`: the ones that can be
    /// used and are switched on.
    func offered(_ choice: SkillChoice) -> [SkillEntry] {
        entries.filter { $0.isUsable && !choice.switchedOff.contains($0.name) }
    }

    /// What a saved agent chat with a working folder is offered of skills under `choice`,
    /// for the estimate of what skills cost in every prompt.
    func offer(_ choice: SkillChoice) -> SkillOffer {
        guard store != nil else { return SkillOffer() }
        let skills = offered(choice).map { OfferedSkill(name: $0.name, description: $0.description) }
        var tools: [SkillTool] = skills.isEmpty ? [] : [.useSkill]
        if choice.allowsSaving { tools += entries.isEmpty ? [.saveSkill] : [.saveSkill, .removeSkill] }
        return SkillOffer(skills: skills, tools: tools)
    }

    // MARK: Changing

    // The user's own changes, made in Settings. Each is read back before it returns, so
    // that the list shows it at once.

    /// Writes a skill's `SKILL.md` (`SkillStore.save`).
    @discardableResult
    func save(_ text: String, replacing expected: String?) async throws(SkillStoreError) -> String {
        let name = try await requireStore().save(text, replacing: expected)
        await reload()
        return name
    }

    /// Reads a folder that is to be added as a skill.
    func inspect(_ source: URL) async throws(SkillStoreError) -> SkillSource {
        try await requireStore().inspect(source)
    }

    /// The skill folders inside a folder that is not one itself (`SkillStore.skillFolders`).
    func skillFolders(below folder: URL) async -> [String] {
        await store?.skillFolders(below: folder) ?? []
    }

    /// Copies a folder in as a skill (`SkillStore.importSkill`).
    @discardableResult
    func importSkill(from source: URL, replacing expected: String?) async throws(SkillStoreError) -> String {
        let name = try await requireStore().importSkill(from: source, replacing: expected)
        await reload()
        return name
    }

    /// Removes a skill's folder.
    func remove(_ name: String) async throws(SkillStoreError) {
        try await requireStore().remove(name)
        await reload()
    }

    private func requireStore() throws(SkillStoreError) -> any SkillStore {
        guard let store else { throw .failed(Self.noStoreMessage) }
        return store
    }

    // MARK: Settings

    /// Asks for Settings > Skills to be shown, on this skill if one is given. The window
    /// is opened by the view that asked.
    func requestSettings(for skillName: String? = nil) {
        settingsRequest = SettingsRequest(count: settingsRequest.count + 1, skillName: skillName)
    }

    /// Whether this request is new to Settings. Asking marks it as acted on.
    func take(_ request: SettingsRequest) -> Bool {
        guard request.count != handledSettingsRequest else { return false }
        handledSettingsRequest = request.count
        return true
    }
}
