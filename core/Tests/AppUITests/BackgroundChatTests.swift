import AgentTools
import AppCore
import AppKit
import Foundation
import Inference
import Testing

@testable import AppUI

/// A response keeps running when its window moves on to another chat, and the sidebar says
/// what each chat is doing (docs/spec/ui.md, "Chats that keep working").
@MainActor
@Suite("Chats that keep working in the background", .hangBackstop)
struct BackgroundChatTests {
    let harness = Harness()

    var session: AppSession { harness.session }
    var activity: ChatActivity { harness.session.activity }

    /// A window whose `run()` has loaded everything. Call `stop` when done.
    private func runningWindow(chatID: UUID = UUID()) async -> (window: ChatWindowModel, task: Task<Void, Never>) {
        let window = session.makeWindow(chatID: chatID)
        let task = Task { await window.run() }
        await eventually { window.chat.isLoaded && window.picker.hasLoaded && window.sidebar.hasLoaded }
        return (window, task)
    }

    private func stop(_ tasks: Task<Void, Never>...) async {
        harness.catalog.finishUpdates()
        harness.library.finishChanges()
        for task in tasks {
            await task.value
        }
    }

    /// Sends a message in the window's chat and lets the response begin.
    private func startResponse(in window: ChatWindowModel, _ text: String = "Hello") async -> StreamScript<
        GenerationEvent
    > {
        window.chat.selectModel(.primary)
        let run = harness.inference.enqueueRun()
        window.chat.send(text)
        await run.emit(.started, .text("Partial"))
        return run
    }

    // MARK: Navigating away

    @Test("Starting a new chat does not stop the response; when it ends the chat is unread, then closed")
    func newChatLeavesTheResponseRunning() async throws {
        let (window, task) = await runningWindow()
        let first = window.chat
        let firstID = window.chatID
        let run = await startResponse(in: window)
        #expect(activity.mark(for: firstID) == .running, "also while it is on screen")

        window.newChat()

        #expect(window.chat !== first)
        #expect(window.chatID != firstID)
        #expect(session.isKeptInBackground(firstID))
        #expect(first.isBusy)
        #expect(first.closeTask == nil)
        #expect(harness.inference.cancelled.isEmpty)
        #expect(harness.inference.discarded.isEmpty)
        #expect(activity.mark(for: firstID) == .running)
        #expect(activity.mark(for: window.chatID) == nil)

        // The rest of the response arrives with nobody looking, and is saved whole.
        await run.emit(.text(" and the rest"))
        await run.end(.finished(.fixture()))
        await first.generationTask?.value
        #expect(activity.mark(for: firstID) == .unread)
        #expect(!session.isKeptInBackground(firstID))
        await first.closeTask?.value
        #expect(first.isClosed)
        #expect(harness.inference.discarded == [firstID])
        let store = try #require(harness.library.existingStore(for: firstID))
        #expect(store.storedMessages.map(\.content) == ["Hello", "Partial and the rest"])
        #expect(store.storedMessages.last?.status == .complete)
        #expect(harness.recorder.records.count == 1)

        // Opening it shows the answer, read from the store, and it is no longer unread.
        window.select(firstID)
        #expect(activity.mark(for: firstID) == nil)
        #expect(window.chat !== first, "the chat that ended was closed; this is a fresh view of it")
        await window.chat.loadTask?.value
        #expect(window.chat.messages.last?.content == "Partial and the rest")
        await stop(task)
    }

    @Test("Selecting another chat does not stop the response, and coming back shows it still arriving")
    func comingBackToAChatThatIsStillWorking() async throws {
        let (window, task) = await runningWindow()
        let first = window.chat
        let firstID = window.chatID
        let run = await startResponse(in: window)
        let other = UUID()

        window.select(other)
        #expect(window.chatID == other)
        #expect(session.isKeptInBackground(firstID))
        await run.emit(.text(" more"))

        window.select(firstID)
        #expect(window.chat === first, "the same chat, turn in progress and all")
        #expect(!session.isKeptInBackground(firstID))
        #expect(first.isBusy)
        #expect(activity.mark(for: firstID) == .running)
        harness.ticker.tick()
        #expect(first.messages.last?.content == "Partial more")
        #expect(first.messages.last?.isStreaming == true)

        // It ends on screen: nothing is unread, and the chat stays open.
        await run.end(.finished(.fixture()))
        await first.generationTask?.value
        #expect(activity.mark(for: firstID) == nil)
        #expect(first.closeTask == nil)
        #expect(!first.isClosed)
        #expect(!harness.inference.cancelled.contains(firstID))
        await stop(task)
    }

    @Test("A chat that is not working is closed when the window moves on, as before")
    func anIdleChatIsClosed() async {
        let (window, task) = await runningWindow()
        let first = window.chat
        let firstID = window.chatID

        window.newChat()
        await first.closeTask?.value
        #expect(first.isClosed)
        #expect(!session.isKeptInBackground(firstID))
        #expect(activity.mark(for: firstID) == nil)
        await stop(task)
    }

    @Test("Several chats can be left working; each is marked, and the second waits for the first")
    func severalChats() async {
        let (window, task) = await runningWindow()
        let firstID = window.chatID
        let firstRun = await startResponse(in: window, "One")
        let first = window.chat

        window.newChat()
        let secondID = window.chatID
        await window.chat.loadTask?.value
        let secondRun = await startResponse(in: window, "Two")
        let second = window.chat
        window.newChat()

        #expect(session.isKeptInBackground(firstID))
        #expect(session.isKeptInBackground(secondID))
        #expect(activity.running == [firstID, secondID])

        await secondRun.end(.finished(.fixture()))
        await second.generationTask?.value
        #expect(activity.mark(for: secondID) == .unread)
        #expect(activity.mark(for: firstID) == .running)
        await firstRun.end(.finished(.fixture()))
        await first.generationTask?.value
        #expect(activity.unread == [firstID, secondID])
        #expect(activity.running.isEmpty)
        await stop(task)
    }

    @Test("A response that fails in the background is unread too: there is something to see")
    func aFailureIsUnread() async {
        let (window, task) = await runningWindow()
        let first = window.chat
        let firstID = window.chatID
        let run = await startResponse(in: window)

        window.newChat()
        await run.end(.failed(.generationFailed(detail: "boom"), nil))
        await first.generationTask?.value
        #expect(activity.mark(for: firstID) == .unread)
        await stop(task)
    }

    @Test("A turn that failed with nothing to show for it keeps its error until the chat is opened")
    func aFailureWithNothingProducedIsKept() async throws {
        let (window, task) = await runningWindow()
        let first = window.chat
        let firstID = window.chatID
        first.selectModel(.primary)
        let run = harness.inference.enqueueRun()
        first.send("Hello")
        await eventually { self.harness.inference.calls.count == 1 }
        window.newChat()

        // The model could not be loaded: no response, only the reason, which is not saved.
        await run.end(.failed(.modelFilesMissing(detail: "weights"), nil))
        await first.generationTask?.value
        #expect(first.holdsTurnOutcome)
        #expect(activity.mark(for: firstID) == .unread)
        #expect(session.isKeptInBackground(firstID), "closing it would leave only \"No response\"")
        #expect(first.closeTask == nil)

        // Opened, it is the same chat, with the error and Retry.
        window.select(firstID)
        #expect(window.chat === first)
        guard case .error = first.footer else {
            Issue.record("the error is gone: \(first.footer)")
            return
        }
        #expect(activity.mark(for: firstID) == nil)

        // Seen now. Moving on closes it like any chat that is not working.
        window.newChat()
        #expect(!session.isKeptInBackground(firstID))
        await first.closeTask?.value
        #expect(first.isClosed)
        await stop(task)
    }

    @Test("A reply that could not be saved in the background is kept, with the banner, until the chat is opened")
    func anUnsavedReplyIsKept() async throws {
        let (window, task) = await runningWindow()
        let first = window.chat
        let firstID = window.chatID
        let run = await startResponse(in: window)
        window.newChat()

        // The question was saved. The reply is not: the store fails when it arrives.
        let store = try #require(harness.library.existingStore(for: firstID))
        store.fail(.append)
        await run.emit(.text(" and the rest"))
        await run.end(.finished(.fixture()))
        await first.generationTask?.value

        #expect(store.storedMessages.map(\.content) == ["Hello"])
        #expect(first.storageError == ChatViewModel.saveFailure)
        #expect(first.holdsTurnOutcome)
        #expect(activity.mark(for: firstID) == .unread)
        #expect(session.isKeptInBackground(firstID), "closing it would lose the only copy of the reply")
        #expect(first.closeTask == nil)

        // Opened, it is the same chat: the whole reply, and the banner that says it is not saved.
        window.select(firstID)
        #expect(window.chat === first)
        #expect(first.messages.map(\.content) == ["Hello", "Partial and the rest"])
        #expect(first.storageError == ChatViewModel.saveFailure)
        #expect(!first.isClosed)
        await stop(task)
    }

    @Test("A chat kept for how its turn ended gives up its prompt cache; one kept for its queue does not")
    func aKeptChatReleasesItsPromptCache() async throws {
        let (window, task) = await runningWindow()
        let failed = window.chat
        let failedID = window.chatID
        failed.selectModel(.primary)
        let failedRun = harness.inference.enqueueRun()
        failed.send("Hello")
        await eventually { self.harness.inference.calls.count == 1 }
        window.newChat()
        await failedRun.end(.failed(.modelFilesMissing(detail: "weights"), nil))
        await failed.generationTask?.value

        #expect(session.isKeptInBackground(failedID))
        await session.cacheReleaseTask?.value
        #expect(harness.inference.discarded == [failedID])
        #expect(failed.closeTask == nil, "the chat itself is still there, error and all")
        guard case .error = failed.footer else {
            Issue.record("the error is gone: \(failed.footer)")
            return
        }

        // A chat whose queue paused goes on from where its conversation stands: it keeps its cache.
        await window.chat.loadTask?.value
        let queued = window.chat
        let queuedID = window.chatID
        let queuedRun = await startResponse(in: window)
        queued.send("Next")
        window.newChat()
        await queuedRun.end(.failed(.generationFailed(detail: "boom"), nil))
        await queued.generationTask?.value
        #expect(session.isKeptInBackground(queuedID))
        #expect(queued.queuedMessages.map(\.text) == ["Next"])
        await session.cacheReleaseTask?.value
        #expect(harness.inference.discarded == [failedID])
        await stop(task)
    }

    @Test("An agent that stopped at its step limit in the background keeps its notice and gives up its prompt cache")
    func anAgentAtItsStepLimitReleasesItsPromptCache() async throws {
        let engine = ScriptedEngine(responses: [.calling(.list()), .reply("Listed.")])
        let (harness, window, folder) = try await agentWindow([], allowed: true, engine: engine)
        harness.preferences.setStepLimit(1, for: .agent)
        let hold = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0 { await hold.wait() }
        }
        let chat = window.chat
        let id = window.chatID
        chat.send("List the folder")
        window.newChat()
        #expect(harness.session.isKeptInBackground(id))
        #expect(await engine.discardedConversations.isEmpty)

        // One step was allowed and the model was still calling tools, with nobody looking.
        hold.open()
        await chat.generationTask?.value
        #expect(chat.footer == .turn(.stepLimit(1)))
        #expect(chat.queuedMessages.isEmpty)
        #expect(harness.session.isKeptInBackground(id), "closing it would lose the notice")
        #expect(chat.closeTask == nil)
        await harness.session.cacheReleaseTask?.value
        #expect(await engine.discardedConversations == [id], "the cache of the turn that ended is not kept with it")

        // Opened, the notice is there, and Continue carries on: the conversation is processed again.
        window.select(id)
        #expect(window.chat === chat)
        #expect(chat.footer == .turn(.stepLimit(1)))
        chat.continueTurn()
        await chat.generationTask?.value
        #expect(chat.messages.last?.content == "Listed.")
        #expect(chat.footer == .none)
        #expect(folder.exists("."), "the folder is the test's until here")
    }

    @Test("An agent's turn that ended in the background shows its tool's time, its summary and its meter when opened")
    func aBackgroundTurnIsShownWholeWhenOpened() async throws {
        let engine = ScriptedEngine(responses: [
            .calling(.list(), promptTokens: 900), .reply("Two files.", promptTokens: 960, promptTokensCached: 900),
        ])
        let (harness, window, folder) = try await agentWindow([], allowed: true, engine: engine)
        let hold = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0 { await hold.wait() }
        }
        let working = window.chat
        let id = window.chatID
        working.send("List the folder")
        window.newChat()
        #expect(harness.session.isKeptInBackground(id))
        #expect(harness.session.activity.mark(for: id) == .running)

        // The whole turn runs with nobody looking: a response that calls a tool, the tool,
        // and the answer. It ended with an answer in the store, so the chat is closed.
        hold.open()
        await working.generationTask?.value
        await eventually { working.isClosed }
        #expect(!harness.session.isKeptInBackground(id))
        #expect(harness.session.activity.mark(for: id) == .unread)

        // Opened again it is read back from its store, and everything about the turn is
        // there: how long the tool ran, the line that sums the turn up, and a meter that is
        // the engine's own count, not an estimate.
        window.select(id)
        let chat = window.chat
        #expect(chat !== working)
        await chat.loadTask?.value
        #expect(harness.session.activity.mark(for: id) == nil)
        #expect(chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant])
        let row = try #require(chat.messages[1].toolCalls.first)
        #expect(row.state == .finished(.succeeded))
        #expect(row.result?.durationMs != nil)
        #expect(row.durationText() != nil)
        let last = try #require(chat.messages.last)
        let summary = try #require(chat.turnSummary(for: last))
        #expect(summary.hasPrefix("2 steps · 1 tool call · "))
        #expect(summary.hasSuffix(" in tools"))
        #expect(chat.turnSummary(for: chat.messages[1]) == nil, "only under the turn's last response")
        let meter = try #require(chat.contextMeter)
        let metrics = try #require(last.metrics)
        #expect(metrics.promptTokens == 960)
        #expect(meter.counted?.tokens == 960 + metrics.outputTokens)
        #expect(meter.counted?.promptTokensCached == 900)
        #expect(!meter.isEstimate)
        // Its responses were asked for in a window, wherever the chat was when they came,
        // and each tool call has its row.
        #expect(harness.recorder.records.map(\.metrics.origin) == [.window, .window])
        #expect(harness.recorder.toolRuns.map(\.run.kind) == [.listFiles])
        #expect(harness.recorder.toolRuns.map(\.appVersion) == [harness.environment.appVersion])
        #expect(folder.exists("."), "the folder is the test's until here")
    }

    // MARK: Windows

    @Test("A chat working in the background can be opened in another window, which it then belongs to")
    func anotherWindowTakesTheChat() async {
        let (first, firstTask) = await runningWindow()
        let (second, secondTask) = await runningWindow()
        let chat = first.chat
        let id = first.chatID
        let run = await startResponse(in: first)
        first.newChat()

        second.select(id)
        #expect(second.chat === chat)
        #expect(chat.picker === second.picker, "the picker is the window's")
        #expect(session.windowForChat(id, outside: first) === second)
        // And the first window does not open it a second time.
        var focused: [UUID] = []
        first.focusWindow = { focused.append($0) }
        first.select(id)
        #expect(focused == [id])

        // Moving to the picker it already has changes nothing.
        chat.move(to: second.picker)
        #expect(chat.picker === second.picker)
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        await stop(firstTask, secondTask)
    }

    @Test("A new window on a chat that is working in the background takes it over")
    func aNewWindowTakesTheChat() async {
        let (window, task) = await runningWindow()
        let chat = window.chat
        let id = window.chatID
        let run = await startResponse(in: window)
        window.newChat()

        let opened = session.makeWindow(chatID: id)
        #expect(opened.chat === chat)
        #expect(!session.isKeptInBackground(id))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(activity.mark(for: id) == nil)
        await stop(task)
    }

    @Test("Closing the window stops the chat it shows, and leaves the ones it moved on from running")
    func closingTheWindow() async {
        let (window, task) = await runningWindow()
        let left = window.chat
        let leftID = window.chatID
        let leftRun = await startResponse(in: window, "One")
        window.newChat()
        await window.chat.loadTask?.value
        let shown = window.chat
        let shownID = window.chatID
        let shownRun = await startResponse(in: window, "Two")

        window.close()
        await eventually { self.harness.inference.cancelled.contains(shownID) }
        await shownRun.end(.finished(.fixture(stopReason: .cancelled)))
        await shown.closeTask?.value
        #expect(shown.isClosed)
        #expect(activity.mark(for: shownID) == nil, "stopped by closing its window: not unread")

        #expect(!harness.inference.cancelled.contains(leftID))
        #expect(session.isKeptInBackground(leftID))
        await leftRun.end(.finished(.fixture()))
        await left.generationTask?.value
        #expect(activity.mark(for: leftID) == .unread)
        await stop(task)
    }

    // MARK: Quitting

    /// An agent chat in a window, over the real tool loop and a real tool session in a
    /// temporary folder, with only the model scripted.
    private func agentWindow(
        _ responses: [ScriptedEngine.Response],
        allowed: Bool,
        engine: ScriptedEngine? = nil
    ) async throws -> (harness: Harness, window: ChatWindowModel, folder: WorkFolder) {
        let harness = Harness(models: [.tools, .primary], engine: engine ?? ScriptedEngine(responses: responses))
        let folder = try WorkFolder()
        if allowed { harness.permissions.seed(alwaysAllow: folder.path) }
        let window = harness.session.makeWindow(chatID: UUID())
        // Loaded the way a window loads its chat, so that showing the chat again later
        // does not load it a second time.
        window.chat.start()
        await window.chat.loadTask?.value
        window.picker.refresh()
        await window.picker.refreshTask?.value
        window.chat.selectModel(.tools)
        window.chat.setSessionType(.agent)
        window.chat.setWorkingFolder(folder.url)
        await window.chat.saveTask?.value
        await window.chat.tools.modeTask?.value
        await window.chat.tools.refresh()
        return (harness, window, folder)
    }

    private func processExists(_ identifier: pid_t) -> Bool {
        kill(identifier, 0) == 0 || errno != ESRCH
    }

    @Test(
        "Quitting kills the command an agent is running, in a window or in the background",
        arguments: [false, true]
    )
    func quittingKillsARunningCommand(inBackground: Bool) async throws {
        let command = ToolCall.run("echo $$ > pid.txt; sleep 60")
        let (harness, window, folder) = try await agentWindow([.calling(command), .reply("Done.")], allowed: true)
        let chat = window.chat
        chat.send("Run it")
        /// The shell's process identifier, once the command has written it.
        func shellIdentifier() -> Int32? {
            Int32((folder.read("pid.txt") ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        await eventually("the command is running") { shellIdentifier() != nil }
        let shell = try #require(shellIdentifier())
        if inBackground {
            window.newChat()
            #expect(harness.session.isKeptInBackground(chat.chat.id))
        }
        #expect(processExists(shell))

        // The app says it is about to quit. Nothing is awaited: by the time the
        // notification has been posted the command's whole process group has been killed.
        harness.notifications.post(name: NSApplication.willTerminateNotification, object: nil)

        await eventually("the command was killed") { !self.processExists(shell) }
        await chat.generationTask?.value
        #expect(chat.messages.last?.toolResult?.isError == true)
        #expect(!chat.isBusy)
    }

    @Test("Quitting withdraws a permission prompt, also in an anonymous chat, and nothing is written")
    func quittingWithdrawsAPrompt() async throws {
        let engine = ScriptedEngine(responses: [.calling(.write("a.txt", "one\n")), .reply("Written.")])
        let harness = Harness(models: [.tools, .primary], engine: engine)
        let folder = try WorkFolder()
        let window = harness.session.makeAnonymousWindow()
        await window.chat.load()
        window.picker.refresh()
        await window.picker.refreshTask?.value
        let chat = window.chat
        chat.selectModel(.tools)
        chat.setSessionType(.agent)
        chat.setWorkingFolder(folder.url)
        chat.send("Write a.txt")
        await eventually("the turn asked for permission") { chat.needsPermission }

        harness.session.stopAllTurns()

        await chat.generationTask?.value
        #expect(chat.tools.pendingRequest == nil)
        #expect(!folder.exists("a.txt"))
        #expect(harness.session.activity.running.isEmpty, "an anonymous chat is still never reported")
        // With nothing running, quitting has nothing to stop.
        harness.session.stopAllTurns()
        Harness().session.stopAllTurns()
    }

    /// Whether the quit that was asked for has been let go ahead.
    @MainActor
    private final class QuitAnswer {
        var isGiven = false
    }

    @Test(
        "Asked to quit while a reply is arriving, the app waits until the reply and its metrics are saved",
        arguments: [false, true]
    )
    func quittingSavesAReplyInProgress(inBackground: Bool) async throws {
        let (window, task) = await runningWindow()
        let chat = window.chat
        let id = window.chatID
        let run = await startResponse(in: window)
        if inBackground {
            window.newChat()
            #expect(session.isKeptInBackground(id))
        }
        let answer = QuitAnswer()

        let quitsAtOnce = harness.quit { answer.isGiven = true }

        #expect(!quitsAtOnce, "there is a reply to save first")
        // Every chat is closed, the idle one on screen too, so nothing new starts meanwhile.
        #expect(chat.closeTask != nil)
        #expect(window.chat.closeTask != nil)
        await eventually { self.harness.inference.cancelled.contains(id) }
        #expect(!answer.isGiven)

        await run.end(.finished(.fixture(outputTokens: 1, stopReason: .cancelled)))
        await eventually { answer.isGiven }
        #expect(chat.isClosed)
        let store = try #require(harness.library.existingStore(for: id))
        #expect(store.storedMessages.map(\.content) == ["Hello", "Partial"])
        #expect(store.storedMessages.last?.status == .cancelled)
        #expect(harness.recorder.records.count == 1)

        // The app then says it is quitting; there is nothing left to stop.
        harness.notifications.post(name: NSApplication.willTerminateNotification, object: nil)
        await stop(task)
    }

    @Test("With nothing running the app quits at once, and no chat is closed for it")
    func quittingWithNothingRunning() async {
        let (window, task) = await runningWindow()
        let anonymous = session.makeAnonymousWindow()
        await anonymous.chat.load()
        let answer = QuitAnswer()

        #expect(harness.quit { answer.isGiven = true })

        #expect(window.chat.closeTask == nil)
        #expect(anonymous.chat.closeTask == nil)
        #expect(!answer.isGiven, "the answer was \"now\", not \"later\"")
        await stop(task)
    }

    @Test("A chat that is still closing when the app is asked to quit is waited for")
    func quittingWaitsForAChatThatIsClosing() async {
        let (window, task) = await runningWindow()
        let chat = window.chat
        window.close()
        #expect(!chat.isBusy)
        #expect(!chat.isClosed)
        let answer = QuitAnswer()

        #expect(!harness.quit { answer.isGiven = true })

        await eventually { answer.isGiven }
        #expect(chat.isClosed)
        await stop(task)
    }

    @Test("An anonymous chat that is answering when the app quits is discarded, and writes only its metrics row")
    func quittingDiscardsAnAnonymousChat() async throws {
        let window = session.makeAnonymousWindow()
        await window.chat.load()
        window.picker.refresh()
        await window.picker.refreshTask?.value
        let chat = window.chat
        chat.selectModel(.primary)
        let run = harness.inference.enqueueRun()
        chat.send("Private question")
        await run.emit(.started, .text("Private"))
        let answer = QuitAnswer()

        #expect(!harness.quit { answer.isGiven = true })
        await eventually { self.harness.inference.cancelled.contains(chat.chat.id) }
        await run.end(.finished(.fixture(outputTokens: 1, stopReason: .cancelled)))
        await eventually { answer.isGiven }

        #expect(chat.isClosed)
        #expect(chat.messages.isEmpty)
        let store = try #require(harness.anonymousStores.all.first)
        #expect(store.storedMessages.isEmpty)
        #expect(harness.recorder.records.map(\.anonymous) == [true], "the one content-free row")
        #expect(harness.library.storeRequests.isEmpty, "nothing of it went near the saved chats")
        #expect(!harness.defaultsDump.contains("Private"))
    }

    // MARK: Deleting

    @Test("A chat that is being deleted cannot be opened again while it is on its way out")
    func aChatBeingDeletedCannotBeOpened() async throws {
        let (window, task) = await runningWindow()
        let id = window.chatID
        let run = await startResponse(in: window)
        window.newChat()
        let shown = window.chatID
        let shownChat = window.chat
        #expect(session.canOpen(id))

        window.deleteChat(id)
        await eventually { self.harness.inference.cancelled.contains(id) }
        // Closing it waits for the response to end, and its row is still in the sidebar.
        #expect(!session.canOpen(id))
        #expect(session.canOpen(shown))
        let stores = harness.library.storeRequests.count
        window.select(id)
        #expect(window.chatID == shown)
        #expect(window.chat === shownChat)
        #expect(harness.library.storeRequests.count == stores, "no second view of the chat was made")

        await run.end(.finished(.fixture(stopReason: .cancelled)))
        await window.deleteTask?.value
        #expect(harness.library.deleted == [id])
        #expect(session.canOpen(id), "the id is free again once the chat is gone")
        // Nothing was written to the chat after it was deleted.
        let deleteIndex = try #require(harness.log.index(of: "library.deleteChat"))
        #expect(harness.log.all.lastIndex(of: "store.append")! < deleteIndex)
        await stop(task)
    }

    @Test("While every chat is being deleted no saved chat can be opened, and a new one can")
    func noChatCanBeOpenedWhileAllAreDeleted() async {
        let (window, task) = await runningWindow()
        let saved = UUID()
        var checked = false

        await session.deleteAllChats {
            let shown = window.chatID
            #expect(!self.session.canOpen(saved))
            window.select(saved)
            #expect(window.chatID == shown)
            window.newChat()
            #expect(window.chatID != shown)
            checked = true
        }

        #expect(checked)
        #expect(session.canOpen(saved))
        await stop(task)
    }

    @Test("Deleting a chat that is working in the background stops it first and leaves no mark")
    func deletingAChatInTheBackground() async throws {
        let (window, task) = await runningWindow()
        let doomed = window.chat
        let id = window.chatID
        let run = await startResponse(in: window)
        window.newChat()
        let shownID = window.chatID

        window.deleteChat(id)
        await eventually { self.harness.inference.cancelled.contains(id) }
        await run.end(.finished(.fixture(stopReason: .cancelled)))
        await window.deleteTask?.value

        #expect(doomed.isClosed)
        #expect(!session.isKeptInBackground(id))
        #expect(activity.mark(for: id) == nil, "a deleted chat is not unread")
        #expect(harness.library.deleted == [id])
        #expect(window.chatID == shownID, "the window was showing another chat and stays there")
        // Nothing was written to the chat after it was deleted.
        let deleteIndex = try #require(harness.log.index(of: "library.deleteChat"))
        #expect(harness.log.all.lastIndex(of: "store.append")! < deleteIndex)
        await stop(task)
    }

    @Test("Deleting all chats stops the ones working in the background and clears every mark")
    func deletingAllChats() async {
        let (window, task) = await runningWindow()
        let working = window.chat
        let workingID = window.chatID
        let run = await startResponse(in: window)
        window.newChat()
        let unreadID = UUID()
        activity.markUnread(unreadID)

        let closing = Task { await self.session.closeAllChats() }
        await eventually { self.harness.inference.cancelled.contains(workingID) }
        await run.end(.finished(.fixture(stopReason: .cancelled)))
        await closing.value

        #expect(working.isClosed)
        #expect(!session.isKeptInBackground(workingID))
        #expect(activity.running.isEmpty)
        #expect(activity.unread.isEmpty)
        #expect(activity.awaitingPermission.isEmpty)
        await stop(task)
    }

    @Test("While every chat is being deleted a new chat sends nothing; the text stays, and is sent afterwards")
    func nothingIsSentWhileAllChatsAreDeleted() async throws {
        let (window, task) = await runningWindow()
        let old = window.chat
        let oldID = window.chatID
        // The chat on screen is answering, so the deletion has to wait for it to stop.
        let oldRun = await startResponse(in: window)
        let anonymous = session.makeAnonymousWindow()
        await anonymous.chat.load()
        anonymous.picker.refresh()
        await anonymous.picker.refreshTask?.value
        var savedBeforeTheErase: [String]?
        var replacementID: UUID?

        let deleting = Task {
            await self.session.deleteAllChats {
                let store = replacementID.flatMap { self.harness.library.existingStore(for: $0) }
                savedBeforeTheErase = store?.storedMessages.map(\.content)
            }
        }
        await eventually { self.harness.inference.cancelled.contains(oldID) }

        // The window is on a new chat already. The user types the next question and sends it.
        let replacement = window.chat
        replacementID = window.chatID
        #expect(replacement !== old)
        await replacement.loadTask?.value
        replacement.selectModel(.primary)
        await replacement.saveTask?.value
        replacement.draft = "New question"
        #expect(!replacement.canSend)
        #expect(replacement.composerNotice == ChatViewModel.deletionNotice)
        replacement.send()
        #expect(replacement.draft == "New question", "not sent, and not lost")
        #expect(!replacement.isBusy)
        #expect(!replacement.send("Another way in"))
        #expect(replacement.queuedMessages.isEmpty)
        #expect(harness.inference.calls.count == 1)

        // An anonymous chat has nothing to do with the saved chats, and works as ever.
        anonymous.chat.selectModel(.primary)
        let anonymousRun = harness.inference.enqueueRun()
        anonymous.chat.send("Private")
        await anonymousRun.emit(.started, .text("Answer"))
        await anonymousRun.end(.finished(.fixture()))
        await anonymous.chat.generationTask?.value
        #expect(anonymous.chat.messages.map(\.content) == ["Private", "Answer"])
        #expect(anonymous.chat.composerNotice == nil)

        // The old chat stops, the chats are erased, and only then can the new chat send.
        await oldRun.end(.finished(.fixture(stopReason: .cancelled)))
        await deleting.value
        #expect(savedBeforeTheErase == [], "nothing of the new chat was there to be erased")
        #expect(replacement.composerNotice == nil)
        #expect(replacement.canSend)
        let run = harness.inference.enqueueRun()
        replacement.send()
        #expect(replacement.draft.isEmpty)
        await run.emit(.started, .text("The answer"))
        await run.end(.finished(.fixture()))
        await replacement.generationTask?.value
        let store = try #require(harness.library.existingStore(for: window.chatID))
        #expect(store.storedMessages.map(\.content) == ["New question", "The answer"])
        await stop(task)
    }

    @Test("Deleting all chats tells every turn to stop at once, and a queued message is not sent meanwhile")
    func deletingAllChatsStopsEveryTurnAtOnce() async throws {
        let (window, task) = await runningWindow()
        // Left answering in the background, with a message queued behind the answer.
        let background = window.chat
        let backgroundID = window.chatID
        let backgroundRun = await startResponse(in: window, "One")
        background.send("Queued")
        window.newChat()
        await window.chat.loadTask?.value
        // The chat on screen is answering too, and takes its time to stop.
        let shown = window.chat
        let shownID = window.chatID
        let shownRun = await startResponse(in: window, "Two")

        let deleting = Task { await self.session.deleteAllChats {} }
        await eventually { self.harness.inference.cancelled.contains(shownID) }

        // The chat in the background was not left waiting for the one on screen.
        #expect(background.closeTask != nil)
        #expect(background.queuedMessages.isEmpty)
        #expect(!shown.isClosed)
        await eventually { self.harness.inference.cancelled.contains(backgroundID) }

        // Its answer was complete just then. The message queued behind it is not sent.
        await backgroundRun.end(.finished(.fixture()))
        await background.closeTask?.value
        #expect(harness.inference.calls.count == 2, "the queued message never reached the model")
        let store = try #require(harness.library.existingStore(for: backgroundID))
        #expect(store.storedMessages.map(\.content) == ["One", "Partial"])

        await shownRun.end(.finished(.fixture(stopReason: .cancelled)))
        await deleting.value
        #expect(shown.isClosed)
        #expect(background.isClosed)
        await stop(task)
    }

    @Test("Deleting all chats kills a command an agent runs in the background while another chat is still loading")
    func deletingAllChatsKillsABackgroundCommandAtOnce() async throws {
        let command = ToolCall.run("echo $$ > pid.txt; sleep 60")
        let engine = ScriptedEngine(responses: [.calling(command), .reply("Slow to start.")])
        let (harness, window, folder) = try await agentWindow([], allowed: true, engine: engine)
        // An open window, as far as the session is concerned: its chat is moved on from first.
        harness.session.register(window)
        let agent = window.chat
        agent.send("Run it")
        func shellIdentifier() -> Int32? {
            Int32((folder.read("pid.txt") ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        await eventually("the command is running") { shellIdentifier() != nil }
        let shell = try #require(shellIdentifier())
        window.newChat()
        #expect(harness.session.isKeptInBackground(agent.chat.id))

        // The chat on screen asks for another model, whose load cannot be interrupted.
        let shown = window.chat
        await shown.loadTask?.value
        shown.setSessionType(.chat)
        shown.selectModel(.primary)
        let loading = Gate()
        await engine.setLoadHook { await loading.pass() }
        try #require(shown.send("Hello"))
        await loading.arrival()

        let deleting = Task { await harness.session.deleteAllChats {} }

        await eventually("the command was killed") { !self.processExists(shell) }
        #expect(!shown.isClosed, "the chat on screen is still waiting for its model")
        loading.open()
        await deleting.value
        #expect(shown.isClosed)
        #expect(agent.isClosed)
        #expect(agent.messages.last?.toolResult?.isError == true)
    }

    /// A chat that is closing in no window and not in the background, with a reply and a
    /// metrics row still to write, and a deletion of every chat started meanwhile.
    private func deleteAllChats(
        whileClosing chat: ChatViewModel,
        _ run: StreamScript<GenerationEvent>,
        until isAsFarAsItGets: @MainActor () -> Bool
    ) async {
        let id = chat.chat.id
        await eventually { self.harness.inference.cancelled.contains(id) }
        #expect(!session.isKeptInBackground(id))
        #expect(!chat.isClosed)
        var closedWhenErased: Bool?
        var recordsWhenErased: Int?

        let deleting = Task {
            await self.session.deleteAllChats {
                closedWhenErased = chat.isClosed
                recordsWhenErased = self.harness.recorder.records.count
            }
        }
        // The deletion has done all it can without the chat that is closing.
        await eventually { closedWhenErased != nil || isAsFarAsItGets() }
        #expect(closedWhenErased == nil, "erased before the chat had finished writing")

        await run.end(.finished(.fixture(outputTokens: 1, stopReason: .cancelled)))
        await deleting.value
        #expect(closedWhenErased == true)
        #expect(recordsWhenErased == 1, "its metrics row was written before the erase, not after")
        #expect(harness.recorder.records.count == 1)
    }

    @Test("Deleting all chats waits for a chat that is being deleted from the sidebar")
    func bulkDeletionWaitsForASidebarDeletion() async throws {
        let (window, task) = await runningWindow()
        let doomed = window.chat
        let id = window.chatID
        let run = await startResponse(in: window)
        window.newChat()
        let shown = window.chat
        window.deleteChat(id)

        await deleteAllChats(whileClosing: doomed, run) { shown.isClosed }

        await window.deleteTask?.value
        #expect(doomed.isClosed)
        #expect(harness.library.deleted == [id])
        await stop(task)
    }

    @Test("Deleting all chats waits for a chat whose window closed while it was answering")
    func bulkDeletionWaitsForAClosedWindow() async throws {
        let (window, task) = await runningWindow()
        let closing = window.chat
        let run = await startResponse(in: window)
        window.close()
        let other = UUID()

        await deleteAllChats(whileClosing: closing, run) { !self.session.canOpen(other) }

        #expect(closing.isClosed)
        #expect(session.canOpen(other))
        await stop(task)
    }

    // MARK: Tool chats

    @Test("A tool chat left waiting for permission says so in the sidebar, and carries on once answered")
    func waitingForPermissionInTheBackground() async throws {
        let engine = ScriptedEngine(responses: [.calling(.write("a.txt", "one\n")), .reply("Written.")])
        let harness = Harness(models: [.tools, .primary], engine: engine)
        let session = harness.session
        let folder = try WorkFolder()
        let window = session.makeWindow(chatID: UUID())
        // Loaded the way a window loads its chat, so that showing the chat again later
        // does not load it a second time (which would replace its tool session mid-turn).
        window.chat.start()
        await window.chat.loadTask?.value
        window.picker.refresh()
        await window.picker.refreshTask?.value
        let chat = window.chat
        let id = window.chatID
        chat.selectModel(.tools)
        chat.setSessionType(.agent)
        chat.setWorkingFolder(folder.url)
        await chat.saveTask?.value

        chat.send("Write a.txt")
        await eventually("the turn asked for permission") { chat.needsPermission }
        #expect(session.activity.mark(for: id) == .needsPermission)

        // Left alone, it waits: nothing is written, and the row says what it waits for.
        window.newChat()
        #expect(session.isKeptInBackground(id))
        #expect(session.activity.mark(for: id) == .needsPermission)
        #expect(!folder.exists("a.txt"))

        // Back in the chat, the prompt is still there to answer.
        window.select(id)
        #expect(window.chat === chat)
        #expect(chat.tools.pendingRequest != nil)
        chat.tools.answer(.allowOnce)
        #expect(session.activity.mark(for: id) == .running)
        await chat.generationTask?.value
        #expect(folder.read("a.txt") == "one\n")
        #expect(session.activity.mark(for: id) == nil)
        #expect(
            chat.messages.last?.content == "Written.",
            "\(chat.messages.map { "\($0.role) \($0.status) [\($0.content)]" }), footer \(chat.footer)"
        )
    }

    // MARK: What is and is not tracked

    @Test("An anonymous chat is never reported: it has no row to mark")
    func anonymousChatsAreNotTracked() async {
        let window = session.makeAnonymousWindow()
        await window.chat.load()
        window.picker.refresh()
        await window.picker.refreshTask?.value
        #expect(window.chat.onActivityChange == nil)

        window.chat.selectModel(.primary)
        let run = harness.inference.enqueueRun()
        window.chat.send("Hello")
        await run.emit(.started, .text("Hi"))
        #expect(window.chat.isBusy)
        #expect(activity.running.isEmpty)
        await run.end(.finished(.fixture()))
        await window.chat.generationTask?.value
        #expect(activity.running.isEmpty && activity.unread.isEmpty && activity.awaitingPermission.isEmpty)
    }

    @Test("The marks: permission before running before unread, and nothing saved")
    func marks() {
        let board = ChatActivity()
        let id = UUID()
        #expect(board.mark(for: id) == nil)

        board.markUnread(id)
        #expect(board.mark(for: id) == .unread)
        board.report(id, isRunning: true, needsPermission: false)
        #expect(board.mark(for: id) == .running)
        board.report(id, isRunning: true, needsPermission: true)
        #expect(board.mark(for: id) == .needsPermission)
        board.report(id, isRunning: true, needsPermission: true)
        #expect(board.awaitingPermission == [id])
        board.report(id, isRunning: false, needsPermission: false)
        #expect(board.mark(for: id) == .unread, "still not looked at")
        board.markRead(id)
        board.markRead(id)
        #expect(board.mark(for: id) == nil)

        let other = UUID()
        board.markUnread(other)
        board.report(id, isRunning: true, needsPermission: true)
        board.forget(id)
        #expect(board.mark(for: id) == nil)
        #expect(board.unread == [other])
        board.report(id, isRunning: true, needsPermission: false)
        board.forgetAll()
        #expect(board.running.isEmpty && board.unread.isEmpty && board.awaitingPermission.isEmpty)

        #expect(ChatMark.allCases.map(\.label) == ["Working", "Waiting for your permission", "New response"])
        // Chat identifiers in memory and nothing more: the marks are not in preferences.
        #expect(!harness.defaultsDump.contains(id.uuidString))
    }

    @Test("The sidebar reads a chat's mark from the app's one board")
    func sidebarMarks() async {
        let chat = ChatSummary(id: UUID(), title: "Saved", updatedAt: Harness.now)
        let window = session.makeWindow(chatID: UUID())
        #expect(window.sidebar.mark(for: chat) == nil)
        activity.report(chat.id, isRunning: true, needsPermission: false)
        #expect(window.sidebar.mark(for: chat) == .running)
        // Every window's sidebar shows the same.
        #expect(session.makeWindow(chatID: UUID()).sidebar.mark(for: chat) == .running)
        activity.report(chat.id, isRunning: false, needsPermission: false)
        activity.markUnread(chat.id)
        #expect(window.sidebar.mark(for: chat) == .unread)
    }
}
