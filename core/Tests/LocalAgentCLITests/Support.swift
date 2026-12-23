import AppCore
import Foundation
import ImageTestSupport
import Inference
import ModelCatalog
import ScreenshotOrganizer
import Synchronization
import Testing

@testable import LocalAgentCLI

// The folder, the clock, the watcher and the stand-in for `launchctl` are the same as the
// organizer's tests have (`ScreenshotOrganizerTests/Support.swift`). A test target cannot
// take another's files, so they are here again, with only what these tests use.

/// A folder of a test's own under the system's temporary folder, removed when the test lets
/// go of it. Nothing in these tests touches the Desktop, the app's data folder, the home
/// folder or the Hugging Face cache.
final class Scratch: Sendable {
    let path: String

    init() {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "localagent-cli-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = url.standardizedFileURL.path
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Makes a folder inside, with the folders above it, and returns its path.
    @discardableResult
    func folder(_ name: String) -> String {
        let folder = path + "/" + name
        try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Writes a file inside, a small PNG unless other bytes are given, and returns its path.
    @discardableResult
    func file(_ name: String, _ data: Data = TestImage.file(.png), created: Date? = nil) -> String {
        let file = path + "/" + name
        folder((name as NSString).deletingLastPathComponent)
        try! data.write(to: URL(fileURLWithPath: file))
        if let created { try! FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: file) }
        return file
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: path + "/" + name)
    }

    func data(_ name: String) -> Data? {
        FileManager.default.contents(atPath: path + "/" + name)
    }

    /// The names in a folder inside, sorted. Empty when there is no such folder.
    func names(_ name: String = "") -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path + "/" + name)) ?? []).sorted()
    }

    /// Every file inside, by its path from the folder, sorted.
    func files(_ name: String = "") -> [String] {
        let root = path + "/" + name
        let found = FileManager.default.enumerator(atPath: root)?.compactMap { $0 as? String } ?? []
        return found.filter { FileManager.default.contents(atPath: root + "/" + $0) != nil }.sorted()
    }
}

/// A clock a test moves by hand. A sleep moves it on by its own length and returns at once,
/// so nothing here waits for real. A test may hold the long sleeps, which then wait until
/// their task is cancelled.
final class ManualClock: Sendable {
    private struct State {
        var now: Date
        var holdsFrom: Duration?
        var held: [Int: CheckedContinuation<Void, any Error>] = [:]
        var cancelled: Set<Int> = []
        var nextID = 0
    }

    private let state: Mutex<State>

    /// The second of January 2026, at 03:04:05 in Greenwich: before any file a test makes.
    static let start = Date(timeIntervalSince1970: 1_767_323_045)

    init(now: Date = ManualClock.start) {
        state = Mutex(State(now: now))
    }

    var now: Date { state.withLock { $0.now } }
    /// How many sleeps are being held.
    var held: Int { state.withLock { $0.held.count } }

    var clock: OrganizerClock {
        OrganizerClock(now: { [self] in now }, sleep: { [self] in try await sleep($0) })
    }

    func advance(by seconds: TimeInterval) {
        state.withLock { $0.now = $0.now.addingTimeInterval(seconds) }
    }

    /// Holds every following sleep of at least `duration` until its task is cancelled.
    func hold(from duration: Duration) {
        state.withLock { $0.holdsFrom = duration }
    }

    private func sleep(_ duration: Duration) async throws {
        if state.withLock({ $0.holdsFrom.map { duration >= $0 } == true }) { try await hold() }
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        advance(by: seconds)
    }

    private func hold() async throws {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let wasCancelled = state.withLock { state in
                    if state.cancelled.remove(id) != nil { return true }
                    state.held[id] = continuation
                    return false
                }
                if wasCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                if let continuation = state.held.removeValue(forKey: id) { return continuation }
                state.cancelled.insert(id)
                return nil
            }
            continuation?.resume(throwing: CancellationError())
        }
    }
}

/// Waits, without sleeping, for something another task is about to do.
func eventually(
    _ condition: @Sendable () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    for _ in 0..<2_000_000 {
        if await condition() { return }
        await Task.yield()
    }
    Issue.record("the condition never became true", sourceLocation: sourceLocation)
}

/// A folder watcher a test triggers by hand.
final class FakeWatcher: FolderWatching {
    private struct State {
        var folders: [URL] = []
        var onChange: (@Sendable () -> Void)?
        var stops = 0
    }

    private let state = Mutex(State())

    var folders: [URL] { state.withLock { $0.folders } }
    var stops: Int { state.withLock { $0.stops } }
    var isWatching: Bool { state.withLock { $0.onChange != nil } }

    func watch(_ folders: [URL], onChange: @escaping @Sendable () -> Void) {
        state.withLock {
            $0.folders = folders
            $0.onChange = onChange
        }
    }

    func stop() {
        state.withLock {
            $0.stops += 1
            $0.onChange = nil
        }
    }

    /// Says that something in the watched folders changed.
    func change() {
        state.withLock { $0.onChange }?()
    }
}

/// Stands in for `launchctl`: records what was run, and answers by the first argument.
final class CommandLog: Sendable {
    private struct State {
        var calls: [[String]] = []
        var answers: [String: CommandRunner.Result] = [:]
    }

    private let state = Mutex(State())

    /// The program and the arguments of every command run, in order.
    var calls: [[String]] { state.withLock { $0.calls } }
    /// The first argument of every command run, in order.
    var subcommands: [String] { calls.map { $0[1] } }

    /// What a command whose first argument is `subcommand` answers. Every other one succeeds
    /// and writes nothing.
    func answer(_ subcommand: String, status: Int32, output: String = "") {
        state.withLock { $0.answers[subcommand] = CommandRunner.Result(status: status, output: output) }
    }

    var runner: CommandRunner {
        CommandRunner { [self] executable, arguments in
            state.withLock { state in
                state.calls.append([executable] + arguments)
                return arguments.first.flatMap { state.answers[$0] } ?? CommandRunner.Result(status: 0, output: "")
            }
        }
    }
}

/// Stands in for the terminal: what the tool wrote as its answer, and what it wrote as
/// having gone wrong, each as the lines a person would see.
final class Terminal: Sendable {
    private let state = Mutex<(answer: [String], wrong: [String])>(([], []))

    /// The lines of the answer, in order. One write of several lines is several here.
    var lines: [String] { state.withLock { $0.answer } }
    /// The lines that said what went wrong.
    var errors: [String] { state.withLock { $0.wrong } }
    var text: String { lines.joined(separator: "\n") }

    var write: @Sendable (String) -> Void {
        { [self] text in state.withLock { $0.answer += text.components(separatedBy: "\n") } }
    }

    var writeError: @Sendable (String) -> Void {
        { [self] text in state.withLock { $0.wrong += text.components(separatedBy: "\n") } }
    }
}

enum Models {
    static let folder = "/models"

    /// A chat model that takes images, as the catalog would describe it.
    static func vision(_ repo: String = "org/vision", folder: String = Models.folder) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: folder, repoID: repo, revision: "abc"),
            directory: URL(fileURLWithPath: "\(folder)/\(repo)"),
            format: .mlx,
            availability: .available,
            hasChatTemplate: true,
            supportsImages: true,
            contextLength: 8192
        )
    }

    /// A chat model that takes text only.
    static func text(_ repo: String = "org/text") -> ModelDescriptor {
        var model = vision(repo)
        model.supportsImages = false
        return model
    }

    /// The JSON a model answers with.
    static func answer(
        _ category: String,
        _ filename: String,
        confidence: Double = 0.95,
        reason: String = "A test picture."
    ) -> ScriptedEngine.Response {
        .reply(
            #"{"category": "\#(category)", "filename": "\#(filename)", "#
                + #""confidence": \#(confidence), "reason": "\#(reason)"}"#
        )
    }
}

/// A Mac of a test's own: a home folder with a Desktop in it and a folder the tool is
/// started in, a scripted engine behind the app's inference service, a clock moved by hand,
/// and recorders for the terminal, `launchctl` and the folder watcher.
final class Home: Sendable {
    let scratch = Scratch()
    let clock = ManualClock()
    let terminal = Terminal()
    let launchctl = CommandLog()
    let watcher = FakeWatcher()
    let engine: ScriptedEngine
    let inference: InferenceService
    private let installed: Mutex<[ModelDescriptor]>
    private let asked = Mutex<[String?]>([])

    static let screenshotName = "Screenshot 2026-12-19 at 10.15.30.png"
    static let version = "9.8.7"
    static let userID: UInt32 = 501

    /// - Parameters:
    ///   - replies: What the model answers, in turn.
    ///   - models: The installed models.
    init(_ replies: [ScriptedEngine.Response] = [], models: [ModelDescriptor] = [Models.vision()]) {
        engine = ScriptedEngine(responses: replies)
        inference = InferenceService(engine: engine, idleUnloadInterval: nil, physicalMemory: { 64 << 30 })
        installed = Mutex(models)
        scratch.folder("home/Desktop")
        scratch.folder("work")
    }

    var home: String { scratch.path + "/home" }
    var desktop: String { home + "/Desktop" }
    /// The folder the tool is started in.
    var work: String { scratch.path + "/work" }
    var executable: String { scratch.path + "/LocalAgent.app/Contents/MacOS/localagent-cli" }
    var paths: OrganizerPaths { OrganizerPaths(home: home) }
    /// The model folders the tool asked to be looked in besides the usual ones, one for
    /// each time it asked for the models.
    var askedFolders: [String?] { asked.withLock { $0 } }

    var environment: CommandLineEnvironment {
        CommandLineEnvironment(
            inference: inference,
            models: { [self] folder in
                asked.withLock { $0.append(folder) }
                return installed.withLock { $0 }
            },
            folderWatcher: { [watcher] in watcher },
            clock: clock.clock,
            commands: launchctl.runner,
            home: home,
            workingDirectory: work,
            executable: executable,
            userID: Self.userID,
            version: Self.version,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            write: terminal.write,
            writeError: terminal.writeError
        )
    }

    /// Runs the tool with what followed its name, and returns the status it ended with.
    func run(_ arguments: String...) async -> Int32 {
        await CommandLineTool(environment).run(arguments)
    }

    /// Runs `organize-screenshot` with these arguments.
    func organize(_ arguments: String...) async -> Int32 {
        await CommandLineTool(environment).run([ScreenshotOrganizerTask.command] + arguments)
    }

    /// The task as the tool sees it, to read what a command saved.
    func task(dataFolder: String? = nil) -> ScreenshotOrganizerTask {
        ScreenshotOrganizerTask(
            paths: OrganizerPaths(home: home, dataFolder: dataFolder),
            executable: executable,
            clock: clock.clock,
            commands: launchctl.runner,
            userID: Self.userID,
            userHome: home
        )
    }

    /// Saves a screenshot to the Desktop, and returns its path.
    @discardableResult
    func screenshot(_ name: String = Home.screenshotName, created: Date? = nil) -> String {
        scratch.file("home/Desktop/" + name, created: created)
    }

    /// The names in a folder of the default destination, sorted.
    func filed(_ category: String = "") -> [String] {
        scratch.names("home/Desktop/Screenshots/" + category)
    }

    /// The saved runs, newest first.
    var runs: [TaskRun] { task().runs.runs(limit: 100) }
}
