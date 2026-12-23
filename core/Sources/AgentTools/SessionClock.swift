/// The session's view of an injected clock: time elapsed since the session was created, and
/// a sleep. Erasing the clock here keeps the session non-generic while tests still drive
/// every time limit with a manual clock.
struct SessionClock: Sendable {
    let now: @Sendable () -> Duration
    let sleep: @Sendable (Duration) async throws -> Void

    init<C: Clock<Duration>>(_ clock: C) {
        let origin = clock.now
        now = { origin.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
    }
}
