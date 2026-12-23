import AppCore
import Foundation
import Persistence
import ScreenshotOrganizer
import Testing

@testable import AppUI

/// The Tasks window's scheduled tasks: the list, the page of the selected task, its history,
/// and what its buttons do. The scheduler's own work is in `TaskSchedulerTests`; here the
/// window reads what the tasks folder holds and writes it.
@MainActor
@Suite("Tasks window: scheduled tasks", .hangBackstop)
struct TasksViewModelScheduledTests {
    let fixture: TasksFixture
    private let noon = Date(timeIntervalSince1970: 1_795_003_200)

    init() throws {
        fixture = try TasksFixture(models: [.vision, .primary])
        fixture.clock.set(noon)
        fixture.harness.preferences.lastModel = ModelDescriptor.vision.ref
    }

    var model: TasksViewModel { fixture.model }
    var harness: Harness { fixture.harness }
    var store: ScheduledTaskFolderStore { fixture.store }

    private func daily(_ hour: Int = 9) -> TaskSchedule { TaskSchedule(cadence: .daily, hour: hour, minute: 0) }

    private func rows() -> [String: TasksViewModel.TaskRow] {
        Dictionary(uniqueKeysWithValues: model.taskRows.map { ($0.name, $0) })
    }

    // MARK: The list

    @Test("The list is every task by name, each with when it runs and how it stands")
    func list() async throws {
        try await fixture.add("Beta", schedule: daily())
        try await fixture.add("alpha", schedule: TaskSchedule(cadence: .weekdays, hour: 7, minute: 30))
        try await fixture.add("Gamma", schedule: TaskSchedule(cadence: .weekly, hour: 18, minute: 0, weekday: 2))
        try await fixture.add("Delta", schedule: TaskSchedule(cadence: .hourly))
        try await fixture.add("Echo")
        try await fixture.add("Foxtrot", schedule: daily(), paused: true)
        try fixture.write("broken", "no settings")
        await model.reload()

        #expect(model.taskRows.map(\.name) == ["alpha", "Beta", "broken", "Delta", "Echo", "Foxtrot", "Gamma"])
        let rows = rows()
        func expect(_ name: String, _ schedule: String, _ tone: TasksViewModel.Tone, _ status: String) {
            #expect(plain(rows[name]?.schedule ?? "") == schedule, "\(name)")
            #expect(rows[name]?.tone == tone, "\(name)")
            #expect(rows[name]?.status == status, "\(name)")
        }
        expect("alpha", "Weekdays at 7:30 AM", .ok, "Active")
        expect("Beta", "Daily at 9:00 AM", .ok, "Active")
        expect("broken", "Manual", .error, "Cannot run")
        expect("Delta", "Hourly", .ok, "Active")
        expect("Echo", "Manual", .ok, "Runs when you start it")
        expect("Foxtrot", "Daily at 9:00 AM", .off, "Paused")
        expect("Gamma", "Mondays at 6:00 PM", .ok, "Active")
        #expect(model.taskRows.map(\.id) == ["alpha", "beta", "broken", "delta", "echo", "foxtrot", "gamma"])
    }

    @Test("The first row is selected until another is chosen, and a choice that is gone gives way to the first")
    func selection() async throws {
        #expect(model.selectedID == nil)
        #expect(model.detail == nil)
        await model.reload()
        #expect(model.selectedID == nil)

        try await fixture.add("Beta")
        try await fixture.add("Alpha")
        await model.reload()
        #expect(model.selectedID == "alpha")
        #expect(model.detail?.name == "Alpha")

        await model.select("beta")
        #expect(model.selectedID == "beta")
        #expect(model.detail?.id == "beta")
        // Not a task, the task that is selected, and an organizer that was never added.
        await model.select("nothing")
        await model.select("beta")
        await model.select(ScreenshotOrganizerTask.identifier)
        #expect(model.selectedID == "beta")

        try FileManager.default.removeItem(at: fixture.tasksFolder.appending(path: "beta"))
        await store.reload()
        await model.reload()
        #expect(model.selectedID == "alpha")
        #expect(model.history.isEmpty)
    }

    @Test("Selecting a task closes the organizer's settings")
    func selectingClosesSettings() async throws {
        try await fixture.add("Notes")
        await fixture.addOrganizer()
        model.editSelected()
        #expect(model.isShowingOrganizerSettings)
        await model.select("notes")
        #expect(!model.isShowingOrganizerSettings)
        #expect(model.taskRows.map(\.id) == ["notes", ScreenshotOrganizerTask.identifier])
        await model.select(ScreenshotOrganizerTask.identifier)
        #expect(model.detail?.isOrganizer == true)
    }

    @Test("A run under way is running, and one waiting for permission says so, in the list and on the page")
    func runningStates() async throws {
        let task = try await fixture.add("Runner")
        await model.reload()
        let script = harness.inference.enqueueRun()
        await fixture.scheduler.runNow(task.id)
        await eventually { harness.inference.calls.count == 1 }
        let chat = try #require(fixture.scheduler.liveChat(of: task.id))
        await model.reload()

        #expect(model.taskRows[0].tone == .running)
        #expect(model.taskRows[0].status == "Running")
        var detail = try #require(model.detail)
        #expect(detail.isRunning)
        #expect(!detail.canRun)
        #expect(detail.status.tone == .running)
        #expect(detail.status.text == "Running")
        #expect(detail.runs.first?.title == "Running")
        #expect(detail.runs.first?.tone == .running)
        #expect(detail.runs.first?.canOpen == false)

        harness.session.activity.report(chat, isRunning: true, needsPermission: true)
        #expect(model.taskRows[0].tone == .warning)
        #expect(model.taskRows[0].status == "Waiting for your permission")
        detail = try #require(model.detail)
        #expect(detail.status.tone == .warning)
        #expect(detail.runs.first?.title == "Waiting for your permission")
        #expect(detail.runs.first?.tone == .warning)

        harness.session.activity.report(chat, isRunning: true, needsPermission: false)
        await script.emit(.started, .text("Done."))
        await script.end(.finished(.fixture()))
        await eventually { fixture.scheduler.live.isEmpty }
        await fixture.scheduler.saveTask?.value
        await model.reload()
        #expect(model.taskRows[0].tone == .ok)
        #expect(model.detail?.isRunning == false)
        #expect(model.detail?.canRun == true)
        #expect(model.detail?.runs.first?.title == "Completed")
    }

    // MARK: The page

    @Test("A task's page says how it is set up, and when it runs next")
    func facts() async throws {
        harness.preferences.lastModel = nil
        let made = try await fixture.add("Plain", instructions: "Say hello.\nTwice.", schedule: daily())
        await model.reload()
        var detail = try #require(model.detail)
        #expect(detail.id == made.id)
        #expect(!detail.isOrganizer)
        #expect(detail.summary == nil)
        #expect(detail.isActive && detail.canToggle && detail.canRun && detail.canEdit && !detail.isRunning)
        #expect(detail.instructions == "Say hello.\nTwice.")
        #expect(detail.facts.map(\.id) == ["Schedule", "Model", "Runs as"])
        #expect(
            detail.facts.map { plain($0.label) } == [
                "Daily at 9:00 AM", "Default", "A plain chat, with no tools",
            ]
        )
        #expect(detail.status.tone == .ok)
        // Tomorrow's nine o'clock.
        #expect(plain(detail.status.text) == "Next run: Tomorrow 9:00 AM")
        #expect(
            detail.deleteMessage
                == "\u{201C}Plain\u{201D} and the list of its runs will be deleted. The chats its runs made are kept."
        )
        #expect(detail.noRuns == "A run is listed here each time the task runs.")
        #expect(detail.runs.isEmpty)
        // The default model is named once there is one.
        harness.preferences.lastModel = ModelDescriptor.vision.ref
        await model.picker.reloadModels()
        detail = try #require(model.detail)
        let name = harness.preferences.modelName(ModelDescriptor.vision.ref, compact: true)
        #expect(detail.facts[1].label == "Default \u{00B7} \(name)")
    }

    @Test("When the next run is: today, tomorrow, or on a date")
    func nextRun() async throws {
        try await fixture.add("Hourly", schedule: TaskSchedule(cadence: .hourly))
        try await fixture.add("Weekly", schedule: TaskSchedule(cadence: .weekly, hour: 9, minute: 0, weekday: 2))
        try await fixture.add("Manual")
        try await fixture.add("Paused", schedule: daily(), paused: true)
        await model.reload()
        func status(_ id: String) async -> (TasksViewModel.Tone, String) {
            await model.select(id)
            let status = model.detail?.status
            return (status?.tone ?? .error, plain(status?.text ?? ""))
        }
        let hourly = await status("hourly")
        #expect(hourly.0 == .ok)
        #expect(hourly.1 == "Next run: Today 1:00 PM")
        // The 23rd is the next Monday.
        let weekly = await status("weekly")
        #expect(weekly.1 == "Next run: Nov 23, 9:00 AM")
        let manual = await status("manual")
        #expect(manual.0 == .ok)
        #expect(manual.1 == "Runs when you start it")
        let paused = await status("paused")
        #expect(paused.0 == .off)
        #expect(paused.1 == "Paused")
    }

    @Test("A task's model is named as installed, as one that is gone, or as the default")
    func models() async throws {
        try await fixture.add("Installed", model: ModelDescriptor.primary.ref.repoID)
        try await fixture.add("Gone", model: "mlx-community/Gone-1B-4bit")
        await model.reload()
        // Before the installed models are known, nothing is said to be missing.
        await model.select("gone")
        #expect(model.detail?.facts[1].label == "Gone-1B-4bit")
        await model.picker.reloadModels()
        #expect(model.detail?.facts[1].label == "Gone-1B-4bit (not installed)")
        await model.select("installed")
        #expect(
            model.detail?.facts[1].label == harness.preferences.modelName(ModelDescriptor.primary.ref, compact: true)
        )
        harness.preferences.setAlias("My model", for: ModelDescriptor.primary.ref)
        #expect(model.detail?.facts[1].label == "My model")
    }

    @Test("A task's folder is shown with its permission setting")
    func folderPermission() async throws {
        let allowed = try WorkFolder("allowed")
        harness.permissions.seed(alwaysAllow: allowed.path)
        try await fixture.add("Allowed", folder: allowed.path)
        try await fixture.add("Ask", folder: fixture.home + "/Notes")
        await model.reload()
        await model.select("allowed")
        #expect(model.detail?.facts.map(\.id) == ["Schedule", "Model", "Runs as", "Folder", "Changes"])
        #expect(model.detail?.facts[2].label == "An agent, with tools and skills")
        #expect(model.detail?.facts[3].label == allowed.path)
        #expect(model.detail?.facts[4].label == "Always allowed in this folder")
        await model.select("ask")
        #expect(model.detail?.facts[3].label == "~/Notes")
        #expect(model.detail?.facts[4].label == "Ask first: a run waits in its chat for your answer")
        // The setting could not be read.
        harness.permissions.fail("get")
        await model.reload()
        #expect(model.detail?.facts.map(\.id) == ["Schedule", "Model", "Runs as", "Folder"])
        #expect(TasksViewModel.words(for: .ask).hasPrefix("Ask first"))
        #expect(TasksViewModel.words(for: .alwaysAllow).hasPrefix("Always allowed"))
    }

    @Test("An agent with no folder of its own choosing works in one of its own, and its permission is read there")
    func ownFolder() async throws {
        let made = try await fixture.add("Own", mode: .agent)
        let own = fixture.store.ownFolder(of: made.id)
        #expect(model.workingFolder(of: made) == own)
        #expect(
            model.workingFolder(of: ScheduledTask(id: "x", name: "X", instructions: "Go.", folder: "/Volumes/Work"))
                == "/Volumes/Work"
        )
        await model.reload()
        var detail = try #require(model.detail)
        #expect(detail.facts.map(\.id) == ["Schedule", "Model", "Runs as", "Folder", "Changes"])
        #expect(detail.facts[2].label == "An agent, with tools and skills")
        #expect(detail.facts[3].label == "A folder of its own")
        #expect(detail.facts[4].label == "Ask first: a run waits in its chat for your answer")
        #expect(
            detail.deleteMessage
                == "\u{201C}Own\u{201D}, the list of its runs and its own folder, with the files in it, will be deleted. "
                + "The chats its runs made are kept."
        )
        // Allowing the task's own folder is read from where it is, though it is not made yet.
        harness.permissions.seed(alwaysAllow: own)
        await model.reload()
        detail = try #require(model.detail)
        #expect(detail.facts[4].label == "Always allowed in this folder")
    }

    @Test("A plain chat has no folder and no permission to show, and deleting it says nothing of a folder")
    func chatFacts() async throws {
        try await fixture.add("Chatty", mode: .chat)
        await model.reload()
        let detail = try #require(model.detail)
        #expect(detail.facts.map(\.id) == ["Schedule", "Model", "Runs as"])
        #expect(detail.facts[2].label == "A plain chat, with no tools")
        #expect(!detail.deleteMessage.contains("folder"))
        // A task with a folder of the user's choosing keeps it on deleting.
        let chosen = try await fixture.add("Chosen", folder: fixture.home + "/Notes")
        await model.reload()
        await model.select(chosen.id)
        #expect(
            model.detail?.deleteMessage
                == "\u{201C}Chosen\u{201D} and the list of its runs will be deleted. The chats its runs made are kept."
        )
    }

    @Test("A schedule is put in words for every cadence")
    func scheduleWords() async throws {
        func words(_ schedule: TaskSchedule) -> String {
            plain(
                TasksViewModel.words(
                    for: schedule,
                    calendar: fixture.harness.environment.calendar,
                    locale: Locale(identifier: "en_US")
                )
            )
        }
        #expect(words(TaskSchedule(cadence: .minutes, interval: 1)) == "Every minute")
        #expect(words(TaskSchedule(cadence: .minutes, interval: 15)) == "Every 15 minutes")
        #expect(words(TaskSchedule(cadence: .hourly, minute: 0)) == "Hourly")
        #expect(words(TaskSchedule(cadence: .hourly, minute: 5)) == "Hourly at :05")
        #expect(words(TaskSchedule(cadence: .hourly, minute: 45)) == "Hourly at :45")
        #expect(
            words(TaskSchedule(cadence: .custom, cron: "  */15\t8-18 * *   mon-fri "))
                == "Custom: */15 8-18 * * mon-fri"
        )
        #expect(words(TaskSchedule(cadence: .manual)) == "Manual")
        #expect(words(TaskSchedule(cadence: .daily, hour: 9, minute: 5)) == "Daily at 9:05 AM")
    }

    @Test("A task that cannot be read has a page that says why, and nothing to switch or run")
    func unusable() async throws {
        try fixture.write("broken", "---\nschedule: sometimes\n---\nGo.")
        await model.reload()
        let detail = try #require(model.detail)
        #expect(detail.name == "broken")
        #expect(detail.status.tone == .error)
        #expect(detail.status.text.hasPrefix("schedule in TASK.md is"))
        #expect(!detail.canToggle && !detail.canRun && !detail.canEdit)
        #expect(detail.facts.isEmpty)
        #expect(detail.instructions == nil)

        // It cannot be switched, run or edited, and can be deleted.
        await model.setActive(true)
        await model.setActive(false)
        await model.runNow()
        model.editSelected()
        #expect(model.editor == nil)
        #expect(harness.inference.calls.isEmpty)
        #expect(model.problem == nil)
        await model.deleteSelected()
        #expect(model.taskRows.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.tasksFolder.appending(path: "broken").path))
    }

    // MARK: History

    @Test("History shows the newest 100 runs without discarding older records")
    func visibleHistoryLimit() async throws {
        let task = try await fixture.add("History")
        let runs = (1...101).map { fixture.scheduledRun(minutesAgo: Double($0)) }
        for run in runs { await store.save(run, of: task.id) }
        await model.reload()

        let rows = try #require(model.detail?.runs)
        #expect(rows.map(\.id) == runs.prefix(100).map(\.id))
        #expect(await store.runs(of: task.id).count == runs.count)
    }

    @Test("Each way a run can end has its own words, tone and detail")
    func history() async throws {
        let task = try await fixture.add("History")
        let chats = (0..<3).map { _ in UUID() }
        let due = noon.addingTimeInterval(-3 * 3600)
        let runs = [
            fixture.scheduledRun(minutesAgo: 1, trigger: .manual, chatID: chats[0]),
            fixture.scheduledRun(minutesAgo: 2, outcome: .failed, message: "The model is too large."),
            fixture.scheduledRun(minutesAgo: 3, outcome: .failed),
            fixture.scheduledRun(minutesAgo: 4, outcome: .stopped, message: "Stopped."),
            fixture.scheduledRun(minutesAgo: 5, outcome: .stopped),
            fixture.scheduledRun(minutesAgo: 6, outcome: .skipped, chatID: nil, message: TaskScheduler.stillRunning),
            fixture.scheduledRun(minutesAgo: 7, outcome: .skipped, chatID: nil),
            fixture.scheduledRun(minutesAgo: 8, outcome: .interrupted, chatID: chats[1]),
            fixture.scheduledRun(minutesAgo: 9, outcome: nil, chatID: chats[2]),
            fixture.scheduledRun(minutesAgo: 10, trigger: .catchUp, scheduledFor: due),
            fixture.scheduledRun(minutesAgo: 11, trigger: .catchUp),
            fixture.scheduledRun(minutesAgo: 60 * 24 + 5, chatID: nil),
            fixture.scheduledRun(minutesAgo: 60 * 24 * 9, chatID: nil),
        ]
        for run in runs { await store.save(run, of: task.id) }
        harness.library.setSummaries([
            ChatSummary(id: chats[0], title: "History", updatedAt: noon),
            ChatSummary(id: chats[1], title: "History", updatedAt: noon),
        ])
        await model.reload()

        let rows = try #require(model.detail?.runs)
        #expect(rows.map(\.id) == runs.map(\.id))
        let titles = rows.map(\.title)
        #expect(
            titles == [
                "Completed", "The model is too large.", "Failed", "Stopped.", "Stopped",
                "Skipped: The run before it was still under way.", "Skipped: it did not run", "Interrupted",
                "Interrupted", "Completed", "Completed", "Completed", "Completed",
            ]
        )
        #expect(
            rows.map(\.tone) == [
                .ok, .error, .error, .warning, .warning, .off, .off, .warning, .warning, .ok, .ok, .ok, .ok,
            ]
        )
        let details = rows.map { plain($0.detail) }
        #expect(details[0] == "Today 11:59 AM · Run now · 8.0 s")
        #expect(details[1] == "Today 11:58 AM · On schedule · 8.0 s")
        // A run that never started a chat has no length.
        #expect(details[5] == "Today 11:54 AM · On schedule")
        // A run that did not end has none either.
        #expect(details[8] == "Today 11:51 AM · On schedule")
        #expect(details[9] == "Today 11:50 AM · Late: was due Today 9:00 AM · 8.0 s")
        #expect(details[10] == "Today 11:49 AM · Late · 8.0 s")
        #expect(details[11] == "Yesterday 11:55 AM · On schedule")
        #expect(details[12] == "Nov 9, 12:00 PM · On schedule")
        // Only a chat that is still saved can be opened.
        #expect(
            rows.map(\.canOpen) == [
                true, false, false, false, false, false, false, true, false, false, false, false, false,
            ]
        )
        #expect(rows.allSatisfy { !$0.isExpanded && $0.items.isEmpty })
    }

    @Test("A run opens its chat in a window, if the chat is still there")
    func openingARun() async throws {
        let task = try await fixture.add("Opens")
        let kept = fixture.scheduledRun(minutesAgo: 1)
        let deleted = fixture.scheduledRun(minutesAgo: 2)
        let skipped = fixture.scheduledRun(minutesAgo: 3, outcome: .skipped, chatID: nil)
        for run in [kept, deleted, skipped] { await store.save(run, of: task.id) }
        harness.library.setSummaries([ChatSummary(id: try #require(kept.chatID), title: "Opens", updatedAt: noon)])
        var opened: [UUID] = []
        model.openChat = { opened.append($0) }
        await model.reload()

        model.openRun(kept.id)
        model.openRun(deleted.id)
        model.openRun(skipped.id)
        model.openRun(UUID())
        #expect(opened == [try #require(kept.chatID)])
    }

    @Test("The window follows the tasks folder, the saved chats and the models while it is open")
    func following() async throws {
        let task = try await fixture.add("Followed")
        let run = fixture.scheduledRun(minutesAgo: 1)
        try await fixture.following {
            #expect(model.taskRows.map(\.id) == ["followed"])
            #expect(model.detail?.runs.isEmpty == true)

            // A run is saved by the scheduler, or the tool in a terminal.
            await store.save(run, of: task.id)
            await eventually { model.detail?.runs.count == 1 }
            #expect(model.detail?.runs.first?.canOpen == false)

            // A task is written by hand.
            try fixture.write("by-hand", "---\nname: By hand\nschedule: daily\n---\nGo.")
            await store.reload()
            await eventually { model.taskRows.count == 2 }
            #expect(model.taskRows.map(\.name) == ["By hand", "Followed"])

            // Its chat is saved.
            harness.library.setSummaries([ChatSummary(id: try #require(run.chatID), title: "Followed", updatedAt: noon)]
            )
            await harness.library.emitChange()
            #expect(model.detail?.runs.first?.canOpen == true)
        }
    }

    // MARK: What the buttons do

    @Test("Pausing and resuming write the task's file, and a resumed task counts from now")
    func pausing() async throws {
        let task = try await fixture.add("Switch", schedule: daily())
        await model.reload()
        #expect(model.detail?.isActive == true)

        await model.setActive(true)
        #expect(try #require(await store.task(task.id)).task.isPaused == false)

        await model.setActive(false)
        #expect(try #require(await store.task(task.id)).task.isPaused)
        #expect(model.detail?.isActive == false)
        #expect(model.taskRows[0].status == "Paused")
        #expect(model.detail?.status.text == "Paused")
        #expect(model.problem == nil)

        fixture.clock.set(noon.addingTimeInterval(600))
        await model.setActive(false)
        #expect(await store.state(of: task.id).handledThrough != noon.addingTimeInterval(600))
        await model.setActive(true)
        #expect(try #require(await store.task(task.id)).task.isPaused == false)
        #expect(await store.state(of: task.id).handledThrough == noon.addingTimeInterval(600))
    }

    @Test("A change that cannot be made is said, and the next that works clears it")
    func failures() async throws {
        let task = try await fixture.add("Vanishing")
        try await fixture.add("Staying")
        await model.reload()
        await model.select("vanishing")
        try FileManager.default.removeItem(at: fixture.tasksFolder.appending(path: task.id))

        await model.setActive(false)
        #expect(model.problem == "There is no task \u{201C}vanishing\u{201D} any more.")
        #expect(model.selectedID == "staying")
        await model.select("staying")
        try FileManager.default.removeItem(at: fixture.tasksFolder.appending(path: "staying"))
        await model.deleteSelected()
        #expect(model.problem == "There is no task \u{201C}staying\u{201D} any more.")
        model.dismissProblem()
        #expect(model.problem == nil)

        // A change that works.
        try await fixture.add("Fresh")
        await model.reload()
        await model.setActive(false)
        #expect(model.problem == nil)
    }

    @Test("Run now starts a run of the selected task, and the page says it is running")
    func runNow() async throws {
        await model.runNow()
        #expect(harness.inference.calls.isEmpty)

        let task = try await fixture.add("Now")
        await model.reload()
        harness.preferences.lastModel = ModelDescriptor.vision.ref
        let script = harness.inference.enqueueRun()
        await model.runNow()
        await eventually { harness.inference.calls.count == 1 }
        #expect(model.detail?.isRunning == true)
        #expect(await store.runs(of: task.id).first?.trigger == .manual)
        await script.emit(.started)
        await script.end(.finished(.fixture()))
        await eventually { fixture.scheduler.live.isEmpty }
        await fixture.scheduler.saveTask?.value
    }

    @Test("Deleting the selected task removes it with its runs, keeps the chats, and selects the first row")
    func deleting() async throws {
        let task = try await fixture.add("Doomed")
        try await fixture.add("Zebra")
        let run = fixture.scheduledRun(minutesAgo: 1)
        await store.save(run, of: task.id)
        harness.library.setSummaries([ChatSummary(id: try #require(run.chatID), title: "Doomed", updatedAt: noon)])
        await model.reload()
        #expect(model.selectedID == "doomed")
        #expect(model.history.count == 1)

        await model.deleteSelected()
        #expect(model.taskRows.map(\.id) == ["zebra"])
        #expect(model.selectedID == "zebra")
        #expect(model.history.isEmpty)
        #expect(model.problem == nil)
        #expect(harness.library.deleted.isEmpty)
        #expect(await store.runs(of: task.id).isEmpty)
        await model.deleteSelected()
        #expect(model.taskRows.isEmpty)
        #expect(model.selectedID == nil)
        await model.deleteSelected()
        #expect(model.detail == nil)
    }

    @Test("Clearing the runs of a task removes its history and nothing else")
    func clearing() async throws {
        let task = try await fixture.add("Cleared")
        await store.save(fixture.scheduledRun(minutesAgo: 1), of: task.id)
        await store.save(fixture.scheduledRun(minutesAgo: 2), of: task.id)
        await model.reload()
        #expect(model.detail?.runs.count == 2)
        await model.clearRuns()
        #expect(model.detail?.runs.isEmpty == true)
        #expect(model.taskRows.map(\.id) == ["cleared"])
    }

    @Test("With nothing selected, no button does anything")
    func nothingSelected() async throws {
        await model.reload()
        await model.setActive(true)
        await model.runNow()
        await model.deleteSelected()
        await model.clearRuns()
        model.editSelected()
        #expect(model.editor == nil)
        #expect(!model.isShowingOrganizerSettings)
        #expect(model.problem == nil)
    }

    // MARK: The screenshot organizer beside scheduled tasks

    @Test("The organizer is in the list among the tasks by name, and its buttons are its own")
    func organizerBesideTasks() async throws {
        try await fixture.add("Zebra")
        try await fixture.add("Apple")
        await fixture.addOrganizer()
        #expect(model.taskRows.map(\.name) == ["Apple", "Organize Screenshots", "Zebra"])
        #expect(model.selectedID == ScreenshotOrganizerTask.identifier)

        fixture.save(fixture.run(items: [fixture.item(.organized)]))
        await model.reload()
        #expect(model.detail?.runs.count == 1)
        await model.clearRuns()
        #expect(model.detail?.runs.isEmpty == true)
        #expect(fixture.task.runs.runs().isEmpty)

        await model.deleteSelected()
        #expect(!model.isOrganizerAdded)
        #expect(!FileManager.default.fileExists(atPath: fixture.task.paths.taskFolder))
        #expect(model.taskRows.map(\.name) == ["Apple", "Zebra"])
        #expect(model.selectedID == "apple")
        #expect(model.organizerOffer == TasksViewModel.organizerOfferTitle)
    }

    @Test("Without the organizer, its settings and buttons do nothing")
    func noOrganizer() async throws {
        let fixture = try TasksFixture(models: [.vision], organizer: false)
        let model = fixture.model
        await model.reload()
        #expect(model.organizerOffer == nil)
        await model.picker.reloadModels()

        await model.addOrganizer()
        await model.removeOrganizer()
        await model.setEnabled(true)
        await model.setEnabled(false)
        await model.setWatchedFolder(URL(fileURLWithPath: "/tmp"))
        await model.setDestinationFolder(URL(fileURLWithPath: "/tmp"))
        await model.setModel(ModelDescriptor.vision.ref.settingsKey)
        await model.setTrigger("15")
        await model.setMinimumConfidence(0.9)
        await model.setUncertain(.leave)
        await model.setAcceptsAnyImageName(true)
        await model.setInstructions("Anything.")
        await model.runNow(.new)
        await model.clearOrganizerRuns()
        model.revealDestination()

        #expect(!model.isOrganizerAdded)
        #expect(model.problem == nil)
        #expect(model.activeRun == nil)
        #expect(fixture.harness.revealed.all.isEmpty)
        #expect(model.taskRows.isEmpty)
    }
}
