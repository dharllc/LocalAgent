import AppCore
import Foundation
import ModelCatalog
import ScreenshotOrganizer

// Organize Screenshots in the Tasks window (docs/spec/screenshot-organizer.md). The window
// does not run it: a launch agent starts the command-line tool inside the app's bundle,
// whether or not the app is open, and Run now starts the same tool. The window changes the
// task's settings, which the tool reads, and shows the runs the tool saved. Both go through
// `ScreenshotOrganizerTask`, so the window and the terminal see the same task.
extension TasksViewModel {
    /// How long a run may be without an end before it is taken for one that was cut short.
    static let longestRun: TimeInterval = 30 * 60

    public static let title = "Organize Screenshots"
    public static let summary =
        "Shows each new screenshot to a local vision model, gives it a descriptive name and files it in a folder "
        + "for its category. Everything runs on this Mac, and nothing is sent anywhere."
    public static let noRuns = "A run is listed here each time screenshots are organized."
    static let organizerDeleteMessage =
        "Organize Screenshots will be turned off, and its settings and the list of its runs deleted. The "
        + "screenshots it filed stay where they are."

    // MARK: - Reading the task

    /// What the task's files and launchd say now.
    private struct Reading: Sendable {
        var isAdded: Bool
        var settings: OrganizerSettings?
        var problem: String?
        var runs: [TaskRun] = []
        var agent = LaunchAgent.Status.notInstalled
    }

    /// Reads the organizer's settings, runs and launch agent again. It is in the list once
    /// its settings have been saved, in the window or in the terminal.
    func reloadOrganizer() async {
        guard let task else { return }
        let reading = await Self.offMain {
            var reading = Reading(isAdded: task.fileSystem.status(task.paths.settingsFile) != nil)
            guard reading.isAdded else { return reading }
            reading.runs = task.runs.runs(limit: Self.shownRuns)
            reading.agent = task.launchAgent.status()
            do throws(OrganizeFailure) {
                reading.settings = try task.settings()
            } catch {
                reading.problem = error.message
            }
            return reading
        }
        isOrganizerAdded = reading.isAdded
        runs = reading.runs
        agent = reading.agent
        expandedRuns.formIntersection(runs.map(\.id))
        if let read = reading.settings {
            settings = read
        } else if reading.isAdded {
            problem = reading.problem
        } else {
            settings = OrganizerSettings()
            isShowingOrganizerSettings = false
        }
    }

    /// File and process work is done away from the main actor.
    static func offMain<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await Task.detached(operation: work).value
    }

    // MARK: - Adding and removing

    /// Adds the organizer to the list: saves its usual settings, off, and shows it.
    func addOrganizer() async {
        guard let task else { return }
        await attempt(task) { () throws(OrganizeFailure) in try task.save(OrganizerSettings()) }
        selectedID = ScreenshotOrganizerTask.identifier
        await reload()
    }

    /// Turns the organizer off and removes its settings, what it remembers and its runs.
    func removeOrganizer() async {
        guard let task else { return }
        await attempt(task) { () throws(OrganizeFailure) in try task.removeEverything() }
    }

    // MARK: - On and off

    /// Turns the task on, so that it runs by itself from now, or off.
    ///
    /// Turning it on needs a model: the one chosen, or the only one installed that takes
    /// images. It is written down with the folder it was found in, since the launch agent
    /// starts without the app and must find it there.
    func setEnabled(_ enabled: Bool) async {
        guard let task else { return }
        guard enabled else {
            await attempt(task) { () throws(OrganizeFailure) in try task.disable() }
            return
        }
        var wanted = settings
        guard let model = usableModel else {
            problem = noModelProblem
            return
        }
        wanted.model = model.ref.repoID
        wanted.modelFolder = model.ref.sourceFolder
        let enabling = wanted
        await attempt(task) { () throws(OrganizeFailure) in _ = try task.enable(enabling) }
    }

    /// Does one thing to the task away from the main actor, then reads the task again. A
    /// failure is shown; a success clears the one shown before.
    private func attempt(
        _ task: ScreenshotOrganizerTask,
        _ work: @escaping @Sendable () throws(OrganizeFailure) -> Void
    ) async {
        let failure = await Self.offMain { () -> String? in
            do throws(OrganizeFailure) {
                try work()
                return nil
            } catch {
                return error.message
            }
        }
        await reloadOrganizer()
        if settingsAreReadable(of: task) { problem = failure }
    }

    /// False while the settings file cannot be read, which `reloadOrganizer` says and
    /// nothing else should hide.
    private func settingsAreReadable(of task: ScreenshotOrganizerTask) -> Bool {
        task.fileSystem.status(task.paths.settingsFile) == nil || (try? task.settings()) != nil
    }

    // MARK: - Settings

    /// Changes the settings and saves them.
    private func change(_ edit: (inout OrganizerSettings) -> Void) async {
        guard let task else { return }
        var edited = settings
        edit(&edited)
        guard edited != settings else { return }
        let (current, wanted) = (settings, edited)
        await attempt(task) { () throws(OrganizeFailure) in try task.apply(wanted, over: current) }
    }

    /// A folder the user chose in the system's panel, written with the home folder as `~`.
    public func setWatchedFolder(_ folder: URL) async {
        guard let path = task?.paths.abbreviated(folder.standardizedFileURL.path) else { return }
        await change { $0.watchedFolder = path }
    }

    public func setDestinationFolder(_ folder: URL) async {
        guard let path = task?.paths.abbreviated(folder.standardizedFileURL.path) else { return }
        await change { $0.destinationFolder = path }
    }

    /// Chooses the model, by its option's id. An id that is not offered changes nothing.
    public func setModel(_ id: String) async {
        guard let model = imageModels.first(where: { $0.ref.settingsKey == id }) else { return }
        await change {
            $0.model = model.ref.repoID
            $0.modelFolder = model.ref.sourceFolder
        }
    }

    /// Chooses when the task runs, by its option's id.
    public func setTrigger(_ id: String) async {
        guard let option = triggerOptions.first(where: { $0.id == id }) else { return }
        await change { $0.everyMinutes = option.minutes }
    }

    public func setMinimumConfidence(_ value: Double) async {
        let clamped = min(max(value, 0), 1)
        await change { $0.minimumConfidence = (clamped * 100).rounded() / 100 }
    }

    public func setUncertain(_ uncertain: OrganizerSettings.Uncertain) async {
        await change { $0.uncertain = uncertain }
    }

    public func setAcceptsAnyImageName(_ accepts: Bool) async {
        await change { $0.acceptsAnyImageName = accepts }
    }

    public func setInstructions(_ text: String) async {
        await change { $0.instructions = text }
    }

    // MARK: - Runs

    /// Starts a run now, with the tool the launch agent starts, and waits for it. The run
    /// it saves is shown as the task's folder changes.
    ///
    /// - Parameter scope: What is new since the last run, or every screenshot already in
    ///   the watched folder.
    ///
    /// With no model to use, the run is refused here, in the window's words, and the tool
    /// is not started to say the same in the terminal's. Before the installed models are
    /// known the tool is left to find one.
    public func runNow(_ scope: ScreenshotOrganizer.Scope) async {
        guard let task, isOrganizerAdded, activeRun == nil else { return }
        guard !hasLoadedModels || usableModel != nil else {
            problem = noModelProblem
            return
        }
        activeRun = scope
        let arguments = task.arguments(for: scope)
        let result = await Self.offMain { task.commands.run(task.executable, arguments) }
        activeRun = nil
        await reloadOrganizer()
        // A screenshot that failed, or a run that could not start, is in the runs. Only a
        // tool that did not run at all is said here.
        switch result.status {
        case 0, 1: break
        default: problem = "The run could not be started. Install the app again with make run, then try again."
        }
    }

    public func toggleRun(_ id: UUID) {
        guard runs.contains(where: { $0.id == id }) else { return }
        if expandedRuns.remove(id) == nil { expandedRuns.insert(id) }
    }

    /// Removes every saved run. The screenshots they filed stay where they are.
    func clearOrganizerRuns() async {
        guard let task else { return }
        await Self.offMain { task.runs.clear() }
    }

    /// Shows a filed screenshot in the Finder.
    public func reveal(run id: UUID, item index: Int) {
        guard let run = runs.first(where: { $0.id == id }), run.items.indices.contains(index),
            let destination = run.items[index].destination, run.items[index].outcome != .planned
        else { return }
        revealer.reveal(URL(fileURLWithPath: destination))
    }

    /// Shows the destination folder in the Finder.
    public func revealDestination() {
        guard let task else { return }
        revealer.reveal(URL(fileURLWithPath: task.paths.expanded(settings.destinationFolder), isDirectory: true))
    }

    // MARK: - What the window shows

    /// The installed models that can be shown a screenshot.
    public var imageModels: [ModelDescriptor] { ModelSelection.eligible(picker.models) }

    /// Whether the catalog has answered. Until it has, no model is said to be missing.
    public var hasLoadedModels: Bool { picker.hasLoaded }

    /// The model a run would use: the one chosen, or the only one installed that takes
    /// images.
    private var usableModel: ModelDescriptor? {
        chosenModel ?? (settings.model == nil && imageModels.count == 1 ? imageModels[0] : nil)
    }

    /// Why there is no model to use.
    private var noModelProblem: String {
        modelNote ?? "Choose a model for the task first."
    }

    /// The model the settings name, when it is installed: in the folder they name, or
    /// else anywhere.
    var chosenModel: ModelDescriptor? {
        guard let repository = settings.model else { return nil }
        let named = imageModels.filter { $0.ref.repoID == repository }
        return named.first { $0.ref.sourceFolder == settings.modelFolder } ?? named.first
    }

    /// The installed models that take images. The folder is added to a name two share.
    public var modelOptions: [Option] {
        let repeated = Dictionary(grouping: imageModels, by: \.ref.repoID).filter { $0.value.count > 1 }.keys
        return imageModels.map { model in
            let folder = abbreviated(model.ref.sourceFolder)
            let label = repeated.contains(model.ref.repoID) ? "\(model.ref.repoID) (\(folder))" : model.ref.repoID
            return Option(id: model.ref.settingsKey, label: label)
        }
    }

    public var selectedModel: String? { chosenModel?.ref.settingsKey }

    /// What to say under the model's menu, when there is something to say.
    public var modelNote: String? {
        guard hasLoadedModels else { return nil }
        if imageModels.isEmpty {
            return "No installed model takes images. docs/adding-a-model.md says how to add one."
        }
        if let repository = settings.model, chosenModel == nil {
            return "\(repository) is not installed any more. Choose another model."
        }
        if settings.model == nil, imageModels.count > 1 { return "Choose the model that looks at each screenshot." }
        return nil
    }

    public struct TriggerOption: Hashable, Sendable, Identifiable {
        public var id: String
        public var label: String
        /// `nil` runs as each screenshot is saved.
        var minutes: Int?
    }

    static let onSave = "save"

    /// When the task can run: as each screenshot is saved, or every so often. An interval
    /// that was set in the terminal and is not one of the offered ones is listed too.
    public var triggerOptions: [TriggerOption] {
        var minutes = OrganizerSettings.offeredIntervals
        if let saved = settings.everyMinutes, !minutes.contains(saved) { minutes = (minutes + [saved]).sorted() }
        return [TriggerOption(id: Self.onSave, label: "As each screenshot is saved", minutes: nil)]
            + minutes.map { TriggerOption(id: String($0), label: Self.interval($0), minutes: $0) }
    }

    public var selectedTrigger: String { settings.everyMinutes.map(String.init) ?? Self.onSave }

    static func interval(_ minutes: Int) -> String {
        switch minutes {
        case 60: "Every hour"
        case 1440: "Every day"
        case let hours where hours % 60 == 0: "Every \(hours / 60) hours"
        case 1: "Every minute"
        default: "Every \(minutes) minutes"
        }
    }

    public var uncertainOptions: [Option] {
        [
            Option(
                id: OrganizerSettings.Uncertain.review.rawValue,
                label: "Move to \u{201C}\(Destination.needsReview)\u{201D}"
            ),
            Option(id: OrganizerSettings.Uncertain.leave.rawValue, label: "Leave where it is"),
        ]
    }

    public var confidenceLabel: String { Self.percent(settings.minimumConfidence) }

    static func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    /// When the organizer runs, in a few words.
    private var organizerSchedule: String {
        settings.everyMinutes.map(Self.interval) ?? "As each screenshot is saved"
    }

    /// Whether the task runs by itself, and whether launchd agrees.
    public var status: (tone: Tone, text: String) {
        guard settings.enabled else { return (.off, "Off") }
        let folder = settings.watchedFolder
        switch agent {
        case .loaded:
            return (
                .ok,
                "On: organizes \(folder) \(organizerSchedule.prefix(1).lowercased() + organizerSchedule.dropFirst())"
            )
        case .notLoaded, .notInstalled:
            return (.warning, "On, but not running. Turn it off and on again to start it.")
        }
    }

    /// The organizer in the list of tasks.
    var organizerRow: TaskRow {
        let status = status
        let state =
            activeRun != nil
            ? "Running" : status.tone == .off ? "Off" : status.tone == .ok ? "Active" : "On, but not running"
        return TaskRow(
            id: ScreenshotOrganizerTask.identifier,
            name: Self.title,
            schedule: organizerSchedule,
            tone: activeRun != nil ? .running : status.tone,
            status: state
        )
    }

    /// The organizer's page.
    var organizerDetail: Detail {
        Detail(
            id: ScreenshotOrganizerTask.identifier,
            isOrganizer: true,
            name: Self.title,
            summary: Self.summary,
            isActive: settings.enabled,
            canToggle: true,
            status: status,
            facts: [
                Option(id: "Schedule", label: organizerSchedule),
                Option(id: "Watches", label: settings.watchedFolder),
                Option(id: "Files into", label: settings.destinationFolder),
                Option(
                    id: "Model",
                    label: chosenModel.map { environment.preferences.modelName($0.ref, compact: true) }
                        ?? settings.model ?? "None chosen"
                ),
            ],
            instructions: nil,
            isRunning: activeRun != nil,
            canRun: activeRun == nil,
            canEdit: true,
            deleteMessage: Self.organizerDeleteMessage,
            noRuns: Self.noRuns,
            runs: runRows
        )
    }

    public var runRows: [RunRow] {
        runs.map { run in
            RunRow(
                id: run.id,
                title: title(of: run),
                detail: detail(of: run),
                tone: tone(of: run),
                isExpanded: expandedRuns.contains(run.id),
                items: run.items.map(row)
            )
        }
    }

    private func isCutShort(_ run: TaskRun) -> Bool {
        run.endedAt == nil && now().timeIntervalSince(run.startedAt) > Self.longestRun
    }

    private func title(of run: TaskRun) -> String {
        if let problem = run.problem { return problem }
        if run.items.count == 1 { return row(run.items[0]).result }
        if run.items.isEmpty { return run.endedAt == nil && !isCutShort(run) ? "Starting…" : "Nothing was organized" }
        let labels: [(TaskRun.Item.Outcome, String)] = [
            (.organized, "organized"), (.review, "to review"), (.left, "left where it was"),
            (.planned, "would be moved"), (.failed, "failed"),
        ]
        let counts = labels.compactMap { outcome, label in
            let count = run.count(outcome)
            return count > 0 ? "\(count) \(label)" : nil
        }
        return "\(run.items.count) screenshots: " + counts.joined(separator: ", ")
    }

    private func detail(of run: TaskRun) -> String {
        var parts = [time(run.startedAt), Self.name(of: run.trigger)]
        if let model = run.model { parts.append(ModelRef(sourceFolder: "", repoID: model, revision: "").shortName) }
        if run.repeats > 1 { parts.append("\(run.repeats) times in a row") }
        if run.endedAt == nil { parts.append(isCutShort(run) ? "cut short" : "under way") }
        return parts.joined(separator: StatsFormatter.separator)
    }

    private func tone(of run: TaskRun) -> Tone {
        if run.problem != nil || run.count(.failed) > 0 { return .error }
        if run.endedAt == nil { return isCutShort(run) ? .warning : .running }
        return run.count(.review) + run.count(.left) > 0 ? .warning : .ok
    }

    static func name(of trigger: TaskRun.Trigger) -> String {
        switch trigger {
        case .manual: "From the terminal"
        case .watch: "On save"
        case .schedule: "On schedule"
        case .app: "From the app"
        }
    }

    private func row(_ item: TaskRun.Item) -> ItemRow {
        let destination = item.destination.map(abbreviated)
        // The category folder and the file's name there: the end of where it went.
        let filed = item.destination.map { path in
            URL(fileURLWithPath: path).pathComponents.suffix(2).joined(separator: " / ")
        }
        let (tone, result): (Tone, String?) =
            switch item.outcome {
            case .organized: (.ok, filed)
            case .review: (.warning, filed)
            case .planned: (.ok, filed.map { "Would be \($0)" })
            case .left: (.warning, "Left where it is: the model was not sure")
            case .failed: (.error, item.message)
            }
        let details: [(String, String?)] = [
            ("Category", item.category),
            ("Name", item.name),
            ("Confidence", item.confidence.map(Self.percent)),
            ("Reason", item.reason),
            (item.outcome == .planned ? "Would move to" : "Moved to", destination),
            ("Note", item.outcome == .failed ? nil : item.message),
            ("Took", item.seconds.map { String(format: "%.1f s", $0) }),
        ]
        return ItemRow(
            source: item.source,
            tone: tone,
            result: result ?? item.source,
            details: details.compactMap { label, value in
                value.flatMap { $0.isEmpty ? nil : Option(id: label, label: $0) }
            },
            canReveal: item.destination != nil && item.outcome != .planned
        )
    }
}

extension ScreenshotOrganizerTask {
    /// The tool's arguments for a run the app starts. It is told where the task's files
    /// are when that is not where it would look by itself, as the launch agent's is.
    func arguments(for scope: ScreenshotOrganizer.Scope) -> [String] {
        [Self.command, scope == .new ? "--new" : "--existing", "--started-by", TaskRun.Trigger.app.rawValue]
            + whereabouts
    }

    /// Saves settings the window changed, once they have been checked.
    ///
    /// While the task runs by itself, a watched folder that was just chosen starts counting
    /// screenshots as new from now, so what is in it already is left alone; and the launch
    /// agent is installed again, which starts it again, when what it runs has changed (as
    /// each screenshot is saved, or how often) or the folder it watches has. Everything
    /// else the tool reads from the saved settings at its next run, the watcher too.
    func apply(_ edited: OrganizerSettings, over current: OrganizerSettings) throws(OrganizeFailure) {
        let wanted = try configuration(for: edited)
        try save(edited)
        guard edited.enabled else { return }
        let moved = wanted.watchedFolder != paths.expanded(current.watchedFolder)
        if moved { try organizer(for: edited).markWatched(reset: true) }
        if moved || job(for: edited) != job(for: current) { try launchAgent.install(job(for: edited)) }
    }
}
