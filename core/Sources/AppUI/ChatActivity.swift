import Foundation
import Observation

/// What the sidebar shows beside a chat that is doing something, or has something new.
enum ChatMark: Equatable, CaseIterable {
    /// A turn is running: the model is being loaded, is answering, or its tools are running.
    case running
    /// A tool call is waiting for the user's decision. Nothing happens until they give it.
    case needsPermission
    /// The turn ended while the chat was not on screen, and it has not been looked at since.
    case unread

    /// For the tooltip and for assistive technology.
    var label: String {
        switch self {
        case .running: "Working"
        case .needsPermission: "Waiting for your permission"
        case .unread: "New response"
        }
    }
}

/// Which persisted chats are working, are waiting for a decision, or have a response the
/// user has not seen. One for the app, read by every window's sidebar.
///
/// It holds chat identifiers and nothing else, in memory only: nothing here is saved, so
/// the marks do not outlive the app. An anonymous chat is never reported to it; it has no
/// sidebar row to mark.
@MainActor
@Observable
final class ChatActivity {
    private(set) var running: Set<UUID> = []
    private(set) var awaitingPermission: Set<UUID> = []
    private(set) var unread: Set<UUID> = []

    /// The mark for a chat's row, or `nil` for a chat with nothing to say. A decision the
    /// chat is waiting for comes first, because the chat goes nowhere without it.
    func mark(for id: UUID) -> ChatMark? {
        if awaitingPermission.contains(id) { return .needsPermission }
        if running.contains(id) { return .running }
        return unread.contains(id) ? .unread : nil
    }

    /// A chat's turn began or ended, or a permission prompt came or went.
    func report(_ id: UUID, isRunning: Bool, needsPermission: Bool) {
        Self.set(&running, id, isRunning)
        Self.set(&awaitingPermission, id, needsPermission)
    }

    /// A turn ended with nobody looking at the chat.
    func markUnread(_ id: UUID) {
        Self.set(&unread, id, true)
    }

    /// The chat is on screen.
    func markRead(_ id: UUID) {
        Self.set(&unread, id, false)
    }

    /// The chat was deleted.
    func forget(_ id: UUID) {
        report(id, isRunning: false, needsPermission: false)
        markRead(id)
    }

    /// Every chat was deleted.
    func forgetAll() {
        for id in running.union(awaitingPermission).union(unread) { forget(id) }
    }

    /// Changes a set only when it changes, so a sidebar is not redrawn for nothing.
    private static func set(_ ids: inout Set<UUID>, _ id: UUID, _ isMember: Bool) {
        guard ids.contains(id) != isMember else { return }
        if isMember {
            ids.insert(id)
        } else {
            ids.remove(id)
        }
    }
}
