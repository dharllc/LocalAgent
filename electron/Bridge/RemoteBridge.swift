import AgentTools
import AppCore
import Foundation

/// The entire phone interface. No window handles, desktop RPC names, filesystem operations,
/// clipboard, drafts, attachment bytes, traces, model settings or anonymous stores.
@MainActor
final class RemoteBridge {
    typealias Object = [String: Any]
    private let session: AppSession
    private let transcript = ElectronTranscript()
    private let epoch = UUID().uuidString
    private var models: [ModelRef: UUID] = [:]

    init(_ session: AppSession) {
        self.session = session
    }

    func request(_ args: Object) async throws -> Object {
        func uuid(_ name: String) throws -> UUID {
            guard let value = args[name] as? String, let id = UUID(uuidString: value) else {
                throw ChatBridgeError.badArguments
            }
            return id
        }
        switch args["action"] as? String {
        case "list", "read":
            var state: Object
            if args["action"] as? String == "list" {
                state = try await list()
            } else {
                state = try await read(uuid("id"), args)
            }
            // Only saved chats report activity. The phone can surface a prompt or the
            // end of another turn without downloading a second conversation.
            state["activity"] = [
                "running": session.activity.running.map(\.uuidString),
                "waiting": session.activity.awaitingPermission.map(\.uuidString),
            ]
            return state
        case "new", "reply":
            guard let text = args["text"] as? String, text.utf8.count <= 64 * 1024 else {
                throw ChatBridgeError.badArguments
            }
            let id: UUID
            let refusal: String?
            if args["action"] as? String == "new" {
                let key = try uuid("model")
                guard let model = models.first(where: { $0.value == key })?.key,
                    let raw = args["type"] as? String, let type = SessionType(rawValue: raw)
                else { throw ChatBridgeError.badArguments }
                id = UUID()
                refusal = await session.sendRemote(
                    text,
                    id: id,
                    model: model,
                    type: type,
                    expectedFolder: args["folder"] as? String
                )
            } else {
                id = try uuid("id")
                refusal = await session.sendRemote(text, id: id, after: try uuid("after"))
            }
            if let refusal { return ["error": refusal] }
            return ["id": id.uuidString]
        case "stop":
            let id = try uuid("id")
            let turn = try uuid("turn")
            guard let chat = session.liveSavedChat(id), chat.isBusy,
                chat.messages.last(where: { $0.role == .user })?.id == turn
            else { throw ChatBridgeError.badArguments }
            chat.stop()
            return ["id": id.uuidString]
        case "answer":
            let id = try uuid("id")
            let row = try uuid("row")
            guard let chat = session.liveSavedChat(id),
                let raw = args["decision"] as? String, let choice = PermissionDecision(rawValue: raw),
                chat.answerRemote(row: row, decision: choice)
            else { throw ChatBridgeError.badArguments }
            return ["id": id.uuidString]
        case "run":
            guard let scheduler = session.scheduler, let id = args["task"] as? String,
                let entry = await scheduler.store.tasks().first(where: { $0.id == id && $0.isUsable }),
                !scheduler.isRunning(id), let run = await scheduler.begin(entry.task, trigger: .manual)
            else { throw ChatBridgeError.badArguments }
            guard let chat = run.chatID else { return ["error": run.message ?? ChatViewModel.scheduledRefusal] }
            return ["id": chat.uuidString]
        default: throw ChatBridgeError.unknownCommand
        }
    }

    private func list() async throws -> Object {
        let environment = session.environment
        let summaries = try await environment.library.summaries(matching: "")
        let groups = ChatDateGrouping.groups(for: summaries, now: environment.now(), calendar: environment.calendar)
        let picker = session.makePicker()
        await picker.reloadModels()
        var tasks = [Object]()
        if let scheduler = session.scheduler {
            for entry in await scheduler.store.tasks() where entry.isUsable {
                var row: Object = ["id": entry.id, "name": entry.task.name, "type": entry.task.mode.rawValue]
                row["chat"] = scheduler.liveChat(of: entry.id)?.uuidString
                tasks.append(row)
            }
        }
        let options = picker.availableEntries.map { entry -> Object in
            let key = models[entry.id] ?? UUID()
            models[entry.id] = key
            return [
                "id": key.uuidString, "name": entry.name, "tools": entry.descriptor.supportsTools,
                "selected": entry.id == environment.preferences.lastModel,
            ]
        }
        let sections = groups.map { group -> Object in
            let rows = group.chats.map { chat -> Object in
                var row: Object = [
                    "id": chat.id.uuidString, "title": chat.title.isEmpty ? ChatViewModel.untitled : chat.title,
                    "type": chat.sessionType.rawValue,
                ]
                if let mark = session.activity.mark(for: chat.id) {
                    row["mark"] = mark.label
                    row["status"] = String(describing: mark)
                }
                return row
            }
            return ["title": group.title, "chats": rows]
        }
        var state: Object = ["groups": sections, "models": options, "tasks": tasks]
        state["folder"] = environment.preferences.existingDefaultWorkingFolder
        return state
    }

    private func read(_ id: UUID, _ args: Object) async throws -> Object {
        guard session.canOpen(id) else { throw ChatBridgeError.badArguments }
        if let chat = session.liveSavedChat(id), chat.isLoaded {
            var state = details(chat.chat, model: chat.modelButtonTitle)
            state["busy"] = chat.isBusy
            state["turn"] = chat.messages.last(where: { $0.role == .user })?.id.uuidString
            state["footer"] =
                chat.storageError ?? chat.sessionNotice ?? ElectronChatWindow.footer(chat)?["text"] as? String
            let rows = transcript.update(chat) { message, _, _ in
                Self.message(message, in: chat)
            }
            state["epoch"] = epoch
            state["revision"] = transcript.revision
            if args["epoch"] as? String == epoch, let since = args["revision"] as? Int,
                let patch = transcript.patch(since: since, chatID: id.uuidString)
            {
                state["patch"] = patch
            } else {
                state["messages"] = rows
            }
            return state
        }

        // Viewing history must never open a Mac window, take ownership of the session,
        // load a model, or re-read attachments on every refresh of an unchanged chat.
        let environment = session.environment
        let store = environment.library.store(forChatID: id)
        let chat = try await store.chat()
        let version = "\(id.uuidString)-\(chat.updatedAt.timeIntervalSinceReferenceDate)"
        if args["saved"] as? String == version { return ["unchanged": true] }
        let stored = try await store.messages()
        guard !stored.isEmpty, session.canOpen(id) else { throw ChatBridgeError.badArguments }
        let model = chat.modelRef.map { environment.preferences.modelName($0, compact: true) }
        var state = details(chat, model: model ?? ChatViewModel.noModelTitle)
        state["saved"] = version
        state["messages"] = ChatViewModel.transcript(from: stored).filter { $0.role != .tool }.map {
            Self.message($0, in: nil)
        }
        return state
    }

    private func details(_ chat: Chat, model: String) -> Object {
        var state: Object = [
            "id": chat.id.uuidString, "title": chat.title.isEmpty ? ChatViewModel.untitled : chat.title,
            "model": model, "type": chat.sessionType.rawValue, "busy": false,
        ]
        state["folder"] = chat.workingDirectory
        return state
    }

    private static func message(_ message: MessageViewModel, in chat: ChatViewModel?) -> Object {
        let calls = message.toolCalls.map { call -> Object in
            var row: Object = [
                "id": call.id.uuidString, "name": call.name, "target": call.target, "status": call.statusLabel,
            ]
            if let prompt = chat?.permissionPrompt(for: call) {
                var permission = ElectronChatWindow.permission(prompt)
                permission.removeValue(forKey: "alwaysLabel")
                permission.removeValue(forKey: "explanation")
                permission["folder"] = prompt.workingFolder
                row["permission"] = permission
            }
            return row
        }
        var row: Object = [
            "id": message.id.uuidString, "role": message.role.rawValue, "text": message.content,
            "calls": calls, "attachments": message.attachments.count, "status": message.status.rawValue,
        ]
        row["error"] = message.errorDescription
        row["placeholder"] = chat?.placeholder(for: message)
        return row
    }
}
