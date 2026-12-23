import AppCore
import Foundation
import ImageTestSupport
import Inference
import ModelCatalog
import Synchronization
import Testing

@testable import ScreenshotOrganizer

/// A folder of a test's own under the system's temporary folder, removed when the test lets
/// go of it. Nothing in these tests touches the Desktop, the app's data folder or the home
/// folder.
final class Scratch: Sendable {
    let path: String

    init() {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "localagent-organizer-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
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
}

/// A clock a test moves by hand. A sleep moves it on by its own length and returns at once,
/// so nothing here waits for real. A test may hold the long sleeps, which then wait until
/// they are let go or their task is cancelled, or make every sleep fail as a cancelled one
/// does.
final class ManualClock: Sendable {
    private struct State {
        var now: Date
        var slept: [Duration] = []
        var cancelsSleeps = false
        var holdsFrom: Duration?
        var held: [Int: CheckedContinuation<Void, any Error>] = [:]
        var cancelled: Set<Int> = []
        var nextID = 0
        var beforeSleep: (@Sendable (Int) -> Void)?
    }

    private let state: Mutex<State>

    /// The second of January 2026, at 03:04:05 in Greenwich: before any file a test makes.
    static let start = Date(timeIntervalSince1970: 1_767_323_045)

    init(now: Date = ManualClock.start) {
        state = Mutex(State(now: now))
    }

    var now: Date { state.withLock { $0.now } }
    /// Every sleep asked for, in order.
    var slept: [Duration] { state.withLock { $0.slept } }
    /// How many sleeps are being held.
    var held: Int { state.withLock { $0.held.count } }

    var clock: OrganizerClock {
        OrganizerClock(now: { [self] in now }, sleep: { [self] in try await sleep($0) })
    }

    func advance(by seconds: TimeInterval) {
        state.withLock { $0.now = $0.now.addingTimeInterval(seconds) }
    }

    /// Makes every following sleep throw, as the sleep of a cancelled task does.
    func cancelSleeps() {
        state.withLock { $0.cancelsSleeps = true }
    }

    /// Holds every following sleep of at least `duration` until `release()`.
    func hold(from duration: Duration) {
        state.withLock { $0.holdsFrom = duration }
    }

    /// Lets every held sleep end.
    func release() {
        let held = state.withLock { state in
            defer { state.held = [:] }
            return Array(state.held.values)
        }
        held.forEach { $0.resume() }
    }

    /// Runs `hook` at the start of every sleep, with the number of sleeps so far.
    func beforeSleep(_ hook: @escaping @Sendable (Int) -> Void) {
        state.withLock { $0.beforeSleep = hook }
    }

    private func sleep(_ duration: Duration) async throws {
        let (hook, count, cancels, holds) = state.withLock { state in
            state.slept.append(duration)
            return (
                state.beforeSleep, state.slept.count, state.cancelsSleeps,
                state.holdsFrom.map { duration >= $0 } == true
            )
        }
        hook?(count)
        if cancels { throw CancellationError() }
        if holds { try await hold() }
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

/// A classifier that answers from a script and records what it was asked. The last entry
/// of the script answers every call after it.
final class ScriptedClassifier: ScreenshotClassifying {
    struct Call: Hashable {
        var imageName: String
        var mediaType: String?
        var sourceExtension: String
        var existingCategories: [String]
    }

    private struct State {
        var script: [Result<Classification, OrganizeFailure>]
        var calls: [Call] = []
    }

    private let state: Mutex<State>

    init(_ script: [Result<Classification, OrganizeFailure>]) {
        state = Mutex(State(script: script))
    }

    /// A classifier that gives every screenshot this answer.
    convenience init(
        _ category: String,
        _ filename: String,
        confidence: Double = 0.9,
        reason: String = "A test picture."
    ) {
        self.init([
            .success(Classification(category: category, filename: filename, confidence: confidence, reason: reason))
        ])
    }

    /// A classifier that fails every time.
    convenience init(failing failure: OrganizeFailure) {
        self.init([.failure(failure)])
    }

    var calls: [Call] { state.withLock { $0.calls } }

    func classify(
        _ image: AppCore.Attachment,
        sourceExtension: String,
        existingCategories: [String]
    ) async throws(OrganizeFailure) -> Classification {
        let answer = state.withLock { state in
            state.calls.append(
                Call(
                    imageName: image.fileName,
                    mediaType: image.mediaType,
                    sourceExtension: sourceExtension,
                    existingCategories: existingCategories
                )
            )
            return state.script.count > 1 ? state.script.removeFirst() : state.script[0]
        }
        return try answer.get()
    }
}

/// Stands in for `launchctl`: records what was run, and answers by the first argument.
final class CommandLog: Sendable {
    struct Call: Hashable {
        var executable: String
        var arguments: [String]
    }

    private struct State {
        var calls: [Call] = []
        var answers: [String: CommandRunner.Result] = [:]
    }

    private let state = Mutex(State())

    var calls: [Call] { state.withLock { $0.calls } }
    /// The first argument of every command run, in order.
    var subcommands: [String] { calls.compactMap(\.arguments.first) }

    /// What a command whose first argument is `subcommand` answers. Every other one succeeds
    /// and writes nothing.
    func answer(_ subcommand: String, status: Int32, output: String = "") {
        state.withLock { $0.answers[subcommand] = CommandRunner.Result(status: status, output: output) }
    }

    var runner: CommandRunner {
        CommandRunner { [self] executable, arguments in
            state.withLock { state in
                state.calls.append(Call(executable: executable, arguments: arguments))
                return arguments.first.flatMap { state.answers[$0] } ?? CommandRunner.Result(status: 0, output: "")
            }
        }
    }
}

/// What a session said while it worked.
final class EventLog: Sendable {
    private let state = Mutex<[OrganizerSession.Event]>([])

    var events: [OrganizerSession.Event] { state.withLock { $0 } }
    var report: @Sendable (OrganizerSession.Event) -> Void {
        { [self] event in state.withLock { $0.append(event) } }
    }

    /// The outcomes of the screenshots that were finished, in order.
    var outcomes: [TaskRun.Item.Outcome] {
        events.compactMap { event in
            if case .finished(let item) = event { return item.outcome }
            return nil
        }
    }
}

struct Boom: Error {}

enum Models {
    /// A chat model that takes images, as the catalog would describe it.
    static func vision(_ repo: String = "org/vision", folder: String = "/models") -> ModelDescriptor {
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

    /// An inference service over a scripted engine that answers with these replies in turn.
    static func service(_ replies: [ScriptedEngine.Response]) -> (InferenceService, ScriptedEngine) {
        let engine = ScriptedEngine(responses: replies)
        let service = InferenceService(engine: engine, idleUnloadInterval: nil, physicalMemory: { 64 << 30 })
        return (service, engine)
    }

    /// The JSON a model answers with.
    static func answer(
        _ category: String,
        _ filename: String,
        confidence: Double = 0.9,
        reason: String = "A test picture."
    ) -> String {
        #"{"category": "\#(category)", "filename": "\#(filename)", "#
            + #""confidence": \#(confidence), "reason": "\#(reason)"}"#
    }
}

/// A watched folder with its destination inside it, as the defaults have them, and the
/// organizer's own files beside them, all in a scratch folder.
struct Library {
    let scratch = Scratch()
    let clock = ManualClock()

    static let screenshotName = "Screenshot 2026-12-19 at 10.15.30.png"

    init() {
        scratch.folder("Desktop")
    }

    var watched: String { scratch.path + "/Desktop" }
    var destination: String { scratch.path + "/Desktop/Screenshots" }
    var state: StateStore { StateStore(file: scratch.path + "/data/state.json") }
    var runs: RunStore { RunStore(folder: scratch.path + "/data/runs") }

    func organizer(
        minimumConfidence: Double = 0.6,
        uncertain: OrganizerSettings.Uncertain = .review,
        anyName: Bool = false,
        fileSystem: FileSystem = .system,
        stability: StabilityCheck = StabilityCheck(),
        limits: AttachmentLimits = .standard
    ) -> ScreenshotOrganizer {
        ScreenshotOrganizer(
            configuration: ScreenshotOrganizer.Configuration(
                watchedFolder: watched,
                destinationFolder: destination,
                minimumConfidence: minimumConfidence,
                uncertain: uncertain,
                acceptsAnyImageName: anyName
            ),
            state: StateStore(file: scratch.path + "/data/state.json", fileSystem: fileSystem),
            fileSystem: fileSystem,
            clock: clock.clock,
            stability: stability,
            limits: limits
        )
    }

    /// Saves a screenshot to the watched folder, and returns its path.
    @discardableResult
    func screenshot(
        _ name: String = Library.screenshotName,
        _ data: Data = TestImage.file(.png),
        created: Date? = nil
    ) -> String {
        scratch.file("Desktop/" + name, data, created: created)
    }

    /// The names in a folder of the destination, sorted.
    func filed(_ category: String = "") -> [String] {
        scratch.names("Desktop/Screenshots/" + category)
    }
}
