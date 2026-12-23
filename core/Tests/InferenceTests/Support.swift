import AppCore
import Foundation
import Synchronization
import Testing

@testable import Inference

/// A clock that only moves when a test moves it, so nothing in these tests waits on real time.
final class TestClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        let id: Int
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var nextID = 0
        var sleepers: [Sleeper] = []
        /// Sleeps cancelled before they were registered.
        var cancelled: Set<Int> = []
        var sleeperWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>]? in
                    if state.cancelled.remove(id) != nil {
                        continuation.resume(throwing: CancellationError())
                        return nil
                    }
                    if deadline <= state.now {
                        continuation.resume()
                        return nil
                    }
                    state.sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    let waiters = state.sleeperWaiters
                    state.sleeperWaiters = []
                    return waiters
                }
                for waiter in waiters ?? [] { waiter.resume() }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else {
                    state.cancelled.insert(id)
                    return nil
                }
                return state.sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time forward and wakes every sleeper whose deadline has passed.
    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now.advanced(by: duration)
            let due = state.sleepers.filter { $0.deadline <= state.now }
            state.sleepers.removeAll { $0.deadline <= state.now }
            return due
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Returns once some task is sleeping on this clock.
    func waitForSleeper() async {
        await withCheckedContinuation { continuation in
            let isSleeping = state.withLock { state in
                if state.sleepers.isEmpty { state.sleeperWaiters.append(continuation) }
                return !state.sleepers.isEmpty
            }
            if isSleeping { continuation.resume() }
        }
    }
}

struct Boom: Error {}

enum Fixture {
    static func model(
        _ repo: String = "org/model",
        contextLength: Int? = 4096,
        availability: ModelAvailability = .available,
        hasDirectory: Bool = true,
        hasChatTemplate: Bool = true,
        supportsTools: Bool = false,
        supportsImages: Bool = false
    ) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: repo, revision: "abc"),
            directory: hasDirectory ? URL(fileURLWithPath: "/models/\(repo)") : nil,
            format: .mlx,
            availability: availability,
            hasChatTemplate: hasChatTemplate,
            supportsTools: supportsTools,
            supportsImages: supportsImages,
            contextLength: contextLength
        )
    }

    static func request(
        _ conversationID: UUID = UUID(),
        _ text: String = "Hi",
        settings: GenerationSettings = GenerationSettings()
    ) -> GenerationRequest {
        GenerationRequest(
            conversationID: conversationID,
            messages: [ChatMessage(role: .user, content: text)],
            settings: settings
        )
    }
}

typealias Events = AsyncStream<GenerationEvent>.Iterator

/// Reads events up to and including the first one that matches.
func events(from iterator: inout Events, through match: (GenerationEvent) -> Bool) async -> [GenerationEvent] {
    var seen: [GenerationEvent] = []
    while let event = await iterator.next() {
        seen.append(event)
        if match(event) { break }
    }
    return seen
}

/// Reads every remaining event.
func remainingEvents(from iterator: inout Events) async -> [GenerationEvent] {
    await events(from: &iterator, through: { _ in false })
}

func allEvents(_ stream: AsyncStream<GenerationEvent>) async -> [GenerationEvent] {
    var iterator = stream.makeAsyncIterator()
    return await remainingEvents(from: &iterator)
}

/// Waits, without sleeping, for something another task is about to do.
func eventually(
    _ condition: @Sendable () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    for _ in 0..<500_000 {
        if await condition() { return }
        await Task.yield()
    }
    Issue.record("the condition never became true", sourceLocation: sourceLocation)
}

/// Gives other tasks plenty of chances to run, for asserting that something did not happen.
func settle() async {
    for _ in 0..<2_000 { await Task.yield() }
}

func isClose(_ value: Double?, _ expected: Double?) -> Bool {
    switch (value, expected) {
    case (nil, nil): true
    case (let value?, let expected?): abs(value - expected) <= 1e-6 * max(1, abs(expected))
    default: false
    }
}

extension GenerationEvent {
    var metrics: GenerationMetrics? {
        switch self {
        case .finished(let metrics): metrics
        case .failed(_, let metrics): metrics
        default: nil
        }
    }

    var isTerminal: Bool {
        switch self {
        case .finished, .failed: true
        default: false
        }
    }
}
