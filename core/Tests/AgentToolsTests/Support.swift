import AppCore
import Foundation
import Inference
import Synchronization
import Testing

@testable import AgentTools

/// A fresh temporary directory for one test, removed when released. Tools change real
/// files, so no test in this target touches anything outside one of these.
///
/// ```
/// <root>/work      the working folder
/// <root>/outside   a folder next to it, for paths that must be refused
/// ```
final class Sandbox: Sendable {
    /// With symbolic links resolved (`/var` is a link on macOS), so that paths compare equal.
    let root: String

    var work: String { root + "/work" }
    var outside: String { root + "/outside" }

    init() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "AgentToolsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = WorkingFolder.canonicalPath(url.path(percentEncoded: false))
        try FileManager.default.createDirectory(atPath: root + "/work", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: true)
    }

    deinit {
        // Tests take permissions away from some folders; give them back so removal works.
        if let paths = FileManager.default.enumerator(atPath: root)?.allObjects as? [String] {
            for path in paths { chmod(root + "/" + path, 0o700) }
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    var folder: WorkingFolder {
        get throws { try WorkingFolder(path: work) }
    }

    /// Writes a file under the working folder (or under `base`), creating its folders.
    func write(_ relativePath: String, _ content: String, in base: String? = nil) throws {
        try write(relativePath, Data(content.utf8), in: base)
    }

    func write(_ relativePath: String, _ content: Data, in base: String? = nil) throws {
        let url = URL(filePath: (base ?? work) + "/" + relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url)
    }

    func makeFolder(_ relativePath: String, in base: String? = nil) throws {
        try FileManager.default.createDirectory(
            atPath: (base ?? work) + "/" + relativePath,
            withIntermediateDirectories: true
        )
    }

    /// Makes a symbolic link at `relativePath` under the working folder.
    func link(_ relativePath: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: work + "/" + relativePath, withDestinationPath: destination)
    }

    /// The text of a file under the working folder (or under `base`); `nil` if there is none.
    func read(_ relativePath: String, in base: String? = nil) -> String? {
        FileManager.default.contents(atPath: (base ?? work) + "/" + relativePath)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    func exists(_ relativePath: String, in base: String? = nil) -> Bool {
        var info = stat()
        return lstat((base ?? work) + "/" + relativePath, &info) == 0
    }

    /// Every file and folder under the root, relative to it, sorted. Two snapshots being
    /// equal shows that nothing was created, removed or renamed in between.
    func snapshot() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root).sorted()
    }
}

/// A clock a test controls.
final class TestClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (left: Instant, right: Instant) -> Bool { left.offset < right.offset }
    }

    enum Sleep: Sendable {
        /// Every sleep is over at once: every time limit is reached immediately.
        case returnsAtOnce
        /// A sleep ends only when its task is cancelled: no time limit is ever reached.
        case neverEnds
        /// A sleep ends when the test calls ``TestClock/release()``: the time limit is
        /// reached at a moment the test chooses.
        case endsWhenReleased
    }

    private let elapsed = Mutex(Duration.zero)
    private let isReleased = Mutex(false)
    private let step: Duration
    private let sleep: Sleep

    /// Lets every sleep of an `.endsWhenReleased` clock end.
    func release() {
        isReleased.withLock { $0 = true }
    }

    /// - Parameter step: How far the clock moves each time it is read.
    init(sleep: Sleep = .neverEnds, step: Duration = .zero) {
        self.sleep = sleep
        self.step = step
    }

    var now: Instant {
        elapsed.withLock { elapsed in
            elapsed += step
            return Instant(offset: elapsed)
        }
    }

    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        switch sleep {
        case .returnsAtOnce: return
        case .neverEnds: try await Task.sleep(for: .seconds(86_400))
        case .endsWhenReleased:
            while !isReleased.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
        }
    }
}

/// Waits, checking every few milliseconds, until `condition` holds. Used to wait for a
/// command a test started to reach a known point, instead of guessing how long that takes.
/// Gives up after a minute so that a broken test fails instead of hanging.
func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
    for _ in 0..<30_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("The condition never held")
}

/// Whether a process with this identifier still exists.
func processExists(_ identifier: pid_t) -> Bool {
    kill(identifier, 0) == 0 || errno != ESRCH
}

/// Starts `sleep 300` as a child of the test process and a member of an existing process
/// group, with none of the test process's open files. The caller ends it and waits for it.
func startSleeper(inGroup group: pid_t) throws -> pid_t {
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setpgroup(&attributes, group)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("300"), nil]
    defer { arguments.forEach { free($0) } }
    var child: pid_t = 0
    let failure = posix_spawn(&child, "/bin/sleep", nil, &attributes, arguments, nil)
    try #require(failure == 0, "Could not start a process in the group: \(String(cString: strerror(failure)))")
    return child
}

/// Stands in for the permission prompt: records every request and gives scripted answers.
final class Prompter: Sendable {
    private struct State {
        var answers: [PermissionDecision]
        var requests: [PermissionRequest] = []
    }

    private let state: Mutex<State>
    private let whileAsking: @Sendable (PermissionRequest) async -> Void

    /// - Parameters:
    ///   - answers: Given in order. When they run out the answer is `.deny`.
    ///   - whileAsking: Runs while the "user" is looking at the prompt.
    init(
        _ answers: PermissionDecision...,
        whileAsking: @escaping @Sendable (PermissionRequest) async -> Void = { _ in }
    ) {
        state = Mutex(State(answers: answers))
        self.whileAsking = whileAsking
    }

    var requests: [PermissionRequest] { state.withLock { $0.requests } }

    var ask: PermissionPrompt {
        { request in
            self.state.withLock { $0.requests.append(request) }
            await self.whileAsking(request)
            return self.state.withLock { $0.answers.isEmpty ? .deny : $0.answers.removeFirst() }
        }
    }
}

/// A permission store that records every use of it, and can be made to fail.
actor SpyStore: PermissionStore {
    struct Unavailable: Error {}

    private(set) var reads: [String] = []
    private(set) var writes: [String: PermissionMode] = [:]
    private var modes: [String: PermissionMode]
    private let failsToRead: Bool
    private let failsToWrite: Bool

    init(modes: [String: PermissionMode] = [:], failsToRead: Bool = false, failsToWrite: Bool = false) {
        self.modes = modes
        self.failsToRead = failsToRead
        self.failsToWrite = failsToWrite
    }

    var useCount: Int { reads.count + writes.count }

    func permissionMode(forWorkingFolder path: String) throws -> PermissionMode {
        reads.append(path)
        if failsToRead { throw Unavailable() }
        return modes[path] ?? .ask
    }

    func setPermissionMode(_ mode: PermissionMode, forWorkingFolder path: String) throws {
        writes[path] = mode
        if failsToWrite { throw Unavailable() }
        modes[path] = mode
    }
}

extension CommandShell {
    /// What the tests run commands with: plain `sh`, and an environment that does not
    /// depend on the machine or read anything from the home folder.
    static let test = CommandShell(executable: "/bin/sh", arguments: ["-c"], environment: ["PATH": "/usr/bin:/bin"])
}

extension ToolResult {
    /// The result without how long the tool ran, for comparing with what a call should
    /// return. The timing is tested on its own, in `ToolTimingTests`.
    var untimed: ToolResult {
        var result = self
        result.durationMs = nil
        return result
    }
}

extension ToolSession {
    /// A session in the sandbox's working folder with harmless defaults: a store in memory,
    /// a clock on which no time limit is reached, and a prompt that denies.
    static func make(
        in sandbox: Sandbox,
        type: SessionType = .agent,
        privacy: PrivacyMode = .persisted,
        store: any PermissionStore = InMemoryPermissionStore(),
        limits: ToolLimits = ToolLimits(),
        shell: CommandShell = .test,
        clock: any Clock<Duration> = TestClock(),
        prompter: Prompter = Prompter(),
        servers: ServerToolAccess = .none(),
        serverIDs: [UUID] = [],
        skills: (any SkillStore)? = nil,
        inference: (any InferenceServing)? = nil,
        imageSeed: UInt64 = 42,
        videoSeed: UInt64 = 43,
        withFolder: Bool = true
    ) throws -> ToolSession {
        try ToolSession(
            workingFolder: withFolder ? sandbox.work : nil,
            sessionType: type,
            privacyMode: privacy,
            permissionStore: store,
            servers: servers,
            serverIDs: serverIDs,
            skills: skills,
            inference: inference,
            imageSeed: { imageSeed },
            videoSeed: { videoSeed },
            limits: limits,
            shell: shell,
            clock: clock,
            askPermission: prompter.ask
        )
    }

    /// Runs a call built from a tool name and arguments.
    func run(_ tool: String, _ arguments: [String: JSONValue] = [:], id: String = "call-1") async -> ToolResult {
        await execute(ToolCall(id: id, name: tool, arguments: arguments))
    }
}

extension ToolResult {
    /// The result's lines, for comparing listings.
    var lines: [String] { content.components(separatedBy: "\n") }
}
