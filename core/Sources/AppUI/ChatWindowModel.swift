import AppCore
import Foundation
import Observation

/// One persisted chat window: sidebar, model picker, and the chat currently shown.
///
/// The window shows one chat at a time. Picking another in the sidebar replaces the chat
/// view model. The chat that was showing is handed to the app session: if its turn is
/// still running it carries on in the background and its sidebar row says so, and if it
/// has messages queued it is kept so they are not lost; otherwise it is closed. Closing the
/// window itself stops the chat it shows.
@MainActor
@Observable
final class ChatWindowModel {
    @ObservationIgnored private let session: AppSession
    let picker: ModelPickerViewModel
    let sidebar: SidebarViewModel
    /// Copy Trace, for any saved chat the window names by id.
    let traces: TraceExportViewModel
    /// The chat this window shows. The main process saves it with the window, so the same
    /// chat comes back when the app reopens the window.
    private(set) var chatID: UUID
    private(set) var chat: ChatViewModel
    /// Brings the window that already shows a chat to the front. Set by the bridge, which
    /// asks the main process.
    @ObservationIgnored var focusWindow: @MainActor (UUID) -> Void = { _ in }
    @ObservationIgnored private(set) var deleteTask: Task<Void, Never>?

    init(session: AppSession, chatID: UUID) {
        self.session = session
        self.chatID = chatID
        let picker = session.makePicker()
        self.picker = picker
        sidebar = SidebarViewModel(
            library: session.environment.library,
            activity: session.activity,
            now: session.environment.now,
            calendar: session.environment.calendar
        )
        let activity = session.activity
        traces = TraceExportViewModel(
            traces: session.environment.traces,
            pasteboard: session.pasteboard,
            appVersion: session.environment.appVersion,
            now: session.environment.now,
            isWorking: { activity.mark(for: $0).map { $0 != .unread } ?? false }
        )
        // A chat still working in the background is taken as it is; any other is read
        // from its store.
        chat = session.chat(for: chatID, picker: picker)
    }

    /// Loads the chat and follows the catalog and the library until the surrounding task is
    /// cancelled. Safe to call again when the window reappears.
    func run() async {
        session.register(self)
        chat.start()
        async let models: Void = picker.run()
        async let chats: Void = sidebar.run()
        _ = await (models, chats)
    }

    // MARK: Intents

    /// The sidebar selection changed. A chat that is open in another window
    /// is brought to the front there instead of being opened twice. A
    /// chat that is being deleted is not opened: its row is on its way out.
    func select(_ id: UUID?) {
        guard let id, id != chatID, session.canOpen(id) else { return }
        if session.windowForChat(id, outside: self) != nil {
            focusWindow(id)
        } else {
            show(id)
        }
    }

    func newChat() {
        show(UUID())
    }

    /// Delete a chat from the sidebar. Windows showing it move to a new chat first.
    func deleteChat(_ id: UUID) {
        deleteTask = Task {
            await session.deleteChat(id) { await self.sidebar.delete(id) }
        }
    }

    /// The window closed. The chat it shows is stopped; chats it moved on from earlier and
    /// that are still working are the session's, and carry on.
    func close() {
        session.unregister(self)
        chat.close()
    }

    /// Replaces the chat with a fresh one and waits until the old one has shut down, so
    /// nothing is written to it afterwards.
    func moveToNewChat() async {
        await leaveChat().shutdown()
    }

    /// Replaces the chat with a fresh one and starts closing the old one, which is handed
    /// back so that its closing can be waited for.
    @discardableResult
    func leaveChat() -> ChatViewModel {
        let old = replaceChat(with: UUID())
        old.close()
        return old
    }

    private func show(_ id: UUID) {
        session.release(replaceChat(with: id))
    }

    @discardableResult
    private func replaceChat(with id: UUID) -> ChatViewModel {
        let old = chat
        chatID = id
        chat = session.chat(for: id, picker: picker)
        chat.start()
        return old
    }
}

/// One anonymous chat window. No sidebar, no restoration, and a store that lives in memory.
@MainActor
@Observable
final class AnonymousWindowModel {
    let picker: ModelPickerViewModel
    let chat: ChatViewModel

    init(picker: ModelPickerViewModel, chat: ChatViewModel) {
        self.picker = picker
        self.chat = chat
    }

    func run() async {
        chat.start()
        await picker.run()
    }

    /// The window closed: discard the conversation. There is no confirmation, since
    /// discarding is the point.
    func close() {
        chat.close()
    }
}
