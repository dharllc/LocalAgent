import Foundation

/// Waits until a file has stopped changing, so a screenshot is never read half written.
///
/// The file is looked at every `interval`. It has settled once its size and its
/// modification time were the same `matches` times in a row, with something in it. A file
/// that is still changing when `timeout` has passed is given up on for now.
public struct StabilityCheck: Hashable, Sendable {
    public var interval: Duration
    public var matches: Int
    public var timeout: Duration

    public init(interval: Duration = .milliseconds(400), matches: Int = 3, timeout: Duration = .seconds(30)) {
        self.interval = interval
        self.matches = matches
        self.timeout = timeout
    }

    /// The file as it was when it had settled.
    func settled(
        _ path: String,
        fileSystem: FileSystem,
        clock: OrganizerClock
    ) async throws(OrganizeFailure) -> FileStatus {
        var last: FileStatus?
        var streak = 0
        var waited = Duration.zero
        var settled: FileStatus?
        var isOver = false
        while settled == nil, !isOver {
            guard let current = fileSystem.status(path), current.kind == .file else { throw .vanished }
            let unchanged = last?.size == current.size && last?.modified == current.modified
            streak = current.size == 0 ? 0 : unchanged ? streak + 1 : 1
            if streak >= matches {
                settled = current
            } else if waited >= timeout {
                isOver = true
            } else {
                do { try await clock.sleep(interval) } catch { throw .cancelled }
                waited += interval
                last = current
            }
        }
        guard let settled else { throw .stillChanging }
        return settled
    }
}
