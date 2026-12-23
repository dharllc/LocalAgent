/// Decides how long to wait before rescanning after a watched folder changes.
///
/// A download writes to disk continuously for minutes. Rescanning on every change would be a
/// scan storm; waiting for the disk to go quiet would hide the model until the whole download
/// ended. So: rescan once changes have stopped for `quietPeriod`, but never later than
/// `maximumDelay` after the first change that has not been scanned yet.
struct RescanDebounce: Sendable, Equatable {
    let quietPeriod: Duration
    let maximumDelay: Duration
    /// When the oldest change not yet covered by a scan arrived.
    private(set) var firstPendingChange: ContinuousClock.Instant?

    init(quietPeriod: Duration, maximumDelay: Duration) {
        self.quietPeriod = quietPeriod
        self.maximumDelay = maximumDelay
    }

    /// Records a change seen at `now` and returns how long to wait from `now` before
    /// rescanning, provided no further change arrives first.
    mutating func recordChange(at now: ContinuousClock.Instant) -> Duration {
        let first = firstPendingChange ?? now
        firstPendingChange = first
        let untilDeadline = first.advanced(by: maximumDelay) - now
        return max(.zero, min(quietPeriod, untilDeadline))
    }

    /// Call when a scan has covered every change recorded so far.
    mutating func reset() {
        firstPendingChange = nil
    }
}
