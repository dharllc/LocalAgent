import Foundation

/// The time of day and a sleep, as the organizer sees them. The system's in the app and the
/// command-line tool; tests give a clock they move by hand, so nothing waits for real.
public struct OrganizerClock: Sendable {
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.now = now
        self.sleep = sleep
    }

    public static let system = OrganizerClock(now: { Date() }, sleep: { try await Task.sleep(for: $0) })
}
