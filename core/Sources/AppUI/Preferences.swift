import AgentTools
import AppCore
import AppKit
import Foundation
import Observation

/// Light, dark, or whatever the system is using.
public enum AppearancePreference: String, CaseIterable, Sendable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// What to set as the app's appearance. `nil` follows the system.
    @MainActor public var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// How long a model stays in memory after its last response.
public enum IdleUnloadPreference: Hashable, Sendable, Identifiable {
    case minutes(Int)
    case never

    public static let `default` = IdleUnloadPreference.minutes(15)

    /// The choices offered in Settings.
    public static let choices: [IdleUnloadPreference] = [
        .minutes(5), .minutes(15), .minutes(30), .minutes(60), .never,
    ]

    public var id: Int { storedValue }

    /// What `InferenceServing.setIdleUnloadInterval` takes. `nil` means never unload.
    public var interval: Duration? {
        switch self {
        case .minutes(let minutes): .seconds(minutes * 60)
        case .never: nil
        }
    }

    public var label: String {
        switch self {
        case .minutes(60): "1 hour"
        case .minutes(let minutes): "\(minutes) minutes"
        case .never: "Never"
        }
    }

    /// Minutes, with 0 standing for "never".
    var storedValue: Int {
        switch self {
        case .minutes(let minutes): minutes
        case .never: 0
        }
    }

    init(storedValue: Int) {
        self = storedValue > 0 ? .minutes(storedValue) : .never
    }
}

/// How many chats may write a response at the same time. More wait their turn. See
/// docs/spec/inference.md, "Model lifecycle".
public enum ResponsesAtOnce {
    public static let `default` = 3

    /// The choices offered in Settings.
    public static let choices = [1, 2, 3, 4]

    /// A stored value that is one of the choices, or the default.
    static func choice(_ stored: Int?) -> Int {
        stored.flatMap { choices.contains($0) ? $0 : nil } ?? Self.default
    }
}

/// User preferences, kept in macOS user defaults.
///
/// Preferences hold no conversation content: no drafts, titles, or message text, in either
/// privacy mode. The chat-adjacent values are the last model used, which is a model
/// identifier, and the defaults from Settings > Models: default sampling values and a
/// default system prompt, which the user typed there for every chat. Nothing set inside a
/// chat is ever copied here; a chat's own settings and system prompt live in its store.
/// For agent chats it keeps the step limits, the tools turned off in Settings > Agent, and
/// one folder: the working folder last chosen in a saved chat, which new agent chats start
/// with. An anonymous chat's folder is never written here, and neither is a list of recent
/// folders or a permission. That one folder is the only location kept: where an attached
/// file was is never written, and the folder the system's open panel would remember by
/// itself is removed (`forgetOpenPanelFolder()`). For skills it keeps the names of the ones
/// switched off and whether the agent may save one; the skills themselves are files
/// (docs/spec/skills.md). It also remembers whether to show the menu-bar icon.
@MainActor
@Observable
public final class Preferences {
    enum Key {
        static let appearance = "appearance"
        static let defaultSessionType = "defaultSessionType"
        static let showStatsLine = "showStatsLine"
        static let displayThinking = "displayThinking"
        static let renderHTML = "renderHTML"
        static let modelFolders = "modelFolders"
        static let idleUnloadMinutes = "idleUnloadMinutes"
        static let responsesAtOnce = "responsesAtOnce"
        static let lastModel = "lastModel"
        static let defaultGenerationSettings = "defaultGenerationSettings"
        static let defaultSystemPrompt = "defaultSystemPrompt"
        static let stepLimits = "toolStepLimits"
        static let disabledTools = "disabledTools"
        static let imageModel = "imageModel"
        static let videoModel = "videoModel"
        static let modelAliases = "modelAliases"
        static let disabledModels = "disabledModels"
        static let defaultWorkingFolder = "defaultWorkingFolder"
        static let disabledSkills = "disabledSkills"
        static let agentSavesSkills = "agentSavesSkills"
        static let showMenuBarIcon = "showMenuBarIcon"
    }

    @ObservationIgnored private let defaults: UserDefaults

    public var appearance: AppearancePreference {
        didSet { defaults.set(appearance.rawValue, forKey: Key.appearance) }
    }

    /// The mode for new chat windows, chosen in General settings or in a saved chat.
    public var defaultSessionType: SessionType {
        didSet { defaults.set(defaultSessionType.rawValue, forKey: Key.defaultSessionType) }
    }

    /// Whether the stats line is shown under each finished response.
    public var showStatsLine: Bool {
        didSet { defaults.set(showStatsLine, forKey: Key.showStatsLine) }
    }

    /// Whether a response's thinking is on show while the model is still thinking. Either
    /// way it folds away behind its "Thinking" toggle once the answer is there.
    public var displayThinking: Bool {
        didSet { defaults.set(displayThinking, forKey: Key.displayThinking) }
    }

    /// Whether HTML in a response is shown as the document it describes. Each block has a
    /// switch that goes to its code and back; this is where the switch starts.
    public var renderHTML: Bool {
        didSet { defaults.set(renderHTML, forKey: Key.renderHTML) }
    }

    /// Absolute paths of the model folders. Empty means "use the catalog's defaults".
    public var modelFolders: [String] {
        didSet { defaults.set(modelFolders, forKey: Key.modelFolders) }
    }

    public var idleUnload: IdleUnloadPreference {
        didSet { defaults.set(idleUnload.storedValue, forKey: Key.idleUnloadMinutes) }
    }

    /// How many chats may write a response at once: one of `ResponsesAtOnce.choices`.
    public var responsesAtOnce: Int {
        didSet { defaults.set(responsesAtOnce, forKey: Key.responsesAtOnce) }
    }

    /// The model most recently chosen or used. New chats start with it.
    public var lastModel: ModelRef? {
        didSet { defaults.set(lastModel.map(Self.encode), forKey: Key.lastModel) }
    }

    /// The user's own default generation settings: what they changed from the app defaults.
    /// Saved as JSON; nothing is saved while it is empty.
    public var defaultGenerationSettings: GenerationSettingsOverrides {
        didSet {
            let json = try? JSONEncoder().encode(defaultGenerationSettings)
            let stored = defaultGenerationSettings.isEmpty ? nil : json.map { String(decoding: $0, as: UTF8.self) }
            defaults.set(stored, forKey: Key.defaultGenerationSettings)
        }
    }

    /// The system prompt for chats that have none of their own and whose model has none
    /// saved. Empty means no system prompt; nothing is saved while it is empty.
    public var defaultSystemPrompt: String {
        didSet {
            defaults.set(defaultSystemPrompt.isEmpty ? nil : defaultSystemPrompt, forKey: Key.defaultSystemPrompt)
        }
    }

    /// The step limit the user chose for an agent chat's turn (Settings > Agent), by
    /// `SessionType.rawValue`. A type with no entry uses the app's default, so nothing is
    /// saved until the limit is changed. These are numbers; nothing about a chat or a folder.
    public var stepLimits: [String: Int] {
        didSet { defaults.set(stepLimits.isEmpty ? nil : stepLimits, forKey: Key.stepLimits) }
    }

    /// The tools turned off in Settings > Agent, by `ToolKind.rawValue`. Empty, and not
    /// saved, while every tool is on, so a tool added later starts on. These are the names
    /// of tools; nothing about a chat or a folder.
    public var disabledTools: [String] {
        didSet { defaults.set(disabledTools.isEmpty ? nil : disabledTools, forKey: Key.disabledTools) }
    }

    /// Settings > Models, keyed by source folder and repository so a revision update keeps the user's choices.
    private(set) var modelAliases: [String: String] {
        didSet { defaults.set(modelAliases.isEmpty ? nil : modelAliases, forKey: Key.modelAliases) }
    }

    private(set) var disabledModels: Set<String> {
        didSet { defaults.set(disabledModels.isEmpty ? nil : disabledModels.sorted(), forKey: Key.disabledModels) }
    }

    /// The preferred image model's settings key. Older versions saved its repository name.
    public var imageModel: String? {
        didSet { defaults.set(imageModel, forKey: Key.imageModel) }
    }

    var videoModel: String? {
        didSet { defaults.set(videoModel, forKey: Key.videoModel) }
    }

    /// The working folder a new agent chat starts with: the one most recently chosen in a
    /// saved chat, as its session named it (absolute, symbolic links resolved). It stays
    /// until another is chosen or "Delete Everything". `nil`, and not saved, until a folder
    /// has been chosen. An anonymous chat reads it and never sets it.
    public var defaultWorkingFolder: String? {
        didSet { defaults.set(defaultWorkingFolder, forKey: Key.defaultWorkingFolder) }
    }

    /// The Mac and phone offer the same default. A moved or deleted directory
    /// stays in preferences but is unavailable until it exists again.
    var existingDefaultWorkingFolder: String? {
        guard let folder = defaultWorkingFolder else { return nil }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue ? folder : nil
    }

    /// The skills switched off in Settings > Skills, by name. Empty, and not saved, while
    /// every skill is on, so a skill added later starts on. A name stays listed when its
    /// skill is removed, so that the skill comes back off if it is added again; "Delete
    /// Everything" forgets them.
    public var disabledSkills: [String] {
        didSet { defaults.set(disabledSkills.isEmpty ? nil : disabledSkills, forKey: Key.disabledSkills) }
    }

    /// Whether an agent chat offers the model `save_skill` (Settings > Skills). On unless
    /// the user turned it off. An anonymous chat never offers it, whatever this says.
    public var agentSavesSkills: Bool {
        didSet { defaults.set(agentSavesSkills, forKey: Key.agentSavesSkills) }
    }

    /// Whether the app's icon is in the menu bar.
    public var showMenuBarIcon: Bool {
        didSet { defaults.set(showMenuBarIcon, forKey: Key.showMenuBarIcon) }
    }

    /// The catalog's own folders, captured by `AppEnvironment.applyPreferences()`. Runtime
    /// state only; never saved.
    public var defaultModelFolders: [String]?

    /// - Parameter defaults: The suite to read and write. Tests pass their own.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = defaults.string(forKey: Key.appearance).flatMap(AppearancePreference.init) ?? .system
        defaultSessionType =
            defaults.string(forKey: Key.defaultSessionType).flatMap(SessionType.init(rawValue:)) ?? .chat
        showStatsLine = defaults.object(forKey: Key.showStatsLine) as? Bool ?? true
        displayThinking = defaults.object(forKey: Key.displayThinking) as? Bool ?? true
        renderHTML = defaults.object(forKey: Key.renderHTML) as? Bool ?? true
        modelFolders = defaults.stringArray(forKey: Key.modelFolders) ?? []
        idleUnload = (defaults.object(forKey: Key.idleUnloadMinutes) as? Int).map(IdleUnloadPreference.init) ?? .default
        responsesAtOnce = ResponsesAtOnce.choice(defaults.object(forKey: Key.responsesAtOnce) as? Int)
        lastModel = defaults.dictionary(forKey: Key.lastModel).flatMap(Self.decode)
        defaultGenerationSettings =
            defaults.string(forKey: Key.defaultGenerationSettings).flatMap(Self.decodeSettings) ?? .init()
        defaultSystemPrompt = defaults.string(forKey: Key.defaultSystemPrompt) ?? ""
        stepLimits = Self.currentStepLimits(defaults.dictionary(forKey: Key.stepLimits) ?? [:])
        disabledTools = defaults.stringArray(forKey: Key.disabledTools) ?? []
        modelAliases = defaults.dictionary(forKey: Key.modelAliases) as? [String: String] ?? [:]
        disabledModels = Set(defaults.stringArray(forKey: Key.disabledModels) ?? [])
        imageModel = defaults.string(forKey: Key.imageModel)
        videoModel = defaults.string(forKey: Key.videoModel)
        defaultWorkingFolder = defaults.string(forKey: Key.defaultWorkingFolder)
        disabledSkills = defaults.stringArray(forKey: Key.disabledSkills) ?? []
        agentSavesSkills = defaults.object(forKey: Key.agentSavesSkills) as? Bool ?? true
        showMenuBarIcon = defaults.object(forKey: Key.showMenuBarIcon) as? Bool ?? true
    }

    // MARK: Models

    func isModelEnabled(_ ref: ModelRef) -> Bool {
        !disabledModels.contains(ref.settingsKey)
    }

    func setModel(_ ref: ModelRef, enabled: Bool) {
        if enabled {
            disabledModels.remove(ref.settingsKey)
        } else {
            disabledModels.insert(ref.settingsKey)
        }
    }

    func setAlias(_ text: String, for ref: ModelRef) {
        // Keep spaces while typing a multiword alias. An empty field restores the repository name.
        modelAliases[ref.settingsKey] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    func modelName(_ ref: ModelRef, compact: Bool = false) -> String {
        modelAliases[ref.settingsKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (compact ? ref.shortName : ref.repoID)
    }

    func preferredImageModel(in models: [ModelDescriptor]) -> ModelDescriptor? {
        let enabled = models.filter { $0.isImageModel && isModelEnabled($0.ref) }
        return enabled.first { $0.ref.settingsKey == imageModel || $0.ref.repoID == imageModel } ?? enabled.first
    }

    func preferredVideoModel(in models: [ModelDescriptor]) -> ModelDescriptor? {
        let enabled = models.filter { $0.isVideoModel && isModelEnabled($0.ref) }
        guard var model = enabled.first(where: { $0.ref.settingsKey == videoModel }) ?? enabled.first,
            let encoder = model.videoEncoders.first(where: { isModelEnabled($0.ref) })
        else { return nil }
        model.videoEncoders = [encoder]
        model.memoryBytes = encoder.pairMemoryBytes
        return model
    }

    func resetModelChoices() {
        modelAliases = [:]
        disabledModels = []
        imageModel = nil
        videoModel = nil
    }

    // MARK: Tools

    /// The tools a tool chat offers the model: every tool that is not turned off, in the
    /// order they are listed. A saved name that is not a tool is ignored.
    public var enabledTools: [ToolKind] {
        ToolKind.allCases.filter { !disabledTools.contains($0.rawValue) }
    }

    /// Whether an agent chat is offered `generate_image` when an image model is installed.
    /// On unless the user turned it off. It is kept in the same list as the tools that are
    /// off, under the tool's name.
    public var isImageToolEnabled: Bool { !disabledTools.contains(ImageTool.name) }

    /// Whether an agent chat is offered `generate_video` when a video model is installed
    /// with its text encoder. On unless the user turned it off, and kept as the image tool's is.
    public var isVideoToolEnabled: Bool { !disabledTools.contains(VideoTool.name) }

    /// Turns every tool not in `tools` off, and the image tool and the video tool on or off.
    /// Applies from the next turn of every tool chat.
    public func setEnabledTools(_ tools: Set<ToolKind>, imageTool: Bool = true, videoTool: Bool = true) {
        disabledTools =
            ToolKind.allCases.filter { !tools.contains($0) }.map(\.rawValue) + (imageTool ? [] : [ImageTool.name])
            + (videoTool ? [] : [VideoTool.name])
    }

    // MARK: Skills

    /// Which skills the next turn of an agent chat may use, and whether it may save one:
    /// read at the start of each turn, so a change applies from the next message.
    public var skillChoice: SkillChoice {
        SkillChoice(switchedOff: Set(disabledSkills), allowsSaving: agentSavesSkills)
    }

    /// Whether a skill is switched on. Every skill is, until it is switched off.
    public func isSkillOn(_ name: String) -> Bool {
        !disabledSkills.contains(name)
    }

    /// Switches a skill on or off, for every agent chat, from its next turn.
    public func setSkill(_ name: String, isOn: Bool) {
        var names = disabledSkills.filter { $0 != name }
        if !isOn { names.append(name) }
        disabledSkills = names
    }

    /// Goes back to every skill on and saving allowed. Part of "Delete Everything".
    public func resetSkills() {
        disabledSkills = []
        agentSavesSkills = true
    }

    // MARK: Step limits

    /// How many steps a turn of this session type may take before the chat asks whether to
    /// go on: the user's setting, or the session type's default. Always within
    /// `ToolSessionProfile.stepLimitRange` for an agent chat; a plain chat has no steps.
    public func stepLimit(for sessionType: SessionType) -> Int {
        let range = ToolSessionProfile.stepLimitRange
        let limit = stepLimits[sessionType.rawValue] ?? ToolSessionProfile(sessionType).stepLimit
        return sessionType == .chat ? 0 : min(max(limit, range.lowerBound), range.upperBound)
    }

    /// Sets the step limit of an agent chat's turn, kept within the allowed range. Setting
    /// the default removes the saved value. A plain chat has no steps and is ignored.
    public func setStepLimit(_ limit: Int, for sessionType: SessionType) {
        guard sessionType != .chat else { return }
        let range = ToolSessionProfile.stepLimitRange
        let limit = min(max(limit, range.lowerBound), range.upperBound)
        stepLimits[sessionType.rawValue] = limit == ToolSessionProfile(sessionType).stepLimit ? nil : limit
    }

    /// The saved step limits as they are read today. There used to be two tool session
    /// types; a limit saved for the coding agent, which the agent chat took its default
    /// from, is the agent's now, unless one was saved for the agent since. The old
    /// entries are left out, and are gone from the defaults the next time a limit is saved.
    static func currentStepLimits(_ stored: [String: Any]) -> [String: Int] {
        var limits = stored.compactMapValues { $0 as? Int }
        let carried = limits[SessionType.formerCodingAgentRawValue]
        for former in SessionType.formerToolRawValues { limits[former] = nil }
        if let carried, limits[SessionType.agent.rawValue] == nil { limits[SessionType.agent.rawValue] = carried }
        return limits
    }

    /// Whether any step limit differs from the app's default.
    public var hasCustomStepLimits: Bool { !stepLimits.isEmpty }

    /// Goes back to the app's default step limits.
    public func resetStepLimits() {
        stepLimits = [:]
    }

    /// Goes back to the app's own defaults and no default system prompt. Part of "Delete
    /// Everything".
    public func resetGenerationDefaults() {
        defaultGenerationSettings = .init()
        defaultSystemPrompt = ""
    }

    /// The keys under which the system's open panel keeps the folder it last showed. They
    /// are AppKit's, not the app's: `NSOSPLastRootDirectory` is the one macOS 27 writes, as
    /// a bookmark; the other two are what earlier versions of the panel used.
    static let openPanelFolderKeys = ["NSOSPLastRootDirectory", "NSNavLastRootDirectory", "NSNavLastCurrentDirectory"]

    /// Removes what the system's open panel remembers about where it last was.
    ///
    /// The panel keeps the folder it last showed in the app's preferences, so that the next
    /// one opens there, whatever chat it was shown for. For this app that is a record of
    /// where an attached file was, which is kept nowhere, and of a folder chosen in an
    /// anonymous chat, which is written nowhere either (docs/spec/attachments.md,
    /// "Privacy"). It is removed whenever a chooser closes, whatever was chosen, and at
    /// launch.
    ///
    /// The one folder the app does keep is its own, written by the app and not by the
    /// panel: ``defaultWorkingFolder``, the folder last chosen in a saved chat. This
    /// leaves it alone.
    public func forgetOpenPanelFolder() {
        for key in Self.openPanelFolderKeys {
            defaults.removeObject(forKey: key)
        }
    }

    private static func decodeSettings(_ json: String) -> GenerationSettingsOverrides? {
        try? JSONDecoder().decode(GenerationSettingsOverrides.self, from: Data(json.utf8))
    }

    private static func encode(_ ref: ModelRef) -> [String: String] {
        ["sourceFolder": ref.sourceFolder, "repoID": ref.repoID, "revision": ref.revision]
    }

    private static func decode(_ stored: [String: Any]) -> ModelRef? {
        guard
            let sourceFolder = stored["sourceFolder"] as? String,
            let repoID = stored["repoID"] as? String,
            let revision = stored["revision"] as? String
        else { return nil }
        return ModelRef(sourceFolder: sourceFolder, repoID: repoID, revision: revision)
    }
}
