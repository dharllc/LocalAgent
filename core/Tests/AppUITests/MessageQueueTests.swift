import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// Messages sent while a turn is running wait in a queue, go out one by one as each turn is
/// answered, and can be reordered and removed meanwhile (docs/spec/ui.md, "Queued messages").
@MainActor
@Suite("Queued messages", .hangBackstop)
struct MessageQueueTests {
    let harness = Harness()

    /// A chat with a response under way, and the script that response follows.
    private func busyChat(
        _ text: String = "One"
    ) async -> (chat: ChatViewModel, store: FakeChatStore, run: StreamScript<GenerationEvent>) {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send(text)
        await run.emit(.started, .text("Answer to \(text)"))
        return (chat, store, run)
    }

    /// Lets the response that is under way end with an answer, and waits for the next one
    /// to be asked for.
    private func answer(_ run: StreamScript<GenerationEvent>, thenCalls calls: Int) async {
        await run.end(.finished(.fixture()))
        await eventually("the next message was sent") { self.harness.inference.calls.count == calls }
    }

    // MARK: Queueing and sending in order

    @Test("A message sent while the chat is busy waits, and goes out when the answer is in")
    func queuedMessagesAreSentInOrder() async throws {
        let (chat, store, first) = await busyChat()
        let second = harness.inference.enqueueRun()
        let third = harness.inference.enqueueRun()
        var changes = 0
        chat.onActivityChange = { _ in changes += 1 }
        #expect(chat.queuesNextMessage)
        #expect(chat.composerPrompt == "Queue a message")
        #expect(!chat.canQueue, "nothing typed yet")

        chat.draft = "  Two  "
        #expect(chat.canQueue)
        #expect(!chat.canSend)
        chat.send()
        #expect(chat.draft.isEmpty, "the composer is free for the next one")
        #expect(chat.send("Three"))
        #expect(chat.queuedMessages.map(\.text) == ["Two", "Three"])
        #expect(chat.queueTitle == "2 messages queued")
        #expect(!chat.isQueuePaused)
        // Nothing of the queue has been sent or saved.
        #expect(harness.inference.calls.count == 1)
        #expect(store.storedMessages.map(\.content) == ["One"])

        await answer(first, thenCalls: 2)
        #expect(chat.isBusy)
        #expect(chat.queuedMessages.map(\.text) == ["Three"])
        #expect(chat.queueTitle == "1 message queued")
        #expect(chat.messages.map(\.content) == ["One", "Answer to One", "Two"])
        await second.emit(.started, .text("Answer to Two"))
        await answer(second, thenCalls: 3)
        #expect(chat.queuedMessages.isEmpty)
        await third.emit(.started, .text("Answer to Three"))
        await third.end(.finished(.fixture()))
        await chat.generationTask?.value

        #expect(!chat.isBusy)
        #expect(!chat.queuesNextMessage)
        #expect(chat.composerPrompt == "Message")
        #expect(
            chat.messages.map(\.content)
                == ["One", "Answer to One", "Two", "Answer to Two", "Three", "Answer to Three"]
        )
        #expect(store.storedMessages.map(\.content) == chat.messages.map(\.content))
        #expect(harness.recorder.records.count == 3)
        // Each request carried the conversation up to its own message.
        #expect(harness.inference.calls.map(\.request.messages.count) == [1, 3, 5])
        // The chat was busy from the first message to the last answer, without a gap.
        #expect(changes == 1)
    }

    @Test("Blank text is not queued, and neither is anything before the chat has loaded")
    func whatIsNotQueued() async {
        let (chat, _, run) = await busyChat()
        #expect(!chat.send("   \n "))
        #expect(chat.queuedMessages.isEmpty)
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        let unloaded = ChatViewModel(
            store: FakeChatStore(mode: .persisted, log: harness.log),
            environment: harness.environment,
            picker: await harness.makePicker(),
            pasteboard: harness.pasteboard
        )
        #expect(!unloaded.send("Hello"))
        #expect(unloaded.queuedMessages.isEmpty)
        unloaded.draft = "Hello"
        #expect(!unloaded.canQueue)
    }

    // MARK: Rearranging

    @Test("Queued messages can be moved and removed, and are sent in the order they were left in")
    func reorderAndRemove() async throws {
        let (chat, _, first) = await busyChat()
        let second = harness.inference.enqueueRun()
        for text in ["A", "B", "C", "D"] { chat.send(text) }
        let ids = chat.queuedMessages.map(\.id)

        chat.moveQueued(ids[3], to: 0)
        #expect(chat.queuedMessages.map(\.text) == ["D", "A", "B", "C"])
        chat.moveQueued(ids[3], to: 2)
        #expect(chat.queuedMessages.map(\.text) == ["A", "B", "D", "C"])
        chat.moveQueued(ids[0], to: 3)
        #expect(chat.queuedMessages.map(\.text) == ["B", "D", "C", "A"])
        // Past either end is the end; where it already is, and a message that is not there, change nothing.
        chat.moveQueued(ids[1], to: 99)
        #expect(chat.queuedMessages.map(\.text) == ["D", "C", "A", "B"])
        chat.moveQueued(ids[1], to: -4)
        #expect(chat.queuedMessages.map(\.text) == ["B", "D", "C", "A"])
        chat.moveQueued(ids[3], to: 1)
        chat.moveQueued(UUID(), to: 0)
        #expect(chat.queuedMessages.map(\.text) == ["B", "D", "C", "A"])

        chat.removeQueued(ids[1])
        chat.removeQueued(UUID())
        #expect(chat.queuedMessages.map(\.text) == ["D", "C", "A"])
        #expect(chat.queuedMessages.map(\.id) == [ids[3], ids[2], ids[0]])

        await answer(first, thenCalls: 2)
        #expect(chat.messages.last?.content == "D")
        #expect(chat.queuedMessages.map(\.text) == ["C", "A"])
        // What is left can be taken out while the next one is being answered.
        chat.removeQueued(ids[2])
        chat.removeQueued(ids[0])
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(harness.inference.calls.count == 2)
    }

    @Test("Where a dragged row lands, and which rows make room")
    func dragArithmetic() {
        func drag(_ source: Int, by translation: Double, count: Int = 4) -> QueueReorder {
            QueueReorder(source: source, translation: translation, rowHeight: 30, count: count)
        }
        // One place for every row height, to the nearest row.
        #expect(drag(0, by: 0).destination == 0)
        #expect(drag(0, by: 14).destination == 0)
        #expect(drag(0, by: 16).destination == 1)
        #expect(drag(0, by: 61).destination == 2)
        #expect(drag(3, by: -44).destination == 2)
        #expect(drag(3, by: -46).destination == 1)
        // Never out of the queue.
        #expect(drag(1, by: 500).destination == 3)
        #expect(drag(1, by: -500).destination == 0)
        #expect(drag(0, by: 40, count: 1).destination == 0)
        #expect(QueueReorder(source: 2, translation: 50, rowHeight: 0, count: 4).destination == 2)
        #expect(QueueReorder(source: 0, translation: 50, rowHeight: 30, count: 0).destination == 0)

        // Dragged down two places: the two rows it passed step up, the rest stay.
        let down = drag(0, by: 62)
        #expect((0..<4).map(down.offset(forRow:)) == [62, -30, -30, 0])
        // Dragged up one place: the row it passed steps down.
        let up = drag(2, by: -31)
        #expect((0..<4).map(up.offset(forRow:)) == [0, 30, -31, 0])
        // Not far enough to change places: only the dragged row has moved.
        #expect((0..<4).map(drag(1, by: 10).offset(forRow:)) == [0, 10, 0, 0])
        // The dragged row follows the pointer no further than the ends of the queue.
        #expect(drag(1, by: 500).offset(forRow: 1) == 60)
        #expect(drag(1, by: -500).offset(forRow: 1) == -30)
    }

    // MARK: When the queue waits

    @Test("Stop ends the turn and leaves the queue where it is, until Resume")
    func stopPausesTheQueue() async throws {
        let (chat, _, first) = await busyChat()
        let second = harness.inference.enqueueRun()
        chat.send("Two")
        chat.send("Three")

        chat.stop()
        await first.end(.finished(.fixture(stopReason: .cancelled)))
        await chat.generationTask?.value

        #expect(!chat.isBusy)
        #expect(chat.isQueuePaused)
        #expect(chat.queuedMessages.map(\.text) == ["Two", "Three"])
        #expect(chat.queueTitle == "2 messages queued, paused")
        #expect(harness.inference.calls.count == 1, "nothing was sent after Stop")
        #expect(chat.queuesNextMessage)
        #expect(chat.composerPrompt == "Queue a message")

        chat.resumeQueue()
        #expect(chat.isBusy)
        #expect(!chat.isQueuePaused)
        #expect(chat.queuedMessages.map(\.text) == ["Three"])
        await eventually { self.harness.inference.calls.count == 2 }
        #expect(chat.messages.last?.content == "Two")
        // Resume while it is running does nothing.
        chat.resumeQueue()
        #expect(chat.queuedMessages.map(\.text) == ["Three"])
        chat.removeQueued(chat.queuedMessages[0].id)
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(!chat.isQueuePaused)
        // And with nothing queued.
        chat.resumeQueue()
        #expect(!chat.isBusy)
    }

    @Test("A response that fails leaves the queue waiting; sending again puts the message behind it and goes on")
    func failurePausesTheQueue() async throws {
        let (chat, _, first) = await busyChat()
        let second = harness.inference.enqueueRun()
        let third = harness.inference.enqueueRun()
        chat.send("Two")

        await first.end(.failed(.generationFailed(detail: "boom"), nil))
        await chat.generationTask?.value
        #expect(chat.isQueuePaused)
        #expect(chat.messages.last?.status == .interrupted)
        #expect(harness.inference.calls.count == 1)

        // A message sent now does not jump the queue: it goes to the end, and the queue resumes.
        chat.draft = "Three"
        #expect(chat.canQueue)
        chat.send()
        #expect(chat.draft.isEmpty)
        #expect(chat.isBusy)
        #expect(chat.queuedMessages.map(\.text) == ["Three"])
        await eventually { self.harness.inference.calls.count == 2 }
        #expect(chat.messages.last?.content == "Two")
        await second.emit(.started, .text("Answer to Two"))
        await answer(second, thenCalls: 3)
        #expect(chat.messages.last?.content == "Three")
        await third.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.queuedMessages.isEmpty)
    }

    @Test("A failure that leaves no response behind pauses the queue too")
    func failureWithNothingProduced() async {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("One")
        chat.send("Two")
        await run.end(.failed(.generationFailed(detail: "boom"), nil))
        await chat.generationTask?.value
        #expect(chat.footer != .none)
        #expect(chat.isQueuePaused)
        #expect(harness.inference.calls.count == 1)
    }

    @Test("The queue does not send to a model that needs the memory question; Resume asks it")
    func memoryQuestionPausesTheQueue() async throws {
        let (chat, _, first) = await busyChat()
        let second = harness.inference.enqueueRun()
        chat.send("Two")
        // The Mac turns out to be short of memory for this model, and nobody has agreed yet.
        harness.inference.setPhysicalMemory(gibibytes: 9)

        await first.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.isQueuePaused)
        #expect(harness.inference.calls.count == 1)

        chat.resumeQueue()
        #expect(chat.memoryPrompt != nil)
        #expect(chat.queuedMessages.map(\.text) == ["Two"], "still queued while the question is open")
        #expect(!chat.isBusy)
        chat.cancelMemoryPrompt()
        #expect(chat.queuedMessages.map(\.text) == ["Two"])
        #expect(harness.inference.calls.count == 1)

        chat.resumeQueue()
        chat.confirmMemoryPrompt()
        #expect(chat.isBusy)
        #expect(chat.queuedMessages.isEmpty)
        await eventually { self.harness.inference.calls.count == 2 }
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
    }

    @Test("The memory question Resume asked goes away with the last queued message")
    func removingTheLastMessageWithdrawsTheMemoryQuestion() async throws {
        let (chat, _, first) = await busyChat()
        chat.send("Two")
        chat.send("Three")
        harness.inference.setPhysicalMemory(gibibytes: 9)
        await first.end(.finished(.fixture()))
        await chat.generationTask?.value

        chat.resumeQueue()
        #expect(chat.memoryPrompt != nil)
        // One message removed: the question is still about the other.
        chat.removeQueued(chat.queuedMessages[0].id)
        #expect(chat.memoryPrompt != nil)
        // The last one removed: there is nothing left to ask about, and nothing in the way.
        chat.removeQueued(chat.queuedMessages[0].id)
        #expect(chat.memoryPrompt == nil)
        #expect(chat.queuedMessages.isEmpty)
        chat.draft = "A new message"
        #expect(chat.canSend)

        // A message's own question is its own: the queue has no say over it.
        chat.send()
        #expect(chat.memoryPrompt != nil)
        chat.removeQueued(UUID())
        #expect(chat.memoryPrompt != nil, "not the queue's to withdraw")
        chat.cancelMemoryPrompt()
        #expect(chat.draft == "A new message")
    }

    @Test("With no model to send to, the queue waits and Resume does nothing")
    func noModelPausesTheQueue() async {
        let (chat, _, first) = await busyChat()
        chat.send("Two")
        // The model is removed while the response is being written. Nothing tells the
        // chat's picker, which is what a picker is like once its window has closed: the
        // queue itself looks at the catalog before it sends.
        harness.catalog.setModels([.unavailable])
        #expect(chat.selectedModel != nil, "the picker has not heard")

        await first.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.selectedModel == nil)
        #expect(chat.isQueuePaused)
        // The composer says what the queue is waiting for at once, not only after Resume.
        #expect(chat.composerNotice == ChatViewModel.noModelNotice)
        chat.resumeQueue()
        #expect(!chat.isBusy)
        #expect(chat.queuedMessages.map(\.text) == ["Two"])
        #expect(chat.composerNotice == ChatViewModel.noModelNotice)
    }

    // MARK: Tool chats

    @Test("In a tool chat the queue waits for the whole turn, and for a turn that stopped at its step limit")
    func toolTurns() async throws {
        let fixture = try await ToolChat(
            [.calling(.list()), .reply("Listed."), .reply("Second answer.")],
            allowed: true
        )
        fixture.harness.preferences.setStepLimit(1, for: .agent)
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { step in
            if step.call == 0 { await hold.wait() }
        }

        fixture.chat.send("List the folder")
        fixture.chat.send("And then?")
        #expect(fixture.chat.queuedMessages.map(\.text) == ["And then?"])
        hold.open()
        await fixture.chat.generationTask?.value

        // One step was allowed and the model was still calling tools: the queue waits.
        #expect(fixture.chat.footer == .turn(.stepLimit(1)))
        #expect(fixture.chat.holdsTurnOutcome, "why it stopped is known only to the chat")
        #expect(fixture.chat.isQueuePaused)
        #expect(await fixture.engine.requests.count == 1)

        // Continue lets the turn finish, and then the queued message goes out.
        fixture.chat.continueTurn()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.queuedMessages.isEmpty)
        #expect(await fixture.engine.requests.count == 3)
        let texts = fixture.chat.transcriptMessages.map(\.content)
        #expect(texts == ["List the folder", "", "Listed.", "And then?", "Second answer."])
        #expect(fixture.chat.footer == .none)
    }

    @Test("An agent's queue does not send into a working folder that has gone; choosing one sets it going again")
    func aMissingFolderPausesTheQueue() async throws {
        let fixture = try await ToolChat([.reply("First answer."), .reply("Second answer.")], allowed: true)
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { step in
            if step.call == 0 { await hold.wait() }
        }
        fixture.chat.send("One")
        fixture.chat.send("Two")
        // The folder is deleted while the model is answering.
        try FileManager.default.removeItem(atPath: fixture.folder.path)
        #expect(fixture.chat.sessionNotice == nil, "the session was made when the folder was there")
        hold.open()
        await fixture.chat.generationTask?.value

        #expect(fixture.chat.isQueuePaused)
        #expect(fixture.chat.queuedMessages.map(\.text) == ["Two"])
        #expect(await fixture.engine.requests.count == 1, "nothing was sent against the missing folder")
        #expect(fixture.store.storedMessages.map(\.content) == ["One", "First answer."])
        #expect(fixture.chat.sessionNotice?.hasSuffix(ChatViewModel.folderProblemAdvice) == true)
        #expect(fixture.chat.offersFolderChoice)
        #expect(fixture.chat.tools.loop == nil)

        // Resume cannot send either, and leaves the message where it is.
        fixture.chat.resumeQueue()
        #expect(!fixture.chat.isBusy)
        #expect(fixture.chat.queuedMessages.map(\.text) == ["Two"])

        // With a folder chosen the queue can go on.
        let replacement = try WorkFolder("replacement")
        fixture.chat.workingFolderChosen(.success(replacement.url))
        #expect(fixture.chat.sessionNotice == nil)
        fixture.chat.resumeQueue()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.queuedMessages.isEmpty)
        #expect(fixture.chat.messages.last?.content == "Second answer.")
    }

    @Test("A queue does not carry \"always allow\" to where a folder's path now leads")
    func aFolderReplacedByALinkPausesTheQueue() async throws {
        let command = ToolCall.run("echo ran > ran.txt")
        let fixture = try await ToolChat(
            [.reply("First answer."), .calling(command), .reply("Ran it.")],
            allowed: true
        )
        let elsewhere = try WorkFolder("elsewhere")
        let original = fixture.folder.path
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { step in
            if step.call == 0 { await hold.wait() }
        }
        fixture.chat.send("One")
        fixture.chat.send("Run the command")
        #expect(fixture.tools.permissionMode == .alwaysAllow)
        // During the turn the folder is moved away and a link to another directory is put
        // where it was. The path still exists and is still a directory.
        try FileManager.default.moveItem(atPath: original, toPath: original + "-moved")
        try FileManager.default.createSymbolicLink(atPath: original, withDestinationPath: elsewhere.path)
        hold.open()
        await fixture.chat.generationTask?.value

        // The queued message was not sent: the command never ran, here or there.
        #expect(fixture.chat.isQueuePaused)
        #expect(fixture.chat.queuedMessages.map(\.text) == ["Run the command"])
        #expect(await fixture.engine.requests.count == 1)
        #expect(!elsewhere.exists("ran.txt"))
        #expect(fixture.chat.tools.loop == nil)
        #expect(
            fixture.chat.sessionNotice == ToolSessionViewModel.folderMovedProblem + ChatViewModel.folderProblemAdvice
        )
        #expect(fixture.chat.offersFolderChoice)
        fixture.chat.resumeQueue()
        #expect(!fixture.chat.isBusy)

        // Choosing the same path again opens the directory it now leads to, as itself, with
        // that directory's own setting: Ask. The grant stayed with the folder it was for.
        fixture.chat.workingFolderChosen(.success(URL(filePath: original)))
        await fixture.settle()
        #expect(fixture.tools.workingFolder == elsewhere.path)
        #expect(fixture.tools.permissionMode == .ask)
        #expect(fixture.harness.permissions.allowed == [original])

        // Now the queue goes on, and the command waits for the user instead of running.
        fixture.chat.resumeQueue()
        await eventually("the command asks first") { fixture.tools.pendingRequest != nil }
        #expect(!elsewhere.exists("ran.txt"))
        fixture.chat.tools.answer(.deny)
        await fixture.chat.generationTask?.value
        #expect(!elsewhere.exists("ran.txt"))
    }

    @Test("A message sent when the folder has gone is not sent, and stays in the composer")
    func sendingChecksTheFolder() async throws {
        let fixture = try await ToolChat([.reply("Never.")], allowed: true)
        try FileManager.default.removeItem(atPath: fixture.folder.path)
        fixture.chat.draft = "Hello"
        fixture.chat.send()
        #expect(fixture.chat.draft == "Hello")
        #expect(!fixture.chat.isBusy)
        #expect(fixture.chat.tools.folderProblem == ToolSessionViewModel.folderMovedProblem)
        #expect(await fixture.engine.requests.isEmpty)
        // A chat with no session has nothing to check.
        #expect(fixture.chat.tools.checkFolderInPlace())
    }

    @Test("Resume finds a folder that has gone, too")
    func resumeChecksTheFolder() async throws {
        let fixture = try await ToolChat([.reply("First answer.")], allowed: true)
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { _ in await hold.wait() }
        fixture.chat.send("One")
        fixture.chat.send("Two")
        fixture.chat.stop()
        hold.open()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.isQueuePaused)

        try FileManager.default.removeItem(atPath: fixture.folder.path)
        fixture.chat.resumeQueue()
        #expect(!fixture.chat.isBusy)
        #expect(fixture.chat.queuedMessages.map(\.text) == ["Two"])
        #expect(fixture.chat.tools.folderProblem != nil)
    }

    // MARK: Leaving the chat, and closing it

    @Test("A chat left with messages queued sends them all in the background, then is unread")
    func theQueueRunsInTheBackground() async throws {
        let window = harness.session.makeWindow(chatID: UUID())
        // Loaded the way a window loads its chat, so that showing the chat again later
        // does not load it a second time (which would replace its tool session mid-turn).
        window.chat.start()
        await window.chat.loadTask?.value
        window.picker.refresh()
        await window.picker.refreshTask?.value
        let chat = window.chat
        let id = window.chatID
        chat.selectModel(.primary)
        let first = harness.inference.enqueueRun()
        let second = harness.inference.enqueueRun()
        chat.send("One")
        await first.emit(.started, .text("Answer to One"))
        chat.send("Two")

        window.newChat()
        #expect(harness.session.isKeptInBackground(id))
        await answer(first, thenCalls: 2)
        #expect(harness.session.activity.mark(for: id) == .running, "one answer is in, but it is not done")
        #expect(harness.session.isKeptInBackground(id))
        #expect(chat.closeTask == nil)

        await second.emit(.started, .text("Answer to Two"))
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(harness.session.activity.mark(for: id) == .unread)
        #expect(!harness.session.isKeptInBackground(id))
        await chat.closeTask?.value
        let store = try #require(harness.library.existingStore(for: id))
        #expect(store.storedMessages.map(\.content) == ["One", "Answer to One", "Two", "Answer to Two"])
    }

    @Test("A chat whose queue paused in the background is kept, queue and all, until it is opened again")
    func aPausedQueueIsKept() async throws {
        let window = harness.session.makeWindow(chatID: UUID())
        // Loaded the way a window loads its chat, so that showing the chat again later
        // does not load it a second time (which would replace its tool session mid-turn).
        window.chat.start()
        await window.chat.loadTask?.value
        window.picker.refresh()
        await window.picker.refreshTask?.value
        let chat = window.chat
        let id = window.chatID
        chat.selectModel(.primary)
        let first = harness.inference.enqueueRun()
        chat.send("One")
        await first.emit(.started, .text("Partial"))
        chat.send("Two")
        window.newChat()

        await first.end(.failed(.generationFailed(detail: "boom"), nil))
        await chat.generationTask?.value
        #expect(harness.session.activity.mark(for: id) == .unread)
        #expect(harness.session.isKeptInBackground(id), "closing it would lose what is queued")
        #expect(chat.closeTask == nil)

        window.select(id)
        #expect(window.chat === chat)
        #expect(chat.queuedMessages.map(\.text) == ["Two"])
        #expect(chat.isQueuePaused)
        #expect(harness.session.activity.mark(for: id) == nil)

        // Leaving it again, still paused, keeps it again.
        window.newChat()
        #expect(harness.session.isKeptInBackground(id))
        #expect(chat.closeTask == nil)
        window.select(id)
        #expect(window.chat === chat)

        // With the queue emptied it is an ordinary idle chat, closed when the window moves on.
        chat.removeQueued(chat.queuedMessages[0].id)
        window.newChat()
        #expect(!harness.session.isKeptInBackground(id))
        await chat.closeTask?.value
        #expect(chat.isClosed)
    }

    @Test("Closing a chat drops what was queued, and nothing queued is ever saved")
    func closingDropsTheQueue() async throws {
        let (chat, store) = await harness.makeChat(mode: .anonymous)
        let run = harness.inference.enqueueRun()
        chat.send("One")
        await run.emit(.started, .text("Partial"))
        chat.send("QUEUED-SECRET-7F3K")
        #expect(chat.queuedMessages.count == 1)
        #expect(!store.storedMessages.contains { $0.content.contains("QUEUED-SECRET") })
        #expect(!harness.defaultsDump.contains("QUEUED-SECRET"))

        chat.close()
        await eventually { self.harness.inference.cancelled.contains(chat.chat.id) }
        await run.end(.finished(.fixture(stopReason: .cancelled)))
        await chat.closeTask?.value
        #expect(chat.queuedMessages.isEmpty)
        #expect(harness.inference.calls.count == 1, "the queued message was never sent")
        #expect(store.storedMessages.isEmpty)
        #expect(!harness.log.all.joined().contains("QUEUED-SECRET"))
    }
}
