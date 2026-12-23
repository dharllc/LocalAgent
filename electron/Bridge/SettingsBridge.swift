import AgentTools
import AppCore
import AppKit
import Foundation
import Observation

/// The Settings window, for a renderer that draws it itself.
///
/// It holds a `SettingsViewModel` for as long as the renderer's window is open, and does for
/// it what a view would: runs a tab's task while that tab is showing, follows a chat's
/// request for the MCP Servers or the Skills tab and shows the system's folder chooser.
@MainActor
final class ElectronSettings {
    private enum Choosing: String {
        case modelFolder, skillFolder
    }

    let session: AppSession
    let markdown = ElectronMarkdown()
    private let snapshots: SurfaceSnapshots
    private var model: SettingsViewModel?
    /// The tab whose task is running, and the task: what `.task` on a tab's view is.
    private var shownTab: SettingsTab?
    private var tabTask: Task<Void, Never>?
    private var panel: NSOpenPanel?
    private var choosing: Choosing?

    init(session: AppSession, emit: @escaping ElectronSurfaces.Emit) {
        self.session = session
        snapshots = SurfaceSnapshots(surface: "settings", emit: emit)
    }

    /// What the folder chooser is open for, while it is open.
    var choosingName: String? { choosing?.rawValue }

    // MARK: The window

    private func open(tab: SettingsTab?) async {
        if let model {
            if let tab { select(tab, in: model) }
            return
        }
        let model = session.makeSettings()
        self.model = model
        if let tab { select(tab, in: model) }
        follow(model)
        await model.load()
    }

    private func close() {
        guard model != nil else { return }
        tabTask?.cancel()
        tabTask = nil
        shownTab = nil
        panel?.cancel(nil)
        model = nil
        snapshots.forget()
    }

    private func select(_ tab: SettingsTab, in model: SettingsViewModel) {
        // Settings has a Skills tab only in a copy of the app that has skills.
        guard tab != .skills || model.showsSkills else { return }
        model.selectedTab = tab
    }

    /// What `SettingsContent` does with `onChange`: a chat's request for the MCP Servers
    /// or the Skills tab is taken when the window opens and whenever one is made, and the
    /// tab that is showing has its task.
    private func follow(_ model: SettingsViewModel) {
        guard self.model === model else { return }
        let (servers, skills) = withObservationTracking {
            _ = model.selectedTab
            return (model.settingsRequest, model.skillsRequest)
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model else { return }
                self.follow(model)
            }
        }
        model.handle(settingsRequest: servers)
        model.handle(skillsRequest: skills)
        show(model.selectedTab, of: model)
    }

    /// Runs what the tab's view runs while it is on screen, and ends what the tab before
    /// it was running.
    private func show(_ tab: SettingsTab, of model: SettingsViewModel) {
        guard tab != shownTab else { return }
        shownTab = tab
        tabTask?.cancel()
        switch tab {
        case .models:
            // A model's line opens on what is set for it, so the list and the settings follow
            // the model folders together.
            tabTask = Task {
                async let settings: Void = model.generation.run()
                await model.installedModels.run()
                await settings
            }
        case .agent:
            tabTask = Task { await model.agent.run() }
        case .servers:
            model.servers.refreshStatistics()
            tabTask = Task { await model.servers.run() }
        case .skills:
            tabTask = Task { await model.skills.load() }
        case .general, .privacy:
            tabTask = nil
        }
    }

    // MARK: Commands

    func handle(_ command: String, _ args: SurfaceArguments) async throws -> Any {
        switch command {
        case "settings.open":
            let tab = try args.optionalString("tab").map { name -> SettingsTab in
                guard let tab = SettingsTab(rawValue: name) else { throw SurfaceError.badArguments }
                return tab
            }
            await open(tab: tab)
            return model?.selectedTab.rawValue ?? ""
        case "settings.close":
            close()
            return NSNull()
        default:
            break
        }
        guard let model else { throw SurfaceError.closed }
        switch command {
        case "settings.snapshot":
            return snapshots.read { makeSnapshot(model) }
        case "settings.selectTab":
            guard let tab = SettingsTab(rawValue: try args.string("tab")), tab != .skills || model.showsSkills
            else { throw SurfaceError.badArguments }
            model.selectedTab = tab
            show(tab, of: model)
        case let name where name.hasPrefix("settings.general."):
            try general(name, args, model.preferences)
        case let name where name.hasPrefix("settings.models."):
            try await models(name, args, model)
        case let name where name.hasPrefix("settings.generation."):
            try await generation(name, args, model.generation)
        case let name where name.hasPrefix("settings.agent."):
            try await agent(name, args, model.agent)
        case let name where name.hasPrefix("settings.servers."):
            try await servers(name, args, model.servers)
        case let name where name.hasPrefix("settings.skills."):
            guard model.showsSkills else { throw SurfaceError.unknownCommand }
            try await skills(name, args, model)
        case let name where name.hasPrefix("settings.privacy."):
            try await privacy(name, args, model)
        default:
            throw SurfaceError.unknownCommand
        }
        return NSNull()
    }

    private func general(_ command: String, _ args: SurfaceArguments, _ preferences: Preferences) throws {
        switch command {
        case "settings.general.setAppearance":
            guard let appearance = AppearancePreference(rawValue: try args.string("value")) else {
                throw SurfaceError.badArguments
            }
            preferences.appearance = appearance
            NSApplication.shared.appearance = appearance.nsAppearance
        case "settings.general.setDefaultSessionType":
            guard let type = SessionType(rawValue: try args.string("value")) else { throw SurfaceError.badArguments }
            preferences.defaultSessionType = type
        case "settings.general.setShowMenuBarIcon": preferences.showMenuBarIcon = try args.bool("on")
        case "settings.general.setShowStatsLine": preferences.showStatsLine = try args.bool("on")
        case "settings.general.setDisplayThinking": preferences.displayThinking = try args.bool("on")
        case "settings.general.setRenderHTML": preferences.renderHTML = try args.bool("on")
        default: throw SurfaceError.unknownCommand
        }
    }

    private func models(_ command: String, _ args: SurfaceArguments, _ model: SettingsViewModel) async throws {
        switch command {
        case "settings.models.addFolder":
            choose(.modelFolder, for: model)
            return
        case "settings.models.addFolderPath":
            // Only the main process sends this, for a folder it resolved itself.
            model.addFolder(try args.path("path"))
        case "settings.models.removeFolder": model.removeFolder(try args.string("path"))
        case "settings.models.resetFolders": model.resetFolders()
        case "settings.models.setEnabled", "settings.models.setAlias":
            let key = try args.string("key")
            guard let ref = model.installedModels.installed.first(where: { $0.ref.settingsKey == key })?.ref else {
                throw SurfaceError.badArguments
            }
            if command == "settings.models.setEnabled" {
                model.preferences.setModel(ref, enabled: try args.bool("on"))
            } else {
                model.preferences.setAlias(try args.string("text"), for: ref)
            }
        case "settings.models.setImageModel":
            let key = try args.string("key")
            guard model.installedModels.imageOptions.contains(where: { $0.id == key }) else {
                throw SurfaceError.badArguments
            }
            model.preferences.imageModel = key
        case "settings.models.setVideoModel":
            let key = try args.string("key")
            guard model.installedModels.videoOptions.contains(where: { $0.id == key }) else {
                throw SurfaceError.badArguments
            }
            model.preferences.videoModel = key
        case "settings.models.setIdleUnload":
            let minutes = try args.int("minutes")
            guard let choice = IdleUnloadPreference.choices.first(where: { $0.id == minutes }) else {
                throw SurfaceError.badArguments
            }
            model.idleUnload = choice
        case "settings.models.setResponsesAtOnce":
            let count = try args.int("count")
            guard ResponsesAtOnce.choices.contains(count) else { throw SurfaceError.badArguments }
            model.responsesAtOnce = count
        default: throw SurfaceError.unknownCommand
        }
        await model.applyTask?.value
    }

    private func generation(
        _ command: String,
        _ args: SurfaceArguments,
        _ model: GenerationSettingsViewModel
    ) async throws {
        var editor = model.editor
        var prompt = model.systemPromptEditor
        switch command {
        case "settings.generation.setScope":
            guard let key = try args.optionalString("model") else {
                model.scope = .defaults
                return
            }
            guard model.choices.contains(where: { $0.key == key }) else { throw SurfaceError.badArguments }
            model.scope = .model(key)
            return
        case "settings.generation.setValue":
            switch try setting(args) {
            case .temperature: editor.temperature = try args.double("value")
            case .topP: editor.topP = try args.double("value")
            case .repetitionPenalty: editor.repetitionPenalty = try args.double("value")
            case .maxTokens: editor.maxTokens = try args.int("value")
            case .contextWindow: editor.contextWindow = try args.int("value")
            case .seed: editor.seed = try seed(args)
            case .topK: throw SurfaceError.badArguments
            }
            model.editor = editor
        case "settings.generation.setEnabled":
            let isOn = try args.bool("on")
            switch try setting(args) {
            case .repetitionPenalty: editor.isRepetitionPenaltyOn = isOn
            case .maxTokens: editor.isMaxTokensOn = isOn
            case .contextWindow: editor.isContextWindowOn = isOn
            case .seed: editor.isSeedOn = isOn
            case .temperature, .topP, .topK: throw SurfaceError.badArguments
            }
            model.editor = editor
        case "settings.generation.reset":
            editor.reset(try setting(args))
            model.editor = editor
        case "settings.generation.resetAll":
            if model.canReset { model.reset() }
        case "settings.generation.setSystemPrompt":
            prompt.text = try args.string("text")
            model.systemPromptEditor = prompt
        case "settings.generation.setSystemPromptOff":
            prompt.isOff = try args.bool("on")
            model.systemPromptEditor = prompt
        case "settings.generation.resetSystemPrompt":
            prompt.reset()
            model.systemPromptEditor = prompt
        default: throw SurfaceError.unknownCommand
        }
        await model.saveTask?.value
    }

    private func setting(_ args: SurfaceArguments) throws -> GenerationSetting {
        guard let setting = GenerationSetting(rawValue: try args.string("setting")),
            GenerationSettingsEditor.exposed.contains(setting)
        else { throw SurfaceError.badArguments }
        return setting
    }

    /// A seed is any 64-bit number, which JavaScript cannot hold: it travels as digits.
    private func seed(_ args: SurfaceArguments) throws -> UInt64 {
        if let text = args.values["value"] as? String, let seed = UInt64(text) { return seed }
        if let number = args.values["value"] as? Int, let seed = UInt64(exactly: number) { return seed }
        throw SurfaceError.badArguments
    }

    private func agent(_ command: String, _ args: SurfaceArguments, _ model: AgentSettingsViewModel) async throws {
        switch command {
        case "settings.agent.setTool":
            guard let tool = ToolKind(rawValue: try args.string("tool")) else { throw SurfaceError.badArguments }
            model.setTool(tool, isOn: try args.bool("on"))
        case "settings.agent.setImageTool":
            guard model.offersImageTool else { throw SurfaceError.badArguments }
            model.setImageTool(isOn: try args.bool("on"))
        case "settings.agent.setVideoTool":
            guard model.offersVideoTool else { throw SurfaceError.badArguments }
            model.setVideoTool(isOn: try args.bool("on"))
        case "settings.agent.resetTools": model.resetTools()
        case "settings.agent.revoke":
            let path = try args.string("path")
            guard model.folders.contains(path) else { break }
            model.revoke(path)
            await model.revokeTask?.value
        case "settings.agent.setStepLimit": model.setStepLimit(try args.int("value"))
        case "settings.agent.resetStepLimit": model.resetStepLimits()
        default: throw SurfaceError.unknownCommand
        }
    }

    private func servers(_ command: String, _ args: SurfaceArguments, _ model: MCPSettingsViewModel) async throws {
        switch command {
        case "settings.servers.select": model.select(try args.optionalUUID("id"))
        case "settings.servers.setEnabled": model.setEnabled(try args.bool("on"), for: try args.uuid("id"))
        case "settings.servers.tryAgain": model.tryAgain(try args.uuid("id"))
        case "settings.servers.copyDetails": model.copyDetails(of: try args.uuid("id"))
        case "settings.servers.paste": model.paste()
        case "settings.servers.copyAgentPrompt": model.copyAgentPrompt()
        case "settings.servers.add": model.beginAdding()
        case "settings.servers.revealFile": model.revealFile()
        case "settings.servers.copyPath": model.copyPath()
        case "settings.servers.test":
            // Returns once the test has begun. It can take as long as a server takes to
            // answer; the snapshot says when it is over.
            model.test(try args.uuid("id"))
            return
        case "settings.servers.edit": model.beginEditing(try args.uuid("id"))
        case "settings.servers.remove": model.requestRemoval(of: try args.uuid("id"))
        case "settings.servers.confirmRemoval": model.confirmRemoval()
        case "settings.servers.cancelRemoval": model.cancelRemoval()
        case "settings.servers.setToolOffered":
            model.setTool(try args.string("tool"), isOffered: try args.bool("on"), for: try args.uuid("id"))
        case "settings.servers.setToolPermission":
            let mode: PermissionMode
            switch try args.string("mode") {
            case "ask": mode = .ask
            case "alwaysAllow": mode = .alwaysAllow
            default: throw SurfaceError.badArguments
            }
            model.setPermission(mode, for: .init(serverID: try args.uuid("id"), name: try args.string("tool")))
        case let name where name.hasPrefix("settings.servers.editor."):
            guard model.isEditorPresented else { break }
            try serverEditor(name, args, model)
        case "settings.servers.import.begin":
            // Only the main process sends this: the paste sheet opened on text it was
            // given, with the clipboard left unread.
            model.beginImport()
            if let text = try args.optionalString("text") { model.importText = text }
        case "settings.servers.import.setText":
            guard model.isImportPresented else { break }
            model.importText = try args.string("text")
        case "settings.servers.import.add":
            guard model.isImportPresented else { break }
            model.runImport()
        case "settings.servers.import.done": model.finishImport()
        default: throw SurfaceError.unknownCommand
        }
        await model.saveTask?.value
    }

    private func serverEditor(_ command: String, _ args: SurfaceArguments, _ model: MCPSettingsViewModel) throws {
        switch command {
        case "settings.servers.editor.setName": model.draft.name = try args.string("text")
        case "settings.servers.editor.setCommand": model.draft.command = try args.string("text")
        case "settings.servers.editor.addArgument": model.draft.addArgument()
        case "settings.servers.editor.setArgument":
            let id = try args.uuid("id")
            guard let index = model.draft.arguments.firstIndex(where: { $0.id == id }) else { break }
            model.draft.arguments[index].text = try args.string("text")
        case "settings.servers.editor.removeArgument": model.draft.removeArgument(try args.uuid("id"))
        case "settings.servers.editor.addVariable": model.draft.addVariable()
        case "settings.servers.editor.setVariable":
            let id = try args.uuid("id")
            guard let index = model.draft.variables.firstIndex(where: { $0.id == id }) else { break }
            if let name = try args.optionalString("name") { model.draft.variables[index].name = name }
            if let value = try args.optionalString("value") { model.draft.variables[index].value = value }
        case "settings.servers.editor.removeVariable": model.draft.removeVariable(try args.uuid("id"))
        case "settings.servers.editor.save": model.saveDraft()
        case "settings.servers.editor.cancel": model.cancelEditing()
        default: throw SurfaceError.unknownCommand
        }
    }

    private func skills(_ command: String, _ args: SurfaceArguments, _ settings: SettingsViewModel) async throws {
        let model = settings.skills
        switch command {
        case "settings.skills.select": model.select(try args.optionalString("name"))
        case "settings.skills.setOn": model.setSkill(try args.string("name"), isOn: try args.bool("on"))
        case "settings.skills.setAgentSaves": model.agentSavesSkills = try args.bool("on")
        case "settings.skills.new": model.newSkill()
        case "settings.skills.paste": model.paste()
        case "settings.skills.addFolder":
            choose(.skillFolder, for: settings)
            return
        case "settings.skills.addFolderPath":
            // Only the main process sends this, for a folder it resolved itself.
            model.add(folder: try args.path("path"))
        case "settings.skills.edit": model.edit(try args.string("name"))
        case "settings.skills.reveal": model.reveal(try args.optionalString("name"))
        case "settings.skills.copyFolderPath": model.copyFolderPath()
        case "settings.skills.remove": model.requestRemoval(of: try args.string("name"))
        case "settings.skills.confirmRemoval": model.confirmRemoval()
        case "settings.skills.cancelRemoval": model.cancelRemoval()
        case "settings.skills.confirmReplacement": model.confirmReplacement()
        case "settings.skills.cancelReplacement": model.cancelReplacement()
        case "settings.skills.editor.setText":
            guard model.editor != nil else { break }
            model.editor?.text = try args.string("text")
        case "settings.skills.editor.save": model.saveEditor()
        case "settings.skills.editor.cancel": model.cancelEditor()
        default: throw SurfaceError.unknownCommand
        }
        await model.changeTask?.value
    }

    private func privacy(_ command: String, _ args: SurfaceArguments, _ model: SettingsViewModel) async throws {
        switch command {
        case "settings.privacy.request":
            guard let action = PrivacyAction(rawValue: try args.string("action")) else {
                throw SurfaceError.badArguments
            }
            guard !model.isDeleting else { break }
            model.request(action)
        case "settings.privacy.confirm":
            model.confirmPendingAction()
            await model.deleteTask?.value
        case "settings.privacy.cancel": model.cancelPendingAction()
        default: throw SurfaceError.unknownCommand
        }
    }

    // MARK: Folder chooser

    /// Shows the system's folder chooser. The command that asked returns at once: the
    /// renderer goes on working while the panel is up.
    private func choose(_ purpose: Choosing, for model: SettingsViewModel) {
        guard panel == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        self.panel = panel
        choosing = purpose
        snapshots.changed()
        panel.begin { [weak self] response in
            guard let self else { return }
            self.panel = nil
            choosing = nil
            let chosen = response == .OK && self.model === model ? panel.url : nil
            let result: Result<URL, any Error> = chosen.map { .success($0) } ?? .failure(CancellationError())
            switch purpose {
            case .modelFolder:
                // Which also takes where the chooser was out of preferences.
                model.folderChosen(result)
            case .skillFolder:
                model.skills.folderChosen(result)
            }
            snapshots.changed()
        }
    }
}
