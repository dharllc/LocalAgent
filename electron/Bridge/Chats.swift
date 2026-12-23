import AgentTools
import AppCore
import AppKit
import Foundation
import Observation

/// Every chat BrowserWindow owns a Swift window model (`ChatWindowModel`, or an
/// `AnonymousWindowModel`), made by the app session.
/// The key comes from Electron's main process, never from a renderer-supplied window id.
@MainActor
final class ElectronChats {
    let session: AppSession
    private var windows: [String: ElectronChatWindow] = [:]
    var changed: (@MainActor (String) -> Void)?
    var focusWindow: (@MainActor (String) -> Void)?

    init(session: AppSession) {
        self.session = session
    }

    func chat(for window: String) -> ChatViewModel? {
        windows[window]?.target.chat
    }

    /// The window that shows this saved chat, if one does.
    func window(showing id: UUID) -> String? {
        windows.first { $0.value.target.chatWindow?.chatID == id }?.key
    }

    func handle(_ command: String, _ args: [String: Any], window: String) async throws -> Any {
        switch command {
        case "open":
            open(window, args: args)
            return NSNull()
        case "close":
            if let entry = windows.removeValue(forKey: window) { await entry.close() }
            return NSNull()
        default:
            break
        }
        guard let entry = windows[window] else { throw ChatBridgeError.windowClosed }
        let target = entry.target
        let chat = target.chat
        // A click from the chat being replaced must never act on its successor.
        if let expected = args["expectedChatID"] as? String, UUID(uuidString: expected) != chat.chat.id {
            return NSNull()
        }
        switch command {
        case "snapshot":
            var state = snapshot(of: entry, window: window)
            if let previous = args["since"] as? Int, let id = args["chatID"] as? String,
                let patch = entry.transcript.patch(since: previous, chatID: id)
            {
                state["messages"] = nil
                state["messagePatch"] = patch
            }
            return state
        case "markdown":
            return entry.markdown.blocks(
                args["text"] as? String ?? "",
                streaming: args["streaming"] as? Bool ?? false,
                html: args["html"] as? Bool ?? false
            )
        case "draft": chat.draft = try args.chatString("text")
        case "send":
            if let text = args["text"] as? String { chat.draft = text }
            chat.send()
        case "stop": chat.stop()
        case "selectModel":
            let id = try args.chatString("id")
            if let model = target.picker.availableModels.first(where: {
                ElectronChatWindow.key($0.ref) == id
            }) {
                chat.selectModel(model)
            }
        case "pickerOpen": target.picker.present()
        case "pickerClose": target.picker.dismiss()
        case "refreshModels": target.picker.refresh()
        case "search": target.chatWindow?.sidebar.searchText = try args.chatString("text")
        case "selectChat": target.chatWindow?.select(try args.chatUUID("id"))
        case "newChat": target.chatWindow?.newChat()
        case "deleteChat":
            guard let saved = target.chatWindow else { break }
            let id = try args.chatUUID("id")
            // The sidebar can change between showing a delete confirmation and answering it.
            guard saved.sidebar.groups.contains(where: { $0.chats.contains { $0.id == id } }) else {
                break
            }
            saved.deleteChat(id)
            await saved.deleteTask?.value
        case "sessionType":
            guard let type = SessionType(rawValue: try args.chatString("type")) else {
                throw ChatBridgeError.badArguments
            }
            chat.setSessionType(type)
        case "chooseFolder": chooseFolder(for: chat, entry: entry)
        case "setWorkingFolder":
            // Only the main process sends this: it is not on the renderer's list, so a
            // page cannot name a folder for the tools to work in. The packaged tests use it
            // in place of the system's folder chooser, which a script cannot drive.
            guard let path = args["path"] as? String, path.hasPrefix("/") else {
                throw ChatBridgeError.badArguments
            }
            chat.setWorkingFolder(URL(filePath: path, directoryHint: .isDirectory))
        case "offeredTools": return await offeredTools(chat)
        case "revealFolder": chat.revealWorkingFolder()
        case "setServer": chat.setServer(try args.chatUUID("id"), isOn: try args.chatBool("on"))
        case "resetServerGrants": chat.askAgainForServerTools()
        case "serverSettings":
            chat.showServerSettings(for: try args["id"].map { _ in try args.chatUUID("id") })
        case "permissionMode":
            switch try args.chatString("mode") {
            case "ask": chat.tools.choosePermissionMode(.ask)
            case "alwaysAllow": chat.tools.choosePermissionMode(.alwaysAllow)
            default: throw ChatBridgeError.badArguments
            }
        case "answerPermission":
            let rowID = try args.chatUUID("id")
            guard let decision = PermissionDecision(rawValue: try args.chatString("decision")) else {
                throw ChatBridgeError.badArguments
            }
            // Check the per-row UUID as well as the pending request. Providers can reuse
            // tool call identifiers, and a second stale click must never authorize another call.
            guard
                let prompt = chat.transcriptMessages.last(where: { $0.role == .assistant })?.toolCalls
                    .first(where: { $0.id == rowID }).flatMap({ chat.permissionPrompt(for: $0) })
            else { break }
            // Saving or removing a skill asks every time: its prompt offers no "always
            // allow", so an answer that claims one did not come from the prompt.
            if decision == .alwaysAllow, prompt.alwaysAllowLabel == nil { break }
            chat.answerPermission(decision)
        case "confirmAlways":
            if chat.tools.isConfirmingAlwaysAllow { chat.tools.confirmAlwaysAllow() }
        case "cancelAlways": chat.tools.cancelAlwaysAllow()
        case "confirmMemory": chat.confirmMemoryPrompt()
        case "cancelMemory": chat.cancelMemoryPrompt()
        case "confirmRerun":
            if chat.isConfirmingRerun { chat.confirmRerun() }
        case "cancelRerun": chat.cancelRerun()
        case "regenerate": chat.regenerate()
        case "retry": chat.retry()
        case "continueTurn": chat.continueTurn()
        case "copy", "thinking":
            let id = try args.chatUUID("id")
            guard let message = chat.messages.first(where: { $0.id == id }) else { break }
            if command == "copy" {
                chat.copy(message)
            } else {
                chat.setShowsThinking(try args.chatBool("open"), for: message)
            }
        case "beginEdit": chat.beginEdit()
        case "editDraft": chat.editDraft = try args.chatString("text")
        case "commitEdit":
            guard chat.editingMessageID != nil else { break }
            if let text = args["text"] as? String { chat.editDraft = text }
            chat.commitEdit()
        case "cancelEdit": chat.cancelEdit()
        case "chooseAttachments": chooseAttachments(for: chat, entry: entry)
        case "attachPaths":
            // Only the main process sends this intent, after resolving File objects from
            // an actual drop in the isolated preload. The renderer has no path-reading API.
            guard let paths = args["paths"] as? [String], paths.allSatisfy({ $0.hasPrefix("/") }) else {
                throw ChatBridgeError.badArguments
            }
            // A drop captured by the editor must never appear in the regular composer
            // if the edit has ended while the preload was resolving the file handles.
            let editing = chat.attachmentEditorID != nil
            if let destinationIsEdit = args["edit"] as? Bool, destinationIsEdit != editing { break }
            chat.attach(paths.map { URL(filePath: $0) })
        case "pasteFiles": return chat.pasteFiles()
        case "removeAttachment":
            let tray = args["edit"] as? Bool == true ? chat.editAttachments : chat.attachments
            tray.remove(try args.chatUUID("id"))
        case "dismissAttachment":
            let tray = args["edit"] as? Bool == true ? chat.editAttachments : chat.attachments
            tray.dismissNotice()
        // "Reading…" and its button that stops it (docs/spec/attachments.md).
        case "cancelReading":
            let tray = args["edit"] as? Bool == true ? chat.editAttachments : chat.attachments
            tray.cancelReading()
        case "attachmentPreview":
            return try entry.preview(try args.chatUUID("id"))
        case "removeQueued": chat.removeQueued(try args.chatUUID("id"))
        case "moveQueued":
            guard let index = args["index"] as? Int else { throw ChatBridgeError.badArguments }
            chat.moveQueued(try args.chatUUID("id"), to: index)
        case "resumeQueue": chat.resumeQueue()
        case "dismissStorage": chat.dismissStorageError()
        // Skills (docs/spec/skills.md, "In the window"). The renderer opens Settings.
        case "skillSettings": chat.showSkillSettings(for: args["name"] as? String)
        // The inspector, as data (`ElectronChatWindow.inspector`).
        case "setInspector":
            guard chat.isToolChat else { break }
            chat.tools.isInspectorPresented = try args.chatBool("open")
        case "revealChangedFile":
            let path = try args.chatString("path")
            // Only a file the session itself reports having changed, never a path as given.
            guard let file = chat.tools.changedFiles.first(where: { $0.path == path }) else { break }
            chat.tools.reveal(file)
        // The chat's generation settings, as data (`ElectronChatWindow.chatSettings`).
        case "chatSettings":
            if let open = args["open"] as? Bool {
                if open { chat.presentSettings() } else { chat.isSettingsPresented = false }
            }
            return entry.chatSettings(chat)
        case "setChatSetting": try entry.changeSetting(args, in: chat)
        case "setSystemPrompt": try entry.changeSystemPrompt(args, in: chat)
        case "resetChatSettings": chat.resetChatSettings()
        // A generated image: in full for its row, and what the menu on the picture and the
        // eye on its row's header do.
        case "toolImage": return try entry.toolImage(try args.chatUUID("id"))
        case "copyImage", "saveImage":
            guard let image = entry.generatedImage(try args.chatUUID("id")) else { break }
            if command == "copyImage" { chat.copyImage(image) } else { chat.saveImage(image) }
        case "setImageHidden":
            // A generated video is hidden and shown by the same command, by its own id.
            let hidden = try args.chatBool("hidden")
            let id = try args.chatUUID("id")
            if let image = entry.generatedImage(id) {
                chat.setImage(image, hidden: hidden)
            } else if let video = entry.generatedVideo(id) {
                chat.setVideo(video, hidden: hidden)
            }
        // A generated video: in full for its row, and what the menu on it does. Saving goes
        // through Swift's save panel; the page is never given a path.
        case "toolVideo": return try entry.toolVideo(try args.chatUUID("id"))
        case "saveVideo":
            guard let video = entry.generatedVideo(try args.chatUUID("id")) else { break }
            chat.saveVideo(video)
        // Copy Trace (docs/spec/trace-export.md): of the saved chat the page names by id,
        // read from the database, whichever chat the window shows now, and put on the
        // pasteboard at once. An anonymous window has none. The page never sees the trace.
        case "copyTrace":
            guard let saved = target.chatWindow else { break }
            await saved.traces.copy(chatID: try args.chatUUID("id"))
        case "dismissTrace": target.chatWindow?.traces.dismissNotice()
        default: throw ChatBridgeError.unknownCommand
        }
        return NSNull()
    }

    private func open(_ window: String, args: [String: Any]) {
        guard windows[window] == nil else { return }
        let entry: ElectronChatWindow
        if args["anonymous"] as? Bool == true {
            entry = ElectronChatWindow(.anonymous(session.makeAnonymousWindow()))
        } else {
            let id = (args["chatID"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
            if args["agent"] as? Bool == true {
                session.commands.requestSessionType(.agent, forChat: id)
            }
            let saved = session.makeWindow(chatID: id)
            saved.focusWindow = { [weak self] id in
                guard let self,
                    let key = windows.first(where: { $0.value.target.chatWindow?.chatID == id })?.key
                else { return }
                focusWindow?(key)
            }
            entry = ElectronChatWindow(.persisted(saved))
            session.register(saved)
        }
        windows[window] = entry
        entry.target.chat.start()
        entry.watch = Task {
            guard !Task.isCancelled else { return }
            switch entry.target {
            case .persisted(let saved): await saved.run()
            case .anonymous(let anonymous): await anonymous.run()
            }
        }
        if args["agent"] as? Bool == true {
            let chat = entry.target.chat
            Task {
                await chat.loadTask?.value
                if chat.isChoosingFolder { self.chooseFolder(for: chat, entry: entry) }
            }
        }
    }

    private func snapshot(of entry: ElectronChatWindow, window: String) -> [String: Any] {
        // Repeated reads between notifications share one subscription and payload. A
        // notification is delivered after the mutation, on the same main actor as the UI.
        if let cached = entry.snapshot { return cached }
        let snapshot = withObservationTracking {
            entry.makeSnapshot(session: session)
        } onChange: { [weak self, weak entry] in
            Task { @MainActor in
                guard let self, let entry, self.windows[window] === entry else { return }
                entry.snapshot = nil
                self.changed?(window)
            }
        }
        entry.snapshot = snapshot
        return snapshot
    }

    /// The names of the tools the next turn of this chat would offer the model, decided
    /// where a turn decides it (`ToolSession.offer`): the chat's servers, the skills that
    /// are on, the image model and the video model are handed over as a turn hands them
    /// over, and the session is asked. While a turn is running the answer is empty: the turn
    /// keeps the tools it began with, and preparing again would change them under it. Only
    /// the main process asks this, for the packaged tests.
    private func offeredTools(_ chat: ChatViewModel) async -> [String] {
        guard !chat.isBusy, let tools = chat.tools.loop?.session else { return [] }
        let preferences = session.environment.preferences
        await chat.tools.beginTurn(servers: chat.usableServerIDs, skills: preferences.skillChoice)
        tools.setImageModel(chat.imageModel)
        tools.setVideoModel(chat.videoModel)
        _ = await tools.prepareTools()
        return tools.offer(preferences.enabledTools).specs.map(\.name)
    }

    private func chooseFolder(for chat: ChatViewModel, entry: ElectronChatWindow) {
        guard entry.target.chat === chat, chat.canChooseFolder, entry.panel == nil, !entry.closed else { return }
        chat.chooseWorkingFolder()
        guard chat.isChoosingFolder else { return }
        chat.isChoosingFolder = false
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        entry.panel = panel
        // Acknowledge presentation now so subsequent renderer actions can run while
        // the modeless panel is open. Recheck its owner when the user finishes.
        panel.begin { response in
            entry.panel = nil
            if response == .OK, let url = panel.url, entry.target.chat === chat, !entry.closed {
                chat.workingFolderChosen(.success(url))
            } else {
                chat.workingFolderChosen(.failure(CancellationError()))
            }
        }
    }

    private func chooseAttachments(for chat: ChatViewModel, entry: ElectronChatWindow) {
        guard chat.canAttach, entry.panel == nil, !entry.closed else { return }
        chat.chooseAttachments()
        guard chat.isChoosingAttachments else { return }
        chat.isChoosingAttachments = false
        let editor = chat.attachmentEditorID
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        entry.panel = panel
        panel.begin { response in
            entry.panel = nil
            let active = entry.target.chat === chat && !entry.closed && chat.attachmentEditorID == editor
            chat.attachmentsChosen(
                response == .OK && active ? .success(panel.urls) : .failure(CancellationError())
            )
        }
    }
}

enum ChatBridgeError: LocalizedError {
    case windowClosed, badArguments, unknownCommand

    var errorDescription: String? {
        switch self {
        case .windowClosed: "The chat window has closed."
        case .badArguments: "The chat action could not be applied."
        case .unknownCommand: "Unrecognized chat action."
        }
    }
}

extension Dictionary where Key == String, Value == Any {
    fileprivate func chatString(_ key: String) throws -> String {
        guard let value = self[key] as? String else { throw ChatBridgeError.badArguments }
        return value
    }

    fileprivate func chatBool(_ key: String) throws -> Bool {
        guard let value = self[key] as? Bool else { throw ChatBridgeError.badArguments }
        return value
    }

    fileprivate func chatUUID(_ key: String) throws -> UUID {
        guard let id = UUID(uuidString: try chatString(key)) else { throw ChatBridgeError.badArguments }
        return id
    }
}
