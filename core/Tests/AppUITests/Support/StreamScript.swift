import Foundation
import Observation
import Synchronization
import Testing

/// A stream a test feeds by hand, with a handshake instead of sleeps.
///
/// The stream is pull-driven: the consumer asks for an element, and `send` returns only once
/// the consumer has come back to ask for the *next* one, which means it has finished
/// processing the element just sent. So after `await script.send(x)` the test can assert on
/// the effects of `x` deterministically.
final class StreamScript<Element: Sendable>: Sendable {
    private typealias Consumer = CheckedContinuation<Element?, Never>
    private typealias Waiter = CheckedContinuation<Void, Never>

    private struct State {
        /// Elements not yet pulled. `nil` ends the stream.
        var queue: [Element?] = []
        /// The consumer, when it is waiting for an element. Only set while `queue` is empty.
        var consumer: Consumer?
        /// How many times the consumer has asked for an element.
        var demands = 0
        var sent = 0
        var isDone = false
        var waiters: [(demands: Int, continuation: Waiter)] = []

        mutating func takeReadyWaiters() -> [Waiter] {
            let ready = waiters.filter { isDone || demands >= $0.demands }
            waiters.removeAll { isDone || demands >= $0.demands }
            return ready.map(\.continuation)
        }
    }

    private let state = Mutex(State())

    /// The stream to hand to the code under test. Call once per script.
    func stream() -> AsyncStream<Element> {
        AsyncStream(unfolding: { await self.next() })
    }

    /// Queue an element without waiting for the consumer.
    func push(_ element: Element) {
        _ = enqueue(element)
    }

    /// Hand over an element and wait until the consumer has processed it.
    ///
    /// There is no time limit here. Every test in this bundle runs on the main actor, side
    /// by side with the others, so how long the consumer takes to get its turn says nothing
    /// about whether it is coming: on a busy machine it has taken well over ten seconds.
    /// If nothing ever consumes the element (the code under test never asked for the
    /// stream, say), the wait ends when the test is cancelled, which is what the suite's
    /// time limit does (`Trait.hangBackstop`), and is recorded as a failure here.
    func send(_ element: Element, sourceLocation: SourceLocation = #_sourceLocation) async {
        let target = enqueue(element) + 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: Waiter) in
                let ready = state.withLock { state in
                    if state.demands >= target || state.isDone { return true }
                    state.waiters.append((target, continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            // Ends the stream, which lets go of this wait and of every later one.
            let waiters = state.withLock { state in
                state.isDone = true
                return state.takeReadyWaiters()
            }
            waiters.forEach { $0.resume() }
        }
        if Task.isCancelled, state.withLock({ $0.demands < target }) {
            Issue.record("Nothing consumed the element sent to the stream.", sourceLocation: sourceLocation)
        }
    }

    /// End the stream after everything already queued.
    func finish() {
        _ = enqueue(nil)
    }

    /// How many times the consumer has asked for an element so far.
    var demands: Int { state.withLock { $0.demands } }

    /// Delivers to a waiting consumer or queues. Returns how many real elements have been sent.
    private func enqueue(_ element: Element?) -> Int {
        let (sent, consumer, waiters) = state.withLock { state -> (Int, Consumer?, [Waiter]) in
            if element != nil { state.sent += 1 }
            guard let consumer = state.consumer else {
                state.queue.append(element)
                return (state.sent, nil, [])
            }
            state.consumer = nil
            if element == nil { state.isDone = true }
            return (state.sent, consumer, state.takeReadyWaiters())
        }
        consumer?.resume(returning: element)
        waiters.forEach { $0.resume() }
        return sent
    }

    private func next() async -> Element? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: Consumer) in
                let (deliver, element, waiters) = state.withLock { state -> (Bool, Element?, [Waiter]) in
                    state.demands += 1
                    if !state.queue.isEmpty {
                        let element = state.queue.removeFirst()
                        if element == nil { state.isDone = true }
                        return (true, element, state.takeReadyWaiters())
                    }
                    if state.isDone {
                        return (true, nil, state.takeReadyWaiters())
                    }
                    state.consumer = continuation
                    return (false, nil, state.takeReadyWaiters())
                }
                if deliver { continuation.resume(returning: element) }
                waiters.forEach { $0.resume() }
            }
        } onCancel: {
            let (consumer, waiters) = state.withLock { state -> (Consumer?, [Waiter]) in
                state.isDone = true
                let consumer = state.consumer
                state.consumer = nil
                return (consumer, state.takeReadyWaiters())
            }
            consumer?.resume(returning: nil)
            waiters.forEach { $0.resume() }
        }
    }
}

/// Holds a fake's call until the test lets it through, and lets the test wait for the call
/// to arrive.
final class Gate: Sendable {
    private struct State {
        var isOpen = false
        var arrivals = 0
        var held: [CheckedContinuation<Void, Never>] = []
        var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    /// Called by the fake: suspends until `open()`.
    func pass() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let (proceed, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
                state.arrivals += 1
                defer { state.arrivalWaiters = [] }
                if state.isOpen { return (true, state.arrivalWaiters) }
                state.held.append(continuation)
                return (false, state.arrivalWaiters)
            }
            if proceed { continuation.resume() }
            waiters.forEach { $0.resume() }
        }
    }

    /// Called by the test: suspends until a call is waiting at the gate.
    func arrival() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let arrived = state.withLock { state in
                if state.arrivals > 0 { return true }
                state.arrivalWaiters.append(continuation)
                return false
            }
            if arrived { continuation.resume() }
        }
    }

    func open() {
        let held = state.withLock { state in
            state.isOpen = true
            defer { state.held = [] }
            return state.held
        }
        held.forEach { $0.resume() }
    }
}

/// Waits for a condition that depends on work the test has no handle on. Polls by yielding,
/// never by sleeping.
///
/// There is no time limit here, for the reason given at `StreamScript.send`: the tests of
/// this bundle share the main actor, so a turn that needs a handful of main-actor hops can
/// wait a long time behind the others, and longer on a busy machine. A condition that
/// never becomes true ends the wait when the test is cancelled, which is what the suite's
/// time limit does (`Trait.hangBackstop`), and is recorded as a failure here.
@MainActor
func eventually(
    _ comment: Comment? = nil,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @MainActor () -> Bool
) async {
    while !condition() {
        guard !Task.isCancelled else {
            Issue.record(comment ?? "The condition never became true.", sourceLocation: sourceLocation)
            return
        }
        await Task.yield()
    }
}

extension Trait where Self == TimeLimitTrait {
    /// What turns a test that hangs into a failure. Every suite in this target has it
    /// (`SuiteTimeLimitTests` checks).
    ///
    /// It is not a limit on how long one test should take. The tests of this bundle all
    /// run on the main actor and are started together, so each one is finished only when
    /// the main actor has got through most of the others' work too: a test's time is
    /// close to the whole target's, which is half a minute on a quiet machine and has been
    /// measured at over a minute on a busy one. The one-minute limit some suites had was
    /// exceeded by dozens of correct tests in a single run. This limit is set far beyond
    /// the whole target's time, so that only a test that would never end reaches it.
    ///
    /// The waits in the test support (`eventually`, `StreamScript.send`) have no limits of
    /// their own; they end when this one cancels the test.
    static var hangBackstop: Self { .timeLimit(.minutes(10)) }
}

/// Counts how many times observable state read by `read` changed.
@MainActor
final class ChangeCounter {
    private(set) var count = 0

    func observe(_ read: @escaping @MainActor @Sendable () -> Void) {
        withObservationTracking {
            read()
        } onChange: {
            Task { @MainActor in
                self.count += 1
                self.observe(read)
            }
        }
    }
}
