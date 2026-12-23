import AppCore
import Foundation
import Persistence
import ScreenshotOrganizer
import Testing

@testable import AppUI

/// The form a scheduled task is made and edited in, and what saving it does.
@MainActor
@Suite("Tasks window: the form", .hangBackstop)
struct TasksViewModelFormTests {
    let fixture: TasksFixture

    init() throws {
        fixture = try TasksFixture(models: [.vision, .primary, .imageModel, .videoModel])
    }

    var model: TasksViewModel { fixture.model }
    var harness: Harness { fixture.harness }
    var store: ScheduledTaskFolderStore { fixture.store }

    private func current() throws -> TasksViewModel.Form {
        try #require(model.form)
    }

    // MARK: A new task

    @Test("A new task's form starts as an agent with a folder of its own, a daily nine o'clock and the default model")
    func newForm() async throws {
        #expect(model.form == nil)
        model.newTask()
        let form = try current()
        #expect(form.title == "New scheduled task")
        #expect(form.submitTitle == "Create")
        #expect(!form.canSubmit)
        #expect(form.hint == "Enter a name.")
        #expect(form.name.isEmpty && form.instructions.isEmpty)
        #expect(form.model == "default")
        #expect(form.models.map(\.id) == ["default"])
        #expect(form.models.map(\.label) == ["Default"])
        #expect(form.modelNote == nil)
        #expect(form.cadence == "daily")
        #expect(form.cadences.map(\.id) == ["minutes", "hourly", "daily", "weekdays", "weekly", "custom", "manual"])
        #expect(
            form.cadences.map(\.label) == [
                "Every few minutes", "Hourly", "Daily", "Weekdays", "Weekly", "Custom", "Manual",
            ]
        )
        #expect(form.time == "09:00")
        #expect(form.day == nil)
        #expect(form.days.map(\.id) == ["1", "2", "3", "4", "5", "6", "7"])
        #expect(
            form.days.map(\.label) == [
                "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
            ]
        )
        #expect(plain(form.scheduleNote) == "Runs daily at 9:00 AM, while LocalAgent is open.")
        #expect(form.minute == nil && form.interval == nil && form.cron == nil)
        #expect(form.scheduleProblem == nil)
        #expect(form.mode == "agent")
        #expect(form.modes.map(\.id) == ["agent", "chat"])
        #expect(form.modes.map(\.label) == ["Agent", "Chat"])
        #expect(form.folder == "A folder of its own")
        #expect(!form.canClearFolder)
        #expect(form.folderNote == TasksViewModel.ownFolderNote)
        #expect(TasksViewModel.namePlaceholder == "Daily briefing")
        #expect(!TasksViewModel.instructionsPlaceholder.isEmpty)
        #expect(!TasksViewModel.heading.isEmpty && !TasksViewModel.emptyTitle.isEmpty)
        #expect(!TasksViewModel.emptyDetail.isEmpty && !TasksViewModel.whileOpen.isEmpty)

        model.cancelEditing()
        #expect(model.form == nil)
    }

    @Test("Each control sets its part of the form, and input that makes no sense is ignored")
    func setters() async throws {
        // With no form open nothing is set.
        model.setDraftName("Nobody")
        model.setDraftInstructions("Nobody")
        model.setDraftModel("default")
        model.setDraftCadence("daily")
        model.setDraftTime("10:00")
        model.setDraftDay("3")
        model.setDraftFolder(URL(fileURLWithPath: "/tmp"))
        model.setDraftMode("chat")
        model.setDraftMinute(5)
        model.setDraftInterval(5)
        model.setDraftCron("* * * * *")
        #expect(model.form == nil)

        await model.picker.reloadModels()
        model.newTask()
        model.setDraftName("Morning notes")
        model.setDraftInstructions("Read the notes.")
        #expect(try current().name == "Morning notes")
        #expect(try current().instructions == "Read the notes.")
        #expect(try current().hint == nil)
        #expect(try current().canSubmit)

        // A model that is installed, one that is not offered, and the default again.
        let vision = ModelDescriptor.vision.ref.settingsKey
        model.setDraftModel(vision)
        #expect(try current().model == vision)
        #expect(model.editor?.model == ModelDescriptor.vision.ref.repoID)
        #expect(model.editor?.modelFolder == "/models/hub")
        model.setDraftModel("no such model")
        #expect(try current().model == vision)
        model.setDraftModel("default")
        #expect(try current().model == "default")
        #expect(model.editor?.model == nil)
        #expect(model.editor?.modelFolder == nil)

        // The schedule.
        model.setDraftCadence("weekly")
        #expect(try current().cadence == "weekly")
        #expect(try current().time == "09:00")
        #expect(try current().day == "2")
        model.setDraftCadence("fortnightly")
        #expect(try current().cadence == "weekly")
        model.setDraftTime("6:45")
        #expect(try current().time == "06:45")
        model.setDraftTime("25:00")
        model.setDraftTime("later")
        #expect(try current().time == "06:45")
        model.setDraftDay("6")
        #expect(try current().day == "6")
        for bad in ["0", "8", "-1", "friday", ""] { model.setDraftDay(bad) }
        #expect(try current().day == "6")
        #expect(plain(try current().scheduleNote) == "Runs fridays at 6:45 AM, while LocalAgent is open.")

        model.setDraftCadence("weekdays")
        #expect(try current().day == nil)
        #expect(plain(try current().scheduleNote) == "Runs weekdays at 6:45 AM, while LocalAgent is open.")
        model.setDraftCadence("hourly")
        #expect(try current().time == nil)
        #expect(try current().day == nil)
        // The minute of the time set before is the hour's.
        #expect(try current().minute == 45)
        #expect(try current().scheduleNote == "Runs every hour, at :45, while LocalAgent is open.")
        model.setDraftMinute(0)
        #expect(try current().scheduleNote == "Runs every hour, on the hour, while LocalAgent is open.")
        model.setDraftCadence("manual")
        #expect(try current().time == nil)
        #expect(try current().scheduleNote == "Runs only when you click Run now.")

        // The folder, as the system's panel gives it.
        model.setDraftFolder(URL(fileURLWithPath: fixture.home + "/Work/../Notes", isDirectory: true))
        #expect(try current().folder == "~/Notes")
        #expect(model.editor?.folder == fixture.home + "/Notes")
        #expect(try current().folderNote == TasksViewModel.folderNote)
        #expect(try current().canClearFolder)
        model.setDraftFolder(nil)
        #expect(try current().folder == "A folder of its own")
        #expect(!(try current().canClearFolder))
        #expect(try current().folderNote == TasksViewModel.ownFolderNote)
        model.setDraftFolder(URL(fileURLWithPath: "/Volumes/Work", isDirectory: true))
        #expect(try current().folder == "/Volumes/Work")
    }

    @Test("What a form still needs is said, one thing at a time")
    func hints() async throws {
        model.newTask()
        #expect(try current().hint == "Enter a name.")
        model.setDraftName("  \n ")
        #expect(try current().hint == "Enter a name.")
        model.setDraftName("Name")
        #expect(try current().hint == "Enter the instructions.")
        model.setDraftInstructions(" \t ")
        #expect(try current().hint == "Enter the instructions.")
        model.setDraftInstructions("Do it.")
        #expect(try current().hint == nil)

        // A custom schedule that cannot be read stops the form, until it is corrected.
        model.setDraftCadence("custom")
        #expect(try current().hint == nil)
        model.setDraftCron("61 * * * *")
        #expect(try current().hint == "Correct the schedule.")
        #expect(!(try current().canSubmit))
        model.setDraftCron("*/5 * * * *")
        #expect(try current().hint == nil)
        #expect(try current().canSubmit)
    }

    // MARK: Models

    @Test("The model menu has the default, every model that can chat, and the task's own if it is gone")
    func modelOptions() async throws {
        harness.preferences.lastModel = ModelDescriptor.vision.ref
        harness.preferences.setAlias("Primary", for: ModelDescriptor.primary.ref)
        await model.picker.reloadModels()
        model.newTask()
        let name = harness.preferences.modelName(ModelDescriptor.vision.ref, compact: true)
        var form = try current()
        // Image and video models are not for a chat.
        #expect(
            form.models.map(\.id) == [
                "default", ModelDescriptor.vision.ref.settingsKey, ModelDescriptor.primary.ref.settingsKey,
            ]
        )
        #expect(form.models.map(\.label) == ["Default \u{00B7} \(name)", name, "Primary"])
        #expect(form.model == "default")

        model.editor?.model = "mlx-community/Gone-1B-4bit"
        model.editor?.modelFolder = "/models/hub"
        form = try current()
        #expect(form.model == "missing")
        #expect(form.models.last?.id == "missing")
        #expect(form.models.last?.label == "Gone-1B-4bit (not installed)")

        // The same repository in another folder is the same model.
        model.editor?.model = ModelDescriptor.primary.ref.repoID
        model.editor?.modelFolder = "/elsewhere"
        #expect(try current().model == ModelDescriptor.primary.ref.settingsKey)
    }

    @Test("Before the installed models are known, a task's model is not said to be missing")
    func modelsNotLoaded() async throws {
        model.newTask()
        model.editor?.model = "mlx-community/Gone-1B-4bit"
        let form = try current()
        #expect(form.model == "missing")
        #expect(form.models.last?.label == "Gone-1B-4bit")
    }

    @Test("A model that cannot use tools is said to be no use in an agent chat, and only for an agent")
    func modelNote() async throws {
        await model.picker.reloadModels()
        let note = InferenceError.toolsNotSupported.userMessage
        model.newTask()
        // A new task is an agent.
        model.editor?.model = ModelDescriptor.primary.ref.repoID
        #expect(try current().modelNote == note)
        model.editor?.model = ModelDescriptor.vision.ref.repoID
        #expect(try current().modelNote == nil)
        // A model that is gone is no one's to judge.
        model.editor?.model = "mlx-community/Gone-1B-4bit"
        #expect(try current().modelNote == nil)

        // A plain chat has no tools.
        model.editor?.model = ModelDescriptor.primary.ref.repoID
        model.setDraftMode("chat")
        #expect(try current().modelNote == nil)
        model.setDraftMode("agent")
        #expect(try current().modelNote == note)

        // The default is the model a new chat starts with.
        model.setDraftModel("default")
        harness.preferences.lastModel = nil
        #expect(try current().modelNote == nil)
        harness.preferences.lastModel = ModelDescriptor.primary.ref
        #expect(try current().modelNote == note)
        harness.preferences.lastModel = ModelDescriptor.vision.ref
        #expect(try current().modelNote == nil)
    }

    // MARK: The schedule and what a run is

    @Test("A plain chat shows no folder, and the folder chosen is there again when the form returns to an agent")
    func chatForm() async throws {
        model.newTask()
        model.setDraftFolder(URL(fileURLWithPath: "/Volumes/Work", isDirectory: true))
        model.setDraftMode("chat")
        var form = try current()
        #expect(form.mode == "chat")
        #expect(form.folder == nil)
        #expect(!form.canClearFolder)
        #expect(form.folderNote == TasksViewModel.chatNote)
        // A change of mind gives the folder back.
        model.setDraftMode("agent")
        form = try current()
        #expect(form.mode == "agent")
        #expect(form.folder == "/Volumes/Work")
        #expect(form.canClearFolder)
        #expect(form.folderNote == TasksViewModel.folderNote)
        // Saved as a plain chat, the task keeps none.
        model.setDraftMode("chat")
        var saved = ScheduledTask(id: "kept", name: "Kept", instructions: "Say hello.")
        try #require(model.editor).apply(to: &saved)
        #expect(saved.mode == .chat)
        #expect(saved.folder == nil)
        model.setDraftMode("agent")
        model.setDraftFolder(nil)
        form = try current()
        #expect(form.folder == "A folder of its own")
        #expect(!form.canClearFolder)
        #expect(form.folderNote == TasksViewModel.ownFolderNote)
        // A mode that is not one changes nothing, and nor does one with no form.
        model.setDraftMode("robot")
        #expect(try current().mode == "agent")
        model.cancelEditing()
        model.setDraftMode("chat")
        #expect(model.form == nil)
    }

    @Test("Every cadence has the controls it needs, and its own note")
    func cadenceControls() async throws {
        model.newTask()
        model.setDraftCadence("minutes")
        var form = try current()
        #expect(form.interval == 15 && form.minute == nil && form.cron == nil && form.time == nil)
        #expect(form.scheduleNote == "Runs every 15 minutes, while LocalAgent is open.")
        model.setDraftInterval(1)
        #expect(try current().scheduleNote == "Runs every minute, while LocalAgent is open.")
        #expect(try current().interval == 1)
        // A count that divides the hour runs at the same minutes in every hour, and says nothing more.
        model.setDraftInterval(30)
        #expect(try current().scheduleNote == "Runs every 30 minutes, while LocalAgent is open.")
        model.setDraftInterval(7)
        #expect(try current().scheduleNote == "Runs every 7 minutes, counted from midnight, while LocalAgent is open.")
        model.setDraftInterval(90)
        #expect(
            try current().scheduleNote == "Runs every 90 minutes, counted from midnight, while LocalAgent is open."
        )
        // A count outside a day's minutes changes nothing.
        for bad in [0, -1, 1441, 100_000] { model.setDraftInterval(bad) }
        #expect(try current().interval == 90)
        model.setDraftInterval(1440)
        #expect(try current().interval == 1440)

        model.setDraftCadence("hourly")
        form = try current()
        #expect(form.minute == 0 && form.interval == nil && form.time == nil)
        model.setDraftMinute(17)
        #expect(try current().minute == 17)
        #expect(try current().scheduleNote == "Runs every hour, at :17, while LocalAgent is open.")
        model.setDraftMinute(5)
        #expect(try current().scheduleNote == "Runs every hour, at :05, while LocalAgent is open.")
        for bad in [-1, 60, 1000] { model.setDraftMinute(bad) }
        #expect(try current().minute == 5)

        model.setDraftCadence("custom")
        form = try current()
        #expect(form.cron == TasksViewModel.cronPlaceholder && form.cron == "*/15 * * * *")
        #expect(form.minute == nil && form.interval == nil && form.time == nil)
        #expect(form.scheduleProblem == nil)
        #expect(form.scheduleNote.hasPrefix(TasksViewModel.cronFields + " Next: "))
        #expect(form.scheduleNote.hasSuffix("."))
        model.setDraftCron("30 8 * * mon-fri")
        #expect(try current().cron == "30 8 * * mon-fri")
        // A custom schedule that is cleared and chosen again starts from the example; one written is kept.
        model.setDraftCadence("daily")
        #expect(try current().cron == nil)
        model.setDraftCadence("custom")
        #expect(try current().cron == "30 8 * * mon-fri")
        // The fields can be emptied while they are typed, and choosing the cadence again gives the example.
        model.setDraftCron("")
        #expect(try current().cron == "")
        model.setDraftCadence("custom")
        #expect(try current().cron == TasksViewModel.cronPlaceholder)
    }

    @Test("A custom schedule that cannot be read is said, in place of the next time, and not saved")
    func cronProblem() async throws {
        model.newTask()
        model.setDraftName("Cron")
        model.setDraftInstructions("Go.")
        model.setDraftCadence("custom")
        model.setDraftCron("* * *")
        var form = try current()
        #expect(form.scheduleProblem?.hasPrefix("A custom schedule is five fields") == true)
        #expect(form.scheduleNote == TasksViewModel.cronFields)
        #expect(form.hint == "Correct the schedule.")
        #expect(!form.canSubmit)
        await model.submit()
        #expect(model.editor != nil)
        #expect(await store.tasks().isEmpty)

        model.setDraftCron("0 0 31 2 *")
        form = try current()
        #expect(form.scheduleProblem?.hasPrefix("The schedule names a day") == true)
        model.setDraftCron("0 9 31 2 mon")
        form = try current()
        #expect(form.scheduleProblem == nil)
        #expect(form.canSubmit)
        await model.submit()
        #expect(model.editor == nil)
        #expect(await store.tasks().first?.task.schedule.cron == "0 9 31 2 mon")
    }

    @Test("Saving a form keeps the mode, and a plain chat is saved with no folder")
    func savingModes() async throws {
        model.newTask()
        model.setDraftName("Agent")
        model.setDraftInstructions("Go.")
        await model.submit()
        let agent = try #require(await store.task("agent")?.task)
        #expect(agent.mode == .agent && agent.folder == nil)

        model.newTask()
        model.setDraftName("Chat")
        model.setDraftInstructions("Go.")
        model.setDraftFolder(URL(fileURLWithPath: "/Volumes/Work", isDirectory: true))
        model.setDraftMode("chat")
        await model.submit()
        let chat = try #require(await store.task("chat")?.task)
        #expect(chat.mode == .chat && chat.folder == nil)
        #expect(chat.schedule.cadence == .daily)
    }

    @Test("The days of the week begin with the day the calendar's week begins with")
    func weekStart() async throws {
        var environment = harness.environment
        environment.calendar.firstWeekday = 2
        let monday = TasksViewModel(
            scheduler: fixture.scheduler,
            picker: harness.session.makePicker(),
            activity: harness.session.activity,
            environment: environment,
            locale: Locale(identifier: "en_US")
        )
        monday.newTask()
        let days = try #require(monday.form?.days)
        #expect(days.map(\.id) == ["2", "3", "4", "5", "6", "7", "1"])
        #expect(days.map(\.label) == ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"])
    }

    // MARK: Saving

    @Test("Saving a new task makes its folder and file, dates it, and shows it selected")
    func creating() async throws {
        model.newTask()
        model.setDraftName("  Morning notes  ")
        model.setDraftInstructions("\n Read the notes. \n")
        model.setDraftCadence("weekly")
        model.setDraftDay("4")
        model.setDraftTime("7:15")
        model.setDraftModel(ModelDescriptor.vision.ref.settingsKey)
        await model.picker.reloadModels()
        model.setDraftModel(ModelDescriptor.vision.ref.settingsKey)
        model.setDraftFolder(URL(fileURLWithPath: fixture.home + "/Notes", isDirectory: true))

        await model.submit()
        #expect(model.problem == nil)
        #expect(model.editor == nil)
        #expect(model.selectedID == "morning-notes")
        let saved = try #require(await store.task("morning-notes")).task
        #expect(saved.name == "Morning notes")
        #expect(saved.instructions == "Read the notes.")
        #expect(saved.schedule == TaskSchedule(cadence: .weekly, hour: 7, minute: 15, weekday: 4))
        #expect(saved.model == ModelDescriptor.vision.ref.repoID)
        #expect(saved.modelFolder == "/models/hub")
        #expect(saved.folder == fixture.home + "/Notes")
        #expect(saved.created == harness.clock.now)
        #expect(!saved.isPaused)
        #expect(await store.state(of: saved.id).handledThrough == harness.clock.now)
        #expect(model.detail?.id == "morning-notes")
        #expect(model.taskRows.map(\.id) == ["morning-notes"])

        // The same name again is another task.
        model.newTask()
        model.setDraftName("Morning notes")
        model.setDraftInstructions("Again.")
        await model.submit()
        #expect(model.selectedID == "morning-notes-2")
    }

    @Test("A form that needs something is not saved")
    func notSaved() async throws {
        await model.submit()
        model.newTask()
        await model.submit()
        model.setDraftName("Name")
        await model.submit()
        #expect(model.editor != nil)
        #expect(await store.tasks().isEmpty)
        #expect(model.problem == nil)
    }

    @Test("Editing a task shows its settings, and saving changes the task and keeps what the form does not show")
    func editing() async throws {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        var task = ScheduledTask(
            name: "Digest",
            instructions: "Read it.",
            schedule: TaskSchedule(cadence: .daily, hour: 6, minute: 30),
            model: ModelDescriptor.primary.ref.repoID,
            modelFolder: "/models/hub",
            folder: fixture.home + "/Notes",
            isPaused: true,
            created: created
        )
        task = try await store.create(task)
        await model.reload()
        await model.picker.reloadModels()
        model.editSelected()

        var form = try current()
        #expect(form.title == "Edit scheduled task")
        #expect(form.submitTitle == "Save")
        #expect(form.name == "Digest" && form.instructions == "Read it.")
        #expect(form.model == ModelDescriptor.primary.ref.settingsKey)
        #expect(form.time == "06:30")
        #expect(form.folder == "~/Notes")
        #expect(form.canSubmit)
        #expect(model.editor?.editing == task.id)

        model.setDraftName(" Digest of notes ")
        model.setDraftCadence("hourly")
        model.setDraftFolder(nil)
        model.setDraftModel("default")
        await model.submit()
        #expect(model.editor == nil)
        #expect(model.problem == nil)
        #expect(model.selectedID == task.id)
        let saved = try #require(await store.task(task.id)).task
        #expect(saved.id == task.id)
        #expect(saved.name == "Digest of notes")
        #expect(saved.schedule.cadence == .hourly)
        #expect(saved.folder == nil && saved.model == nil && saved.modelFolder == nil)
        #expect(saved.isPaused)
        #expect(saved.created == created)
        #expect(model.detail?.name == "Digest of notes")
        // The schedule changed, so it counts from now.
        #expect(await store.state(of: task.id).handledThrough == harness.clock.now)

        model.editSelected()
        form = try current()
        model.cancelEditing()
        #expect(model.form == nil)
        #expect(form.time == nil)
    }

    @Test("A task that went away while its form was open is said, and the form stays")
    func taskGone() async throws {
        let task = try await fixture.add("Fleeting")
        await model.reload()
        model.editSelected()
        model.setDraftName("Renamed")
        try FileManager.default.removeItem(at: fixture.tasksFolder.appending(path: task.id))
        await store.reload()
        await model.reload()
        await model.submit()
        #expect(model.problem == "There is no task \u{201C}fleeting\u{201D} any more.")
        #expect(model.editor != nil)
        #expect(model.editor?.name == "Renamed")
    }

    @Test("A task that cannot be written is said, the form stays open, and the next try can work")
    func cannotWrite() async throws {
        try await fixture.add("First")
        await model.reload()
        model.newTask()
        model.setDraftName("Second")
        model.setDraftInstructions("Go.")
        chmod(fixture.tasksFolder.path, 0o500)
        defer { chmod(fixture.tasksFolder.path, 0o700) }
        await model.submit()
        #expect(model.problem == "The task could not be saved.")
        #expect(model.editor?.name == "Second")
        #expect(model.selectedID == "first")

        chmod(fixture.tasksFolder.path, 0o700)
        await model.submit()
        #expect(model.problem == nil)
        #expect(model.editor == nil)
        #expect(model.selectedID == "second")
    }
}
