import CoreGraphics

/// What the transcript's scroll view reports when it scrolls, grows, or is resized.
struct ScrollMetrics: Equatable, Sendable {
    /// Height of everything in the transcript.
    var contentHeight: CGFloat
    /// Bottom edge of the visible part, measured from the top of the content.
    var visibleMaxY: CGFloat
    /// Height of the scroll view itself.
    var containerHeight: CGFloat
}

/// Decides when the transcript follows new text.
///
/// The transcript stays pinned to the bottom while a response streams, unless the user has
/// scrolled up to read something; scrolling back to the bottom pins it again.
struct TranscriptScrollState: Equatable {
    /// How close to the bottom still counts as "at the bottom".
    static let threshold: CGFloat = 24

    private(set) var isPinned = true
    /// Set when the user sends a message, until the view has reached the bottom.
    private var isCatchingUp = false
    private var last = ScrollMetrics(contentHeight: 0, visibleMaxY: 0, containerHeight: 0)

    /// Records the new geometry. Returns true when the view should scroll to the bottom.
    mutating func update(_ metrics: ScrollMetrics) -> Bool {
        defer { last = metrics }
        if isCatchingUp {
            // A message was just sent: head for the bottom wherever the view was, and keep
            // asking until it gets there.
            isCatchingUp = metrics.contentHeight - metrics.visibleMaxY > Self.threshold
            return isCatchingUp
        }
        if metrics.contentHeight > last.contentHeight {
            // Text arrived. Follow it if the user was at the bottom before it did; if they
            // scrolled away in the same frame, let them go.
            isPinned = last.contentHeight - metrics.visibleMaxY <= Self.threshold
            return isPinned
        }
        if metrics.containerHeight != last.containerHeight, isPinned {
            // The window was resized while pinned: stay at the bottom.
            return true
        }
        // The user scrolled, or content was removed.
        isPinned = metrics.contentHeight - metrics.visibleMaxY <= Self.threshold
        return false
    }

    /// The user sent a message: go to the bottom and stay there.
    mutating func pin() {
        isPinned = true
        isCatchingUp = true
    }
}
