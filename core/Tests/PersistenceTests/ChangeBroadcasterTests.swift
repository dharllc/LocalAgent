import Testing

@testable import Persistence

@Suite(.timeLimit(.minutes(1))) struct ChangeBroadcasterTests {
    @Test func aSubscriptionReceivesSignalsSentAfterItWasMade() async {
        let broadcaster = ChangeBroadcaster()
        broadcaster.notify()  // nobody listening: dropped

        var iterator = broadcaster.stream().makeAsyncIterator()
        broadcaster.notify()

        await expectSignal(&iterator)
    }

    @Test func aCancelledSubscriberIsForgotten() async {
        let broadcaster = ChangeBroadcaster()
        let stream = broadcaster.stream()
        #expect(broadcaster.subscriberCount == 1)

        let consumer = Task { await drain(stream) }
        consumer.cancel()

        #expect(await consumer.value == 0)
        #expect(broadcaster.subscriberCount == 0)
        broadcaster.notify()  // no one left to signal; must not crash
    }

    @Test func aSubscriptionThatIsDroppedIsForgotten() {
        let broadcaster = ChangeBroadcaster()
        do {
            _ = broadcaster.stream()
        }

        #expect(broadcaster.subscriberCount == 0)
    }

    @Test func releasingTheBroadcasterEndsItsSubscriptions() async {
        var broadcaster: ChangeBroadcaster? = ChangeBroadcaster()
        let first = broadcaster!.stream()
        let second = broadcaster!.stream()
        broadcaster!.notify()

        broadcaster = nil

        #expect(await drain(first) == 1)
        #expect(await drain(second) == 1)
    }

    @Test func aSubscriptionEndingAfterTheBroadcasterIsReleasedIsHarmless() async {
        var broadcaster: ChangeBroadcaster? = ChangeBroadcaster()
        let stream = broadcaster!.stream()
        broadcaster = nil

        // The stream's termination handler runs with the broadcaster already gone.
        #expect(await drain(stream) == 0)
    }
}
