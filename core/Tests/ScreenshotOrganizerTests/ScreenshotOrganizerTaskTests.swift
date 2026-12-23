import Darwin
import Foundation
import Inference
import Testing

@testable import ScreenshotOrganizer

@Suite("The screenshot organizer as a task")
struct ScreenshotOrganizerTaskTests {
    let scratch = Scratch()
    let clock = ManualClock()
    let commands = CommandLog()

    static let tool = "/Applications/LocalAgent.app/Contents/MacOS/localagent-cli"
    static let service = "gui/501/com.dharllc.LocalAgent.screenshot-organizer"

    init() {
        scratch.folder("home/Desktop")
    }

    private var home: String { scratch.path + "/home" }
    private var paths: OrganizerPaths { OrganizerPaths(home: home) }

    private func task(_ files: FileSystem = .system, paths: OrganizerPaths? = nil) -> ScreenshotOrganizerTask {
        ScreenshotOrganizerTask(
            paths: paths ?? self.paths,
            executable: Self.tool,
            fileSystem: files,
            clock: clock.clock,
            commands: commands.runner,
            userID: 501,
            userHome: home
        )
    }

    /// What the organizer says went wrong in `work`, or `nil` when nothing did.
    private func failure(_ work: () throws -> Void) -> String? {
        do {
            try work()
            return nil
        } catch let failure as OrganizeFailure {
            return failure.message
        } catch {
            return "not the organizer's failure: \(error)"
        }
    }

    private func definition() throws -> [String: Any] {
        let data = try #require(FileManager.default.contents(atPath: paths.launchAgentFile))
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test("The task is known by one name in its folder, its runs and its command")
    func names() {
        #expect(ScreenshotOrganizerTask.identifier == "screenshot-organizer")
        #expect(ScreenshotOrganizerTask.command == "organize-screenshot")
        let task = task()
        #expect(task.runs.folder == paths.runsFolder)
        #expect(task.state.file == paths.stateFile)
        #expect(task.launchAgent.file == paths.launchAgentFile)
        #expect(task.launchAgent.userID == 501)
    }

    @Test("A task made with nothing but its paths uses the system's own files, clock and user")
    func systemDefaults() async throws {
        let task = ScreenshotOrganizerTask(paths: paths, executable: Self.tool)
        #expect(task.userID == getuid())
        #expect(task.userHome == NSHomeDirectory())
        #expect(abs(task.clock.now().timeIntervalSinceNow) < 5)
        try await task.clock.sleep(.zero)
        try task.save(OrganizerSettings(model: "org/vision"))
        #expect(try task.settings().model == "org/vision")
    }

    // MARK: - Settings

    @Test("Before anything is saved the settings are the defaults, and nothing is written to read them")
    func defaultSettings() throws {
        #expect(try task().settings() == OrganizerSettings())
        #expect(!scratch.exists("home/Library"))
    }

    @Test("Settings are saved in the task's folder and read back")
    func savesSettings() throws {
        let settings = OrganizerSettings(
            watchedFolder: "~/Pictures",
            model: "org/vision",
            minimumConfidence: 0.75,
            uncertain: .leave,
            everyMinutes: 60,
            instructions: "File receipts by shop."
        )
        try task().save(settings)

        #expect(try task().settings() == settings)
        let folder = "home/Library/Application Support/LocalAgent Electron/tasks/screenshot-organizer"
        #expect(scratch.names(folder) == ["settings.json"])
        // Written for a person to read and to change by hand.
        let text = String(decoding: try #require(scratch.data(folder + "/settings.json")), as: UTF8.self)
        #expect(text.contains("\"watchedFolder\" : \"~/Pictures\""))
        #expect(text.contains("\n"))
    }

    @Test("A settings file written by hand may leave out what it does not change")
    func handWrittenSettings() throws {
        try task().save(OrganizerSettings())
        scratch.file(
            "home/Library/Application Support/LocalAgent Electron/tasks/screenshot-organizer/settings.json",
            Data(#"{"destinationFolder": "~/Pictures/Sorted"}"#.utf8)
        )
        #expect(try task().settings() == OrganizerSettings(destinationFolder: "~/Pictures/Sorted"))
    }

    @Test("A settings file that cannot be read as one is an error that names it, not the defaults")
    func invalidSettingsFile() throws {
        let file = scratch.file(
            "home/Library/Application Support/LocalAgent Electron/tasks/screenshot-organizer/settings.json",
            Data("not json".utf8)
        )
        let message = "\(file) cannot be read as the organizer's settings. Fix or delete it."
        #expect(failure { _ = try task().settings() } == message)

        try Data("{}".utf8).write(to: URL(fileURLWithPath: file))
        chmod(file, 0)
        defer { chmod(file, 0o644) }
        #expect(failure { _ = try task().settings() } == message)
    }

    @Test("Settings that cannot be saved are an error")
    func cannotSave() {
        scratch.file("home/Library", Data())
        #expect(
            failure { try task().save(OrganizerSettings()) }
                == "The settings could not be saved to \(paths.settingsFile)."
        )
    }

    // MARK: - Checking the settings

    @Test("The folders are made absolute: from the home folder, or from the folder the tool was started in")
    func configuration() throws {
        var settings = OrganizerSettings(minimumConfidence: 0.75, uncertain: .leave, acceptsAnyImageName: true)
        let standard = try task().configuration(for: settings)
        #expect(standard.watchedFolder == home + "/Desktop")
        #expect(standard.destinationFolder == home + "/Desktop/Screenshots")
        #expect(standard.minimumConfidence == 0.75)
        #expect(standard.uncertain == .leave)
        #expect(standard.acceptsAnyImageName)

        settings.watchedFolder = "inbox"
        settings.destinationFolder = "../sorted"
        let relative = try task().configuration(for: settings, relativeTo: "/work/project")
        #expect(relative.watchedFolder == "/work/project/inbox")
        #expect(relative.destinationFolder == "/work/sorted")
        #expect(try task().configuration(for: settings).watchedFolder == home + "/inbox")
    }

    @Test("A watched folder inside the destination is refused: what is filed there would be organized again")
    func watchedInsideDestination() {
        let settings = OrganizerSettings(
            watchedFolder: "~/Desktop/Screenshots/Inbox",
            destinationFolder: "~/Desktop/Screenshots"
        )
        #expect(
            failure { _ = try task().configuration(for: settings) }
                == "The watched folder cannot be inside the destination folder: "
                + "a screenshot filed there would be organized again."
        )
        // The destination inside the watched folder is the default, and is fine.
        #expect(failure { _ = try task().configuration(for: OrganizerSettings()) } == nil)
        // A folder whose name only begins the same is another folder.
        let beside = OrganizerSettings(
            watchedFolder: "~/Desktop/Screenshots New",
            destinationFolder: "~/Desktop/Screenshots"
        )
        #expect(failure { _ = try task().configuration(for: beside) } == nil)
    }

    @Test("A confidence outside 0 to 1, and a schedule of less than a minute, are refused")
    func outOfRange() {
        for confidence in [-0.1, 1.5] {
            #expect(
                failure { _ = try task().configuration(for: OrganizerSettings(minimumConfidence: confidence)) }
                    == "The confidence below which a screenshot is uncertain must be from 0 to 1."
            )
        }
        for minutes in [0, -5] {
            #expect(
                failure { _ = try task().configuration(for: OrganizerSettings(everyMinutes: minutes)) }
                    == "A schedule runs every whole number of minutes, 1 or more."
            )
        }
        #expect(
            failure { _ = try task().configuration(for: OrganizerSettings(minimumConfidence: 1, everyMinutes: 1)) }
                == nil
        )
        #expect(failure { _ = try task().organizer(for: OrganizerSettings(minimumConfidence: 2)) } != nil)
    }

    // MARK: - Doing the work

    @Test("A session classifies with the chosen model, through the inference service, and saves the run")
    func session() async throws {
        let source = scratch.file("home/Desktop/Screenshot 2026-12-19 at 10.15.30.png")
        let (service, engine) = Models.service([.reply(Models.answer("Maps and Routes", "Portland Family Route"))])
        let events = EventLog()
        let settings = OrganizerSettings(model: "vision", instructions: "File maps by city.")
        let session = try task().session(
            for: settings,
            inference: service,
            models: { [Models.text(), Models.vision()] },
            report: events.report
        )

        let run = await session.organize(files: [source], trigger: .app, dryRun: false)

        #expect(run.model == "org/vision")
        #expect(run.items.map(\.outcome) == [.organized])
        #expect(run.items[0].destination == home + "/Desktop/Screenshots/Maps and Routes/Portland Family Route.png")
        #expect(FileManager.default.fileExists(atPath: try #require(run.items[0].destination)))
        #expect(events.outcomes == [.organized])
        #expect(task().runs.runs().map(\.id) == [run.id])
        #expect(task().handled() == [.organized: 1])

        let request = try #require(await engine.requests.first)
        #expect(request.messages[0].content.hasSuffix("File maps by city."))
        #expect(request.messages[1].attachments.count == 1)
        #expect(await engine.requestModels == [Models.vision().ref])
    }

    @Test("The models are asked for only when there is a screenshot to classify")
    func modelsAskedLate() async throws {
        let (service, _) = Models.service([])
        let session = try task().session(
            for: OrganizerSettings(),
            inference: service,
            models: {
                Issue.record("the models were asked for with nothing to classify")
                return []
            }
        )
        #expect(await session.pass(.new, trigger: .schedule, dryRun: false) == nil)
    }

    @Test("With no model that takes images the run says so, to whoever listens or to no one")
    func noModel() async throws {
        let source = scratch.file("home/Desktop/Screenshot 2026-12-19 at 10.15.30.png")
        let (service, _) = Models.service([])
        let session = try task().session(for: OrganizerSettings(), inference: service, models: { [Models.text()] })

        let run = await session.organize(files: [source], trigger: .watch, dryRun: false)

        #expect(run.problem == "No installed model takes images. docs/adding-a-model.md says how to add one.")
        #expect(FileManager.default.fileExists(atPath: source))
        #expect(task().handled().isEmpty)
    }

    @Test("Settings that cannot be used make no session")
    func noSessionForBadSettings() {
        let (service, _) = Models.service([])
        #expect(
            failure {
                _ = try task().session(for: OrganizerSettings(minimumConfidence: 7), inference: service, models: { [] })
            } != nil
        )
    }

    @Test("How many files were handled each way is counted from what is remembered")
    func handled() throws {
        #expect(task().handled().isEmpty)
        try task().state.update { state in
            let at = Date(timeIntervalSince1970: 0)
            state.files["1:1"] = OrganizerState.FileRecord(size: 1, modified: 1, status: .organized, at: at)
            state.files["1:2"] = OrganizerState.FileRecord(size: 1, modified: 1, status: .organized, at: at)
            state.files["1:3"] = OrganizerState.FileRecord(size: 1, modified: 1, status: .review, at: at)
            state.files["1:4"] = OrganizerState.FileRecord(size: 1, modified: 1, status: .failed, attempts: 1, at: at)
        }
        #expect(task().handled() == [.organized: 2, .review: 1, .failed: 1])
    }

    @Test("A run that could not start is recorded with why, and the same again counts it up")
    func recordProblem() {
        let first = task().recordProblem("The settings cannot be read.", trigger: .schedule)
        #expect(first.problem == "The settings cannot be read.")
        #expect(first.trigger == .schedule)
        #expect(first.task == "screenshot-organizer")
        #expect(first.startedAt == ManualClock.start)
        #expect(first.endedAt == ManualClock.start)
        #expect(first.items.isEmpty)

        let second = task().recordProblem("The settings cannot be read.", trigger: .schedule)
        #expect(second.id == first.id)
        #expect(second.repeats == 2)
        #expect(task().runs.runs().count == 1)
    }

    // MARK: - The launch agent

    @Test("By itself the task watches; on a schedule it makes a pass over what is new")
    func job() {
        let watcher = task().job(for: OrganizerSettings())
        #expect(
            watcher
                == LaunchAgent.Job(
                    executable: Self.tool,
                    arguments: ["organize-screenshot", "--watch"],
                    everyMinutes: nil
                )
        )

        let schedule = task().job(for: OrganizerSettings(everyMinutes: 15))
        #expect(
            schedule
                == LaunchAgent.Job(
                    executable: Self.tool,
                    arguments: ["organize-screenshot", "--new", "--started-by", "schedule"],
                    everyMinutes: 15
                )
        )
    }

    @Test("The data folder is named to the agent only when it is not the app's usual one")
    func jobWithDataFolder() {
        let other = OrganizerPaths(home: home, dataFolder: scratch.path + "/other data")
        #expect(
            task(paths: other).job(for: OrganizerSettings()).arguments
                == ["organize-screenshot", "--watch", "--data-folder", scratch.path + "/other data"]
        )
        #expect(
            task(paths: other).job(for: OrganizerSettings(everyMinutes: 5)).arguments
                == [
                    "organize-screenshot", "--new", "--started-by", "schedule", "--data-folder",
                    scratch.path + "/other data",
                ]
        )
        let usual = OrganizerPaths(home: home, dataFolder: home + "/Library/Application Support/LocalAgent Electron")
        #expect(task(paths: usual).job(for: OrganizerSettings()).arguments == ["organize-screenshot", "--watch"])
        #expect(task(paths: usual).whereabouts == [])
    }

    @Test("A home folder that is not the user's is named to the tool, before the data folder")
    func jobWithItsOwnHome() {
        // A task made without saying whose home it is in takes the user's to be the real
        // one, as the app does. This one's is a test's folder, so the tool is told.
        let elsewhere = ScreenshotOrganizerTask(paths: paths, executable: Self.tool, commands: commands.runner)
        #expect(elsewhere.whereabouts == ["--home", home])
        #expect(
            elsewhere.job(for: OrganizerSettings()).arguments == ["organize-screenshot", "--watch", "--home", home]
        )
        var other = elsewhere
        other.paths = OrganizerPaths(home: home, dataFolder: scratch.path + "/other data")
        #expect(
            other.job(for: OrganizerSettings(everyMinutes: 5)).arguments
                == [
                    "organize-screenshot", "--new", "--started-by", "schedule", "--home", home, "--data-folder",
                    scratch.path + "/other data",
                ]
        )
    }

    @Test("Enabling saves the settings, counts screenshots as new from now, and loads the agent")
    func enable() throws {
        let enabled = try task().enable(OrganizerSettings(model: "org/vision", modelFolder: "/models"))

        #expect(enabled == OrganizerSettings(enabled: true, model: "org/vision", modelFolder: "/models"))
        #expect(try task().settings() == enabled)
        #expect(task().state.read().since == [home + "/Desktop": ManualClock.start])
        #expect(try definition()["ProgramArguments"] as? [String] == [Self.tool, "organize-screenshot", "--watch"])
        #expect(
            commands.calls == [
                CommandLog.Call(executable: "/bin/launchctl", arguments: ["bootout", Self.service]),
                CommandLog.Call(
                    executable: "/bin/launchctl",
                    arguments: ["bootstrap", "gui/501", paths.launchAgentFile]
                ),
            ]
        )
    }

    @Test("Enabling again, on a schedule, starts the count again and replaces the agent")
    func enableAgain() throws {
        try task().enable(OrganizerSettings())
        clock.advance(by: 3600)
        try task().enable(OrganizerSettings(everyMinutes: 15))

        #expect(task().state.read().since == [home + "/Desktop": ManualClock.start.addingTimeInterval(3600)])
        #expect(try definition()["StartInterval"] as? Int == 900)
        #expect(
            try definition()["ProgramArguments"] as? [String]
                == [Self.tool, "organize-screenshot", "--new", "--started-by", "schedule"]
        )
        #expect(try task().settings().everyMinutes == 15)
        #expect(commands.subcommands == ["bootout", "bootstrap", "bootout", "bootstrap"])
    }

    @Test("When launchd will not load the agent, the settings are kept as not enabled")
    func enableRollsBack() throws {
        commands.answer("bootstrap", status: 5, output: "Bootstrap failed: 5: Input/output error")
        #expect(
            failure { try task().enable(OrganizerSettings(model: "org/vision")) }
                == "launchctl could not load the launch agent: Bootstrap failed: 5: Input/output error"
        )
        #expect(try task().settings() == OrganizerSettings(enabled: false, model: "org/vision"))
    }

    @Test("When the watch cannot be started, the agent is not loaded and the settings are kept as not enabled")
    func enableWithoutState() throws {
        var files = FileSystem.system
        files.write = { data, path in
            if path.hasSuffix("state.json") { throw POSIXError(.ENOSPC) }
            try FileSystem.system.write(data, path)
        }
        #expect(failure { try task(files).enable(OrganizerSettings()) } == OrganizeFailure.stateUnavailable.message)
        #expect(try task().settings().enabled == false)
        #expect(commands.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: paths.launchAgentFile))
    }

    @Test("A watched folder that is not a folder is refused before anything is saved or loaded")
    func enableWithoutFolder() throws {
        #expect(
            failure { try task().enable(OrganizerSettings(watchedFolder: "~/Missing")) }
                == "The watched folder, ~/Missing, is not a folder."
        )
        scratch.file("home/Shots", Data())
        #expect(
            failure { try task().enable(OrganizerSettings(watchedFolder: "~/Shots")) }
                == "The watched folder, ~/Shots, is not a folder."
        )
        let inside = OrganizerSettings(
            watchedFolder: "~/Desktop/Screenshots/Inbox",
            destinationFolder: "~/Desktop/Screenshots"
        )
        #expect(failure { try task().enable(inside) }?.hasPrefix("The watched folder cannot be inside") == true)

        #expect(!FileManager.default.fileExists(atPath: paths.settingsFile))
        #expect(commands.calls.isEmpty)
    }

    @Test("Settings that cannot be saved enable nothing")
    func enableWithoutSaving() {
        var files = FileSystem.system
        files.write = { _, _ in throw POSIXError(.ENOSPC) }
        #expect(
            failure { try task(files).enable(OrganizerSettings()) }
                == "The settings could not be saved to \(paths.settingsFile)."
        )
        #expect(commands.calls.isEmpty)
    }

    @Test("Disabling unloads and removes the agent, and keeps the settings as not enabled")
    func disable() throws {
        try task().enable(OrganizerSettings(model: "org/vision", everyMinutes: 60))
        try task().disable()

        #expect(try task().settings() == OrganizerSettings(enabled: false, model: "org/vision", everyMinutes: 60))
        #expect(!FileManager.default.fileExists(atPath: paths.launchAgentFile))
        #expect(
            commands.calls.last == CommandLog.Call(executable: "/bin/launchctl", arguments: ["bootout", Self.service])
        )
        // What is remembered and the runs are kept.
        #expect(task().state.read().since.count == 1)
    }

    @Test("Disabling a task that was never set up leaves the defaults, not enabled")
    func disableWhenNeverEnabled() throws {
        try task().disable()
        #expect(try task().settings() == OrganizerSettings())
        #expect(commands.subcommands == ["bootout"])
    }

    @Test("Disabling with a settings file that cannot be read still removes the agent")
    func disableWithInvalidSettings() throws {
        try task().enable(OrganizerSettings())
        try Data("not json".utf8).write(to: URL(fileURLWithPath: paths.settingsFile))

        #expect(failure { try task().disable() }?.contains("cannot be read as the organizer's settings") == true)
        #expect(!FileManager.default.fileExists(atPath: paths.launchAgentFile))
        #expect(commands.subcommands.last == "bootout")
    }

    @Test("Deleting the organizer reports a failure after the launch agent is removed")
    func failedRemoval() throws {
        try task().enable(OrganizerSettings())
        var files = FileSystem.system
        let folder = paths.taskFolder
        files.remove = { path in
            if path == folder { throw POSIXError(.EPERM) }
            try FileSystem.system.remove(path)
        }
        #expect(
            failure { try task(files).removeEverything() } == "The screenshot organizer’s files could not be deleted."
        )
        #expect(FileManager.default.fileExists(atPath: folder))
    }

    @Test("Removing everything unloads the agent and deletes the task's settings, record and runs, and nothing else")
    func removeEverything() throws {
        try task().enable(OrganizerSettings())
        task().recordProblem("A problem.", trigger: .watch)
        scratch.file("home/Library/Application Support/LocalAgent Electron/localagent.sqlite", Data([1]))
        scratch.file("home/Desktop/Screenshot kept.png")

        try task().removeEverything()

        #expect(!FileManager.default.fileExists(atPath: paths.taskFolder))
        #expect(!FileManager.default.fileExists(atPath: paths.launchAgentFile))
        #expect(commands.subcommands.last == "bootout")
        #expect(scratch.exists("home/Library/Application Support/LocalAgent Electron/localagent.sqlite"))
        #expect(scratch.exists("home/Desktop/Screenshot kept.png"))
        #expect(try task().settings() == OrganizerSettings())

        // With nothing there it does nothing, and fails at nothing.
        try task().removeEverything()
    }
}
