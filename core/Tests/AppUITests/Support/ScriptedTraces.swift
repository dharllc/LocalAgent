import AppCore
import Foundation
import Persistence
import Synchronization

/// Reads traces from the chats a test hands it, and can hold a read until the test lets it
/// go: what stands for the database behind Copy Trace.
final class ScriptedTraces: ChatTraceReading {
    private struct State {
        var sources: [UUID: ChatTraceSource] = [:]
        var failure: (any Error)?
        var isHolding = false
        var waiting: [CheckedContinuation<Void, Never>] = []
        var reads: [UUID] = []
    }

    private let state = Mutex(State())

    /// What reading the chat gives from now on.
    func set(_ source: ChatTraceSource) {
        state.withLock { $0.sources[source.chat.id] = source }
    }

    /// Every read fails with `error` from now on, or none does again.
    func fail(with error: (any Error)?) {
        state.withLock { $0.failure = error }
    }

    /// Reads wait from now on until ``release()``.
    func hold() {
        state.withLock { $0.isHolding = true }
    }

    /// Lets every waiting read go on, and the next ones not wait.
    func release() {
        let waiting = state.withLock { state in
            state.isHolding = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for read in waiting { read.resume() }
    }

    /// The chats asked for, in order.
    var reads: [UUID] { state.withLock { $0.reads } }

    /// How many reads are waiting to be let go.
    var held: Int { state.withLock { $0.waiting.count } }

    func traceSource(forChatID id: UUID) async throws -> ChatTraceSource? {
        await withCheckedContinuation { read in
            let goesOn = state.withLock { state in
                state.reads.append(id)
                guard state.isHolding else { return true }
                state.waiting.append(read)
                return false
            }
            if goesOn { read.resume() }
        }
        return try state.withLock { state in
            if let failure = state.failure { throw failure }
            return state.sources[id]
        }
    }
}
