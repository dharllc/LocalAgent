import AppCore
import Foundation

/// What a chat window's commands act on, and the session type a new chat was asked for.
///
/// The bridge keeps a `Target` for each chat window the main process opened, and sends the
/// application menu's window commands (Choose Model, Stop, Show Inspector) to the chat it
/// names. "New Agent Chat…" asks here for the chat it opens to start as an agent chat.
@MainActor
final class CommandRouter {
    /// What one window's commands act on.
    @MainActor
    enum Target {
        case persisted(ChatWindowModel)
        case anonymous(AnonymousWindowModel)

        /// The chat the window is showing now. A persisted window's chat changes when
        /// another is picked in the sidebar, so this is read at the time of the command.
        var chat: ChatViewModel {
            switch self {
            case .persisted(let window): window.chat
            case .anonymous(let window): window.chat
            }
        }

        var picker: ModelPickerViewModel {
            switch self {
            case .persisted(let window): window.picker
            case .anonymous(let window): window.picker
            }
        }

        /// The sidebar exists only in persisted windows.
        var chatWindow: ChatWindowModel? {
            if case .persisted(let window) = self { return window }
            return nil
        }
    }

    /// The session type each new chat was asked for by "New Agent Chat…", until the window
    /// for that chat picks it up.
    private var requestedSessionTypes: [UUID: SessionType] = [:]

    // MARK: New chats of a given type

    /// Notes that the chat about to be opened under `id` should start as `type`. The menu
    /// command calls this and then opens the window; the window's chat takes it from here.
    func requestSessionType(_ type: SessionType, forChat id: UUID) {
        requestedSessionTypes[id] = type
    }

    /// The session type asked for when the chat was opened, once.
    func takeRequestedSessionType(forChat id: UUID) -> SessionType? {
        requestedSessionTypes.removeValue(forKey: id)
    }
}
