import AppCore
import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("Windows and the app session", .hangBackstop)
struct ChatWindowModelTests {
    let harness = Harness()

    /// A window whose `run()` has loaded everything. Call `stop` when done.
    private func runningWindow(chatID: UUID = UUID()) async -> (window: ChatWindowModel, task: Task<Void, Never>) {
        let window = harness.session.makeWindow(chatID: chatID)
        let task = Task { await window.run() }
        await eventually { window.chat.isLoaded && window.picker.hasLoaded && window.sidebar.hasLoaded }
        return (window, task)
    }

    /// Ends the windows' `run()` the way the app does, by cancelling the tasks they run in,
    /// so that it ends wherever it has got to.
    private func stop(_ tasks: Task<Void, Never>...) async {
        harness.catalog.finishUpdates()
        harness.library.finishChanges()
        for task in tasks {
            task.cancel()
            await task.value
        }
    }

    @Test("A window loads its chat, the models, and the sidebar")
    func run() async {
        let id = UUID()
        harness.library.setSummaries([ChatSummary(id: id, title: "Saved", updatedAt: Harness.now)])
        let (window, task) = await runningWindow(chatID: id)

        #expect(window.chatID == id)
        #expect(window.chat.chat.id == id)
        #expect(!window.chat.isAnonymous)
        #expect(harness.library.storeRequests == [id])
        #expect(window.picker.availableModels.count == 2)
        #expect(window.sidebar.groups.first?.chats.first?.id == id)
        #expect(window.chat.picker === window.picker)
        await stop(task)
    }

    @Test("Selecting a chat in the sidebar shows it and closes the one that was showing")
    func select() async {
        let (window, task) = await runningWindow()
        let first = window.chat
        let firstID = window.chatID
        let other = UUID()

        window.select(nil)
        window.select(firstID)
        #expect(window.chat === first)

        window.select(other)
        #expect(window.chatID == other)
        #expect(window.chat !== first)
        #expect(window.chat.picker === window.picker, "The picker belongs to the window")
        await window.chat.loadTask?.value
        #expect(window.chat.chat.id == other)
        await first.closeTask?.value
        #expect(first.isClosed)
        #expect(harness.inference.discarded == [firstID])
        await stop(task)
    }

    @Test("New Chat moves the window to a fresh chat")
    func newChat() async {
        let (window, task) = await runningWindow()
        let old = window.chatID
        window.newChat()
        #expect(window.chatID != old)
        await window.chat.loadTask?.value
        #expect(window.chat.emptyState == .freshChat)
        await stop(task)
    }

    @Test("Deleting the open chat stops it, moves every window showing it to a new chat, then deletes")
    func deleteOpenChat() async throws {
        let id = UUID()
        harness.library.setSummaries([ChatSummary(id: id, title: "Doomed", updatedAt: Harness.now)])
        let (window, task) = await runningWindow(chatID: id)
        let (bystander, bystanderTask) = await runningWindow()
        let bystanderID = bystander.chatID
        let doomed = window.chat
        doomed.selectModel(.primary)

        // A response is in progress when the chat is deleted.
        let run = harness.inference.enqueueRun()
        doomed.send("Hello")
        await run.emit(.started, .text("Partial"))
        window.deleteChat(id)
        await eventually { self.harness.inference.cancelled.contains(id) }
        await run.end(.finished(.fixture(stopReason: .cancelled)))
        await window.deleteTask?.value

        #expect(window.chatID != id)
        #expect(bystander.chatID == bystanderID)
        #expect(doomed.isClosed)
        #expect(harness.library.deleted == [id])
        #expect(window.sidebar.groups.isEmpty)
        // Nothing was written to the chat after it was deleted.
        let deleteIndex = try #require(harness.log.index(of: "library.deleteChat"))
        #expect(harness.log.all.lastIndex(of: "store.append")! < deleteIndex)
        #expect(harness.log.all.lastIndex(of: "inference.discard")! < deleteIndex)
        await stop(task, bystanderTask)
    }

    @Test("Deleting a chat that is not open leaves the window alone")
    func deleteOtherChat() async {
        let other = UUID()
        harness.library.setSummaries([ChatSummary(id: other, title: "Other", updatedAt: Harness.now)])
        let (window, task) = await runningWindow()
        let current = window.chat

        window.deleteChat(other)
        await window.deleteTask?.value
        #expect(window.chat === current)
        #expect(harness.library.deleted == [other])
        await stop(task)
    }

    @Test("Closing a window closes its chat and forgets the window")
    func close() async {
        let (first, firstTask) = await runningWindow()
        let (second, secondTask) = await runningWindow()
        let id = first.chatID
        #expect(harness.session.windowForChat(id, outside: second) === first)
        #expect(harness.session.windowForChat(id, outside: first) == nil)

        first.close()
        await first.chat.closeTask?.value
        #expect(first.chat.isClosed)
        #expect(harness.session.windowForChat(id, outside: second) == nil)
        await stop(firstTask, secondTask)
    }

    @Test("The session does not keep windows alive, and registering twice is harmless")
    func registry() async {
        let observer = harness.session.makeWindow(chatID: UUID())
        var window: ChatWindowModel? = harness.session.makeWindow(chatID: UUID())
        let id = window!.chatID
        harness.session.register(window!)
        harness.session.register(window!)
        #expect(harness.session.windowForChat(id, outside: observer) === window)

        weak let released = window
        window = nil
        #expect(released == nil)
        #expect(harness.session.windowForChat(id, outside: observer) == nil)
        harness.session.register(observer)
        harness.session.unregister(observer)
        await harness.session.closeChat(id)
        await harness.session.closeAllChats()
        await harness.session.reloadSidebars()
        #expect(harness.library.queries.isEmpty)
    }

    @Test("An anonymous window has its own in-memory store and forgets everything when closed")
    func anonymousWindow() async throws {
        let window = harness.session.makeAnonymousWindow()
        let task = Task { await window.run() }
        await eventually { window.chat.isLoaded && window.picker.hasLoaded }
        let store = try #require(harness.anonymousStores.all.first)

        #expect(window.chat.isAnonymous)
        #expect(window.chat.picker === window.picker)
        #expect(harness.library.storeRequests.isEmpty)
        #expect(window.chat.chat.id == store.storedChat.id)

        window.chat.selectModel(.primary)
        let run = harness.inference.enqueueRun()
        window.chat.send("Hello")
        await run.emit(.started, .text("Hi"))
        await run.end(.finished(.fixture()))
        await window.chat.generationTask?.value
        #expect(store.storedMessages.count == 2)

        window.close()
        await window.chat.closeTask?.value
        #expect(store.storedMessages.isEmpty)
        #expect(window.chat.messages.isEmpty)
        await stop(task)
    }
}
