import Foundation
import Synchronization
import Testing

@testable import MCPClient

/// The queue between the thread that reads a server and the task that handles what it
/// wrote. A thread of the test's own stands in for the reading thread; wherever a test
/// needs it to have reached some point, it waits for the backlog to say so.
@Suite("Event backlog", .timeLimit(.minutes(1)))
struct EventBacklogTests {
    /// Adds lines from a thread of its own, counting those that have been taken in.
    final class Producer: Sendable {
        private let added = Mutex(0)

        /// How many of the lines `add` has returned for.
        var count: Int { added.withLock { $0 } }

        /// Adds each line in turn and then, if asked, says that no more will come.
        func add(_ lines: [String], to backlog: EventBacklog, finishing: Bool = false) {
            Thread.detachNewThread { [self] in
                for line in lines {
                    backlog.add(.line(line))
                    added.withLock { $0 += 1 }
                }
                if finishing { backlog.finish() }
            }
        }
    }

    @Test("Adding waits while as many lines as the limit wait, goes on as each is taken, and loses none")
    func lineLimit() async throws {
        let backlog = EventBacklog(maxLines: 2, maxBytes: 1_000)
        let producer = Producer()
        producer.add(["1", "2", "3", "4"], to: backlog, finishing: true)
        try await waitUntil { backlog.isProducerWaiting }
        #expect(producer.count == 2)
        #expect(backlog.count == 2)

        #expect(await backlog.next() == .line("1"))
        try await waitUntil { backlog.isProducerWaiting }
        #expect(producer.count == 3)
        #expect(backlog.count == 2)

        #expect(await backlog.next() == .line("2"))
        #expect(await backlog.next() == .line("3"))
        #expect(await backlog.next() == .line("4"))
        // What waited was handed out before the end, and the end stays the end.
        #expect(await backlog.next() == nil)
        #expect(await backlog.next() == nil)
        #expect(producer.count == 4)
    }

    @Test("Adding waits while the lines waiting come to the byte limit; the line that reaches it is taken whole")
    func byteLimit() async throws {
        let backlog = EventBacklog(maxLines: 100, maxBytes: 10)
        let producer = Producer()
        // Characters of more than one byte count as their bytes: "éé" is four.
        producer.add(["12345678", "éé", "after"], to: backlog)
        try await waitUntil { backlog.isProducerWaiting }
        // Eight bytes were under the limit, so the second line went in and made twelve.
        #expect(producer.count == 2)

        #expect(await backlog.next() == .line("12345678"))
        try await waitUntil { producer.count == 3 }
        #expect(!backlog.isProducerWaiting)
        #expect(await backlog.next() == .line("éé"))
        #expect(await backlog.next() == .line("after"))
        #expect(backlog.count == 0)
    }

    @Test("A notice of an oversized line takes a place in the backlog and no bytes")
    func oversizedLines() async {
        let backlog = EventBacklog(maxLines: 100, maxBytes: 1)
        backlog.add(.oversizedLine)
        backlog.add(.oversizedLine)
        backlog.add(.line("x"))
        #expect(backlog.count == 3)
        #expect(await backlog.next() == .oversizedLine)
        #expect(await backlog.next() == .oversizedLine)
        #expect(await backlog.next() == .line("x"))
    }

    @Test("An event goes straight to a consumer that is waiting, and the end does too")
    func waitingConsumer() async throws {
        let backlog = EventBacklog(maxLines: 2, maxBytes: 1_000)
        let first = Task { await backlog.next() }
        try await waitUntil { backlog.isConsumerWaiting }
        backlog.add(.line("handed over"))
        #expect(await first.value == .line("handed over"))
        #expect(backlog.count == 0)

        let second = Task { await backlog.next() }
        try await waitUntil { backlog.isConsumerWaiting }
        backlog.finish()
        #expect(await second.value == nil)
        #expect(!backlog.isConsumerWaiting)
    }

    @Test("With no room at all, an event still passes from hand to hand")
    func noRoom() async throws {
        let backlog = EventBacklog(maxLines: 0, maxBytes: 0)
        let producer = Producer()
        producer.add(["only"], to: backlog)
        try await waitUntil { backlog.isProducerWaiting }
        #expect(backlog.count == 0)
        #expect(await backlog.next() == .line("only"))
        #expect(producer.count == 1)
    }

    @Test("Closing drops what waits and what comes after, and lets a held reading thread go")
    func closing() async throws {
        let backlog = EventBacklog(maxLines: 1, maxBytes: 1_000)
        let producer = Producer()
        producer.add(["1", "2", "3"], to: backlog)
        try await waitUntil { backlog.isProducerWaiting }
        #expect(producer.count == 1)

        backlog.close()
        try await waitUntil { producer.count == 3 }
        #expect(backlog.count == 0)
        #expect(!backlog.isProducerWaiting)
        #expect(await backlog.next() == nil)
        // Closing again, and the end after it, change nothing.
        backlog.close()
        backlog.finish()
        #expect(await backlog.next() == nil)
    }

    @Test("Closing gives a waiting consumer the end")
    func closingUnderAConsumer() async throws {
        let backlog = EventBacklog(maxLines: 1, maxBytes: 1_000)
        let taking = Task { await backlog.next() }
        try await waitUntil { backlog.isConsumerWaiting }
        backlog.close()
        #expect(await taking.value == nil)
    }

    @Test("A consumer whose task is cancelled gets the end, and the backlog is closed")
    func cancelledConsumer() async throws {
        let backlog = EventBacklog(maxLines: 1, maxBytes: 1_000)
        let taking = Task { await backlog.next() }
        try await waitUntil { backlog.isConsumerWaiting }
        taking.cancel()
        #expect(await taking.value == nil)
        // Nothing is held for a consumer that has gone.
        backlog.add(.line("late"))
        #expect(backlog.count == 0)

        // Cancelled before it asked: the same.
        let other = EventBacklog(maxLines: 1, maxBytes: 1_000)
        other.add(.line("waiting"))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await other.next()
        }
        #expect(await cancelled.value == nil)
        #expect(other.count == 0)
    }
}
