import AppCore
import Foundation
import Synchronization

@testable import ModelCatalog

/// A watcher the test drives by hand.
final class FakeWatcher: FolderWatching {
    private struct State {
        var watched: [[URL]] = []
        var onChange: (@Sendable () -> Void)?
        var stopCount = 0
    }

    private let state = Mutex(State())

    func watch(_ folders: [URL], onChange: @escaping @Sendable () -> Void) {
        state.withLock {
            $0.watched.append(folders)
            $0.onChange = onChange
        }
    }

    func stop() {
        state.withLock {
            $0.stopCount += 1
            $0.onChange = nil
        }
    }

    /// Reports a change, as the real watcher would after something changed on disk.
    func fire() {
        state.withLock { $0.onChange }?()
    }

    /// Every folder set passed to `watch`, in order.
    var watched: [[URL]] { state.withLock { $0.watched } }
    var stopCount: Int { state.withLock { $0.stopCount } }
}

/// Stands in for the scanner: returns whatever the test set, and counts calls.
final class ScanStub: Sendable {
    private struct State {
        var result: [ModelDescriptor] = []
        var scannedFolders: [[URL]] = []
        var ranOnMainThread = false
    }

    private let state = Mutex(State())

    init(_ result: [ModelDescriptor] = []) {
        setResult(result)
    }

    func setResult(_ result: [ModelDescriptor]) {
        state.withLock { $0.result = result }
    }

    func scan(_ folders: [URL]) -> [ModelDescriptor] {
        state.withLock {
            $0.scannedFolders.append(folders)
            $0.ranOnMainThread = $0.ranOnMainThread || Thread.isMainThread
            return $0.result
        }
    }

    var count: Int { state.withLock { $0.scannedFolders.count } }
    var scannedFolders: [[URL]] { state.withLock { $0.scannedFolders } }
    var ranOnMainThread: Bool { state.withLock { $0.ranOnMainThread } }
}

/// Counts calls from any thread.
final class Counter: Sendable {
    private let count = Mutex(0)

    func increment() {
        count.withLock { $0 += 1 }
    }

    var value: Int { count.withLock { $0 } }
}

/// Says when it has been released. Captured by a closure, it says when everything that
/// held the closure has let go of it.
final class Farewell: Sendable {
    private let continuation: AsyncStream<Never>.Continuation

    private init(_ continuation: AsyncStream<Never>.Continuation) {
        self.continuation = continuation
    }

    deinit {
        continuation.finish()
    }

    /// A stream that ends when the object is released, and the object. Keep no other
    /// reference to the object than the one whose release is to be waited for.
    static func make() -> (released: AsyncStream<Never>, farewell: Farewell) {
        let (stream, continuation) = AsyncStream<Never>.makeStream()
        return (stream, Farewell(continuation))
    }
}

/// Records values from any thread, in order.
final class Log<Element: Sendable>: Sendable {
    private let entries = Mutex<[Element]>([])

    func append(_ element: Element) {
        entries.withLock { $0.append(element) }
    }

    var values: [Element] { entries.withLock { $0 } }
}

/// Gathers everything a stream emits, on a background task.
final class Collector<Element: Sendable>: Sendable {
    private struct State {
        var values: [Element] = []
        var isFinished = false
    }

    private let state = Mutex(State())
    private let task = Mutex<Task<Void, Never>?>(nil)

    init(_ stream: AsyncStream<Element>) {
        let task = Task { [weak self] in
            for await value in stream {
                self?.state.withLock { $0.values.append(value) }
            }
            self?.state.withLock { $0.isFinished = true }
        }
        self.task.withLock { $0 = task }
    }

    var values: [Element] { state.withLock { $0.values } }
    /// True once the stream has ended.
    var isFinished: Bool { state.withLock { $0.isFinished } }

    /// Stops consuming, which ends the stream from the consumer's side.
    func cancel() {
        task.withLock { $0 }?.cancel()
    }
}

/// Polls until `condition` holds or `timeout` passes. Returns whether it held.
func eventually(
    timeout: Duration = .seconds(20),
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

/// Makes one more change on disk every so often until `condition` holds, so the test does
/// not depend on the exact moment the watcher starts listening.
func changing(
    timeout: Duration = .seconds(30),
    _ change: (Int) throws -> Void,
    until condition: @Sendable () -> Bool
) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    var round = 0
    while ContinuousClock.now < deadline {
        try change(round)
        round += 1
        if await eventually(timeout: .milliseconds(500), condition) { return true }
    }
    return false
}

/// An architecture check the test answers by hand: each question waits until the test
/// answers it, which holds the scan that asked in the middle of its work.
final class ArchitectureGate: Sendable {
    private struct State {
        var asked: [String] = []
        var waiting: [CheckedContinuation<Bool, Never>?] = []
    }

    private let state = Mutex(State())

    /// The check to hand to the catalog.
    func isSupported(_ modelType: String) async -> Bool {
        await withCheckedContinuation { continuation in
            state.withLock {
                $0.asked.append(modelType)
                $0.waiting.append(continuation)
            }
        }
    }

    /// Every type asked about so far, in order, answered or not.
    var asked: [String] { state.withLock { $0.asked } }

    /// Answers one question, counted in the order they were asked, and lets its scan go on.
    func answer(_ index: Int, supported: Bool = true) {
        let continuation = state.withLock { state in
            let continuation = state.waiting[index]
            state.waiting[index] = nil
            return continuation
        }
        continuation?.resume(returning: supported)
    }
}

/// A made-up model. With a `modelType` it is one the catalog asks the engine about.
func descriptor(_ repoID: String, available: Bool = true, modelType: String? = nil) -> ModelDescriptor {
    ModelDescriptor(
        ref: ModelRef(sourceFolder: "/models", repoID: repoID, revision: "rev1"),
        directory: URL(fileURLWithPath: "/models/\(repoID)", isDirectory: true),
        format: available ? .mlx : .gguf,
        availability: available ? .available : .unavailable(reason: ModelScanner.ggufReason),
        modelType: modelType
    )
}
