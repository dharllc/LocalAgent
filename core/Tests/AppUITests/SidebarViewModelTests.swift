import AppCore
import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("SidebarViewModel", .hangBackstop)
struct SidebarViewModelTests {
    let harness = Harness()
    let today = ChatSummary(id: UUID(), title: "Cooking rice", updatedAt: Harness.now)
    let yesterday = ChatSummary(id: UUID(), title: "Swift actors", updatedAt: Harness.now.addingTimeInterval(-86_400))

    private func makeSidebar() -> SidebarViewModel {
        harness.library.setSummaries([today, yesterday])
        return SidebarViewModel(
            library: harness.library,
            activity: harness.session.activity,
            now: harness.environment.now,
            calendar: harness.environment.calendar
        )
    }

    @Test("Chats are listed grouped by date")
    func grouped() async {
        let sidebar = makeSidebar()
        #expect(sidebar.emptyMessage == nil, "Nothing is claimed before the first load")
        await sidebar.reload()

        #expect(sidebar.groups.map(\.title) == ["Today", "Yesterday"])
        #expect(sidebar.groups.flatMap(\.chats) == [today, yesterday])
        #expect(sidebar.hasLoaded)
        #expect(sidebar.errorMessage == nil)
        #expect(sidebar.emptyMessage == nil)
        #expect(!sidebar.isSearching)
        #expect(sidebar.title(for: today) == "Cooking rice")
        #expect(sidebar.title(for: ChatSummary(id: UUID(), title: "", updatedAt: Harness.now)) == "New Chat")
    }

    @Test("Typing searches the library")
    func search() async {
        let sidebar = makeSidebar()
        await sidebar.reload()

        sidebar.searchText = "  rice "
        await sidebar.searchTask?.value
        #expect(harness.library.queries.last == "rice")
        #expect(sidebar.groups.flatMap(\.chats) == [today])
        #expect(sidebar.isSearching)

        // Setting the same text again does not search again.
        let count = harness.library.queries.count
        sidebar.searchText = "  rice "
        #expect(harness.library.queries.count == count)

        sidebar.searchText = "zebra"
        await sidebar.searchTask?.value
        #expect(sidebar.groups.isEmpty)
        #expect(sidebar.emptyMessage == "No chats match your search.")

        sidebar.searchText = ""
        await sidebar.searchTask?.value
        #expect(sidebar.groups.flatMap(\.chats).count == 2)
    }

    @Test("An empty library says so")
    func emptyLibrary() async {
        let sidebar = makeSidebar()
        harness.library.setSummaries([])
        await sidebar.reload()
        #expect(sidebar.emptyMessage == "No saved chats yet.")
    }

    @Test("The list refreshes when the library changes")
    func followsChanges() async {
        let sidebar = makeSidebar()
        let task = Task { await sidebar.run() }
        await eventually { sidebar.hasLoaded && self.harness.library.subscriberCount == 1 }
        #expect(sidebar.groups.flatMap(\.chats).count == 2)

        let added = ChatSummary(id: UUID(), title: "New one", updatedAt: Harness.now)
        harness.library.setSummaries([added, today, yesterday])
        await harness.library.emitChange()
        #expect(sidebar.groups.first?.chats == [added, today])

        harness.library.finishChanges()
        await task.value
    }

    @Test("A failed load shows a message and keeps the old list")
    func loadFailure() async {
        let sidebar = makeSidebar()
        await sidebar.reload()
        harness.library.setFailing(summaries: true)
        await sidebar.reload()

        #expect(sidebar.errorMessage == SidebarViewModel.loadFailure)
        #expect(sidebar.groups.flatMap(\.chats).count == 2)

        harness.library.setFailing()
        await sidebar.reload()
        #expect(sidebar.errorMessage == nil)
    }

    @Test("Deleting removes the chat and refreshes")
    func delete() async {
        let sidebar = makeSidebar()
        await sidebar.reload()
        await sidebar.delete(today.id)

        #expect(harness.library.deleted == [today.id])
        #expect(sidebar.groups.flatMap(\.chats) == [yesterday])
    }

    @Test("A failed delete shows a message")
    func deleteFailure() async {
        let sidebar = makeSidebar()
        await sidebar.reload()
        harness.library.setFailing(delete: true)
        await sidebar.delete(today.id)

        #expect(sidebar.errorMessage == SidebarViewModel.deleteFailure)
        #expect(sidebar.groups.flatMap(\.chats).count == 2)
    }

    @Test("A slow, older search cannot overwrite a newer one")
    func staleSearch() async {
        let sidebar = makeSidebar()
        let gate = harness.library.hold(query: "rice")

        sidebar.searchText = "rice"
        let slow = sidebar.searchTask
        await gate.arrival()

        sidebar.searchText = "actors"
        await sidebar.searchTask?.value
        #expect(sidebar.groups.flatMap(\.chats) == [yesterday])

        gate.open()
        await slow?.value
        #expect(sidebar.groups.flatMap(\.chats) == [yesterday], "The older result was dropped")
    }
}
