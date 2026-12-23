import Foundation

/// The service's view of an injected clock: time elapsed since the service was created, and
/// a sleep. Erasing the clock here keeps `InferenceService` non-generic while tests still
/// drive every timing with a manual clock.
struct MonotonicTime: Sendable {
    let now: @Sendable () -> Duration
    let sleep: @Sendable (Duration) async throws -> Void

    init<C: Clock<Duration>>(_ clock: C) {
        let origin = clock.now
        now = { origin.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
    }
}

extension Duration {
    /// This duration as fractional seconds.
    var inSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) * 1e-18
    }

    /// This duration as fractional milliseconds.
    var inMilliseconds: Double { inSeconds * 1000 }
}
