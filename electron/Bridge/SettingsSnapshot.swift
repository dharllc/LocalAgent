import AgentTools
import AppCore
import Foundation

/// Everything the Settings window shows, as presentation data: every tab's values, lists,
/// states and messages, with the words the view models have for them. A value that is not
/// there (no message, no sheet, nothing selected) is left out, never `null`.
///
/// Settings are not conversation content, and nothing here comes from a chat. An
/// environment variable's value, which can be a secret, is in the payload only while the
/// sheet that edits it is open, as it is on screen in the native sheet.
extension ElectronSettings {
    typealias Object = [String: Any]

    func makeSnapshot(_ model: SettingsViewModel) -> Object {
        let preferences = model.preferences
        var tabs: [Object] = []
        for tab in SettingsTab.allCases where tab != .skills || model.showsSkills {
            var row: Object = ["id": tab.rawValue, "title": tab.title, "systemImage": tab.systemImage]
            // The number of servers that do not work, where the system shows a tab's badge.
            if tab == .servers, model.servers.failedCount > 0 { row["badge"] = model.servers.failedCount }
            tabs.append(row)
        }
        var state: Object = [
            "surface": "settings",
            "version": session.environment.appVersion,
            "appearance": preferences.appearance.rawValue,
            "selectedTab": model.selectedTab.rawValue,
            "tabs": tabs,
            "general": general(preferences),
            "models": models(model),
            "generation": generation(model.generation),
            "agent": agent(model.agent),
            "servers": servers(model.servers),
            "privacy": privacy(model),
        ]
        if model.showsSkills { state["skills"] = skills(model.skills) }
        state["choosing"] = choosingName
        return state
    }

    // MARK: General

    private func general(_ preferences: Preferences) -> Object {
        [
            "appearance": preferences.appearance.rawValue,
            "appearanceOptions": AppearancePreference.allCases.map { ["id": $0.rawValue, "label": $0.label] },
            "defaultSessionType": preferences.defaultSessionType.rawValue,
            "sessionTypeOptions": SessionType.choices.map { ["id": $0.rawValue, "label": $0.label] },
            "showMenuBarIcon": preferences.showMenuBarIcon,
            "showStatsLine": preferences.showStatsLine,
            "displayThinking": preferences.displayThinking,
            "renderHTML": preferences.renderHTML,
        ]
    }

    // MARK: Models

    private func models(_ model: SettingsViewModel) -> Object {
        let inventory = model.installedModels
        func row(_ row: InstalledModelRow) -> Object {
            [
                "key": row.id, "name": row.ref.repoID, "detail": row.detail, "alias": row.alias,
                "enabled": row.enabled,
            ]
        }
        var state: Object = [
            "catalogLoaded": inventory.hasLoaded,
            "chatModels": inventory.chatRows.map(row),
            "loaded": model.isLoaded,
            "folders": model.folders.map { ["path": $0, "display": model.displayPath($0)] },
            "usesDefaultFolders": model.usesDefaultFolders,
            "idleUnload": model.idleUnload.id,
            "idleUnloadOptions": IdleUnloadPreference.choices.map { ["minutes": $0.id, "label": $0.label] as Object },
            "responsesAtOnce": model.responsesAtOnce,
            "responsesAtOnceOptions": ResponsesAtOnce.choices.map { ["count": $0, "label": "\($0)"] as Object },
        ]
        if inventory.showsImageModels {
            state["imageModels"] = inventory.imageRows.map(row)
            state["imageOptions"] = inventory.imageOptions.map { ["key": $0.id, "label": $0.label] }
            state["defaultImageKey"] = inventory.defaultImageKey
        }
        if inventory.showsVideoModels {
            state["videoModels"] = inventory.videoRows.map(row)
            state["videoOptions"] = inventory.videoOptions.map { ["key": $0.id, "label": $0.label] }
            state["defaultVideoKey"] = inventory.defaultVideoKey
        }
        return state
    }

    // MARK: Generation

    private func generation(_ model: GenerationSettingsViewModel) -> Object {
        let editor = model.editor
        let prompt = model.systemPromptEditor
        let selected = model.selectedChoice
        var systemPrompt: Object = [
            "text": prompt.text, "placeholder": prompt.placeholder, "status": prompt.status,
            "overridden": prompt.isOverridden, "canTurnOff": prompt.canTurnOff, "off": prompt.isOff,
        ]
        systemPrompt["offLabel"] = prompt.canTurnOff ? SystemPromptEditor.noPrompt : nil
        var state: Object = [
            "choices": model.choices.map { choice -> Object in
                [
                    "key": choice.key, "name": choice.name, "customized": choice.isCustomized,
                    "onDisk": choice.descriptor != nil,
                ]
            },
            "explanation": model.explanation,
            "systemPrompt": systemPrompt,
            "settings": GenerationSettingsEditor.exposed.map { row($0, editor) },
            "canReset": model.canReset,
        ]
        state["model"] = selected?.key
        state["error"] = model.errorMessage
        // "From the model's files": only for a model that is on disk.
        if selected?.descriptor != nil {
            state["modelDefaults"] = model.modelDefaults.map { ["title": $0.title, "value": $0.value] }
        }
        return state
    }

    /// One setting: what its header says, and the control under it.
    private func row(_ setting: GenerationSetting, _ editor: GenerationSettingsEditor) -> Object {
        var row: Object = [
            "id": setting.rawValue,
            "title": GenerationSettingsEditor.title(for: setting),
            "help": GenerationSettingsEditor.help(for: setting),
            "valueLabel": editor.valueLabel(for: setting),
            "sourceLabel": editor.sourceLabel(for: setting),
            "overridden": editor.isOverridden(setting),
        ]
        func slider(_ value: Double, _ range: ClosedRange<Double>) {
            row["control"] = "slider"
            row["value"] = value
            row["min"] = range.lowerBound
            row["max"] = range.upperBound
            // The editor keeps two decimals.
            row["step"] = 0.01
        }
        func switched(_ isOn: Bool, canTurnOn: Bool = true) {
            row["optional"] = true
            row["on"] = isOn
            row["canTurnOn"] = canTurnOn
        }
        switch setting {
        case .temperature:
            slider(editor.temperature, GenerationSettingsLimits.temperature)
        case .topP:
            // The slider runs from 0; the editor keeps the value just above it.
            slider(editor.topP, 0...GenerationSettingsLimits.topP.upperBound)
        case .repetitionPenalty:
            slider(editor.repetitionPenalty, GenerationSettingsLimits.repetitionPenalty)
            switched(editor.isRepetitionPenaltyOn)
        case .maxTokens:
            row["control"] = "integer"
            row["value"] = editor.maxTokens
            row["min"] = GenerationSettingsLimits.minimumMaxTokens
            switched(editor.isMaxTokensOn)
        case .contextWindow:
            let range = editor.contextWindowRange
            row["control"] = "integer"
            row["value"] = editor.contextWindow
            row["min"] = range.lowerBound
            // A model that states no maximum has none.
            if range.upperBound != Int.max { row["max"] = range.upperBound }
            switched(editor.isContextWindowOn, canTurnOn: editor.canLimitContextWindow)
        case .seed:
            // Any 64-bit number, which JavaScript cannot hold: digits.
            row["control"] = "seed"
            row["value"] = String(editor.seed)
            switched(editor.isSeedOn)
        case .topK:
            break
        }
        return row
    }

    // MARK: Agent

    private func agent(_ model: AgentSettingsViewModel) -> Object {
        var state: Object = [
            "tools": model.tools.map { tool -> Object in
                var row: Object = [
                    "id": tool.rawValue, "summary": model.summary(of: tool), "on": model.isOn(tool),
                ]
                row["note"] = model.permissionNote(for: tool)
                return row
            },
            "canResetTools": model.canResetTools,
            "folders": model.folders.map { ["path": $0, "display": model.displayPath($0)] },
            "stepLimit": [
                "value": model.stepLimit, "rangeLabel": model.stepLimitRangeLabel,
                "min": model.stepLimitRange.lowerBound, "max": model.stepLimitRange.upperBound,
                "canReset": model.canResetStepLimits,
            ] as Object,
        ]
        // Only in a copy of the app that can make images.
        if model.offersImageTool {
            state["imageTool"] = [
                "id": ImageTool.name, "summary": AgentSettingsViewModel.imageToolSummary,
                "note": AgentSettingsViewModel.imageToolNote, "on": model.isImageToolOn,
            ]
        }
        // Only in a copy of the app that can make videos.
        if model.offersVideoTool {
            state["videoTool"] = [
                "id": VideoTool.name, "summary": AgentSettingsViewModel.videoToolSummary,
                "note": model.videoToolNote, "on": model.isVideoToolOn,
                "needsModel": model.videoToolNeedsModel,
            ]
        }
        state["toolsNote"] = model.toolsNote
        state["foldersEmptyMessage"] = model.emptyMessage
        state["foldersError"] = model.errorMessage
        return state
    }

    // MARK: MCP Servers

    private func servers(_ model: MCPSettingsViewModel) -> Object {
        var state: Object = [
            "isEmpty": model.isEmpty,
            "rows": model.rows.map { row -> Object in
                var item: Object = [
                    "id": row.id.uuidString, "name": row.name, "usable": row.isUsable, "enabled": row.isEnabled,
                    "state": Self.name(of: row.state), "systemImage": row.state.symbolName,
                    "statusText": row.statusText, "selected": row.id == model.selection,
                ]
                item["failureReason"] = row.failureReason
                item["changeNotice"] = row.changeNotice
                item["errorOutput"] = row.errorOutput
                return item
            },
            "permissionOptions": [PermissionMode.ask, .alwaysAllow].map {
                ["id": Self.name(of: $0), "label": ToolSessionViewModel.label(for: $0)]
            },
            "strings": [
                "explanation": MCPSettingsViewModel.explanation,
                "emptyMessage": MCPSettingsViewModel.emptyMessage,
                "setupNote": MCPSettingsViewModel.setupNote,
                "fileProblemTitle": MCPSettingsViewModel.fileProblemTitle,
                "fileProblemAdvice": MCPSettingsViewModel.fileProblemAdvice,
                "toolsNote": MCPSettingsViewModel.toolsNote,
                "secretsNote": MCPSettingsViewModel.secretsNote,
                "commandExample": MCPSettingsViewModel.commandExample,
                "commandNote": MCPSettingsViewModel.commandNote,
                "argumentsNote": MCPSettingsViewModel.argumentsNote,
                "importNote": MCPSettingsViewModel.importNote,
                "importExample": MCPSettingsViewModel.importExample,
            ],
        ]
        state["fileProblem"] = model.fileProblem
        state["filePath"] = model.filePath
        state["notice"] = model.notice
        state["error"] = model.errorMessage
        state["selected"] = model.selectedServer.map { selectedServer($0, model) }
        if model.isEditorPresented { state["editor"] = serverEditor(model) }
        if model.isImportPresented { state["import"] = serverImport(model) }
        state["removal"] = model.pendingRemoval.map {
            [
                "id": $0.id.uuidString, "name": $0.name, "title": model.removalTitle,
                "message": MCPSettingsViewModel.removalMessage,
            ]
        }
        return state
    }

    private func selectedServer(_ server: MCPServerConfiguration, _ model: MCPSettingsViewModel) -> Object {
        var state: Object = [
            "id": server.id.uuidString, "name": server.name, "command": server.command,
            "arguments": model.selectedArguments,
            // The names only: a variable's value may be a secret.
            "variableNames": model.selectedVariableNames,
            "testLabel": model.testLabel(for: server.id), "canTest": model.canTest(server.id),
            "testing": model.isTesting(server.id),
            "tools": (model.toolRows ?? []).map { tool -> Object in
                var row: Object = [
                    "name": tool.name, "description": tool.description, "offered": tool.isOffered,
                    "permission": Self.name(of: tool.permission),
                ]
                row["title"] = tool.title
                return row
            },
            "unlisted": model.unlistedAlwaysAllowed.map(\.name),
            "unlistedHeading": model.unlistedHeading,
        ]
        state["splitNote"] = model.selectedSplitNote
        state["toolsMessage"] = model.toolsMessage
        state["contextCost"] = model.contextCost
        state["statistics"] = model.statisticsText
        return state
    }

    private func serverEditor(_ model: MCPSettingsViewModel) -> Object {
        let draft = model.draft
        var state: Object = [
            "title": draft.title, "isNew": draft.isNew, "name": draft.name, "command": draft.command,
            "arguments": draft.arguments.map { ["id": $0.id.uuidString, "text": $0.text] },
            "variables": draft.variables.map { ["id": $0.id.uuidString, "name": $0.name, "value": $0.value] },
        ]
        state["message"] = model.editorMessage
        return state
    }

    private func serverImport(_ model: MCPSettingsViewModel) -> Object {
        let preview = model.pastePreview
        var state: Object = [
            "text": model.importText,
            "importing": model.isImporting,
            "canAdd": !model.isImporting && !preview.servers.isEmpty,
            "preview": [
                "summary": preview.problem?.message ?? preview.summary,
                "understood": !preview.servers.isEmpty,
                "servers": preview.servers.map { server -> Object in
                    var row: Object = [
                        "name": server.name, "nameDerived": server.isNameDerived, "command": server.command,
                        "arguments": server.arguments,
                        "variableNames": server.environment.keys.sorted(),
                    ]
                    // What adding it would do to a server that is there already.
                    row["remark"] = preview.remarks[server.name]
                    return row
                },
                "skipped": preview.skipped.map { ["name": $0.name, "message": $0.message] },
            ] as Object,
        ]
        state["report"] = model.importReport.map { ["summary": $0.summary, "notes": $0.notes] as Object }
        state["error"] = model.errorMessage
        return state
    }

    private static func name(of state: ServerMark.State) -> String {
        switch state {
        case .running: "running"
        case .failed: "failed"
        case .starting: "starting"
        case .off: "off"
        case .unchecked: "unchecked"
        }
    }

    /// The words the chat bridge uses for the two modes.
    private static func name(of mode: PermissionMode) -> String {
        switch mode {
        case .ask: "ask"
        case .alwaysAllow: "alwaysAllow"
        }
    }

    // MARK: Skills

    private func skills(_ model: SkillsSettingsViewModel) -> Object {
        var state: Object = [
            "isEmpty": model.isEmpty,
            "rows": model.rows.map { row -> Object in
                var item: Object = [
                    "name": row.name, "description": row.description, "on": row.isOn, "status": row.status,
                    "systemImage": row.symbolName, "selected": row.name == model.selection,
                ]
                item["problem"] = row.problem
                return item
            },
            "agentSavesSkills": model.agentSavesSkills,
            "strings": [
                "emptyMessage": SkillsSettingsViewModel.emptyMessage,
                "setupNote": SkillsSettingsViewModel.setupNote,
                "footer": SkillsSettingsViewModel.footer,
                "agentNote": SkillsSettingsViewModel.agentNote,
                "agentToggleTitle": SkillsSettingsViewModel.agentToggleTitle,
                "agentToggleNote": SkillsSettingsViewModel.agentToggleNote,
            ],
        ]
        state["statusMessage"] = model.statusMessage
        state["costNote"] = model.costNote
        state["folderPath"] = model.folderPath
        if let skill = model.selected {
            var selected: Object = ["name": skill.name, "usable": skill.isUsable]
            if skill.isUsable {
                // The instructions as the chat's Markdown is presented: blocks, never markup.
                selected["blocks"] = markdown.blocks(skill.instructions, streaming: false)
            } else if !skill.text.isEmpty {
                selected["text"] = skill.text
            }
            selected["files"] = model.selectedFiles
            state["selected"] = selected
        }
        if let editor = model.editor {
            var sheet: Object = ["id": editor.id.uuidString, "title": editor.title, "text": editor.text]
            sheet["editing"] = editor.editing
            sheet["error"] = editor.error
            state["editor"] = sheet
        }
        state["replacement"] = model.replacement.map { ["name": $0.found.name, "message": $0.message] }
        state["removal"] = model.removal.map { ["name": $0] }
        return state
    }

    // MARK: Privacy

    private func privacy(_ model: SettingsViewModel) -> Object {
        var state: Object = [
            "actions": PrivacyAction.allCases.map {
                ["id": $0.rawValue, "buttonTitle": $0.buttonTitle, "explanation": $0.explanation]
            },
            "deleting": model.isDeleting,
        ]
        state["statusMessage"] = model.statusMessage
        state["confirmation"] = model.pendingAction.map {
            [
                "action": $0.rawValue, "title": $0.confirmationTitle,
                "message": $0.confirmationMessage, "confirmLabel": $0.confirmLabel,
            ]
        }
        return state
    }
}
