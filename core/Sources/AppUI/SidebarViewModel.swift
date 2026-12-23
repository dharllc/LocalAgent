import AppCore
import Foundation
import Observation
import Persistence

/// The sidebar of a persisted window: saved chats grouped by date, with search, each
/// marked when it is working, waiting for a decision, or has a response not yet seen.
@MainActor
@Observable
final class SidebarViewModel {
    static let loadFailure = "Chats could not be loaded."
    static let deleteFailure = "The chat could not be deleted."

    @ObservationIgnored private let library: any ChatLibrary
    @ObservationIgnored private let activity: ChatActivity
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var latestRequest = 0
    @ObservationIgnored private(set) var searchTask: Task<Void, Never>?

    private(set) var groups: [ChatGroup] = []
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false
    /// Bound to the search field. In memory only.
    var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            searchTask = Task { await reload() }
        }
    }

    init(
        library: any ChatLibrary,
        activity: ChatActivity,
        now: @escaping @Sendable () -> Date,
        calendar: Calendar
    ) {
        self.library = library
        self.activity = activity
        self.now = now
        self.calendar = calendar
    }

    var isSearching: Bool { !query.isEmpty }

    /// What to say when the list is empty. `nil` when there are chats, or before the first load.
    var emptyMessage: String? {
        guard hasLoaded, groups.isEmpty else { return nil }
        return isSearching ? "No chats match your search." : "No saved chats yet."
    }

    /// A chat saved before it was titled still needs a name in the list.
    func title(for chat: ChatSummary) -> String {
        chat.title.isEmpty ? ChatViewModel.untitled : chat.title
    }

    /// The symbol that marks a tool chat in the list. A plain chat has none.
    func symbolName(for chat: ChatSummary) -> String? {
        chat.sessionType.usesTools ? chat.sessionType.symbolName : nil
    }

    /// What the chat's row says about it: working, waiting for permission, or unread.
    func mark(for chat: ChatSummary) -> ChatMark? {
        activity.mark(for: chat.id)
    }

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Loads the list and keeps it current until the surrounding task is cancelled.
    func run() async {
        await reload()
        for await _ in library.changes() {
            await reload()
        }
    }

    func reload() async {
        latestRequest += 1
        let request = latestRequest
        let summaries = try? await library.summaries(matching: query)
        // A slower, older search must not overwrite a newer one.
        guard request == latestRequest else { return }
        if let summaries {
            groups = ChatDateGrouping.groups(for: summaries, now: now(), calendar: calendar)
            errorMessage = nil
        } else {
            errorMessage = Self.loadFailure
        }
        hasLoaded = true
    }

    func delete(_ id: UUID) async {
        do {
            try await library.deleteChat(id)
        } catch {
            errorMessage = Self.deleteFailure
            return
        }
        await reload()
    }
}
