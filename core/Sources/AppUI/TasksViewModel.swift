import AppCore
import Foundation
import ModelCatalog
import Observation
import Persistence
import ScreenshotOrganizer

/// The Tasks window: the scheduled tasks in a list, the one that is selected with its
/// runs, and the form a task is made and edited in. See docs/spec/tasks.md.
///
/// A scheduled task is instructions the app sends to a model by itself. The window does
/// not run one: the app's `TaskScheduler` does, whether or not the window is open, and each
/// run is a saved chat. The window writes the task's file, which the scheduler reads, and
/// shows the runs the scheduler saved.
///
/// Organize Screenshots is in the same list once it has been added
/// (docs/spec/screenshot-organizer.md). It is not instructions but a fixed procedure, run
/// by the command-line tool under a launch agent; what the window does for it is in
/// `TasksViewModel+Organizer.swift`.
@MainActor
@Observable
public final class TasksViewModel {
    @ObservationIgnored let scheduler: TaskScheduler
    @ObservationIgnored let picker: ModelPickerViewModel
    @ObservationIgnored let activity: ChatActivity
    @ObservationIgnored let task: ScreenshotOrganizerTask?
    @ObservationIgnored let environment: AppEnvironment
    @ObservationIgnored let revealer: any FileRevealing
    @ObservationIgnored let now: @Sendable () -> Date
    @ObservationIgnored let calendar: Calendar
    @ObservationIgnored let locale: Locale
    @ObservationIgnored let home: String
    /// Opens a run's chat in a window. Set by the bridge, which asks the main process.
    @ObservationIgnored public var openChat: @MainActor (UUID) -> Void = { _ in }

    // MARK: Scheduled tasks

    /// The scheduled tasks, as the tasks folder holds them.
    public private(set) var entries: [ScheduledTaskEntry] = []
    /// The task the window shows: a scheduled task's id, or the screenshot organizer's.
    public internal(set) var selectedID: String?
    /// The selected scheduled task's runs, newest first.
    public private(set) var history: [ScheduledRun] = []
    /// The task being made or edited in the form, while the form is open.
    public internal(set) var editor: TaskDraft?
    /// The saved chats there are, so that a run whose chat was deleted is not offered.
    private(set) var savedChats: Set<UUID> = []
    /// The permission setting of the selected task's folder.
    private(set) var folderPermission: PermissionMode?
    /// Why the last change or run could not be made, until it is dismissed or one works.
    public internal(set) var problem: String?

    // MARK: The screenshot organizer

    /// Whether the screenshot organizer has been added: its settings are saved.
    public internal(set) var isOrganizerAdded = false
    /// Whether the organizer's settings are shown, in their own dialog.
    public internal(set) var isShowingOrganizerSettings = false
    /// The organizer's settings, as saved.
    public internal(set) var settings = OrganizerSettings()
    /// The organizer's saved runs, newest first.
    public internal(set) var runs: [TaskRun] = []
    /// What launchd says of the organizer's launch agent.
    public internal(set) var agent = LaunchAgent.Status.notInstalled
    /// The organizer's run that the window started and that is still under way.
    public internal(set) var activeRun: ScreenshotOrganizer.Scope?
    /// The organizer's runs shown with each of their screenshots.
    public internal(set) var expandedRuns: Set<UUID> = []

    /// How many runs the window lists.
    public nonisolated static let shownRuns = 100

    public static let heading = "Scheduled tasks"
    public static let emptyTitle = "Put tasks on repeat"
    public static let emptyDetail = "LocalAgent runs them and leaves the results here."
    public static let whileOpen = "Tasks run while LocalAgent is open. A missed time is made up once."
    static let noHistory = "A run is listed here each time the task runs."

    init(
        scheduler: TaskScheduler,
        picker: ModelPickerViewModel,
        activity: ChatActivity,
        environment: AppEnvironment,
        locale: Locale = .autoupdatingCurrent,
        home: String = NSHomeDirectory()
    ) {
        self.scheduler = scheduler
        self.picker = picker
        self.activity = activity
        self.environment = environment
        task = environment.screenshotOrganizer
        revealer = environment.fileRevealer
        now = environment.now
        calendar = environment.calendar
        self.locale = locale
        // The organizer writes its folders from its own home, which a test may have named.
        self.home = environment.screenshotOrganizer?.paths.home ?? home
    }

    // MARK: - Following the tasks

    /// Reads the tasks, then follows them until the window closes: the tasks folder, where
    /// a task's file is and where each run is saved; the installed models; and the saved
    /// chats, which a run is opened as.
    public func run() async {
        await reload()
        let (changes, chats) = (scheduler.store.changes(), environment.library.changes())
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.picker.run() }
            group.addTask {
                for await _ in changes { await self.reload() }
            }
            group.addTask {
                for await _ in chats { await self.reloadChats() }
            }
        }
    }

    /// Reads everything the window shows again.
    public func reload() async {
        entries = await scheduler.store.tasks()
        await reloadOrganizer()
        if selected == nil { selectedID = taskRows.first?.id }
        await reloadSelection()
        await reloadChats()
    }

    /// Reads what the selected task's page shows: its runs, and its folder's permission.
    private func reloadSelection() async {
        guard let entry = selectedEntry else {
            history = []
            folderPermission = nil
            return
        }
        history = await scheduler.store.runs(of: entry.id, limit: Self.shownRuns)
        folderPermission = nil
        if entry.task.mode == .agent {
            folderPermission = try? await environment.permissions.permissionMode(
                forWorkingFolder: Self.canonical(workingFolder(of: entry.task))
            )
        }
    }

    private func reloadChats() async {
        guard let summaries = try? await environment.library.summaries(matching: "") else { return }
        savedChats = Set(summaries.map(\.id))
    }

    /// The folder an agent task works in: the one it names, or its own.
    func workingFolder(of task: ScheduledTask) -> String {
        task.folder ?? scheduler.store.ownFolder(of: task.id)
    }

    /// The path with symbolic links resolved, which is how a folder's permission is kept.
    static func canonical(_ path: String) -> String {
        guard let pointer = realpath(path, nil) else { return path }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    // MARK: - The list

    /// How a state reads at a glance.
    public enum Tone: String, Sendable {
        case off, ok, warning, error, running
    }

    public struct Option: Hashable, Sendable, Identifiable {
        public var id: String
        public var label: String
    }

    /// One task in the list.
    public struct TaskRow: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        /// When it runs, in a few words.
        public var schedule: String
        public var tone: Tone
        /// What the tone means, for the tooltip and for assistive technology.
        public var status: String
    }

    /// What is selected.
    enum Selection: Equatable {
        case organizer
        case scheduled(ScheduledTaskEntry)
    }

    var selected: Selection? {
        guard let selectedID else { return nil }
        if selectedID == ScreenshotOrganizerTask.identifier { return isOrganizerAdded ? .organizer : nil }
        return entries.first { $0.id == selectedID }.map(Selection.scheduled)
    }

    var selectedEntry: ScheduledTaskEntry? {
        if case .scheduled(let entry) = selected { return entry }
        return nil
    }

    /// Every task there is, by name: the scheduled ones, and the screenshot organizer once
    /// it has been added.
    public var taskRows: [TaskRow] {
        var rows = entries.map(row)
        if isOrganizerAdded { rows.append(organizerRow) }
        return rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func row(_ entry: ScheduledTaskEntry) -> TaskRow {
        let (tone, status) = state(of: entry)
        return TaskRow(
            id: entry.id,
            name: entry.task.name,
            schedule: Self.words(for: entry.task.schedule, calendar: calendar, locale: locale),
            tone: tone,
            status: status
        )
    }

    /// Whether a scheduled task is running, waiting, paused or unusable.
    private func state(of entry: ScheduledTaskEntry) -> (tone: Tone, text: String) {
        if entry.problem != nil { return (.error, "Cannot run") }
        if let chat = scheduler.liveChat(of: entry.id) {
            return activity.mark(for: chat) == .needsPermission
                ? (.warning, ChatMark.needsPermission.label) : (.running, "Running")
        }
        if entry.task.isPaused { return (.off, "Paused") }
        return (.ok, entry.task.schedule.cadence == .manual ? "Runs when you start it" : "Active")
    }

    public func select(_ id: String) async {
        guard taskRows.contains(where: { $0.id == id }), id != selectedID else { return }
        selectedID = id
        isShowingOrganizerSettings = false
        await reloadSelection()
    }

    public func dismissProblem() {
        problem = nil
    }

    // MARK: - The selected task

    /// The page of the selected task.
    public struct Detail: Sendable {
        public var id: String
        /// Whether it is instructions or the screenshot organizer's procedure.
        public var isOrganizer: Bool
        public var name: String
        /// What it does, in a sentence. The organizer has one.
        public var summary: String?
        /// Whether it runs by itself.
        public var isActive: Bool
        /// False for a task whose file cannot be used: it can be neither on nor off.
        public var canToggle: Bool
        public var status: (tone: Tone, text: String)
        /// How it is set up, as labelled values.
        public var facts: [Option]
        /// What the model is told, for a task that is instructions.
        public var instructions: String?
        /// A run is under way.
        public var isRunning: Bool
        public var canRun: Bool
        public var canEdit: Bool
        /// What deleting it removes, for the question asked first.
        public var deleteMessage: String
        public var noRuns: String
        public var runs: [RunRow]
    }

    public struct RunRow: Identifiable, Sendable {
        public var id: UUID
        public var title: String
        /// When, what started it, and how long it took or with which model.
        public var detail: String
        public var tone: Tone
        /// Whether the run is a chat that can be opened.
        public var canOpen = false
        public var isExpanded = false
        public var items: [ItemRow] = []
    }

    public struct ItemRow: Sendable {
        /// The file's name before it was organized.
        public var source: String
        public var tone: Tone
        /// What became of it, in a few words.
        public var result: String
        /// Everything else there is to say, as labelled values.
        public var details: [Option]
        /// Whether the file is somewhere the Finder can show.
        public var canReveal: Bool
    }

    public var detail: Detail? {
        switch selected {
        case nil: nil
        case .organizer: organizerDetail
        case .scheduled(let entry): detail(of: entry)
        }
    }

    private func detail(of entry: ScheduledTaskEntry) -> Detail {
        let task = entry.task
        let isRunning = scheduler.isRunning(task.id)
        var facts = [
            Option(id: "Schedule", label: Self.words(for: task.schedule, calendar: calendar, locale: locale)),
            Option(id: "Model", label: modelLabel(repository: task.model, folder: task.modelFolder)),
            Option(id: "Runs as", label: task.mode == .agent ? Self.agentWords : Self.chatWords),
        ]
        if task.mode == .agent {
            facts.append(Option(id: "Folder", label: task.folder.map(abbreviated) ?? Self.ownFolderWords))
        }
        if let folderPermission {
            facts.append(Option(id: "Changes", label: Self.words(for: folderPermission)))
        }
        return Detail(
            id: task.id,
            isOrganizer: false,
            name: task.name,
            summary: nil,
            isActive: !task.isPaused,
            canToggle: entry.isUsable,
            status: status(of: entry),
            facts: entry.isUsable ? facts : [],
            instructions: entry.isUsable ? task.instructions : nil,
            isRunning: isRunning,
            canRun: entry.isUsable && !isRunning,
            canEdit: entry.isUsable,
            deleteMessage: Self.deleteMessage(for: task),
            noRuns: Self.noHistory,
            runs: history.map(row)
        )
    }

    /// What the page says under the task's name: why it cannot run, that it is running,
    /// that it is paused, or when it runs next.
    private func status(of entry: ScheduledTaskEntry) -> (tone: Tone, text: String) {
        if let problem = entry.problem { return (.error, problem) }
        let state = state(of: entry)
        guard state.tone == .ok, let next = entry.task.schedule.next(after: now(), calendar: calendar) else {
            return state
        }
        return (.ok, "Next run: \(time(next))")
    }

    static let agentWords = "An agent, with tools and skills"
    static let chatWords = "A plain chat, with no tools"
    static let ownFolderWords = "A folder of its own"

    /// What deleting a task removes, for the question asked first. A folder of the task's
    /// own goes with it; a folder the user chose is not touched.
    static func deleteMessage(for task: ScheduledTask) -> String {
        let goes =
            task.mode == .agent && task.folder == nil
            ? ", the list of its runs and its own folder, with the files in it,"
            : " and the list of its runs"
        return "\u{201C}\(task.name)\u{201D}\(goes) will be deleted. The chats its runs made are kept."
    }

    static func words(for mode: PermissionMode) -> String {
        switch mode {
        case .ask: "Ask first: a run waits in its chat for your answer"
        case .alwaysAllow: "Always allowed in this folder"
        }
    }

    /// When a schedule runs, in a few words: "Daily at 9:00 AM", "Mondays at 9:00 AM".
    static func words(for schedule: TaskSchedule, calendar: Calendar, locale: Locale) -> String {
        let midnight = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        let moment = midnight.addingTimeInterval(TimeInterval(schedule.hour * 3600 + schedule.minute * 60))
        let style = Date.FormatStyle(
            date: .omitted,
            time: .shortened,
            locale: locale,
            calendar: calendar,
            timeZone: calendar.timeZone
        )
        let clock = moment.formatted(style)
        switch schedule.cadence {
        case .minutes: return schedule.interval == 1 ? "Every minute" : "Every \(schedule.interval) minutes"
        case .hourly: return schedule.minute == 0 ? "Hourly" : "Hourly at :" + String(format: "%02d", schedule.minute)
        case .daily: return "Daily at \(clock)"
        case .weekdays: return "Weekdays at \(clock)"
        case .weekly: return "\(dayName(schedule.weekday, calendar: calendar, locale: locale))s at \(clock)"
        case .custom: return "Custom: " + schedule.cron.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case .manual: return "Manual"
        }
    }

    /// A day's name, by its number in the calendar: 1 is Sunday.
    static func dayName(_ weekday: Int, calendar: Calendar, locale: Locale) -> String {
        var calendar = calendar
        calendar.locale = locale
        return calendar.weekdaySymbols[(weekday + 6) % 7]
    }

    /// What a task's model is called: the installed model's name, "Default" with the model
    /// a new chat starts with, or the repository of one that is gone.
    func modelLabel(repository: String?, folder: String?) -> String {
        guard let repository else {
            let model = picker.availableModel(matching: environment.preferences.lastModel)
            return model.map { "Default \u{00B7} \(environment.preferences.modelName($0.ref, compact: true))" }
                ?? "Default"
        }
        guard let model = installedModel(repository: repository, folder: folder) else {
            let name = ModelRef(sourceFolder: "", repoID: repository, revision: "").shortName
            return picker.hasLoaded ? "\(name) (not installed)" : name
        }
        return environment.preferences.modelName(model.ref, compact: true)
    }

    /// The installed model a task names: in the folder it names, or else anywhere.
    func installedModel(repository: String, folder: String?) -> ModelDescriptor? {
        let named = picker.availableModels.filter { $0.ref.repoID == repository }
        return named.first { $0.ref.sourceFolder == folder } ?? named.first
    }

    func abbreviated(_ path: String) -> String {
        ModelPickerViewModel.abbreviate(path, home: home)
    }

    private func row(_ run: ScheduledRun) -> RunRow {
        let isLive = run.chatID.map { scheduler.live[$0] != nil } ?? false
        let waits = isLive && run.chatID.flatMap(activity.mark) == .needsPermission
        let (tone, title): (Tone, String) =
            switch run.outcome {
            case nil where waits: (.warning, ChatMark.needsPermission.label)
            case nil where isLive: (.running, "Running")
            case nil, .interrupted: (.warning, "Interrupted")
            case .completed: (.ok, "Completed")
            case .failed: (.error, run.message ?? "Failed")
            case .stopped: (.warning, run.message ?? "Stopped")
            case .skipped: (.off, "Skipped: " + (run.message ?? "it did not run"))
            }
        var parts = [time(run.startedAt), trigger(of: run)]
        if let ended = run.endedAt, run.chatID != nil {
            let formatter = StatsFormatter(locale: locale)
            parts.append(formatter.span(milliseconds: ended.timeIntervalSince(run.startedAt) * 1000))
        }
        return RunRow(
            id: run.id,
            title: title,
            detail: parts.joined(separator: StatsFormatter.separator),
            tone: tone,
            canOpen: run.chatID.map(savedChats.contains) ?? false
        )
    }

    private func trigger(of run: ScheduledRun) -> String {
        switch run.trigger {
        case .schedule: "On schedule"
        case .catchUp: run.scheduledFor.map { "Late: was due \(time($0))" } ?? "Late"
        case .manual: "Run now"
        }
    }

    /// "Today 12:03", "Yesterday 18:40", "Tomorrow 9:00", or the date and the time.
    func time(_ date: Date) -> String {
        let clock = date.formatted(
            Date.FormatStyle(
                date: .omitted,
                time: .shortened,
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
        )
        let day = calendar.startOfDay(for: date)
        let today = calendar.startOfDay(for: now())
        switch calendar.dateComponents([.day], from: day, to: today).day {
        case 0: return "Today \(clock)"
        case 1: return "Yesterday \(clock)"
        case -1: return "Tomorrow \(clock)"
        default:
            let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            return date.formatted(style.month(.abbreviated).day()) + ", " + clock
        }
    }

    // MARK: - What the selected task's buttons do

    /// Turns the selected task on or off: a scheduled task is resumed or paused, and the
    /// organizer's launch agent is installed or removed.
    public func setActive(_ active: Bool) async {
        switch selected {
        case nil:
            return
        case .organizer:
            await setEnabled(active)
        case .scheduled(let entry):
            guard entry.isUsable, entry.task.isPaused == active else { return }
            var task = entry.task
            task.isPaused = !active
            await change { () throws(ScheduledTaskStoreError) in try await self.scheduler.update(task) }
        }
    }

    /// Starts a run of the selected task now.
    public func runNow() async {
        switch selected {
        case nil: return
        case .organizer: await runNow(.new)
        case .scheduled(let entry): await scheduler.runNow(entry.id)
        }
    }

    /// Deletes the selected task. Its runs go with it; the chats they made stay.
    public func deleteSelected() async {
        switch selected {
        case nil:
            return
        case .organizer:
            await removeOrganizer()
        case .scheduled(let entry):
            await change { () throws(ScheduledTaskStoreError) in try await self.scheduler.delete(entry.id) }
        }
        selectedID = nil
        await reload()
    }

    /// Removes every saved run of the selected task.
    public func clearRuns() async {
        switch selected {
        case nil: return
        case .organizer: await clearOrganizerRuns()
        case .scheduled(let entry): await scheduler.store.clearRuns(of: entry.id)
        }
        await reload()
    }

    /// Opens a run's chat in a window.
    public func openRun(_ id: UUID) {
        guard let chat = history.first(where: { $0.id == id })?.chatID, savedChats.contains(chat) else { return }
        openChat(chat)
    }

    /// Makes a change to the tasks folder, then reads it again. A failure is shown; a
    /// success clears the one shown before.
    private func change(_ work: () async throws(ScheduledTaskStoreError) -> Void) async {
        do throws(ScheduledTaskStoreError) {
            try await work()
            problem = nil
        } catch {
            problem = error.message
        }
        await reload()
    }

    // MARK: - The form

    static let newTitle = "New scheduled task"
    static let editTitle = "Edit scheduled task"
    public static let namePlaceholder = "Daily briefing"
    public static let instructionsPlaceholder = "Give instructions for how you want this task to go"

    /// Opens the form for a new task.
    public func newTask() {
        editor = TaskDraft()
    }

    /// Opens what the selected task is edited in: the form, or the organizer's settings.
    public func editSelected() {
        switch selected {
        case nil:
            return
        case .organizer:
            isShowingOrganizerSettings = true
        case .scheduled(let entry):
            guard entry.isUsable else { return }
            editor = TaskDraft(entry.task)
        }
    }

    /// Closes the form, or the organizer's settings, with nothing saved from the form.
    public func cancelEditing() {
        editor = nil
        isShowingOrganizerSettings = false
    }

    public func setDraftName(_ name: String) {
        editor?.name = name
    }

    public func setDraftInstructions(_ text: String) {
        editor?.instructions = text
    }

    /// Chooses the form's model, by its option's id. An id that is not offered changes nothing.
    public func setDraftModel(_ id: String) {
        if id == TaskDraft.defaultModel {
            editor?.model = nil
            editor?.modelFolder = nil
        } else if let model = picker.availableModels.first(where: { $0.ref.settingsKey == id }) {
            editor?.model = model.ref.repoID
            editor?.modelFolder = model.ref.sourceFolder
        }
    }

    /// Chooses what a run is: an agent or a plain chat. A folder that was chosen is kept
    /// while the form is open, for a change of mind, and is not saved with a plain chat.
    public func setDraftMode(_ id: String) {
        guard let mode = ScheduledTask.Mode(rawValue: id) else { return }
        editor?.mode = mode
    }

    public func setDraftCadence(_ id: String) {
        guard let cadence = TaskSchedule.Cadence(rawValue: id) else { return }
        editor?.schedule.cadence = cadence
        // A custom schedule starts from one that can be used, and is then edited.
        if cadence == .custom, editor?.schedule.cron.isEmpty == true { editor?.schedule.cron = Self.cronPlaceholder }
    }

    /// Sets the minute of the hour an hourly task runs at. A number that is no minute changes nothing.
    public func setDraftMinute(_ minute: Int) {
        guard (0...59).contains(minute) else { return }
        editor?.schedule.minute = minute
    }

    /// Sets how many minutes apart the runs are. A number outside a day's minutes changes nothing.
    public func setDraftInterval(_ minutes: Int) {
        guard TaskSchedule.intervals.contains(minutes) else { return }
        editor?.schedule.interval = minutes
    }

    /// Sets the five fields of a custom schedule, as typed. What is wrong with them is said
    /// in the form, which cannot be saved until they can be read.
    public func setDraftCron(_ text: String) {
        editor?.schedule.cron = text
    }

    /// Sets the form's time, written as the time field writes it: `09:05`.
    public func setDraftTime(_ text: String) {
        guard let time = TaskSchedule.time(text) else { return }
        editor?.schedule.hour = time.hour
        editor?.schedule.minute = time.minute
    }

    public func setDraftDay(_ id: String) {
        guard let weekday = Int(id), (1...7).contains(weekday) else { return }
        editor?.schedule.weekday = weekday
    }

    /// A folder the user chose in the system's panel, or `nil` for none.
    public func setDraftFolder(_ folder: URL?) {
        // `path` leaves off the slash a folder's address ends with, as the organizer's folders do.
        editor?.folder = folder?.standardizedFileURL.path
    }

    /// Saves the form: a new task, or the task it was opened on. The form stays open, with
    /// the reason, when the task cannot be saved.
    public func submit() async {
        guard let draft = editor, hint(for: draft) == nil else { return }
        var saved: String?
        await change { () throws(ScheduledTaskStoreError) in
            if let id = draft.editing {
                guard var task = self.entries.first(where: { $0.id == id })?.task else { throw .notFound(id) }
                draft.apply(to: &task)
                try await self.scheduler.update(task)
                saved = id
            } else {
                var task = ScheduledTask(name: "", instructions: "")
                draft.apply(to: &task)
                saved = try await self.scheduler.create(task).id
            }
        }
        guard let saved else { return }
        editor = nil
        selectedID = saved
        await reloadSelection()
    }

    /// What the form still needs before it can be saved, or `nil` when it can.
    func hint(for draft: TaskDraft) -> String? {
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a name." }
        if draft.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter the instructions."
        }
        return draft.schedule.problem == nil ? nil : "Correct the schedule."
    }

    /// The form as the window draws it.
    public struct Form: Sendable {
        public var title: String
        public var submitTitle: String
        public var canSubmit: Bool
        /// Why it cannot be saved yet.
        public var hint: String?
        public var name: String
        public var instructions: String
        public var model: String
        public var models: [Option]
        public var modelNote: String?
        public var cadence: String
        public var cadences: [Option]
        /// The time, when the cadence takes one.
        public var time: String?
        /// The day, when the cadence is weekly.
        public var day: String?
        public var days: [Option]
        /// The minute of the hour, when the cadence is hourly.
        public var minute: Int?
        /// The minutes between runs, when the cadence is every so many minutes.
        public var interval: Int?
        /// The five fields, when the cadence is custom.
        public var cron: String?
        public var scheduleNote: String
        /// Why the schedule cannot be used, in place of the note.
        public var scheduleProblem: String?
        public var mode: String
        public var modes: [Option]
        /// The folder an agent works in, as shown: a path, or that it is the task's own.
        /// `nil` for a plain chat, which has none.
        public var folder: String?
        /// Whether the folder is one the user chose, which can be taken back.
        public var canClearFolder: Bool
        public var folderNote: String
    }

    public var form: Form? {
        guard let draft = editor else { return nil }
        let hint = hint(for: draft)
        let schedule = draft.schedule
        return Form(
            title: draft.editing == nil ? Self.newTitle : Self.editTitle,
            submitTitle: draft.editing == nil ? "Create" : "Save",
            canSubmit: hint == nil,
            hint: hint,
            name: draft.name,
            instructions: draft.instructions,
            model: selectedModelOption(of: draft),
            models: modelOptions(for: draft),
            modelNote: modelNote(for: draft),
            cadence: schedule.cadence.rawValue,
            cadences: TaskSchedule.Cadence.allCases.map { Option(id: $0.rawValue, label: Self.label(for: $0)) },
            time: schedule.cadence.takesTime ? schedule.time : nil,
            day: schedule.cadence == .weekly ? String(schedule.weekday) : nil,
            days: dayOptions,
            minute: schedule.cadence == .hourly ? schedule.minute : nil,
            interval: schedule.cadence == .minutes ? schedule.interval : nil,
            cron: schedule.cadence == .custom ? schedule.cron : nil,
            scheduleNote: scheduleNote(for: schedule),
            scheduleProblem: schedule.problem,
            mode: draft.mode.rawValue,
            modes: ScheduledTask.Mode.allCases.map { Option(id: $0.rawValue, label: $0.rawValue.capitalized) },
            folder: draft.mode == .agent ? draft.folder.map(abbreviated) ?? Self.ownFolderWords : nil,
            canClearFolder: draft.mode == .agent && draft.folder != nil,
            folderNote: draft.mode == .chat
                ? Self.chatNote : draft.folder == nil ? Self.ownFolderNote : Self.folderNote
        )
    }

    /// The five fields a custom schedule starts from, and the field's example.
    public static let cronPlaceholder = "*/15 * * * *"
    static let chatNote = "A plain chat: the model answers, and has no tools."
    static let asksFirst =
        "File changes and commands ask unless the folder is set to always allow. MCP tools have separate grants. Answer any prompt in the run’s chat."
    static let ownFolderNote =
        "The task runs as an agent, with its tools, servers and skills, in a folder of its own. " + asksFirst
    static let folderNote =
        "The task runs as an agent, with its tools, servers and skills, in this folder. " + asksFirst

    /// A cadence's name in the form's menu.
    static func label(for cadence: TaskSchedule.Cadence) -> String {
        switch cadence {
        case .minutes: "Every few minutes"
        default: cadence.rawValue.capitalized
        }
    }
    static let missingModel = "missing"

    /// The days of the week, from the one the calendar starts its week with.
    private var dayOptions: [Option] {
        (0..<7).map { offset in
            let weekday = (calendar.firstWeekday - 1 + offset) % 7 + 1
            return Option(id: String(weekday), label: Self.dayName(weekday, calendar: calendar, locale: locale))
        }
    }

    /// The form's models: the default first, then the installed ones, and the task's own
    /// when it is not installed any more.
    private func modelOptions(for draft: TaskDraft) -> [Option] {
        var options = [Option(id: TaskDraft.defaultModel, label: modelLabel(repository: nil, folder: nil))]
        options += picker.availableModels.filter { !$0.isImageModel && !$0.isVideoModel }.map {
            Option(id: $0.ref.settingsKey, label: environment.preferences.modelName($0.ref, compact: true))
        }
        if selectedModelOption(of: draft) == Self.missingModel {
            options.append(
                Option(id: Self.missingModel, label: modelLabel(repository: draft.model, folder: draft.modelFolder))
            )
        }
        return options
    }

    private func selectedModelOption(of draft: TaskDraft) -> String {
        guard let repository = draft.model else { return TaskDraft.defaultModel }
        return installedModel(repository: repository, folder: draft.modelFolder)?.ref.settingsKey ?? Self.missingModel
    }

    /// What to say under the form's model: that an agent's model must be able to use tools.
    private func modelNote(for draft: TaskDraft) -> String? {
        guard draft.mode == .agent else { return nil }
        let model =
            draft.model.flatMap { installedModel(repository: $0, folder: draft.modelFolder) }
            ?? (draft.model == nil ? picker.availableModel(matching: environment.preferences.lastModel) : nil)
        guard let model, !model.supportsTools else { return nil }
        return InferenceError.toolsNotSupported.userMessage
    }

    private func scheduleNote(for schedule: TaskSchedule) -> String {
        let words = Self.words(for: schedule, calendar: calendar, locale: locale)
        let lowercased = words.prefix(1).lowercased() + words.dropFirst()
        switch schedule.cadence {
        case .manual: return "Runs only when you click Run now."
        case .minutes:
            // Counted from midnight: said when the runs do not fall on the same minutes every hour.
            let counted = 60 % max(schedule.interval, 1) == 0 ? "" : ", counted from midnight"
            return "Runs \(lowercased)\(counted), while LocalAgent is open."
        case .hourly:
            let minute = schedule.minute == 0 ? "on the hour" : "at " + String(format: ":%02d", schedule.minute)
            return "Runs every hour, \(minute), while LocalAgent is open."
        case .daily, .weekdays, .weekly:
            return "Runs \(lowercased), while LocalAgent is open."
        case .custom:
            let next = schedule.next(after: now(), calendar: calendar).map { " Next: \(time($0))." }
            return Self.cronFields + (next ?? "")
        }
    }

    static let cronFields =
        "Five fields: minute, hour, day of the month, month, day of the week. Runs while LocalAgent is open."

    // MARK: - The screenshot organizer's offer

    public static let organizerOfferTitle = "Add the screenshot organizer"

    /// What the window offers the screenshot organizer under, until it has been added, in
    /// a copy of the app that has it. It is added as it is: off, with its usual folders.
    public var organizerOffer: String? {
        task != nil && !isOrganizerAdded ? Self.organizerOfferTitle : nil
    }
}

/// A scheduled task as the form holds it while it is being made or edited.
public struct TaskDraft: Equatable, Sendable {
    /// The id of the form's "Default" model.
    static let defaultModel = "default"

    /// The task the form was opened on. `nil` for a new one.
    var editing: String?
    var name = ""
    var instructions = ""
    /// The model's repository and the folder it is in. `nil` for the default.
    var model: String?
    var modelFolder: String?
    var schedule = TaskSchedule()
    /// An agent, unless the user chooses a plain chat.
    var mode = ScheduledTask.Mode.agent
    /// The folder the user chose for the agent. `nil` for the task's own.
    var folder: String?

    init() {}

    /// The form for a task that is already there.
    init(_ task: ScheduledTask) {
        editing = task.id
        name = task.name
        instructions = task.instructions
        model = task.model
        modelFolder = task.modelFolder
        schedule = task.schedule
        mode = task.mode
        folder = task.folder
    }

    /// Puts what the form holds into a task.
    func apply(to task: inout ScheduledTask) {
        task.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        task.instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        task.model = model
        task.modelFolder = modelFolder
        task.schedule = schedule
        task.mode = mode
        task.folder = mode == .agent ? folder : nil
    }
}
