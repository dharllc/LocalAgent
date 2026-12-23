import Foundation
import Observation

/// Holds the rows already sent to one window. A model token or a disclosure change
/// invalidates its own row; the renderer can request just the rows it has missed.
@MainActor
@Observable
final class ElectronTranscript {
    typealias Row = [String: Any]

    // A model change is reported after the mutation on the UI actor. Snapshot readers
    // observe this counter even when every row they read came from the cache.
    private var invalidations = 0
    @ObservationIgnored private var rows: [UUID: Entry] = [:]
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private(set) var revision = 0
    @ObservationIgnored private var orderRevision = 0
    @ObservationIgnored private var firstRevision = 0
    @ObservationIgnored private weak var owner: ChatViewModel?

    @MainActor
    private final class Entry {
        weak var message: MessageViewModel?
        let lastUser: Bool
        let lastMessage: Bool
        let revision: Int
        var row: Row = [:]

        init(_ message: MessageViewModel, lastUser: Bool, lastMessage: Bool, revision: Int) {
            self.message = message
            self.lastUser = lastUser
            self.lastMessage = lastMessage
            self.revision = revision
        }
    }

    func update(
        _ chat: ChatViewModel,
        present: (MessageViewModel, _ lastUser: Bool, _ lastMessage: Bool) -> Row
    ) -> [Row] {
        _ = invalidations
        if owner !== chat {
            rows.removeAll()
            order.removeAll()
            owner = chat
            revision += 1
            firstRevision = revision
        }
        let messages = chat.transcriptMessages
        let ids = messages.map(\.id)
        if ids != order {
            order = ids
            let surviving = Set(ids)
            rows = rows.filter { surviving.contains($0.key) }
            revision += 1
            orderRevision = revision
        }
        let lastUserID = messages.last { $0.role == .user }?.id
        let lastID = ids.last
        return messages.map { message in
            let id = message.id
            let lastUser = id == lastUserID
            let lastMessage = id == lastID
            if let entry = rows[id], entry.message === message, entry.lastUser == lastUser,
                entry.lastMessage == lastMessage
            {
                return entry.row
            }
            revision += 1
            let entry = Entry(message, lastUser: lastUser, lastMessage: lastMessage, revision: revision)
            entry.row = withObservationTracking {
                present(message, lastUser, lastMessage)
            } onChange: { [weak self, weak entry] in
                Task { @MainActor in
                    guard let self, let entry, self.rows[id] === entry else { return }
                    self.rows[id] = nil
                    self.invalidations += 1
                }
            }
            rows[id] = entry
            return entry.row
        }
    }

    /// A new window, a re-opened chat, or a caller without the matching base gets a
    /// full transcript. Deletions, edits, regenerations and multi-step turns may all
    /// change the row order. A streaming frame normally sends just one row.
    func patch(since previous: Int, chatID: String) -> Row? {
        guard owner?.chat.id == UUID(uuidString: chatID), (firstRevision...revision).contains(previous)
        else { return nil }
        var patch: Row = [
            "rows": order.compactMap { id -> Row? in
                guard let entry = rows[id], entry.revision > previous else { return nil }
                return entry.row
            }
        ]
        if orderRevision > previous { patch["order"] = order.map(\.uuidString) }
        return patch
    }
}
