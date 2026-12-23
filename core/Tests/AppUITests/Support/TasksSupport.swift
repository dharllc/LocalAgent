import AppCore
import Foundation
import Inference
import Persistence
import ScreenshotOrganizer
import Synchronization
import Testing

@testable import AppUI

/// Answers for `launchctl` and for the command-line tool, and a record of what was asked.
/// Nothing is ever started.
final class ScriptedCommands: Sendable {
    struct State {
        var calls: [[String]] = []
        var loaded = false
        var bootstrapStatus: Int32 = 0
        var toolStatus: Int32 = 0
        var holdsTool = false
    }

    let state = Mutex(State())
    private let release = DispatchSemaphore(value: 0)

    var calls: [[String]] { state.withLock { $0.calls } }
    /// How many times an agent was loaded.
    var installs: Int { calls.count { $0.dropFirst().first == "bootstrap" } }
    /// What the tool was started with, each time.
    var toolRuns: [[String]] { calls.filter { $0.first != "/bin/launchctl" } }

    /// The tool, once started, waits until `releaseTool()`.
    func holdTool() { state.withLock { $0.holdsTool = true } }
    func releaseTool() { release.signal() }

    var runner: CommandRunner {
        CommandRunner { [self] executable, arguments in
            let held = state.withLock { state in
                state.calls.append([executable] + arguments)
                return state.holdsTool
            }
            guard executable == "/bin/launchctl" else {
                if held { release.wait() }
                return CommandRunner.Result(status: state.withLock { $0.toolStatus }, output: "")
            }
            return state.withLock { state in
                switch arguments.first {
                case "bootstrap":
                    guard state.bootstrapStatus == 0 else {
                        return CommandRunner.Result(status: state.bootstrapStatus, output: "Bootstrap failed: 5")
                    }
                    state.loaded = true
                case "bootout":
                    state.loaded = false
                case "print":
                    return state.loaded
                        ? CommandRunner.Result(status: 0, output: "\tstate = running\n\tpid = 42\n")
                        : CommandRunner.Result(status: 113, output: "Could not find service")
                default:
                    break
                }
                return CommandRunner.Result(status: 0, output: "")
            }
        }
    }
}

/// A Tasks window over a harness that has a tasks folder in a temporary directory, a
/// scheduler in its session, and (by default) the screenshot organizer's task in a
/// temporary home folder, with a scripted `launchctl` and tool, and a catalog of fixtures.
///
/// Changes in the tasks folder reach the window through the store (`store.reload()`),
/// which is what the folder's watcher calls.
@MainActor
final class TasksFixture {
    static let tool = "/Applications/LocalAgent.app/Contents/MacOS/localagent-cli"

    let scratch: ScratchFiles
    let harness: Harness
    let commands = ScriptedCommands()
    let task: ScreenshotOrganizerTask
    let model: TasksViewModel
    let home: String
    let tasksFolder: URL

    /// - Parameters:
    ///   - usualDataFolder: Whether the data folder is where the app's is, under the home
    ///     folder. Otherwise it is a folder of its own, which the tool has to be told.
    ///   - ownHome: Whether the task's home folder is not the user's, as in the packaged
    ///     tests, so that the tool has to be told that too.
    ///   - organizer: Whether the environment has the screenshot organizer's task.
    ///   - engine: With an engine, chats are answered by the real inference service over it.
    ///   - clock: The time the environment reads.
    ///   - timeZone: The calendar's time zone.
    init(
        models: [ModelDescriptor] = [.vision],
        usualDataFolder: Bool = false,
        ownHome: Bool = false,
        organizer: Bool = true,
        engine: ScriptedEngine? = nil,
        clock: TestClock = TestClock(),
        timeZone: TimeZone = TimeZone(identifier: "UTC")!,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) throws {
        scratch = try ScratchFiles(marker: "TASKS")
        home = scratch.folder.path + "/home"
        try FileManager.default.createDirectory(atPath: home + "/Desktop", withIntermediateDirectories: true)
        let paths =
            usualDataFolder
            ? OrganizerPaths(home: home) : OrganizerPaths(home: home, dataFolder: scratch.folder.path + "/data")
        let task = ScreenshotOrganizerTask(
            paths: paths,
            executable: Self.tool,
            clock: OrganizerClock(now: { Harness.now }, sleep: { _ in }),
            commands: commands.runner,
            userID: 501,
            userHome: ownHome ? scratch.folder.path + "/users-home" : home
        )
        self.task = task
        // The organizer keeps its files in a folder of the tasks folder.
        tasksFolder = URL(fileURLWithPath: paths.dataFolder + "/tasks", isDirectory: true)
        harness = Harness(
            models: models,
            engine: engine,
            tasksFolder: tasksFolder,
            screenshotOrganizer: organizer ? task : nil,
            clock: clock,
            timeZone: timeZone,
            sleep: sleep
        )
        model = TasksViewModel(
            scheduler: harness.session.scheduler!,
            picker: harness.session.makePicker(),
            activity: harness.session.activity,
            environment: harness.environment,
            locale: Locale(identifier: "en_US")
        )
    }

    var scheduler: TaskScheduler { harness.session.scheduler! }
    var store: ScheduledTaskFolderStore { scheduler.store }
    var clock: TestClock { harness.clock }

    /// Runs `body` while the model follows the catalog, the tasks folder and the saved
    /// chats, as it does while its window is open, and ends the following afterwards.
    func following(_ body: () async throws -> Void) async rethrows {
        let following = Task { await model.run() }
        await eventually { model.hasLoadedModels }
        try await body()
        harness.catalog.finishUpdates()
        harness.library.finishChanges()
        following.cancel()
        await following.value
    }

    /// Adds the screenshot organizer to the list, as the window's offer does.
    func addOrganizer() async {
        await model.addOrganizer()
    }

    /// Writes a scheduled task into the folder, as it would be written by hand.
    func write(_ id: String, _ text: String) throws {
        let folder = tasksFolder.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appending(path: "TASK.md", directoryHint: .notDirectory))
    }

    /// Saves a scheduled task and returns it with its id. Its schedule counts from the
    /// start of time unless a state is saved. Unless `mode` is given, a task with a folder
    /// is an agent in it and one without is a plain chat, which keeps the tests that are
    /// not about the mode as they were.
    @discardableResult
    func add(
        _ name: String,
        instructions: String = "Say hello.",
        schedule: TaskSchedule = TaskSchedule(cadence: .manual),
        model: String? = nil,
        modelFolder: String? = nil,
        mode: ScheduledTask.Mode? = nil,
        folder: String? = nil,
        paused: Bool = false
    ) async throws -> ScheduledTask {
        let task = ScheduledTask(
            name: name,
            instructions: instructions,
            schedule: schedule,
            model: model,
            modelFolder: modelFolder,
            mode: mode ?? (folder == nil ? .chat : .agent),
            folder: folder,
            isPaused: paused
        )
        return try await store.create(task)
    }

    /// A run of a task that started `minutesAgo`, and took eight seconds unless it did not end.
    func scheduledRun(
        minutesAgo: Double = 1,
        trigger: ScheduledRun.Trigger = .schedule,
        outcome: ScheduledRun.Outcome? = .completed,
        chatID: UUID? = UUID(),
        scheduledFor: Date? = nil,
        message: String? = nil
    ) -> ScheduledRun {
        let started = clock.now.addingTimeInterval(-minutesAgo * 60)
        return ScheduledRun(
            trigger: trigger,
            scheduledFor: scheduledFor,
            startedAt: started,
            endedAt: outcome == nil ? nil : started.addingTimeInterval(8),
            outcome: outcome,
            chatID: chatID,
            message: message
        )
    }

    /// The launch agent's definition, as the task wrote it.
    func agentArguments() throws -> [String] {
        let data = try Data(contentsOf: URL(fileURLWithPath: task.paths.launchAgentFile))
        let list = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return list?["ProgramArguments"] as? [String] ?? []
    }

    var agentExists: Bool { FileManager.default.fileExists(atPath: task.paths.launchAgentFile) }

    func save(_ run: TaskRun) { task.runs.save(run) }

    func run(
        minutesAgo: Double = 1,
        trigger: TaskRun.Trigger = .watch,
        ended: Bool = true,
        model: String? = "mlx-community/Vision-4B-4bit",
        items: [TaskRun.Item] = [],
        problem: String? = nil,
        repeats: Int = 1
    ) -> TaskRun {
        let started = Harness.now.addingTimeInterval(-minutesAgo * 60)
        return TaskRun(
            task: ScreenshotOrganizerTask.identifier,
            trigger: trigger,
            startedAt: started,
            endedAt: ended ? started.addingTimeInterval(8) : nil,
            model: model,
            items: items,
            problem: problem,
            repeats: repeats
        )
    }

    func item(
        _ outcome: TaskRun.Item.Outcome,
        source: String = "Screenshot 2026-11-18 at 11.05.00.png",
        category: String? = "Maps and Routes",
        name: String? = "Portland Family Route",
        confidence: Double? = 0.92,
        reason: String? = "A map with a driving route.",
        filed: String? = "Maps and Routes/Portland Family Route.png",
        message: String? = nil,
        seconds: Double? = 6.44
    ) -> TaskRun.Item {
        var item = TaskRun.Item(source: source, outcome: outcome)
        item.category = category
        item.name = name
        item.confidence = confidence
        item.reason = reason
        item.destination = filed.map { home + "/Desktop/Screenshots/" + $0 }
        item.message = message
        item.seconds = seconds
        return item
    }
}

/// A time as the system writes it has a narrow space before AM or PM. Tests read it as a
/// plain one.
func plain(_ text: String) -> String {
    text.replacingOccurrences(of: String(UnicodeScalar(0x202F)!), with: " ")
}
