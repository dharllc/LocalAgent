import AppCore
import Foundation
import ScreenshotOrganizer
import Synchronization

/// `localagent organize-screenshot`. See docs/spec/command-line.md, "organize-screenshot".
struct OrganizeCommand: Sendable {
    var environment: CommandLineEnvironment

    private static let help = "\(CommandLineTool.name) \(ScreenshotOrganizerTask.command) --help"
    /// How many runs `--runs` shows.
    static let shownRuns = 10

    func run(_ raw: [String]) async -> Int32 {
        let request: OrganizeRequest
        do {
            let arguments = try Arguments(raw, options: OrganizeRequest.options)
            if arguments.has("help") {
                environment.write(HelpText.organizeScreenshot)
                return ExitStatus.done
            }
            request = try OrganizeRequest(arguments)
        } catch {
            environment.writeError("\(error.message) See \(Self.help).")
            return ExitStatus.usage
        }
        // The home folder is the user's, unless the app that started the tool has one of
        // its own and said so: a test's. Everything that is written with `~` follows it.
        let users = OrganizerPaths(home: environment.home)
        let home = request.home.map { users.expanded($0, relativeTo: environment.workingDirectory) } ?? environment.home
        let usual = OrganizerPaths(home: home)
        let paths = OrganizerPaths(
            home: home,
            dataFolder: request.dataFolder.map { usual.expanded($0, relativeTo: environment.workingDirectory) }
        )
        let task = ScreenshotOrganizerTask(
            paths: paths,
            executable: environment.executable,
            fileSystem: environment.fileSystem,
            clock: environment.clock,
            commands: environment.commands,
            userID: environment.userID,
            userHome: environment.home
        )
        let report = Report(paths: paths, timeZone: environment.timeZone)
        do {
            return try await run(request, task: task, report: report)
        } catch {
            environment.writeError(error.message)
            // A run that could not start is shown in the app with the others. A dry run,
            // and a question about the task, are not runs.
            if request.isRun, !request.dryRun { task.recordProblem(error.message, trigger: request.startedBy) }
            return ExitStatus.failed
        }
    }

    private func run(
        _ request: OrganizeRequest,
        task: ScreenshotOrganizerTask,
        report: Report
    ) async throws(OrganizeFailure) -> Int32 {
        let saved = try task.settings()
        let settings = request.settings(over: saved, paths: task.paths, workingDirectory: environment.workingDirectory)
        switch request.action {
        case .status:
            status(of: task, settings: saved, report: report)
            return ExitStatus.done
        case .runs:
            let runs = task.runs.runs(limit: Self.shownRuns)
            if runs.isEmpty { environment.write("No runs yet.") }
            runs.flatMap(report.lines(for:)).forEach(environment.write)
            return ExitStatus.done
        case .disable:
            try task.disable()
            environment.write("The screenshot organizer no longer runs by itself. Its settings and runs are kept.")
            return ExitStatus.done
        case .enable:
            // The model is chosen now and written down with the folder it is in, so the
            // launch agent, which starts without the terminal's environment, finds it.
            var settings = settings
            let model = try ModelSelection.choose(settings.model, from: await environment.models(settings.modelFolder))
            settings.model = model.ref.repoID
            settings.modelFolder = model.ref.sourceFolder
            settings = try task.enable(settings)
            environment.write("The screenshot organizer now runs by itself.")
            status(of: task, settings: settings, report: report)
            return ExitStatus.done
        case .watch:
            // The watcher goes on for days, and the settings may be changed under it, in
            // the app or by `--enable`. Before each run it looks whether the saved ones are
            // still those it began with, and when they are not it begins again with them
            // as they are now, under what was given in the terminal.
            var (saved, settings) = (saved, settings)
            while true {
                let session = try session(for: settings, task: task, report: report, timed: true)
                await announce(session, settings: settings, paths: task.paths)
                let known = saved
                let changed = Mutex<OrganizerSettings?>(nil)
                await session.watch(with: environment.folderWatcher()) {
                    // Settings that cannot be read just now are no reason to stop: the
                    // watcher goes on with the ones it has.
                    guard let now = try? task.settings(), now != known else { return true }
                    changed.withLock { $0 = now }
                    return false
                }
                guard let now = changed.withLock({ $0 }) else { break }
                environment.write("The settings were changed.")
                saved = now
                settings = request.settings(
                    over: now,
                    paths: task.paths,
                    workingDirectory: environment.workingDirectory
                )
            }
            environment.write("Stopped watching.")
            return ExitStatus.done
        case .files(let files):
            let session = try session(for: settings, task: task, report: report, timed: false)
            let paths = files.map { task.paths.expanded($0, relativeTo: environment.workingDirectory) }
            let run = await session.organize(files: paths, trigger: request.startedBy, dryRun: request.dryRun)
            return finish(run, request, report: report)
        case .new, .existing:
            let session = try session(for: settings, task: task, report: report, timed: false)
            let scope: ScreenshotOrganizer.Scope = request.action == .new ? .new : .existing
            guard let run = await session.pass(scope, trigger: request.startedBy, dryRun: request.dryRun) else {
                let folder = task.paths.abbreviated(session.organizer.configuration.watchedFolder)
                environment.write(
                    scope == .new
                        ? "No new screenshots in \(folder). --existing takes the ones that were already there."
                        : "No screenshots to organize in \(folder)."
                )
                return ExitStatus.done
            }
            return finish(run, request, report: report)
        }
    }

    /// What the watcher says when it starts: what it watches, where it files, and the
    /// model it will use.
    private func announce(_ session: OrganizerSession, settings: OrganizerSettings, paths: OrganizerPaths) async {
        let configuration = session.organizer.configuration
        environment.write(
            "Watching \(paths.abbreviated(configuration.watchedFolder)) for new screenshots, "
                + "and filing them in \(paths.abbreviated(configuration.destinationFolder)). "
                + "Stop with Control-C."
        )
        // Said at the start, so a watcher with no model to use does not wait for the
        // first screenshot to say so. It goes on watching: a model may be installed.
        do {
            let model = try ModelSelection.choose(settings.model, from: await environment.models(settings.modelFolder))
            environment.write("Model: \(model.ref.repoID). It runs on this Mac; nothing is sent anywhere.")
        } catch {
            environment.writeError(error.message)
        }
    }

    /// Says how a run ended, and gives the status for it.
    private func finish(_ run: TaskRun, _ request: OrganizeRequest, report: Report) -> Int32 {
        // What went wrong with the whole run was said when it happened.
        guard run.problem == nil else { return ExitStatus.failed }
        environment.write(report.summary(of: run) + (request.dryRun ? " A dry run: nothing was moved." : ""))
        return run.count(.failed) == 0 ? ExitStatus.done : ExitStatus.failed
    }

    /// A session that says what it is doing as it goes: each screenshot's name when it is
    /// taken up, and what became of it when that is known.
    ///
    /// - Parameter timed: Whether a screenshot's name is written with the time of day, as
    ///   the watcher's are.
    private func session(
        for settings: OrganizerSettings,
        task: ScreenshotOrganizerTask,
        report: Report,
        timed: Bool
    ) throws(OrganizeFailure) -> OrganizerSession {
        let environment = environment
        return try task.session(
            for: settings,
            inference: environment.inference,
            models: { await environment.models(settings.modelFolder) },
            report: { event in
                switch event {
                case .watching:
                    break
                case .detected(let name):
                    environment.write(timed ? "\(report.clockTime(environment.clock.now()))  \(name)" : name)
                case .finished(let item):
                    report.details(of: item, indent: timed ? 10 : 2).forEach(environment.write)
                case .problem(let message):
                    environment.writeError(message)
                }
            }
        )
    }

    private func status(of task: ScreenshotOrganizerTask, settings: OrganizerSettings, report: Report) {
        var lines = report.lines(enabled: settings.enabled, agent: task.launchAgent.status())
        lines += report.lines(for: settings)
        lines.append(report.line(handled: task.handled()))
        lines.append(report.line(lastRun: task.runs.latest()))
        lines.forEach(environment.write)
    }
}

extension OrganizeRequest {
    /// Whether the request is for a run, which is saved, and not for a change to the task
    /// or a question about it.
    var isRun: Bool {
        switch action {
        case .files, .watch, .new, .existing: true
        case .enable, .disable, .status, .runs: false
        }
    }

    /// What started the run: what the launch agent or the app said, or else the watcher
    /// for `--watch` and a person for everything else.
    var startedBy: TaskRun.Trigger {
        trigger ?? (action == .watch ? .watch : .manual)
    }
}
