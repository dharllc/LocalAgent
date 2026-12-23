import AppCore
import Foundation
import Inference

/// The screenshot organizer as a task: its settings, its launch agent, its saved runs, and
/// the sessions that do the work. The app's Tasks window and the command-line tool both go
/// through this, so what one sets up the other sees. See
/// docs/spec/screenshot-organizer.md.
public struct ScreenshotOrganizerTask: Sendable {
    /// The task's name in its folder and in its runs.
    public static let identifier = "screenshot-organizer"
    /// The command the tool is given, and the flags the launch agent gives it.
    public static let command = "organize-screenshot"

    public var paths: OrganizerPaths
    /// The command-line tool inside the app's bundle: what the launch agent starts.
    public var executable: String
    public var fileSystem: FileSystem
    public var clock: OrganizerClock
    public var commands: CommandRunner
    public var userID: UInt32
    /// The home folder of the person at the Mac, which the tool takes `~` to be when it
    /// is not told otherwise. It differs from `paths.home` only in tests.
    public var userHome: String

    public init(
        paths: OrganizerPaths,
        executable: String,
        fileSystem: FileSystem = .system,
        clock: OrganizerClock = .system,
        commands: CommandRunner = .system,
        userID: UInt32 = getuid(),
        userHome: String = NSHomeDirectory()
    ) {
        self.paths = paths
        self.executable = executable
        self.fileSystem = fileSystem
        self.clock = clock
        self.commands = commands
        self.userID = userID
        self.userHome = userHome
    }

    public var runs: RunStore { RunStore(folder: paths.runsFolder, fileSystem: fileSystem) }
    public var state: StateStore { StateStore(file: paths.stateFile, fileSystem: fileSystem) }
    public var launchAgent: LaunchAgent {
        LaunchAgent(file: paths.launchAgentFile, userID: userID, fileSystem: fileSystem, commands: commands)
    }

    // MARK: - Settings

    /// The saved settings, or the defaults when none were saved.
    public func settings() throws(OrganizeFailure) -> OrganizerSettings {
        guard fileSystem.status(paths.settingsFile) != nil else { return OrganizerSettings() }
        guard let data = try? fileSystem.read(paths.settingsFile, Int.max - 1),
            let settings = try? JSONDecoder().decode(OrganizerSettings.self, from: data)
        else {
            throw .invalidSettings(
                "\(paths.settingsFile) cannot be read as the organizer's settings. Fix or delete it."
            )
        }
        return settings
    }

    public func save(_ settings: OrganizerSettings) throws(OrganizeFailure) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Encoding a value of these plain types cannot fail.
        let data = try! encoder.encode(settings)
        do {
            try fileSystem.createFolder(paths.taskFolder)
            try fileSystem.write(data, paths.settingsFile)
        } catch {
            throw .invalidSettings("The settings could not be saved to \(paths.settingsFile).")
        }
    }

    /// The settings checked, with their folders as absolute paths.
    ///
    /// - Parameter base: What a folder that is not absolute is taken from: the terminal's
    ///   current folder. Left out, the home folder.
    public func configuration(
        for settings: OrganizerSettings,
        relativeTo base: String? = nil
    ) throws(OrganizeFailure) -> ScreenshotOrganizer.Configuration {
        let watched = paths.expanded(settings.watchedFolder, relativeTo: base)
        let destination = paths.expanded(settings.destinationFolder, relativeTo: base)
        guard !watched.hasPrefix(destination + "/") else {
            throw .invalidSettings(
                "The watched folder cannot be inside the destination folder: "
                    + "a screenshot filed there would be organized again."
            )
        }
        guard (0...1).contains(settings.minimumConfidence) else {
            throw .invalidSettings("The confidence below which a screenshot is uncertain must be from 0 to 1.")
        }
        if let minutes = settings.everyMinutes, minutes < 1 {
            throw .invalidSettings("A schedule runs every whole number of minutes, 1 or more.")
        }
        return ScreenshotOrganizer.Configuration(
            watchedFolder: watched,
            destinationFolder: destination,
            minimumConfidence: settings.minimumConfidence,
            uncertain: settings.uncertain,
            acceptsAnyImageName: settings.acceptsAnyImageName
        )
    }

    // MARK: - Doing the work

    public func organizer(
        for settings: OrganizerSettings,
        relativeTo base: String? = nil
    ) throws(OrganizeFailure) -> ScreenshotOrganizer {
        ScreenshotOrganizer(
            configuration: try configuration(for: settings, relativeTo: base),
            state: state,
            fileSystem: fileSystem,
            clock: clock
        )
    }

    /// A session that organizes with these settings.
    ///
    /// - Parameters:
    ///   - inference: The app's inference service, over the MLX engine.
    ///   - models: The installed models, from the catalog. Asked only when a screenshot
    ///     is there to classify.
    public func session(
        for settings: OrganizerSettings,
        inference: any InferenceServing,
        models: @escaping @Sendable () async -> [ModelDescriptor],
        relativeTo base: String? = nil,
        report: @escaping @Sendable (OrganizerSession.Event) -> Void = { _ in }
    ) throws(OrganizeFailure) -> OrganizerSession {
        OrganizerSession(
            organizer: try organizer(for: settings, relativeTo: base),
            runs: runs,
            makeClassifier: { () async throws(OrganizeFailure) in
                let model = try ModelSelection.choose(settings.model, from: await models())
                let classifier = ModelClassifier(
                    inference: inference,
                    model: model,
                    instructions: settings.instructions
                )
                return (classifier, model.ref.repoID)
            },
            report: report
        )
    }

    // MARK: - The launch agent

    /// What tells the tool where this task's files are, when that is not where it would
    /// look by itself: the home folder when it is not the user's, which only a test's is,
    /// and the data folder when it is not the app's usual one. A tool the app starts must
    /// read `~` as the app does, or a test's run would be of the real Desktop.
    public var whereabouts: [String] {
        var arguments: [String] = []
        if paths.home != userHome { arguments += ["--home", paths.home] }
        if paths.dataFolder != OrganizerPaths(home: paths.home).dataFolder {
            arguments += ["--data-folder", paths.dataFolder]
        }
        return arguments
    }

    /// What the launch agent runs for these settings: the watcher, or a pass over what is
    /// new on a schedule.
    public func job(for settings: OrganizerSettings) -> LaunchAgent.Job {
        var arguments = [Self.command, settings.everyMinutes == nil ? "--watch" : "--new"]
        if settings.everyMinutes != nil { arguments += ["--started-by", TaskRun.Trigger.schedule.rawValue] }
        return LaunchAgent.Job(
            executable: executable,
            arguments: arguments + whereabouts,
            everyMinutes: settings.everyMinutes
        )
    }

    /// Saves the settings as enabled, starts counting screenshots as new from now, and
    /// installs the launch agent, which starts at once. When the agent cannot be loaded
    /// the settings are saved as not enabled.
    @discardableResult
    public func enable(_ settings: OrganizerSettings) throws(OrganizeFailure) -> OrganizerSettings {
        var settings = settings
        settings.enabled = true
        let organizer = try organizer(for: settings)
        let watched = organizer.configuration.watchedFolder
        guard fileSystem.status(watched)?.kind == .folder else {
            throw .invalidSettings("The watched folder, \(paths.abbreviated(watched)), is not a folder.")
        }
        try save(settings)
        do {
            try organizer.markWatched(reset: true)
            try launchAgent.install(job(for: settings))
        } catch {
            settings.enabled = false
            try? save(settings)
            throw error
        }
        return settings
    }

    /// Stops the launch agent and removes it. The settings are kept, as not enabled.
    public func disable() throws(OrganizeFailure) {
        try launchAgent.uninstall()
        var settings = try settings()
        settings.enabled = false
        try save(settings)
    }

    /// Stops the launch agent and removes everything the task keeps: its settings, its
    /// record of handled files and its runs. For "Delete everything".
    public func removeEverything() throws(OrganizeFailure) {
        try launchAgent.uninstall()
        try fileSystem.removeIfPresent(paths.taskFolder)
    }

    /// Records a run that could not start: the settings cannot be used. A session records
    /// its own; this is for when none could be made.
    @discardableResult
    public func recordProblem(_ problem: String, trigger: TaskRun.Trigger) -> TaskRun {
        runs.failed(TaskRun(task: Self.identifier, trigger: trigger, startedAt: clock.now()), problem, at: clock.now())
    }

    /// How many files were handled each way, from what is remembered.
    public func handled() -> [OrganizerState.FileRecord.Status: Int] {
        state.read().files.values.reduce(into: [:]) { $0[$1.status, default: 0] += 1 }
    }
}
