import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("FrameTicker and StreamBuffer", .hangBackstop)
struct FrameTickerTests {
    @MainActor
    final class Counter {
        var value = 0
    }

    @Test("Scheduling twice before the frame fires once")
    func coalesces() async {
        let ticker = TimerFrameTicker(interval: .milliseconds(1))
        let counter = Counter()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ticker.schedule {
                counter.value += 1
                continuation.resume()
            }
            ticker.schedule { counter.value += 100 }
        }
        #expect(counter.value == 1)

        // Once it has fired, it can be scheduled again.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ticker.schedule {
                counter.value += 1
                continuation.resume()
            }
        }
        #expect(counter.value == 2)
    }

    @Test("A cancelled callback never runs")
    func cancel() async {
        let ticker = TimerFrameTicker(interval: .milliseconds(1))
        let counter = Counter()
        ticker.schedule { counter.value += 100 }
        ticker.cancel()
        ticker.cancel()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ticker.schedule {
                counter.value += 1
                continuation.resume()
            }
        }
        #expect(counter.value == 1)
    }

    @Test("The default interval is one frame at 60 Hz")
    func defaultInterval() async {
        let ticker = TimerFrameTicker()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ticker.schedule { continuation.resume() }
        }
    }

    @Test("The buffer hands back everything once")
    func buffer() {
        var buffer = StreamBuffer()
        #expect(buffer.isEmpty)
        #expect(buffer.drain() == nil)

        buffer.appendText("Hello")
        buffer.appendText(", world")
        buffer.appendThinking("hm")
        #expect(!buffer.isEmpty)
        let drained = buffer.drain()
        #expect(drained?.text == "Hello, world")
        #expect(drained?.thinking == "hm")
        #expect(buffer.isEmpty)
        #expect(buffer.drain() == nil)

        buffer.appendThinking("only thinking")
        #expect(buffer.drain()?.text == "")
    }
}
