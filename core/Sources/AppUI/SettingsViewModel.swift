import AppCore
import Foundation
import Observation

/// The deletions offered in Settings > Privacy. Each is confirmed first.
enum PrivacyAction: String, CaseIterable, Identifiable {
    case deleteAllChats
    case deleteAllAnalytics
    case deleteEverything

    var id: String { rawValue }

    var buttonTitle: String {
        switch self {
        case .deleteAllChats: "Delete All Chats…"
        case .deleteAllAnalytics: "Delete All Analytics…"
        case .deleteEverything: "Delete Everything…"
        }
    }

    var explanation: String {
        switch self {
        case .deleteAllChats: "Removes every saved chat. Speed metrics are kept."
        case .deleteAllAnalytics: "Removes the speed metrics recorded for every response. Chats are kept."
        case .deleteEverything:
            "Removes saved chats, metrics, generation settings, system prompts, model aliases and choices, saved “always allow” folder permissions, "
                + "the MCP servers with their tools' permissions, and your skills. " + Self.taskWarning
        }
    }

    private static let taskWarning =
        "This also deletes scheduled tasks, their runs and files in their own folders, plus screenshot organizer settings "
        + "and history. External working folders, filed screenshots and phone pairings remain."

    var confirmationMessage: String {
        let warning = "This cannot be undone."
        return self == .deleteEverything ? explanation + " " + warning : warning
    }

    var confirmationTitle: String {
        switch self {
        case .deleteAllChats: "Delete all chats?"
        case .deleteAllAnalytics: "Delete all analytics?"
        case .deleteEverything: "Delete everything?"
        }
    }

    var confirmLabel: String {
        switch self {
        case .deleteAllChats: "Delete All Chats"
        case .deleteAllAnalytics: "Delete All Analytics"
        case .deleteEverything: "Delete Everything"
        }
    }

    var doneMessage: String {
        switch self {
        case .deleteAllChats: "All chats were deleted."
        case .deleteAllAnalytics: "All analytics were deleted."
        case .deleteEverything: "The listed data was deleted."
        }
    }

    var deletesChats: Bool { self != .deleteAllAnalytics }
}

/// The tabs of the Settings window, in the order they are shown.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case models
    case agent
    case servers
    case skills
    case privacy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .models: "Models"
        case .agent: "Agent"
        case .servers: "MCP Servers"
        case .skills: "Skills"
        case .privacy: "Privacy"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .models: "shippingbox"
        case .agent: "wrench.and.screwdriver"
        case .servers: "puzzlepiece.extension"
        case .skills: "book.closed"
        case .privacy: "hand.raised"
        }
    }
}

/// The Settings window: General, Models, Privacy, and the Agent, MCP Servers and Skills
/// tabs' own models.
@MainActor
@Observable
final class SettingsViewModel {
    static let deleteFailure = "Deletion did not finish. Some data may already be gone."

    @ObservationIgnored private let session: AppSession
    @ObservationIgnored private(set) var applyTask: Task<Void, Never>?
    @ObservationIgnored private(set) var deleteTask: Task<Void, Never>?
    let preferences: Preferences
    let installedModels: InstalledModelsViewModel
    /// What the Models tab's list opens on: the settings of every model, and of each.
    let generation: GenerationSettingsViewModel
    /// The Agent tab.
    let agent: AgentSettingsViewModel
    /// The MCP Servers tab.
    let servers: MCPSettingsViewModel
    /// The Skills tab.
    let skills: SkillsSettingsViewModel

    /// The tab that is showing.
    var selectedTab = SettingsTab.general

    /// The model folders in effect, as absolute paths.
    private(set) var folders: [String] = []
    /// The catalog's own folders: what "Reset to Default" goes back to.
    private(set) var defaultFolders: [String] = []
    private(set) var isLoaded = false
    /// The deletion waiting for confirmation.
    private(set) var pendingAction: PrivacyAction?
    private(set) var isDeleting = false
    /// The outcome of the last deletion, shown under the buttons.
    private(set) var statusMessage: String?
    /// Whether the folder chooser is showing.
    var isChoosingFolder = false

    init(session: AppSession) {
        self.session = session
        preferences = session.environment.preferences
        installedModels = InstalledModelsViewModel(environment: session.environment)
        generation = GenerationSettingsViewModel(environment: session.environment)
        agent = AgentSettingsViewModel(environment: session.environment)
        servers = MCPSettingsViewModel(environment: session.environment, pasteboard: session.pasteboard)
        skills = SkillsSettingsViewModel(environment: session.environment, pasteboard: session.pasteboard)
    }

    private var environment: AppEnvironment { session.environment }

    // MARK: Tabs

    /// The latest request to show Settings > MCP Servers, made by a chat. The view hands
    /// it to ``handle(settingsRequest:)`` when the window appears and whenever it changes.
    var settingsRequest: ServerDirectory.SettingsRequest { environment.servers.settingsRequest }

    /// Shows the MCP Servers tab for a request that has not been acted on yet, and selects
    /// the server it names, if it names one. A request already acted on does nothing, so
    /// opening Settings again later does not go back to that tab.
    func handle(settingsRequest request: ServerDirectory.SettingsRequest) {
        guard environment.servers.take(request) else { return }
        selectedTab = .servers
        if let serverID = request.serverID {
            servers.select(serverID)
        }
    }

    /// Whether Settings has a Skills tab: only in a copy of the app that has skills.
    var showsSkills: Bool { environment.skills.isAvailable }

    /// The latest request to show Settings > Skills, made by a chat.
    var skillsRequest: SkillDirectory.SettingsRequest { environment.skills.settingsRequest }

    /// Shows the Skills tab for a request that has not been acted on yet, and selects the
    /// skill it names, if it names one.
    func handle(skillsRequest request: SkillDirectory.SettingsRequest) {
        guard environment.skills.take(request) else { return }
        selectedTab = .skills
        if let name = request.skillName {
            skills.select(name)
        }
    }

    /// The latest request to show one section, made by a chat's Defaults… or Model
    /// Folders… button. The view hands it to ``handle(tabRequest:)`` when the window
    /// appears and whenever it changes.
    var tabRequest: SettingsTabRequests.Request { environment.settingsTabs.latest }

    /// Shows the section a request asks for, if it has not been acted on yet.
    func handle(tabRequest request: SettingsTabRequests.Request) {
        guard let tab = environment.settingsTabs.take(request) else { return }
        selectedTab = tab
    }

    // MARK: Models

    var usesDefaultFolders: Bool { preferences.modelFolders.isEmpty }

    var idleUnload: IdleUnloadPreference {
        get { preferences.idleUnload }
        set {
            preferences.idleUnload = newValue
            apply { await $0.inference.setIdleUnloadInterval(newValue.interval) }
        }
    }

    /// How many chats may write a response at once. A change applies at once: a higher
    /// number lets chats that wait start, and a lower one lets those running finish.
    var responsesAtOnce: Int {
        get { preferences.responsesAtOnce }
        set {
            preferences.responsesAtOnce = newValue
            apply { await $0.inference.setResponsesAtOnce(newValue) }
        }
    }

    /// Reads the folders in effect. If the preferences were never applied at launch, the
    /// catalog still has its own folders, and those are the defaults.
    func load() async {
        if let known = preferences.defaultModelFolders {
            defaultFolders = known
        } else {
            defaultFolders = await environment.catalog.folders().map(\.path)
            preferences.defaultModelFolders = defaultFolders
        }
        folders = usesDefaultFolders ? defaultFolders : preferences.modelFolders
        isLoaded = true
    }

    func displayPath(_ path: String) -> String {
        ModelPickerViewModel.abbreviate(path, home: NSHomeDirectory())
    }

    func chooseFolder() {
        isChoosingFolder = true
    }

    /// The folder chooser finished. A cancelled or failed choice changes nothing. Where the
    /// chooser was is not left in preferences, whatever was chosen.
    func folderChosen(_ result: Result<URL, any Error>) {
        preferences.forgetOpenPanelFolder()
        if case .success(let url) = result {
            addFolder(url)
        }
    }

    func addFolder(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard !folders.contains(path) else { return }
        setFolders(folders + [path])
    }

    /// Removing the last folder goes back to the defaults: the app always looks somewhere.
    func removeFolder(_ path: String) {
        setFolders(folders.filter { $0 != path })
    }

    func resetFolders() {
        setFolders([])
    }

    private func setFolders(_ requested: [String]) {
        // Until the defaults are known there is nothing safe to fall back to.
        guard isLoaded else { return }
        let effective = requested.isEmpty ? defaultFolders : requested
        preferences.modelFolders = effective == defaultFolders ? [] : effective
        folders = effective
        let urls = effective.map { URL(fileURLWithPath: $0, isDirectory: true) }
        apply { await $0.catalog.setFolders(urls) }
    }

    /// Pushes a change to a service. Changes are applied one after another, in the order
    /// they were made, so the last one made is the one that sticks.
    private func apply(_ change: @escaping @Sendable (AppEnvironment) async -> Void) {
        let previous = applyTask
        let environment = environment
        applyTask = Task {
            await previous?.value
            await change(environment)
        }
    }

    // MARK: Privacy

    func request(_ action: PrivacyAction) {
        statusMessage = nil
        pendingAction = action
    }

    func cancelPendingAction() {
        pendingAction = nil
    }

    /// Whether the confirmation is showing. Dismissing it cancels the deletion.
    var isConfirming: Bool {
        get { pendingAction != nil }
        set {
            if !newValue {
                pendingAction = nil
            }
        }
    }

    /// The user confirmed. Windows showing chats move to a new chat before the chats go, so
    /// nothing writes to a deleted chat afterwards.
    func confirmPendingAction() {
        guard let action = pendingAction, !isDeleting else { return }
        pendingAction = nil
        isDeleting = true
        deleteTask = Task {
            await perform(action)
            isDeleting = false
        }
    }

    private func perform(_ action: PrivacyAction) async {
        guard action.deletesChats else { return await erase(action) }
        // Chats are closed first and cannot be opened again until they are gone, so
        // nothing writes to a deleted chat afterwards.
        await session.deleteAllChats { await self.erase(action) }
    }

    private func erase(_ action: PrivacyAction) async {
        do {
            switch action {
            case .deleteAllChats: try await environment.eraser.deleteAllChats()
            case .deleteAllAnalytics: try await environment.eraser.deleteAllAnalytics()
            case .deleteEverything:
                // A model setting still being saved must not land after the deletion.
                await generation.saveTask?.value
                // Nor may a server, or a tool's permission. The deletion takes its turn
                // among the changes to the servers, whichever window asked for them: the
                // one being saved is finished first and deleted with the rest, the ones
                // waiting are dropped, and the servers are then read again, which has the
                // manager stop their processes and forget them.
                try await environment.servers.eraseEverything(using: environment.eraser)
                // The defaults live in preferences, not the database. They go too: the
                // default system prompt is text the user typed, and the default working
                // folder names a folder the user worked in.
                preferences.resetGenerationDefaults()
                preferences.resetModelChoices()
                preferences.defaultWorkingFolder = nil
                // The skills went with the rest (the eraser removes their folders). Which
                // of them were switched off is forgotten too: those are their names.
                preferences.resetSkills()
                await environment.skills.reload()
            }
            statusMessage = action.doneMessage
        } catch {
            statusMessage = Self.deleteFailure
        }
        await generation.load()
        await session.reloadSidebars()
    }
}
