import Dispatch
import Synchronization

/// What a server has written and the client has not yet handled: a queue with a limit,
/// between the thread that reads the server's output and the task that handles it.
///
/// When the limit is reached, ``add(_:)`` holds the reading thread. Nothing more is read
/// from the server, its pipe fills, and its own writes wait: a server that writes faster
/// than the client handles is slowed to the client's pace instead of filling the app's
/// memory. See docs/spec/mcp.md, "Limits and timeouts".
final class EventBacklog: Sendable {
    private struct State {
        var events: [MCPTransportEvent] = []
        /// The bytes of the lines in `events`.
        var bytes = 0
        /// Nothing more is added. What is waiting is still handed out.
        var isEnded = false
        /// The reading thread found the backlog full and waits for ``room``.
        var isProducerWaiting = false
        /// The consumer, waiting for something to be added. Only while `events` is empty.
        var consumer: CheckedContinuation<MCPTransportEvent?, Never>?
    }

    /// What ``next()`` found.
    private enum Taken {
        case event(MCPTransportEvent)
        case end
        case nothingYet
    }

    private let maxLines: Int
    private let maxBytes: Int
    private let state = Mutex(State())
    /// Signalled once for each time the reading thread found the backlog full.
    private let room = DispatchSemaphore(value: 0)

    /// - Parameters:
    ///   - maxLines: Nothing is added while this many events are waiting.
    ///   - maxBytes: Nor while the lines waiting come to this many bytes. The line that
    ///     reaches the limit is taken whole, so the most held is this and one line more.
    init(maxLines: Int, maxBytes: Int) {
        self.maxLines = maxLines
        self.maxBytes = maxBytes
    }

    // MARK: The reading thread

    /// Adds an event, first waiting, for as long as it takes, while the backlog is full.
    /// An event added after the end is dropped. Called from one thread.
    func add(_ event: MCPTransportEvent) {
        while !offer(event) { room.wait() }
    }

    /// Takes the event if there is room for it, if a consumer is waiting for one, or if
    /// it is to be dropped. Otherwise notes that the reading thread waits for room, and
    /// answers `false`.
    private func offer(_ event: MCPTransportEvent) -> Bool {
        let (isTaken, consumer): (Bool, CheckedContinuation<MCPTransportEvent?, Never>?) = state.withLock { state in
            if state.isEnded { return (true, nil) }
            if let consumer = state.consumer {
                state.consumer = nil
                return (true, consumer)
            }
            if state.events.count < maxLines, state.bytes < maxBytes {
                state.events.append(event)
                state.bytes += Self.size(of: event)
                return (true, nil)
            }
            state.isProducerWaiting = true
            return (false, nil)
        }
        consumer?.resume(returning: event)
        return isTaken
    }

    /// The server will write no more. What is waiting is still handed out, and then the end.
    func finish() {
        end(discarding: false)
    }

    // MARK: The consumer

    /// The oldest event, waiting for one when there is none. `nil` at the end. A consumer
    /// whose task is cancelled gets `nil`, and the backlog is closed.
    func next() async -> MCPTransportEvent? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let (taken, wakesProducer): (Taken, Bool) = state.withLock { state in
                    // Room was made, or a consumer now waits to be handed the next event.
                    let wakesProducer = state.isProducerWaiting
                    state.isProducerWaiting = false
                    if !state.events.isEmpty {
                        let event = state.events.removeFirst()
                        state.bytes -= Self.size(of: event)
                        return (.event(event), wakesProducer)
                    }
                    if state.isEnded { return (.end, wakesProducer) }
                    state.consumer = continuation
                    return (.nothingYet, wakesProducer)
                }
                if wakesProducer { room.signal() }
                switch taken {
                case .event(let event): continuation.resume(returning: event)
                case .end: continuation.resume(returning: nil)
                case .nothingYet: break
                }
            }
        } onCancel: {
            close()
        }
    }

    /// Nobody wants the rest. What is waiting is dropped, as is everything added from now
    /// on; a reading thread that is waiting for room is let go, and a waiting consumer
    /// gets the end.
    func close() {
        end(discarding: true)
    }

    private func end(discarding: Bool) {
        let (consumer, wakesProducer) = state.withLock { state in
            defer {
                state.consumer = nil
                state.isProducerWaiting = false
            }
            state.isEnded = true
            if discarding {
                state.events = []
                state.bytes = 0
            }
            return (state.consumer, state.isProducerWaiting)
        }
        if wakesProducer { room.signal() }
        consumer?.resume(returning: nil)
    }

    private static func size(of event: MCPTransportEvent) -> Int {
        switch event {
        case .line(let line): line.utf8.count
        case .oversizedLine: 0
        }
    }

    // MARK: For tests

    /// Events waiting to be taken.
    var count: Int { state.withLock { $0.events.count } }

    /// Whether the reading thread is being held because the backlog is full.
    var isProducerWaiting: Bool { state.withLock { $0.isProducerWaiting } }

    /// Whether a consumer is waiting for an event.
    var isConsumerWaiting: Bool { state.withLock { $0.consumer != nil } }
}
