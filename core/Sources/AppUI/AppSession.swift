import AppCore
import AppKit
import Foundation

/// App-wide UI state shared by every window: the environment, which persisted chats are
/// open where, and the chats that are still working after their window moved on. Builds
/// the view models, so every one gets the same dependencies.
@MainActor
final class AppSession {
    let environment: AppEnvironment
    /// The session type a new chat was asked for (`CommandRouter`).
    let commands = CommandRouter()
    let menuBar: MenuBarState
    /// Which chats are working, waiting for a decision, or unread: the sidebar's marks.
    let activity = ChatActivity()
    /// The scheduled tasks: what starts a task's run when it is due, for as long as the app
    /// is open. `nil` in a copy of the app that keeps no tasks.
    private(set) var scheduler: TaskScheduler?
    let pasteboard: NSPasteboard
    private var windows: [WeakWindow] = []
    /// Persisted chats that are kept although no window shows them, by chat id: a chat
    /// whose turn is still running, until the turn ends, and a chat with messages still
    /// queued, which would be lost if it were closed.
    private var background: [UUID: ChatViewModel] = [:]
    /// Every chat this session made that is still alive, persisted or anonymous, on
    /// screen or in the background, a chat that is closing included: what
    /// has to be stopped when the app quits, and what has to have closed before every chat
    /// is deleted.
    private var liveChats: [WeakChat] = []
    /// The chats that are a scheduled task's run and whose turn has not ended.
    private var scheduledChats: Set<UUID> = []
    /// Chats that are being deleted. One of these is not opened again, or a window could
    /// show it, and send in it, after its rows are gone.
    private var chatsBeingDeleted: Set<UUID> = []
    private var isDeletingAllChats = false
    /// Clearing the prompt cache of the last chat that was kept in the background for what
    /// its turn ended with.
    private(set) var cacheReleaseTask: Task<Void, Never>?
    private let notifications: NotificationCenter
    private var terminationObserver: (any NSObjectProtocol)?

    /// - Parameters:
    ///   - pasteboard: Where "Copy" puts text. The app passes the general pasteboard.
    ///   - notifications: Where the app says it is about to quit. Tests pass their own, so
    ///     that one test's "quit" does not stop the chats of another.
    init(
        environment: AppEnvironment,
        pasteboard: NSPasteboard,
        notifications: NotificationCenter = .default
    ) {
        self.environment = environment
        self.pasteboard = pasteboard
        menuBar = MenuBarState(preferences: environment.preferences)
        self.notifications = notifications
        if let tasks = environment.scheduledTasks {
            scheduler = TaskScheduler(session: self, store: tasks, environment: environment)
        }
        // Posted on the main thread, and handled before it returns: nothing asynchronous
        // gets to run once the app has decided to quit.
        terminationObserver = notifications.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAllTurns() }
        }
    }

    isolated deinit {
        scheduler?.stop()
        if let terminationObserver { notifications.removeObserver(terminationObserver) }
    }

    // MARK: Factories

    func makePicker() -> ModelPickerViewModel {
        ModelPickerViewModel(
            preferences: environment.preferences,
            catalog: environment.catalog,
            metricsReader: environment.metricsReader,
            inference: environment.inference
        )
    }

    /// The view model for a persisted chat. The store saves nothing until the first message.
    private func makeChat(id: UUID, picker: ModelPickerViewModel) -> ChatViewModel {
        let chat = ChatViewModel(
            store: environment.library.store(forChatID: id),
            chatID: id,
            environment: environment,
            picker: picker,
            pasteboard: pasteboard,
            startingAs: commands.takeRequestedSessionType(forChat: id)
        )
        chat.onActivityChange = { [weak self] in self?.activityChanged($0) }
        // A chat made while every chat is being deleted sends nothing until that is over.
        chat.holdForDeletion(isDeletingAllChats)
        track(chat)
        return chat
    }

    private func track(_ chat: ChatViewModel) {
        liveChats.removeAll { $0.chat == nil }
        liveChats.append(WeakChat(chat: chat))
    }

    /// The chats this session made that are still alive. A chat that is closing is alive
    /// until it has closed.
    private var chats: [ChatViewModel] { liveChats.compactMap(\.chat) }

    // MARK: Quitting

    /// What has to finish before the app quits.
    typealias QuitWork = @MainActor () async -> Void

    /// The app was asked to quit. With no turn running, no chat still closing and no MCP
    /// server's process up, there is nothing to wait for and the answer is `nil`.
    ///
    /// Otherwise the quit waits for two things, in this order, under the one time limit the
    /// main process keeps (three seconds, `before-quit` in `electron/main/application.cjs`):
    ///
    /// 1. **The chats.** When a turn is running or a chat is still closing, every chat is
    ///    closed, in a window, in the background or anonymous:
    ///    every turn is told to stop at once, and the wait is until each chat has saved
    ///    what its turn had produced and its metrics row. An anonymous chat discards its
    ///    conversation, as quitting does anyway.
    /// 2. **The MCP servers**, once the chats have closed, so that no tool turn is left to
    ///    call one: every server's process is stopped, for good
    ///    (`AppEnvironment.stopServers`). From then on nothing starts a server again.
    ///
    /// When the time limit passes first the app quits as it is. A server still running
    /// then loses its input with the app's process, and one that does not exit on that is
    /// killed with its process group by the watcher beside it (docs/spec/mcp.md, "When the
    /// app's process ends first").
    func workBeforeQuitting() -> QuitWork? {
        let chats = chats
        let closesChats = chats.contains(where: { $0.isBusy || Self.isClosing($0) })
        guard closesChats || environment.servers.hasLiveServer else { return nil }
        if closesChats {
            for chat in chats {
                chat.close()
            }
        }
        let environment = environment
        return {
            if closesChats {
                for chat in chats {
                    await chat.shutdown()
                }
            }
            await environment.stopServers()
        }
    }

    /// The app is about to quit, now. Every turn is stopped where it stands, at once: a
    /// command an agent is running is killed with everything it started, in a window, in
    /// the background or in an anonymous chat, so nothing goes on changing files after the
    /// app is gone. A command runs in a process group of its own and would otherwise
    /// outlive it. Usually every chat has closed by now (`workBeforeQuitting()`); this is
    /// for a quit that did not wait, or stopped waiting.
    func stopAllTurns() {
        for chat in chats {
            chat.stopForTermination()
        }
    }

    /// Whether a chat has started closing and has not finished.
    private static func isClosing(_ chat: ChatViewModel) -> Bool {
        chat.closeTask != nil && !chat.isClosed
    }

    // MARK: Chats that keep working

    /// The chat a window is about to show. A chat that is still working in the background
    /// is handed back as it is, turn in progress and all; any other is read from its store.
    /// Either way it is on screen now, so it is no longer unread.
    func chat(for id: UUID, picker: ModelPickerViewModel) -> ChatViewModel {
        activity.markRead(id)
        guard let working = background.removeValue(forKey: id) else { return makeChat(id: id, picker: picker) }
        working.move(to: picker)
        // A scheduled task's run that is opened is a window's chat from here on: what is
        // asked in it next is asked in a window.
        if working.origin == .scheduledTask { working.resumeAsUserChat() }
        return working
    }

    // MARK: Remote Control

    /// Look without claiming a window's chat or moving a background chat. The phone never
    /// owns a second writer, and cannot address an anonymous chat even by its exact id.
    func liveSavedChat(_ id: UUID) -> ChatViewModel? {
        guard canOpen(id) else { return nil }
        return chats.first { !$0.isAnonymous && !$0.isClosing && $0.chat.id == id }
    }

    /// A new conversation gets a Mac-generated id and a model. A reply must name the
    /// last message the phone saw. A window opening during the load takes the very same
    /// chat from background, just as it would during a turn.
    func sendRemote(
        _ text: String,
        id: UUID,
        after: UUID? = nil,
        model: ModelRef? = nil,
        type: SessionType = .chat,
        expectedFolder: String? = nil
    ) async -> String? {
        let picker = makePicker()
        await picker.reloadModels()
        guard canOpen(id) else { return ChatViewModel.remoteUnavailable }
        if let live = liveSavedChat(id) {
            return live.sendRemote(text, after: after, model: model, type: type, expectedFolder: expectedFolder)
        }
        let target = makeChat(id: id, picker: picker)
        background[id] = target
        target.start()
        await target.loadTask?.value
        let refusal = target.sendRemote(text, after: after, model: model, type: type, expectedFolder: expectedFolder)
        if refusal != nil, background[id] === target, !target.isBusy, target.queuedMessages.isEmpty,
            !target.holdsTurnOutcome
        {
            background[id] = nil
            target.close()
        }
        return refusal
    }

    // MARK: Scheduled tasks' runs

    /// Starts a saved chat by itself, as a scheduled task's run, and keeps it working with
    /// no window showing it, like a chat a window moved on from: its sidebar row says it
    /// is working, or waiting for permission, and that there is something new when it is
    /// done. The scheduler is told when its turn is over (`TaskScheduler.chatOver`).
    ///
    /// - Parameter id: The chat's id, chosen by the scheduler, so that it knows the run by
    ///   it before anything can end.
    /// - Returns: `nil` when the run has started, or why it could not. Nothing is saved of
    ///   a chat that did not start.
    func startScheduledChat(_ run: ScheduledChat, id: UUID) async -> String? {
        let picker = makePicker()
        // No window is behind this picker, so it follows nothing: it reads the list once.
        await picker.reloadModels()
        let chat = ChatViewModel(
            store: environment.library.store(forChatID: id),
            chatID: id,
            environment: environment,
            picker: picker,
            pasteboard: pasteboard,
            origin: .scheduledTask
        )
        chat.onActivityChange = { [weak self] in self?.activityChanged($0) }
        chat.holdForDeletion(isDeletingAllChats)
        track(chat)
        await chat.load()
        background[id] = chat
        scheduledChats.insert(id)
        guard let refusal = chat.startScheduled(run) else { return nil }
        scheduledChats.remove(id)
        background[id] = nil
        chat.close()
        return refusal
    }

    /// A window moved on from a chat. One whose turn is running keeps running: navigating
    /// away does not stop a response. One with messages queued is kept as well, so they
    /// are still there when it is opened again. Any other chat is closed.
    func release(_ chat: ChatViewModel) {
        if chat.isBusy || !chat.queuedMessages.isEmpty {
            background[chat.chat.id] = chat
        } else {
            chat.close()
        }
    }

    /// Whether a chat is being kept with no window showing it.
    func isKeptInBackground(_ id: UUID) -> Bool {
        background[id] != nil
    }

    private func activityChanged(_ chat: ChatViewModel) {
        let id = chat.chat.id
        activity.report(id, isRunning: chat.isBusy, needsPermission: chat.needsPermission)
        // A scheduled task's run is over when its chat's turn is, wherever the chat is by
        // then: in the background still, or in a window that opened it.
        if !chat.isBusy, scheduledChats.remove(id) != nil {
            let (outcome, message) = chat.scheduledOutcome
            scheduler?.chatOver(id, outcome, message)
        }
        // A turn that ended with nobody looking: its row says there is something new, and
        // the chat is closed, like any chat no window shows. Unless it holds something
        // that closing would lose: messages still queued (the queue paused), or how the
        // turn ended, when that is a failure, a limit or a reply that could not be saved,
        // and not an answer in the store. Then it is kept until it is opened again, so the
        // user finds the error, the notice or the unsaved reply, not a conversation that
        // just stops.
        guard !chat.isBusy else { return }
        guard background[id] === chat else { return }
        activity.markUnread(id)
        // With messages queued the chat is kept as it is, prompt cache included: the
        // queue goes on from where the conversation stands.
        guard chat.queuedMessages.isEmpty else { return }
        guard chat.holdsTurnOutcome else {
            background[id] = nil
            chat.close()
            return
        }
        // Kept for what it has to show, which may be for a long time, and several chats
        // can be kept like this. The prompt cache of the turn that ended is not needed for
        // showing it, and can be gigabytes: it is cleared now, as closing the chat would
        // have. Carrying on in the chat processes the conversation again.
        let inference = environment.inference
        cacheReleaseTask = Task {
            // Not once the chat has been opened again: clearing would then cancel the turn
            // the user has just set going in it. Its cache goes when it is next closed.
            guard self.background[id] === chat else { return }
            await inference.discardConversation(id)
        }
    }

    func makeWindow(chatID: UUID) -> ChatWindowModel {
        ChatWindowModel(session: self, chatID: chatID)
    }

    /// An anonymous window gets its own in-memory store, which has no database handle.
    func makeAnonymousWindow() -> AnonymousWindowModel {
        let picker = makePicker()
        let chat = ChatViewModel(
            store: environment.makeAnonymousStore(),
            environment: environment,
            picker: picker,
            pasteboard: pasteboard
        )
        // Known to the session only so that it can be stopped when the app quits. It is
        // never reported to `activity`, which is for the sidebar.
        track(chat)
        return AnonymousWindowModel(picker: picker, chat: chat)
    }

    func makeSettings() -> SettingsViewModel {
        SettingsViewModel(session: self)
    }

    /// The Tasks window's model, when this copy of the app has tasks.
    func makeTasks() -> TasksViewModel? {
        guard let scheduler else { return nil }
        return TasksViewModel(scheduler: scheduler, picker: makePicker(), activity: activity, environment: environment)
    }

    // MARK: Open windows

    func register(_ window: ChatWindowModel) {
        windows.removeAll { $0.window == nil || $0.window === window }
        windows.append(WeakWindow(window: window))
    }

    func unregister(_ window: ChatWindowModel) {
        windows.removeAll { $0.window == nil || $0.window === window }
    }

    /// The other window that already owns this chat, if any. One chat is only ever live in
    /// one window, so two view models never write to the same conversation.
    func windowForChat(_ id: UUID, outside window: ChatWindowModel) -> ChatWindowModel? {
        openWindows.first { $0 !== window && $0.chatID == id }
    }

    // MARK: Deleting

    /// Whether a window may open this chat. Not while it is being deleted: closing it can
    /// take a while (a model that is loading finishes loading first), its sidebar row is
    /// still there meanwhile, and a window opened on it then could send, which would put
    /// the deleted chat back.
    func canOpen(_ id: UUID) -> Bool {
        !isDeletingAllChats && !chatsBeingDeleted.contains(id)
    }

    /// Deletes one chat: closes it wherever it is, then runs `delete`, which removes it
    /// from the library. The chat cannot be opened from start to finish.
    func deleteChat(_ id: UUID, using delete: () async -> Void) async {
        chatsBeingDeleted.insert(id)
        await closeChat(id)
        await delete()
        chatsBeingDeleted.remove(id)
    }

    /// Deletes every chat: closes them all, then runs `delete`. From start to finish no
    /// saved chat can be opened. New chats can, but they send nothing until it is over:
    /// a message saved while the old chats are still closing would be deleted with them,
    /// and its reply would then put the chat back without the question.
    func deleteAllChats(using delete: () async -> Void) async {
        isDeletingAllChats = true
        await closeAllChats()
        await delete()
        isDeletingAllChats = false
        for chat in chats {
            chat.holdForDeletion(false)
        }
    }

    /// Moves every window showing this chat to a new chat. Called before the chat is deleted.
    func closeChat(_ id: UUID) async {
        for window in openWindows where window.chatID == id {
            await window.moveToNewChat()
        }
        // A chat still working in the background is stopped, and is not "unread": it is gone.
        await background.removeValue(forKey: id)?.shutdown()
        activity.forget(id)
    }

    /// Closes every persisted chat and moves every window to a new one.
    /// Called before all chats are deleted, and returns
    /// when nothing more will be written for any of them.
    ///
    /// Every turn is told to stop first, all at once, in a window or in the
    /// background: a command an agent is running does not go on changing files while
    /// another chat takes its time to close (a model that is loading finishes loading
    /// first). Then every one of them is waited for, whoever closed it: a chat whose window
    /// closed while it was answering, or one being deleted from the sidebar, is in no
    /// window and not in the background, and still has a reply or a metrics row to write.
    /// An anonymous chat is left alone, unless it is closing, which also ends with a
    /// metrics row.
    func closeAllChats() async {
        let closing = chats.filter { !$0.isAnonymous || Self.isClosing($0) }
        for chat in closing {
            chat.close()
        }
        for window in openWindows {
            window.leaveChat()
        }
        background = [:]
        for chat in closing {
            await chat.shutdown()
        }
        activity.forgetAll()
    }

    func reloadSidebars() async {
        for window in openWindows {
            await window.sidebar.reload()
        }
    }

    private var openWindows: [ChatWindowModel] { windows.compactMap(\.window) }

    private struct WeakWindow {
        weak var window: ChatWindowModel?
    }

    private struct WeakChat {
        weak var chat: ChatViewModel?
    }
}
