import AgentTools
import AppCore
import Foundation
import Inference
import Persistence
import Synchronization
import Testing

@testable import AppUI

/// Scheduled tasks run: what makes a task due, how a run starts its chat and how it ends,
/// over a real app session whose model is scripted (docs/spec/tasks.md, "How a scheduled
/// task runs").
@MainActor
@Suite("Scheduled tasks: running", .hangBackstop)
struct TaskSchedulerTests {
    let fixture: TasksFixture
    private let vision = ModelDescriptor.vision

    init() throws {
        fixture = try TasksFixture(models: [.vision, .primary, .tools], organizer: false)
        fixture.harness.preferences.lastModel = ModelDescriptor.vision.ref
    }

    var harness: Harness { fixture.harness }
    var scheduler: TaskScheduler { fixture.scheduler }
    var store: ScheduledTaskFolderStore { fixture.store }
    var clock: TestClock { fixture.clock }
    var session: AppSession { harness.session }

    /// A time in November 2026, in UTC. The 18th is a Wednesday.
    private func november(_ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(
            from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute, second: second)
        )!
    }

    private let daily = TaskSchedule(cadence: .daily, hour: 9, minute: 0)

    /// What the model answers, and the turn's end.
    private func answer(_ run: StreamScript<GenerationEvent>, _ text: String = "Done.") async {
        await run.emit(.started, .text(text))
        await run.end(.finished(.fixture()))
    }

    /// Waits until no run is under way and the last one's end has been saved.
    private func settle() async {
        await eventually("the run ended") { scheduler.live.isEmpty }
        await scheduler.saveTask?.value
    }

    private func runs(_ id: String) async -> [ScheduledRun] {
        await store.runs(of: id)
    }

    /// Starts a run by hand and waits until its model has been asked.
    @discardableResult
    private func start(_ id: String) async throws -> (run: StreamScript<GenerationEvent>, chat: UUID) {
        let before = harness.inference.calls.count
        let script = harness.inference.enqueueRun()
        await scheduler.runNow(id)
        let chat = try #require(scheduler.liveChat(of: id))
        await eventually("the model was asked") { harness.inference.calls.count > before }
        return (script, chat)
    }

    // MARK: A task that is due

    @Test("A task that is due starts a chat of its own, with the instructions as its first message")
    func dueTask() async throws {
        let task = try await fixture.add(
            "Daily briefing",
            instructions: "Summarize my day.",
            schedule: daily
        )
        await store.save(ScheduledTaskState(handledThrough: november(17, 12)), of: task.id)
        clock.set(november(18, 9, 1))
        let script = harness.inference.enqueueRun()

        await scheduler.tick()
        await eventually("the model was asked") { harness.inference.calls.count == 1 }

        let call = harness.inference.calls[0]
        #expect(call.request.messages.last?.role == .user)
        #expect(call.request.messages.last?.content == "Summarize my day.")
        #expect(call.request.origin == .scheduledTask)
        #expect(call.request.tools.isEmpty)
        #expect(call.model.ref == vision.ref)

        // The run is saved as soon as it begins, with nothing of the conversation in it.
        let started = try #require(await runs(task.id).first)
        #expect(await runs(task.id).count == 1)
        #expect(started.trigger == .schedule)
        #expect(started.scheduledFor == november(18, 9))
        #expect(started.startedAt == november(18, 9, 1))
        #expect(started.outcome == nil && started.endedAt == nil && started.message == nil)
        let chatID = try #require(started.chatID)
        #expect(scheduler.isRunning(task.id))
        #expect(scheduler.liveChat(of: task.id) == chatID)
        #expect(session.activity.mark(for: chatID) == .running)
        #expect(session.isKeptInBackground(chatID))
        #expect(await store.state(of: task.id).handledThrough == november(18, 9))

        clock.advance(by: 29)
        await answer(script)
        await settle()

        let ended = try #require(await runs(task.id).first)
        #expect(await runs(task.id).count == 1)
        #expect(ended.id == started.id)
        #expect(ended.outcome == .completed)
        #expect(ended.message == nil)
        #expect(ended.endedAt == november(18, 9, 1, 29))
        #expect(!scheduler.isRunning(task.id))
        #expect(scheduler.liveChat(of: task.id) == nil)

        // The run is an ordinary saved chat, titled with the task's name.
        let saved = try #require(harness.library.existingStore(for: chatID))
        #expect(saved.storedChat.title == "Daily briefing")
        #expect(saved.storedChat.modelRef == vision.ref)
        #expect(saved.storedChat.sessionType == .chat)
        #expect(saved.storedMessages.map(\.role) == [.user, .assistant])
        #expect(saved.storedMessages.map(\.content) == ["Summarize my day.", "Done."])
        #expect(harness.recorder.records.count == 1)
        // Nobody was looking: it is unread, and was closed like any chat no window shows.
        #expect(session.activity.mark(for: chatID) == .unread)
        #expect(!session.isKeptInBackground(chatID))
        await eventually("the chat was closed") { harness.inference.discarded == [chatID] }
    }

    @Test("A task's own model is used, and nothing about the run becomes the user's choice")
    func nothingIsRemembered() async throws {
        let task = try await fixture.add("Sweep", model: "mlx-community/Example-7B-8bit")
        #expect(harness.preferences.lastModel == vision.ref)
        let (script, chat) = try await start(task.id)
        #expect(harness.inference.calls[0].model.ref == ModelDescriptor.primary.ref)
        await answer(script)
        await settle()
        #expect(harness.preferences.lastModel == vision.ref)
        #expect(harness.preferences.defaultSessionType == .chat)
        #expect(harness.preferences.defaultWorkingFolder == nil)
        let saved = try #require(harness.library.existingStore(for: chat))
        #expect(saved.storedChat.modelRef == ModelDescriptor.primary.ref)
        #expect(await runs(task.id).first?.trigger == .manual)
        #expect(await runs(task.id).first?.scheduledFor == nil)
    }

    @Test("A model is found in the folder the task names, or else anywhere")
    func modelFolders() async throws {
        var copy = ModelDescriptor.primary
        copy.ref.sourceFolder = "/external/models"
        harness.catalog.setModels([.vision, .primary, copy])
        let inFolder = try await fixture.add("Here", model: copy.ref.repoID, modelFolder: "/external/models")
        let (first, _) = try await start(inFolder.id)
        #expect(harness.inference.calls[0].model.ref == copy.ref)
        await answer(first)
        await settle()

        let elsewhere = try await fixture.add("There", model: copy.ref.repoID, modelFolder: "/gone")
        let (second, _) = try await start(elsewhere.id)
        #expect(harness.inference.calls[1].model.ref == ModelDescriptor.primary.ref)
        await answer(second)
        await settle()
    }

    @Test("A task with a folder is an agent chat in it, and the folder does not become the default")
    func agentRun() async throws {
        let folder = try WorkFolder()
        let engine = ScriptedEngine(responses: [.calling(.list(), saying: "Listing."), .reply("All done.")])
        let fixture = try TasksFixture(models: [.tools], organizer: false, engine: engine)
        fixture.harness.preferences.lastModel = ModelDescriptor.tools.ref
        let task = try await fixture.add("Folder digest", instructions: "Look around.", folder: folder.path)

        await fixture.scheduler.runNow(task.id)
        await eventually("the run ended") { fixture.scheduler.live.isEmpty }
        await fixture.scheduler.saveTask?.value

        let run = try #require(await fixture.store.runs(of: task.id).first)
        #expect(run.outcome == .completed)
        let chat = try #require(run.chatID)
        let saved = try #require(fixture.harness.library.existingStore(for: chat))
        #expect(saved.storedChat.sessionType == .agent)
        #expect(saved.storedChat.workingDirectory == folder.path)
        #expect(saved.storedMessages.first?.content == "Look around.")
        #expect(saved.storedMessages.contains { $0.role == .tool })
        #expect(saved.storedMessages.last?.content == "All done.")
        #expect(fixture.harness.preferences.defaultSessionType == .chat)
        #expect(fixture.harness.preferences.defaultWorkingFolder == nil)
        #expect(fixture.harness.preferences.lastModel == ModelDescriptor.tools.ref)
        #expect(fixture.harness.recorder.records.map(\.metrics.origin).allSatisfy { $0 == .scheduledTask })
    }

    @Test("An agent with no folder works in a folder of the task's own, which is made for the run")
    func ownFolder() async throws {
        let engine = ScriptedEngine(responses: [.reply("All done.")])
        let fixture = try TasksFixture(models: [.tools], organizer: false, engine: engine)
        fixture.harness.preferences.lastModel = ModelDescriptor.tools.ref
        let task = try await fixture.add("Own folder", mode: .agent)
        let own = fixture.store.ownFolder(of: task.id)
        #expect(!FileManager.default.fileExists(atPath: own))

        await fixture.scheduler.runNow(task.id)
        await eventually("the run ended") { fixture.scheduler.live.isEmpty }
        await fixture.scheduler.saveTask?.value

        var isFolder: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: own, isDirectory: &isFolder) && isFolder.boolValue)
        let run = try #require(await fixture.store.runs(of: task.id).first)
        #expect(run.outcome == .completed)
        let chat = try #require(run.chatID)
        let saved = try #require(fixture.harness.library.existingStore(for: chat))
        #expect(saved.storedChat.sessionType == .agent)
        // The chat keeps the folder with its symbolic links resolved.
        #expect(saved.storedChat.workingDirectory == TasksViewModel.canonical(own))
        #expect(fixture.harness.preferences.defaultWorkingFolder == nil)
    }

    @Test("A plain chat has no folder, and none is made for it, even if the task names one")
    func chatHasNoFolder() async throws {
        let task = try await fixture.add("Plain", mode: .chat)
        let own = store.ownFolder(of: task.id)
        let (script, chat) = try await start(task.id)
        await answer(script)
        await settle()
        #expect(!FileManager.default.fileExists(atPath: own))
        let saved = try #require(harness.library.existingStore(for: chat))
        #expect(saved.storedChat.sessionType == .chat)
        #expect(saved.storedChat.workingDirectory == nil)

        // A task in code with both: the mode decides.
        let both = ScheduledTask(name: "Both", instructions: "Go.", mode: .chat, folder: "/Volumes/Work")
        let made = try await scheduler.create(both)
        let (second, other) = try await start(made.id)
        await answer(second)
        await settle()
        #expect(harness.library.existingStore(for: other)?.storedChat.workingDirectory == nil)
    }

    @Test("An agent run that stops at its step limit is saved as stopped, with the reason")
    func stepLimit() async throws {
        let folder = try WorkFolder()
        let engine = ScriptedEngine(responses: [.calling(.list(), saying: "Listing."), .reply("Never reached.")])
        let fixture = try TasksFixture(models: [.tools], organizer: false, engine: engine)
        fixture.harness.preferences.lastModel = ModelDescriptor.tools.ref
        fixture.harness.preferences.setStepLimit(1, for: .agent)
        let task = try await fixture.add("Limited", folder: folder.path)

        await fixture.scheduler.runNow(task.id)
        await eventually("the run ended") { fixture.scheduler.live.isEmpty }
        await fixture.scheduler.saveTask?.value

        let run = try #require(await fixture.store.runs(of: task.id).first)
        #expect(run.outcome == .stopped)
        #expect(run.message == ToolTurnNotice.stepLimit(1).message)
        #expect(run.endedAt != nil)
    }

    // MARK: How a run ends

    @Test("A turn that fails is saved as failed, with the message")
    func failedTurn() async throws {
        let task = try await fixture.add("Fails")
        let (script, _) = try await start(task.id)
        let error = InferenceError.promptTooLong(promptTokens: 9000, limit: 8192)
        await script.emit(.started)
        await script.end(.failed(error, nil))
        await settle()
        let run = try #require(await runs(task.id).first)
        #expect(run.outcome == .failed)
        #expect(run.message == error.userMessage)
        #expect(run.endedAt != nil)
        #expect(run.chatID != nil)
    }

    @Test("A phone reply to a failed background run counts as a user turn")
    func phoneReplyToBackgroundRun() async throws {
        let task = try await fixture.add("Briefing", model: ModelDescriptor.primary.ref.repoID)
        let (script, id) = try await start(task.id)
        await script.emit(.started)
        await script.end(.failed(.promptTooLong(promptTokens: 9000, limit: 8192), nil))
        await settle()

        let chat = try #require(session.liveSavedChat(id))
        let last = try #require(chat.transcriptMessages.last?.id)
        #expect(session.isKeptInBackground(id))
        #expect(chat.holdsTurnOutcome)
        #expect(harness.inference.calls[0].request.origin == .scheduledTask)
        #expect(await session.sendRemote("Stale", id: id, after: UUID()) != nil)
        #expect(chat.origin == .scheduledTask)
        #expect(harness.preferences.lastModel == vision.ref)

        let followUp = harness.inference.enqueueRun()
        #expect(await session.sendRemote("Try a shorter answer", id: id, after: last) == nil)
        await eventually { harness.inference.calls.count == 2 }
        #expect(harness.inference.calls[1].request.origin == .window)
        #expect(harness.preferences.lastModel == ModelDescriptor.primary.ref)
        await answer(followUp)
        await chat.generationTask?.value
        #expect(harness.recorder.records.last?.metrics.origin == .window)
        #expect(await runs(task.id).map(\.outcome) == [.failed])
    }

    @Test("A chat that a window opens while its turn runs is that window's chat, and the run still ends")
    func openedInAWindow() async throws {
        let task = try await fixture.add("Watched", model: "mlx-community/Example-7B-8bit")
        let (script, chat) = try await start(task.id)
        let window = session.makeWindow(chatID: UUID())
        let following = Task { await window.run() }
        await eventually { window.chat.isLoaded && window.picker.hasLoaded && window.sidebar.hasLoaded }

        window.select(chat)
        let opened = window.chat
        #expect(opened.chat.id == chat)
        #expect(opened.origin == .window)
        #expect(!session.isKeptInBackground(chat))
        #expect(scheduler.isRunning(task.id))
        #expect(session.activity.mark(for: chat) == .running)

        // Stop is the user's, in a window: the run is stopped.
        await script.emit(.started, .text("Partial"))
        opened.stop()
        await script.end(.finished(.fixture(stopReason: .cancelled)))
        await settle()
        let run = try #require(await runs(task.id).first)
        #expect(run.outcome == .stopped)
        #expect(run.message == ToolTurnNotice.stopped.message)
        #expect(!opened.isClosed)

        // What is asked next is a window's, and is remembered like it.
        #expect(harness.preferences.lastModel == vision.ref)
        let next = harness.inference.enqueueRun()
        opened.send("And now?")
        await eventually("the model was asked again") { harness.inference.calls.count == 2 }
        #expect(harness.inference.calls[1].request.origin == .window)
        await answer(next)
        await opened.generationTask?.value
        #expect(harness.preferences.lastModel == ModelDescriptor.primary.ref)
        #expect(harness.recorder.records.count == 2)

        harness.catalog.finishUpdates()
        harness.library.finishChanges()
        following.cancel()
        await following.value
    }

    @Test("Quitting the app while a run is under way ends it as interrupted")
    func quitting() async throws {
        let task = try await fixture.add("Quit")
        let (script, _) = try await start(task.id)
        await script.emit(.started, .text("Partial"))
        let work = try #require(session.workBeforeQuitting())
        let quitting = Task { await work() }
        await script.end(.finished(.fixture(stopReason: .cancelled)))
        await quitting.value
        await settle()
        let run = try #require(await runs(task.id).first)
        #expect(run.outcome == .interrupted)
        #expect(run.message == nil)
        #expect(run.endedAt != nil)
    }

    @Test("Deleting a run's chat while it works ends the run as interrupted")
    func chatDeleted() async throws {
        let task = try await fixture.add("Deleted chat")
        let (script, chat) = try await start(task.id)
        await script.emit(.started, .text("Partial"))
        let deleting = Task { await session.deleteChat(chat) {} }
        await script.end(.finished(.fixture(stopReason: .cancelled)))
        await deleting.value
        await settle()
        #expect(await runs(task.id).first?.outcome == .interrupted)
    }

    @Test("Deleting a task whose run is under way leaves the chat going, and saves nothing more")
    func taskDeletedMidRun() async throws {
        let doomed = try await fixture.add("Doomed")
        let other = try await fixture.add("Other")
        let (script, chat) = try await start(doomed.id)
        let (otherScript, otherChat) = try await start(other.id)
        #expect(scheduler.live.count == 2)

        try await scheduler.delete(doomed.id)
        #expect(!scheduler.isRunning(doomed.id))
        #expect(scheduler.isRunning(other.id))
        #expect(scheduler.liveChat(of: other.id) == otherChat)

        await answer(script)
        await eventually("the chat ended") { harness.recorder.records.count == 1 }
        #expect(scheduler.saveTask == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.tasksFolder.appending(path: doomed.id).path))
        let saved = try #require(harness.library.existingStore(for: chat))
        #expect(saved.storedMessages.last?.content == "Done.")

        await answer(otherScript)
        await settle()
        #expect(await runs(other.id).first?.outcome == .completed)
    }

    // MARK: Runs that cannot start

    @Test("A run that cannot start is saved as failed, with why, and starts no chat")
    func cannotStart() async throws {
        let folder = try WorkFolder()
        let picker = await harness.makePicker()

        func failure(
            _ task: ScheduledTask,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> String? {
            await scheduler.runNow(task.id)
            let run = try #require(await runs(task.id).first, sourceLocation: sourceLocation)
            #expect(run.outcome == .failed, sourceLocation: sourceLocation)
            #expect(run.chatID == nil, sourceLocation: sourceLocation)
            #expect(run.endedAt == clock.now, sourceLocation: sourceLocation)
            #expect(scheduler.live.isEmpty, sourceLocation: sourceLocation)
            #expect(harness.inference.calls.isEmpty, sourceLocation: sourceLocation)
            return run.message
        }

        // A model that is not installed.
        let missing = try await fixture.add("Missing", model: "mlx-community/Gone-1B-4bit")
        #expect(try await failure(missing) == ChatViewModel.scheduledNoModel)

        // A model that is switched off in Settings.
        harness.preferences.setModel(ModelDescriptor.primary.ref, enabled: false)
        let off = try await fixture.add("Off", model: ModelDescriptor.primary.ref.repoID)
        #expect(try await failure(off) == ChatViewModel.scheduledNoModel)
        harness.preferences.setModel(ModelDescriptor.primary.ref, enabled: true)

        // No model to use as the default.
        harness.preferences.lastModel = nil
        let unset = try await fixture.add("Unset")
        #expect(try await failure(unset) == ChatViewModel.scheduledNoDefaultModel)
        harness.preferences.lastModel = vision.ref

        // A model too large for this Mac.
        harness.inference.setPhysicalMemory(gibibytes: 8)
        let large = try await fixture.add("Large", model: ModelDescriptor.primary.ref.repoID)
        let summary = try #require(picker.memoryWarning(for: .primary)?.summary)
        #expect(try await failure(large) == summary)
        harness.inference.setPhysicalMemory(gibibytes: 128)

        // An agent chat's model must be able to use tools.
        let blind = try await fixture.add("Blind", model: ModelDescriptor.primary.ref.repoID, folder: folder.path)
        #expect(try await failure(blind) == ChatViewModel.noToolSupportNotice)

        // A folder that is not there.
        let lost = try await fixture.add("Lost", model: ModelDescriptor.tools.ref.repoID, folder: folder.path + "/gone")
        let message = try #require(try await failure(lost))
        #expect(message.hasSuffix(ChatViewModel.folderProblemAdvice))
    }

    @Test("A model that is a tight fit is loaded without the question a window would ask")
    func tightFit() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let task = try await fixture.add("Tight", model: ModelDescriptor.primary.ref.repoID)
        #expect(!harness.environment.memoryConsent.contains(ModelDescriptor.primary.ref))
        let (script, _) = try await start(task.id)
        #expect(harness.environment.memoryConsent.contains(ModelDescriptor.primary.ref))
        await answer(script)
        await settle()
        #expect(await runs(task.id).first?.outcome == .completed)
    }

    @Test("A run does nothing when the app session is gone")
    func sessionGone() async throws {
        let scratch = try ScratchFiles(marker: "GONE")
        let scheduler: TaskScheduler
        var gone: Harness? = Harness(models: [.vision], tasksFolder: scratch.folder.appending(path: "tasks"))
        scheduler = try #require(gone?.session.scheduler)
        let made = try await scheduler.create(ScheduledTask(name: "Orphan", instructions: "Go."))
        gone = nil
        let run = try #require(await scheduler.begin(made, trigger: .manual))
        #expect(run.outcome == .failed)
        #expect(run.message == TaskScheduler.appClosing)
        #expect(run.chatID == nil)
        #expect(await scheduler.store.runs(of: made.id) == [run])
    }

    @Test("The session refuses to start a chat it cannot")
    func sessionRefusals() async throws {
        func chat(_ instructions: String = "Go.") -> ScheduledChat {
            ScheduledChat(title: "T", instructions: instructions, model: nil, folder: nil)
        }
        // Words that are all white space are no message.
        let blank = UUID()
        #expect(await session.startScheduledChat(chat("  \n "), id: blank) == ChatViewModel.scheduledRefusal)
        #expect(!session.isKeptInBackground(blank))
        #expect(harness.inference.calls.isEmpty)

        // A chat that already has messages is not one to start.
        let used = UUID()
        let earlier = ChatMessage(role: .user, content: "Earlier", createdAt: clock.now)
        harness.library.setStore(
            FakeChatStore(mode: .persisted, chat: Chat(id: used), messages: [earlier], log: harness.log),
            for: used
        )
        #expect(await session.startScheduledChat(chat(), id: used) == ChatViewModel.scheduledRefusal)
        #expect(!session.isKeptInBackground(used))

        // A store that cannot be read says so.
        let broken = UUID()
        let store = FakeChatStore(mode: .persisted, chat: Chat(id: broken), log: harness.log)
        store.fail(.chat)
        harness.library.setStore(store, for: broken)
        let reason = await session.startScheduledChat(chat(), id: broken)
        #expect(reason != nil && reason != ChatViewModel.scheduledRefusal)

        // Nothing is sent while every chat is being deleted.
        var during: String?
        await session.deleteAllChats { during = await session.startScheduledChat(chat(), id: UUID()) }
        #expect(during == ChatViewModel.scheduledRefusal)
        #expect(harness.inference.calls.isEmpty)
    }

    @Test("A turn's end is read from the chat: closing, a store failure, Stop, or an answer")
    func outcomes() async throws {
        let (chat, store) = await harness.makeChat()
        #expect(chat.scheduledOutcome.outcome == .completed)
        #expect(chat.scheduledOutcome.message == nil)

        store.fail(.append)
        let script = harness.inference.enqueueRun()
        chat.send("Hello")
        await script.emit(.started, .text("Hi"))
        await script.end(.finished(.fixture()))
        await chat.generationTask?.value
        let failed = chat.scheduledOutcome
        #expect(failed.outcome == .failed)
        #expect(failed.message != nil)

        chat.close()
        #expect(chat.scheduledOutcome.outcome == .interrupted)
        #expect(chat.scheduledOutcome.message == nil)
        await chat.closeTask?.value
    }

    // MARK: Looking at the schedule

    @Test("A task whose time has not come, a manual one, and one that cannot be read, do not run")
    func notDue() async throws {
        let early = try await fixture.add("Early", schedule: daily)
        let manual = try await fixture.add("Manual")
        try fixture.write("broken", "no settings at all")
        await store.save(ScheduledTaskState(handledThrough: november(18, 9)), of: early.id)
        clock.set(november(18, 12))
        await scheduler.tick()
        #expect(harness.inference.calls.isEmpty)
        #expect(await runs(early.id).isEmpty)
        #expect(await runs(manual.id).isEmpty)
        #expect(await store.state(of: manual.id) == ScheduledTaskState())
        #expect(await store.state(of: "broken") == ScheduledTaskState())
        #expect(await store.state(of: early.id).handledThrough == november(18, 9))
    }

    @Test("A run that comes due while the run before it is under way is saved as skipped")
    func skipped() async throws {
        let task = try await fixture.add("Hourly", schedule: TaskSchedule(cadence: .hourly))
        await store.save(ScheduledTaskState(handledThrough: november(18, 9)), of: task.id)
        clock.set(november(18, 10, 0, 30))
        let script = harness.inference.enqueueRun()
        await scheduler.tick()
        await eventually { harness.inference.calls.count == 1 }
        let first = try #require(await runs(task.id).first)
        #expect(first.trigger == .schedule)
        #expect(first.scheduledFor == november(18, 10))

        clock.set(november(18, 11, 0, 30))
        await scheduler.tick()
        let saved = await runs(task.id)
        #expect(saved.count == 2)
        let skipped = try #require(saved.first)
        #expect(skipped.outcome == .skipped)
        #expect(skipped.message == TaskScheduler.stillRunning)
        #expect(skipped.chatID == nil)
        #expect(skipped.scheduledFor == november(18, 11))
        #expect(skipped.startedAt == november(18, 11, 0, 30))
        #expect(skipped.endedAt == november(18, 11, 0, 30))
        #expect(harness.inference.calls.count == 1)
        #expect(scheduler.isRunning(task.id))

        await answer(script)
        await settle()
        #expect(await runs(task.id).last?.outcome == .completed)
    }

    @Test("Of the times that come due during one run, the first is recorded as skipped and the rest are not")
    func skippedOnce() async throws {
        let task = try await fixture.add("Every minute", schedule: TaskSchedule(cadence: .minutes, interval: 1))
        await store.save(ScheduledTaskState(handledThrough: november(18, 9, 59)), of: task.id)
        clock.set(november(18, 10, 0, 10))
        let first = harness.inference.enqueueRun()
        await scheduler.tick()
        await eventually { harness.inference.calls.count == 1 }
        #expect(await runs(task.id).count == 1)

        // The next minute is recorded as skipped, and the minutes after it are not.
        for minute in 1...4 {
            clock.set(november(18, 10, minute, 10))
            await scheduler.tick()
        }
        var saved = await runs(task.id)
        #expect(saved.map(\.outcome) == [.skipped, nil])
        #expect(saved.first?.scheduledFor == november(18, 10, 1))
        // Their times were dealt with, so none is made up afterwards.
        #expect(await store.state(of: task.id).handledThrough == november(18, 10, 4))
        #expect(harness.inference.calls.count == 1)

        // A new run can be skipped again, once.
        await answer(first)
        await settle()
        let second = harness.inference.enqueueRun()
        clock.set(november(18, 10, 5, 10))
        await scheduler.tick()
        await eventually { harness.inference.calls.count == 2 }
        for minute in 6...8 {
            clock.set(november(18, 10, minute, 10))
            await scheduler.tick()
        }
        saved = await runs(task.id)
        #expect(saved.count == 4)
        #expect(
            saved.filter { $0.outcome == .skipped }.map(\.scheduledFor) == [november(18, 10, 6), november(18, 10, 1)]
        )
        await answer(second)
        await settle()
    }

    @Test("A time that comes due while a run is under way is recorded once, and then begin returns nothing")
    func beginSkips() async throws {
        let task = try await fixture.add("Busy")
        let script = harness.inference.enqueueRun()
        let started = try #require(await scheduler.begin(task, trigger: .schedule, scheduledFor: november(18, 9)))
        #expect(started.outcome == nil && started.chatID != nil)
        let skipped = try #require(await scheduler.begin(task, trigger: .schedule, scheduledFor: november(18, 10)))
        #expect(skipped.outcome == .skipped && skipped.message == TaskScheduler.stillRunning)
        #expect(await scheduler.begin(task, trigger: .schedule, scheduledFor: november(18, 11)) == nil)
        #expect(await scheduler.begin(task, trigger: .catchUp, scheduledFor: november(18, 12)) == nil)
        #expect(await runs(task.id).count == 2)
        await eventually { harness.inference.calls.count == 1 }
        await answer(script)
        await settle()
        // With the run over, a time is no longer in its way.
        let next = harness.inference.enqueueRun()
        let again = try #require(await scheduler.begin(task, trigger: .schedule, scheduledFor: november(18, 13)))
        #expect(again.outcome == nil)
        await eventually { harness.inference.calls.count == 2 }
        await answer(next)
        await settle()
    }

    @Test("A paused task does not run, and the time it missed is not made up when it is resumed")
    func paused() async throws {
        let task = try await fixture.add("Paused", schedule: daily, paused: true)
        await store.save(ScheduledTaskState(handledThrough: november(17, 12)), of: task.id)
        clock.set(november(18, 9, 1))
        await scheduler.tick()
        #expect(await runs(task.id).isEmpty)
        #expect(await store.state(of: task.id).handledThrough == november(18, 9))

        var resumed = task
        resumed.isPaused = false
        try await scheduler.update(resumed)
        #expect(await store.state(of: task.id).handledThrough == november(18, 9, 1))
        clock.set(november(18, 9, 30))
        await scheduler.tick()
        #expect(await runs(task.id).isEmpty)
        #expect(harness.inference.calls.isEmpty)

        // The next time it is due, it runs.
        let script = harness.inference.enqueueRun()
        clock.set(november(19, 9, 2))
        await scheduler.tick()
        await eventually { harness.inference.calls.count == 1 }
        #expect(await runs(task.id).first?.trigger == .schedule)
        await answer(script)
        await settle()
    }

    @Test("A time missed by more than five minutes is made up once, for the latest time only")
    func catchUp() async throws {
        let task = try await fixture.add("Late", schedule: daily)
        await store.save(ScheduledTaskState(handledThrough: november(15, 12)), of: task.id)
        clock.set(november(18, 15))
        let script = harness.inference.enqueueRun()
        await scheduler.tick()
        await eventually { harness.inference.calls.count == 1 }
        let run = try #require(await runs(task.id).first)
        #expect(run.trigger == .catchUp)
        #expect(run.scheduledFor == november(18, 9))
        #expect(await runs(task.id).count == 1)
        #expect(await store.state(of: task.id).handledThrough == november(18, 9))

        // Looking again later makes up for nothing more.
        await answer(script)
        await settle()
        await scheduler.tick()
        #expect(await runs(task.id).count == 1)
        #expect(harness.inference.calls.count == 1)
    }

    @Test("A time that is five minutes late is still on time")
    func onTimeEnough() async throws {
        let task = try await fixture.add("Nearly", schedule: daily)
        await store.save(ScheduledTaskState(handledThrough: november(17, 12)), of: task.id)
        clock.set(november(18, 9, 5))
        let script = harness.inference.enqueueRun()
        await scheduler.tick()
        await eventually { harness.inference.calls.count == 1 }
        #expect(await runs(task.id).first?.trigger == .schedule)
        await answer(script)
        await settle()
    }

    @Test("A time missed by more than seven days is let go")
    func letGo() async throws {
        // On the night the clocks went back in New York, a week is a week and an hour.
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let fixture = try TasksFixture(models: [.vision], organizer: false, timeZone: zone)
        fixture.harness.preferences.lastModel = vision.ref
        func utc(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            return calendar.date(
                from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute, second: second)
            )!
        }
        let sundays = TaskSchedule(cadence: .weekly, hour: 12, minute: 0, weekday: 1)
        let task = try await fixture.add("Sundays", schedule: sundays)
        await fixture.store.save(ScheduledTaskState(handledThrough: utc(10, 20, 12)), of: task.id)

        // The last Sunday noon was 12:00 EDT, 16:00 in UTC, a week and an hour before now.
        fixture.clock.set(utc(11, 1, 16, 59, 59))
        await fixture.scheduler.tick()
        #expect(await fixture.store.runs(of: task.id).isEmpty)
        #expect(await fixture.store.state(of: task.id).handledThrough == utc(10, 25, 16))

        // The next Sunday noon, 12:00 EST, runs on time.
        let script = fixture.harness.inference.enqueueRun()
        fixture.clock.set(utc(11, 1, 17, 0, 30))
        await fixture.scheduler.tick()
        await eventually { fixture.harness.inference.calls.count == 1 }
        #expect(await fixture.store.runs(of: task.id).first?.scheduledFor == utc(11, 1, 17))
        await script.emit(.started)
        await script.end(.finished(.fixture()))
        await eventually { fixture.scheduler.live.isEmpty }
        await fixture.scheduler.saveTask?.value
    }

    @Test("A task written by hand, which the app has not seen, counts from now")
    func handWritten() async throws {
        try fixture.write("hand-made", "---\nname: Hand made\nschedule: daily\ntime: \"09:00\"\n---\nGo.")
        clock.set(november(18, 15))
        await scheduler.tick()
        #expect(await runs("hand-made").isEmpty)
        #expect(await store.state(of: "hand-made").handledThrough == november(18, 15))
        #expect(harness.inference.calls.isEmpty)

        let script = harness.inference.enqueueRun()
        clock.set(november(19, 9, 1))
        await scheduler.tick()
        await eventually { harness.inference.calls.count == 1 }
        #expect(await runs("hand-made").first?.trigger == .schedule)
        await answer(script)
        await settle()
    }

    @Test("A run that was left without an end is marked as interrupted, once, unless it is under way")
    func closeInterrupted() async throws {
        let task = try await fixture.add("Left")
        let left = ScheduledRun(trigger: .schedule, startedAt: november(18, 8), chatID: UUID())
        let finished = ScheduledRun(
            trigger: .manual,
            startedAt: november(18, 7),
            endedAt: november(18, 7, 1),
            outcome: .completed
        )
        await store.save(left, of: task.id)
        await store.save(finished, of: task.id)
        let (script, _) = try await start(task.id)

        await scheduler.closeInterrupted()
        let saved = await runs(task.id)
        #expect(saved.count == 3)
        #expect(saved.first { $0.id == left.id }?.outcome == .interrupted)
        #expect(saved.first { $0.id == finished.id }?.outcome == .completed)
        // The one under way is not cut off.
        #expect(saved.first { $0.id != left.id && $0.id != finished.id }?.outcome == nil)
        await answer(script)
        await settle()
    }

    @Test("Run now does nothing for a task that is running, cannot be used, or is not there")
    func runNow() async throws {
        let task = try await fixture.add("Manual")
        let (script, chat) = try await start(task.id)
        await scheduler.runNow(task.id)
        #expect(await runs(task.id).count == 1)
        #expect(scheduler.liveChat(of: task.id) == chat)
        await answer(script)
        await settle()

        try fixture.write("unusable", "no settings")
        await scheduler.runNow("unusable")
        await scheduler.runNow("nothing")
        await scheduler.runNow("../manual")
        #expect(await runs("unusable").isEmpty)
        #expect(harness.inference.calls.count == 1)
        #expect(scheduler.live.isEmpty)
    }

    // MARK: The loop

    @Test("The loop looks, waits until the minute turns, and looks again, until the wait is ended")
    func loop() async throws {
        let waits = Mutex<[Duration]>([])
        let clock = TestClock()
        let fixture = try TasksFixture(
            models: [.vision],
            organizer: false,
            clock: clock,
            sleep: { duration in
                let count = waits.withLock { waits in
                    waits.append(duration)
                    return waits.count
                }
                if count == 3 { throw CancellationError() }
                // Time passes as long as the wait.
                clock.advance(by: TimeInterval(duration.components.seconds))
            }
        )
        fixture.harness.preferences.lastModel = vision.ref
        let task = try await fixture.add("Looped", schedule: TaskSchedule(cadence: .hourly))
        // A run that was cut off when the app last quit is closed before the first look.
        await fixture.store.save(ScheduledRun(trigger: .manual, startedAt: Harness.now), of: task.id)
        await fixture.store.save(ScheduledTaskState(handledThrough: Harness.now), of: task.id)

        await fixture.scheduler.run()

        // The test's clock is 40 seconds into a minute: 20 seconds to the next, then a whole one each time.
        #expect(waits.withLock { $0 } == [.seconds(20), .seconds(60), .seconds(60)])
        #expect(await fixture.store.runs(of: task.id).first?.outcome == .interrupted)
    }

    @Test("The wait is from a moment to the start of the next minute, and a whole minute from its start")
    func untilNextLook() {
        let minute = Date(timeIntervalSinceReferenceDate: 60 * 1_000_000)
        #expect(TaskScheduler.interval == 60)
        #expect(TaskScheduler.untilNextLook(from: minute) == 60)
        #expect(TaskScheduler.untilNextLook(from: minute.addingTimeInterval(1)) == 59)
        #expect(TaskScheduler.untilNextLook(from: minute.addingTimeInterval(59.5)) == 0.5)
        #expect(TaskScheduler.untilNextLook(from: minute.addingTimeInterval(60)) == 60)
        #expect(TaskScheduler.untilNextLook(from: Harness.now) == 20)
    }

    @Test("Starting looks once, whatever the number of times it is asked, and stopping ends it")
    func startAndStop() async throws {
        scheduler.start()
        let loop = try #require(scheduler.loop)
        scheduler.start()
        #expect(scheduler.loop == loop)
        scheduler.stop()
        #expect(scheduler.loop == nil)
        await loop.value
        scheduler.stop()
    }

    // MARK: Changing tasks

    @Test("A new task is dated, and its schedule counts from now")
    func creating() async throws {
        clock.set(november(18, 9, 0, 30))
        let made = try await scheduler.create(
            ScheduledTask(name: "Daily briefing", instructions: "Go.", schedule: daily)
        )
        #expect(made.id == "daily-briefing")
        #expect(made.created == november(18, 9, 0, 30))
        #expect(try #require(await store.task(made.id)).task == made)
        #expect(await store.state(of: made.id).handledThrough == november(18, 9, 0, 30))

        // Nothing is due for a time before it was made.
        await scheduler.tick()
        #expect(harness.inference.calls.isEmpty)
    }

    @Test("A changed schedule, or a paused or resumed task, counts from now; any other change does not")
    func updating() async throws {
        clock.set(november(18, 9))
        var task = try await scheduler.create(ScheduledTask(name: "Notes", instructions: "Go.", schedule: daily))

        clock.set(november(18, 10))
        task.instructions = "Something else."
        task.folder = "/somewhere"
        try await scheduler.update(task)
        #expect(await store.state(of: task.id).handledThrough == november(18, 9))
        #expect(try #require(await store.task(task.id)).task.instructions == "Something else.")

        clock.set(november(18, 11))
        task.schedule.hour = 14
        try await scheduler.update(task)
        #expect(await store.state(of: task.id).handledThrough == november(18, 11))

        clock.set(november(18, 12))
        task.isPaused = true
        try await scheduler.update(task)
        #expect(await store.state(of: task.id).handledThrough == november(18, 12))

        clock.set(november(18, 13))
        task.isPaused = false
        try await scheduler.update(task)
        #expect(await store.state(of: task.id).handledThrough == november(18, 13))

        var ghost = task
        ghost.id = "ghost"
        do {
            try await scheduler.update(ghost)
            Issue.record("A task that is not there was saved.")
        } catch {
            #expect(error == .notFound("ghost"))
        }
        do {
            try await scheduler.delete("ghost")
            Issue.record("A task that is not there was deleted.")
        } catch {
            #expect(error == .notFound("ghost"))
        }
    }
}
