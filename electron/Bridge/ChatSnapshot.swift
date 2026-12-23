import AgentTools
import AppCore
import AppKit
import Foundation
import Inference

/// Presentation data for a BrowserWindow. Swift still owns the full chat, file bytes and
/// tool results. In particular a renderer gets the full bytes of an attachment only when
/// the user opens its chip, and the full bytes of a generated image or video only when its
/// row is drawn, and in each case only for this window's chat.
@MainActor
final class ElectronChatWindow {
    typealias Object = [String: Any]

    let target: CommandRouter.Target
    let markdown = ElectronMarkdown()
    let transcript = ElectronTranscript()
    var watch: Task<Void, Never>?
    var panel: NSOpenPanel?
    var snapshot: Object?
    private(set) var closed = false
    private var lastMeterKey: ContextMeterRefreshKey?
    private weak var lastChat: ChatViewModel?
    private var meterTask: Task<Void, Never>?
    /// What the context meter last had the model count, and the run that is waiting for
    /// the pause or counting: a new run whenever `chat.contextCountKey` changes.
    private var lastCountKey: ContextCountKey?
    private var countTask: Task<Void, Never>?
    /// Small pictures as data URLs, by attachment: the chips of attached images, and
    /// what stands in for a generated image until the renderer has asked for it. In
    /// memory only, and let go with the chat.
    let thumbnails = NSCache<NSUUID, NSString>()
    /// The pixel sizes of the chat's generated images, read once from each picture.
    var pictureSizes: [UUID: (width: Int, height: Int)] = [:]
    /// The size and length of the chat's generated videos, read once from each MP4.
    var videoFacts: [UUID: MP4Facts] = [:]

    init(_ target: CommandRouter.Target) {
        self.target = target
        thumbnails.totalCostLimit = 2 * 1024 * 1024
    }

    func close() async {
        closed = true
        panel?.cancel(nil)
        watch?.cancel()
        meterTask?.cancel()
        countTask?.cancel()
        switch target {
        case .persisted(let model): model.close()
        case .anonymous(let model): model.close()
        }
        await target.chat.shutdown()
    }

    /// Includes all three identity fields. Two roots can contain the same snapshot.
    static func key(_ ref: ModelRef) -> String {
        [ref.sourceFolder, ref.repoID, ref.revision].map { "\($0.utf8.count):\($0)" }.joined()
    }

    func makeSnapshot(session: AppSession) -> Object {
        let chat = target.chat
        let picker = target.picker
        let sidebar = target.chatWindow?.sidebar
        let locale = Locale.autoupdatingCurrent
        var state: Object = [
            "chatID": chat.chat.id.uuidString, "title": chat.displayTitle, "anonymous": chat.isAnonymous,
            "version": session.environment.appVersion,
            "appearance": session.environment.preferences.appearance.rawValue,
            "loaded": chat.isLoaded, "busy": chat.isBusy, "draft": chat.draft,
            "canSend": chat.canSend, "canQueue": chat.canQueue, "canAttach": chat.canAttach,
            "composerPrompt": chat.composerPrompt, "offersFolderChoice": chat.offersFolderChoice,
            "modelTitle": chat.modelButtonTitle, "pickerOpen": picker.isPresented,
            "refreshingModels": picker.isRefreshing,
            "models": (picker.availableEntries + picker.unavailableEntries).map {
                modelRow($0, chat: chat)
            },
            "groups": sidebar.map(groups) ?? [], "messages": messages(chat),
            "sessionType": chat.chat.sessionType.rawValue, "sessionHelp": chat.sessionHelp,
            "rendersHTML": chat.rendersHTML, "hasChatSettings": chat.hasChatSettings,
            "canChooseFolder": chat.canChooseFolder,
            "explanation": chat.startExplanation, "servers": servers(chat),
            "inspectorOpen": chat.tools.isInspectorPresented,
            "serversLabel": chat.serversLabel, "hasFailedServer": chat.hasFailedServer,
            "permissionMode": chat.tools.permissionMode == .ask ? "ask" : "alwaysAllow",
            "permissionLabel": chat.tools.permissionLabel, "permissionHelp": chat.tools.permissionHelp,
            "serverProblems": chat.serverProblems.map {
                ["id": $0.serverID.uuidString, "text": "\($0.serverName) is not available. \($0.reason)"]
            },
            "queue": chat.queuedMessages.map { message -> Object in
                var row: Object = ["id": message.id.uuidString, "text": message.summary]
                row["note"] = message.attachmentNote
                return row
            },
            "queuePaused": chat.isQueuePaused, "queueTitle": chat.queueTitle,
            "attachments": chat.attachments.items.map { chip($0, chat: chat) },
            "attachmentReading": chat.attachments.isReading,
            "editDraft": chat.editDraft,
            "editAttachments": chat.editAttachments.items.map { chip($0, chat: chat) },
            "editAttachmentReading": chat.editAttachments.isReading, "canCommitEdit": chat.canCommitEdit,
            "sessionTypes": SessionType.choices.map {
                ["type": $0.rawValue, "label": $0.label, "explanation": $0.explanation]
            },
            "hasWorkingFolder": chat.tools.workingFolder != nil,
            "regenerateHelp": chat.regenerateHelp,
            "chatSettingsOpen": chat.isSettingsPresented,
            "imageTool": imageTool(chat, picker: picker, session: session),
            "videoTool": videoTool(chat, picker: picker, session: session),
        ]
        state["folderName"] = chat.workingFolderName
        switch chat.emptyState {
        case .noModels: state["emptyState"] = "noModels"
        case .freshChat: state["emptyState"] = "freshChat"
        case nil: break
        }
        state["skills"] = skills(chat)
        state["inspector"] = inspector(chat)
        // The settings panel's contents travel only while it is open.
        if chat.isSettingsPresented { state["chatSettings"] = chatSettings(chat) }
        state["transcriptRevision"] = transcript.revision
        state["notice"] = chat.composerNotice
        state["storageError"] = chat.storageError
        state["toolError"] = chat.tools.errorMessage
        state["selectedModel"] = chat.selectedModel.map { Self.key($0.ref) }
        state["loadingProgress"] = chat.loadingProgress
        state["sidebarEmpty"] = sidebar?.emptyMessage
        state["sidebarError"] = sidebar?.errorMessage
        state["noModels"] = picker.emptyState.map {
            var info: Object = ["folders": $0.folders, "exampleCommand": $0.exampleCommand]
            info["disabledNotice"] = $0.disabledNotice
            return info
        }
        state["attachmentNotice"] = chat.attachments.notice
        state["editAttachmentNotice"] = chat.editAttachments.notice
        state["editNotice"] = chat.editNotice
        state["editingID"] = chat.editingMessageID?.uuidString
        state["folder"] = chat.workingFolderDisplayPath
        state["contextMarker"] = chat.contextMarkerMessageID?.uuidString
        state["memory"] = chat.memoryPrompt.map {
            [
                "title": $0.title, "message": $0.message, "confirm": $0.confirmTitle,
                "cancel": MemoryWarning.cancelTitle, "fit": $0.fit.rawValue,
            ]
        }
        state["rerunConfirm"] = chat.isConfirmingRerun ? ChatViewModel.rerunMessage : nil
        state["rerunTitle"] = chat.isConfirmingRerun ? ChatViewModel.rerunTitle : nil
        state["alwaysConfirm"] =
            chat.tools.isConfirmingAlwaysAllow ? chat.tools.alwaysAllowExplanation : nil
        state["alwaysTitle"] =
            chat.tools.isConfirmingAlwaysAllow ? ToolSessionViewModel.alwaysAllowTitle : nil
        state["footer"] = Self.footer(chat)
        state["trace"] = target.chatWindow.map { Self.trace($0.traces) }
        if let meter = chat.contextMeter {
            var context: Object = [
                "label": meter.label(locale: locale),
                "detail": meter.rows(locale: locale).map(Self.statsRow),
                "notes": meter.notes, "level": String(describing: meter.level),
            ]
            context["fraction"] = meter.fraction
            state["context"] = context
        }
        // Reread a model's saved context settings on these transitions only. Never schedule
        // another read just because it finished.
        let key = chat.contextMeterRefreshKey
        let countKey = chat.contextCountKey
        let isNewChat = lastChat !== chat
        if isNewChat || lastMeterKey != key {
            if isNewChat {
                thumbnails.removeAllObjects()
                pictureSizes.removeAll()
                videoFacts.removeAll()
            }
            lastChat = chat
            lastMeterKey = key
            meterTask?.cancel()
            meterTask = Task { await chat.refreshModelSettings() }
        }
        // And its other .task(id:) has the model count the next prompt once typing pauses:
        // a change of what would be counted cancels the wait and starts another. A count
        // arriving changes the snapshot but not this key, so it starts nothing.
        if isNewChat || lastCountKey != countKey {
            lastCountKey = countKey
            countTask?.cancel()
            countTask = Task { await chat.countContext() }
        }
        return state
    }

    /// Copy Trace (docs/spec/trace-export.md): whether one is under way, and the line that
    /// says how the last one went. A saved chat's window only.
    private static func trace(_ traces: TraceExportViewModel) -> Object {
        var trace: Object = ["busy": traces.isBusy]
        if let notice = traces.notice {
            trace["notice"] = ["tone": notice.tone.rawValue, "text": notice.text]
        }
        return trace
    }

    private static func statsRow(_ row: StatsRow) -> [String: String] {
        ["label": row.label, "value": row.value]
    }

    /// Whether this copy of the app can make images, and whether the next turn of this
    /// chat is offered `generate_image` (docs/spec/image-generation.md, "When a chat has
    /// the tool").
    private func imageTool(_ chat: ChatViewModel, picker: ModelPickerViewModel, session: AppSession) -> Object {
        var tool: Object = [
            "supported": session.environment.makesImages,
            "enabled": session.environment.preferences.isImageToolEnabled,
            "installed": picker.models.contains(where: \.isImageModel),
            "offered": chat.imageModel != nil,
        ]
        tool["model"] = picker.imageModel.map { session.environment.preferences.modelName($0.ref) }
        return tool
    }

    /// Whether this copy of the app can make videos, and whether the next turn of this
    /// chat is offered `generate_video` (docs/spec/video-generation.md, "When a chat has
    /// the tool"), in the same words as `imageTool`.
    private func videoTool(_ chat: ChatViewModel, picker: ModelPickerViewModel, session: AppSession) -> Object {
        var tool: Object = [
            "supported": session.environment.makesVideos,
            "enabled": session.environment.preferences.isVideoToolEnabled,
            "installed": picker.models.contains(where: \.isVideoModel),
            "offered": chat.videoModel != nil,
        ]
        tool["model"] = picker.videoModel().map { session.environment.preferences.modelName($0.ref) }
        return tool
    }

    private func modelRow(_ entry: ModelPickerEntry, chat: ChatViewModel) -> Object {
        var row: Object = [
            "id": Self.key(entry.id), "repoID": entry.id.repoID, "name": entry.name, "detail": entry.detail,
            "available": entry.isAvailable, "imageModel": entry.descriptor.isImageModel,
            "videoModel": entry.descriptor.isVideoModel,
            // The row's capsules, in the order the picker shows them.
            "badges": [entry.note, entry.toolNote, entry.imageNote].compactMap { $0 },
        ]
        let notes = [
            entry.note, entry.toolNote, entry.imageNote, entry.memoryWarning?.summary,
            chat.pickerNotice(for: entry),
        ].compactMap { $0 }
        row["note"] = notes.isEmpty ? nil : notes.joined(separator: StatsFormatter.separator)
        row["unavailableReason"] = entry.unavailableReason
        row["sessionNotice"] = chat.pickerNotice(for: entry)
        row["memoryWarning"] = entry.memoryWarning.map { ["summary": $0.summary, "fit": $0.fit.rawValue] }
        return row
    }

    private func groups(_ sidebar: SidebarViewModel) -> [Object] {
        sidebar.groups.map { group in
            let chats: [Object] = group.chats.map { summary in
                var row: Object = [
                    "id": summary.id.uuidString, "title": sidebar.title(for: summary),
                    "type": summary.sessionType.rawValue,
                ]
                let mark = sidebar.mark(for: summary)
                row["mark"] = mark?.label
                // The same mark as a word: running, needsPermission or unread.
                row["markKind"] = mark.map { String(describing: $0) }
                return row
            }
            return ["title": group.title, "chats": chats]
        }
    }

    private func servers(_ chat: ChatViewModel) -> [Object] {
        chat.serverChoices.map { server in
            var row: Object = [
                "id": server.id.uuidString, "name": server.name, "on": server.isOn,
                "available": server.isAvailable,
            ]
            row["detail"] = server.detail
            row["state"] = server.state.map { String(describing: $0) }
            return row
        }
    }

    private func messages(_ chat: ChatViewModel) -> [Object] {
        transcript.update(chat) { message, lastUser, lastMessage in
            var row: Object = [
                "id": message.id.uuidString, "role": message.role.rawValue, "text": message.content,
                "thinking": message.thinking,
                "status": message.status.rawValue, "streaming": message.isStreaming,
                "showsThinking": chat.showsThinking(message),
                "canCopy": chat.canCopy(message), "canEdit": lastUser && chat.canEdit(message),
                "canRegenerate": lastMessage && chat.canRegenerate(message),
                "detail": chat.statsDetail(for: message).map(Self.statsRow),
                "attachments": message.attachments.map { chip($0, chat: chat) },
                "calls": message.toolCalls.map { callRow($0, chat: chat) },
            ]
            row["stats"] = chat.statsLine(for: message)
            row["summary"] = chat.turnSummary(for: message)
            row["placeholder"] = chat.placeholder(for: message)
            row["error"] = message.errorDescription
            row["speed"] = chat.liveSpeed(for: message)
            return row
        }
    }

    private func callRow(_ call: ToolCallViewModel, chat: ChatViewModel) -> Object {
        var row: Object = [
            "id": call.id.uuidString, "name": call.name, "title": call.title, "target": call.target,
            "status": call.statusLabel, "state": Self.state(of: call), "kind": Self.kind(of: call),
            "arguments": call.arguments.map { ["name": $0.name, "value": $0.value] },
        ]
        row["duration"] = call.durationText()
        row["output"] = call.output
        row["server"] = call.serverName
        // The picture `generate_image` made is shown under the row's header whether or not
        // the row is opened. A call that failed or was stopped has none.
        let pictures = pictures(of: call)
        if !pictures.isEmpty { row["images"] = pictures }
        if call.isImageCall, call.state == .writing {
            // The model is still writing the prompt: the first stage of the image, with no
            // measure of its own.
            row["imageProgress"] = ["stage": "writing"]
        } else if call.isImageCall, call.state == .running, let progress = call.imageProgress {
            row["imageProgress"] = Self.progress(progress)
        }
        // The video `generate_video` made, the same way: under the header, open or not, and
        // what it has got to while it is made, in the stages an image has.
        let videos = videos(of: call)
        if !videos.isEmpty { row["videos"] = videos }
        // The eye on the header of a call that made a picture or a video, in the view
        // model's words: what clicking it does, and its tooltip.
        if !call.madeMedia.isEmpty {
            row["visibility"] = [
                "hidden": call.mediaHidden, "title": call.visibilityTitle, "help": call.visibilityHelp,
            ]
        }
        if call.isVideoCall, call.state == .writing {
            row["videoProgress"] = ["stage": "writing"]
        } else if call.isVideoCall, call.state == .running, let progress = call.videoProgress {
            row["videoProgress"] = Self.progress(progress)
        }
        if let prompt = chat.permissionPrompt(for: call) {
            row["permission"] = Self.permission(prompt)
        }
        return row
    }

    static func permission(_ prompt: PermissionPromptContent) -> Object {
        var permission: Object = [
            "title": prompt.title, "subject": prompt.subject, "summary": prompt.summary,
            "explanation": prompt.alwaysAllowExplanation,
            "denyLabel": PermissionPromptContent.denyTitle,
            "allowOnceLabel": PermissionPromptContent.allowOnceTitle,
        ]
        // Absent for saving or removing a skill, which asks every time: the prompt has
        // no "always allow" choice then (docs/spec/skills.md, "Saving a skill").
        permission["alwaysLabel"] = prompt.alwaysAllowLabel
        permission["server"] = prompt.serverName
        switch prompt.detail {
        case .command(let command):
            permission["kind"] = "command"
            permission["detail"] = command
        case .serverCall(let arguments):
            permission["kind"] = "serverCall"
            permission["detail"] = arguments
        case .diff(let lines, let truncated):
            permission["kind"] = "diff"
            // The marker is part of the displayed text (including headers and blank lines).
            permission["lines"] = lines.map { ["kind": String(describing: $0.kind), "text": $0.text] }
            permission["detail"] = lines.map(\.text).joined(separator: "\n")
            permission["truncated"] = truncated
            if truncated { permission["truncatedNotice"] = PermissionPromptContent.truncatedNotice }
            // A skill added from a folder, or removed: the files that go with its SKILL.md.
            if !prompt.copiedFiles.isEmpty { permission["files"] = prompt.copiedFiles }
        }
        permission["caution"] = prompt.caution
        return permission
    }

    /// Where a call is on its way to a result, as a word the renderer can switch on. The
    /// row's own wording is `status`.
    private static func state(of call: ToolCallViewModel) -> String {
        switch call.state {
        case .writing: "writing"
        case .waiting: "waiting"
        case .running: "running"
        case .awaitingPermission: "awaitingPermission"
        case .finished(let outcome): outcome.rawValue
        case .unanswered: "unanswered"
        }
    }

    /// Which tool a row is for, for its symbol: one of the six built-in tools, a skill
    /// tool, the image tool, the video tool, a server's tool, or a name the app does not know.
    private static func kind(of call: ToolCallViewModel) -> String {
        if call.serverName != nil { return "server" }
        if call.isImageCall { return ImageTool.name }
        if call.isVideoCall { return VideoTool.name }
        if let skill = SkillTool(rawValue: call.call.name) { return skill.rawValue }
        return ToolKind(rawValue: call.call.name)?.rawValue ?? "unknown"
    }

    private static func progress(_ progress: ImageGenerationProgress) -> Object {
        switch progress {
        case .loading(let fraction): ["stage": "loading", "fraction": fraction]
        case .encodingPrompt: ["stage": "encodingPrompt"]
        case .encodingImages: ["stage": "encodingImages"]
        case .denoising(let step, let total): ["stage": "denoising", "step": step, "total": total]
        case .decoding: ["stage": "decoding"]
        }
    }

    /// Where a video has got to, in exactly the shape of an image's progress: a video has
    /// every stage an image has but reading a picture.
    private static func progress(_ progress: VideoGenerationProgress) -> Object {
        switch progress {
        case .loading(let fraction): ["stage": "loading", "fraction": fraction]
        case .encodingPrompt: ["stage": "encodingPrompt"]
        case .denoising(let step, let total): ["stage": "denoising", "step": step, "total": total]
        case .decoding: ["stage": "decoding"]
        }
    }

    static func footer(_ chat: ChatViewModel) -> Object? {
        switch chat.footer {
        case .none: nil
        case .preparing: ["kind": "preparing", "text": "Preparing…"]
        case .waitingForModel:
            ["kind": "waitingForModel", "text": "Waiting for model. Another chat is generating."]
        case .loadingModel(let progress):
            [
                "kind": "loadingModel", "progress": progress, "progressLabel": "Loading model",
                "text": "Loading model… \(progress.formatted(.percent.precision(.fractionLength(0))))",
            ]
        case .startingServers(let names):
            ["kind": "startingServers", "text": "Starting \(names.formatted(.list(type: .and)))…"]
        case .reading(let progress): Self.readingFooter(progress)
        case .error(let message): ["kind": "error", "text": message, "label": "Retry", "action": "retry"]
        case .unanswered:
            ["kind": "unanswered", "text": "No response.", "label": "Generate", "action": "regenerate"]
        case .turn(let notice):
            ["kind": "turn", "text": notice.message, "label": notice.actionTitle, "action": "continueTurn"]
        }
    }

    /// The line in the response's place while the model reads the prompt: a spinner, or a
    /// bar once the engine has said how much of the prompt it has read.
    private static func readingFooter(_ progress: Double?) -> Object {
        var footer: Object = [
            "kind": "reading", "text": ChatViewModel.readingText(progress), "progressLabel": ChatViewModel.readingLabel,
        ]
        footer["progress"] = progress
        return footer
    }

    private func chip(_ attachment: Attachment, chat: ChatViewModel) -> Object {
        let chip = chat.chip(for: attachment)
        var row: Object = [
            "id": chip.id.uuidString, "name": chip.name, "detail": chip.detail, "kind": attachment.kind.rawValue,
        ]
        let id = chip.id as NSUUID
        if let cached = thumbnails.object(forKey: id) {
            row["image"] = cached as String
        } else if chip.isImage, let image = chat.thumbnails.thumbnail(for: attachment),
            let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        {
            let url = "data:image/png;base64," + png.base64EncodedString()
            thumbnails.setObject(url as NSString, forKey: id, cost: url.utf8.count)
            row["image"] = url
        }
        return row
    }

    func preview(_ id: UUID) throws -> Object {
        let chat = target.chat
        let attached = chat.attachments.items + chat.editAttachments.items
        let sent = chat.messages.lazy.flatMap(\.attachments)
        guard let file = attached.first(where: { $0.id == id }) ?? sent.first(where: { $0.id == id })
        else {
            throw ChatBridgeError.badArguments
        }
        let chip = chat.chip(for: file)
        var preview: Object = [
            "id": id.uuidString, "name": chip.name, "detail": chip.detail, "note": chip.note,
            "kind": file.kind.rawValue,
        ]
        if let bytes = file.data, let media = file.mediaType,
            ["image/png", "image/jpeg"].contains(media)
        {
            preview["image"] = "data:\(media);base64," + bytes.base64EncodedString()
        } else {
            preview["text"] = file.text
        }
        return preview
    }
}
