import AppCore
import CoreGraphics
import Testing

@testable import AppUI

/// Holds the state under test, so its mutating `update` can be called inside `#expect`.
@MainActor
private final class Scroller {
    private var state = TranscriptScrollState()

    var isPinned: Bool { state.isPinned }

    func update(_ metrics: ScrollMetrics) -> Bool {
        state.update(metrics)
    }

    func pin() {
        state.pin()
    }
}

@MainActor
@Suite("Transcript scrolling", .hangBackstop)
struct TranscriptScrollStateTests {
    /// A 500-point-tall transcript showing the part of the content that ends at `bottom`.
    private func metrics(content: CGFloat, bottom: CGFloat, container: CGFloat = 500) -> ScrollMetrics {
        ScrollMetrics(contentHeight: content, visibleMaxY: bottom, containerHeight: container)
    }

    @Test("A transcript starts pinned and scrolls to its end when content first appears")
    func initial() {
        let state = Scroller()
        #expect(state.isPinned)
        #expect(state.update(metrics(content: 2000, bottom: 500)))
        #expect(state.isPinned)
    }

    @Test("While pinned, new text is followed")
    func follows() {
        let state = Scroller()
        _ = state.update(metrics(content: 2000, bottom: 500))
        // The view scrolled to the end as asked: nothing more to do.
        #expect(!state.update(metrics(content: 2000, bottom: 2000)))
        #expect(state.isPinned)
        // A line of text arrives.
        #expect(state.update(metrics(content: 2020, bottom: 2000)))
        #expect(!state.update(metrics(content: 2020, bottom: 2020)))
        // Being a few points short of the end still counts as being there.
        #expect(!state.update(metrics(content: 2020, bottom: 2000)))
        #expect(state.update(metrics(content: 2060, bottom: 2000)))
    }

    @Test("After the user scrolls up, new text is not followed, until they return to the end")
    func userScrollsUp() {
        let state = Scroller()
        _ = state.update(metrics(content: 2000, bottom: 2000))
        #expect(!state.update(metrics(content: 2000, bottom: 1200)))
        #expect(!state.isPinned)
        #expect(!state.update(metrics(content: 2040, bottom: 1200)))
        #expect(!state.update(metrics(content: 2080, bottom: 1200)))

        #expect(!state.update(metrics(content: 2080, bottom: 2080)))
        #expect(state.isPinned)
        #expect(state.update(metrics(content: 2120, bottom: 2080)))
    }

    @Test("Scrolling up in the same frame as new text arrives still lets go")
    func scrollAndGrowthTogether() {
        let state = Scroller()
        _ = state.update(metrics(content: 2000, bottom: 2000))
        #expect(!state.update(metrics(content: 2040, bottom: 1500)))
        #expect(!state.isPinned)
    }

    @Test("Resizing the window while pinned stays at the end")
    func resize() {
        let state = Scroller()
        _ = state.update(metrics(content: 2000, bottom: 2000))
        #expect(state.update(metrics(content: 2000, bottom: 1900, container: 400)))
        #expect(state.isPinned)

        // Not pinned: a resize changes nothing.
        _ = state.update(metrics(content: 2000, bottom: 1000, container: 400))
        #expect(!state.update(metrics(content: 2000, bottom: 1100, container: 500)))
        #expect(!state.isPinned)
    }

    @Test("Removing content, as regenerate does, pins if the end is in view")
    func shrink() {
        let state = Scroller()
        _ = state.update(metrics(content: 2000, bottom: 1000))
        _ = state.update(metrics(content: 2000, bottom: 1000))
        #expect(!state.isPinned)
        #expect(!state.update(metrics(content: 1000, bottom: 1000)))
        #expect(state.isPinned)
    }

    @Test("Sending a message pins the transcript again")
    func pin() {
        let state = Scroller()
        _ = state.update(metrics(content: 2000, bottom: 2000))
        _ = state.update(metrics(content: 2000, bottom: 1000))
        #expect(!state.isPinned)
        state.pin()
        #expect(state.isPinned)

        // The view heads for the end, however far away it was, and then follows as usual.
        #expect(state.update(metrics(content: 2100, bottom: 1000)))
        #expect(state.update(metrics(content: 2100, bottom: 1600)))
        #expect(state.isPinned)
        #expect(!state.update(metrics(content: 2100, bottom: 2100)))
        #expect(state.update(metrics(content: 2140, bottom: 2100)))
        #expect(!state.update(metrics(content: 2140, bottom: 1000)))
        #expect(!state.isPinned)
    }

    @Test("The chat asks the view to scroll only when it should follow")
    func chatFollows() async {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        #expect(chat.scrollToBottomToken == 0)
        chat.transcriptGeometryChanged(metrics(content: 2000, bottom: 500))
        #expect(chat.scrollToBottomToken == 1)
        chat.transcriptGeometryChanged(metrics(content: 2000, bottom: 2000))
        #expect(chat.scrollToBottomToken == 1)

        // The user scrolls up, then sends: the transcript jumps to the end and follows again.
        chat.transcriptGeometryChanged(metrics(content: 2000, bottom: 1000))
        chat.transcriptGeometryChanged(metrics(content: 2040, bottom: 1000))
        #expect(chat.scrollToBottomToken == 1)
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started)
        #expect(chat.scrollToBottomToken == 2)
        chat.transcriptGeometryChanged(metrics(content: 2100, bottom: 1000))
        #expect(chat.scrollToBottomToken == 3)
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }
}
