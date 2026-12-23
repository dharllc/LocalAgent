import Foundation

/// Delivers at most one callback per display frame.
///
/// Streamed text is buffered as it arrives and only applied to observable state when the
/// ticker fires, so a fast model cannot flood the main thread with view updates. The real
/// implementation is `TimerFrameTicker`; tests drive a manual one.
@MainActor
public protocol FrameTicker: AnyObject {
    /// Run `action` on the next frame. While a callback is pending, further calls are
    /// ignored: one frame, one callback.
    func schedule(_ action: @escaping @MainActor () -> Void)

    /// Drop the pending callback, if any.
    func cancel()
}

/// A ticker that fires one frame interval after it is asked to.
@MainActor
public final class TimerFrameTicker: FrameTicker {
    private let interval: Duration
    private var pending: Task<Void, Never>?

    /// - Parameter interval: The frame interval. The default is one frame at 60 Hz.
    public init(interval: Duration = .nanoseconds(16_666_667)) {
        self.interval = interval
    }

    public func schedule(_ action: @escaping @MainActor () -> Void) {
        guard pending == nil else { return }
        let interval = interval
        pending = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            self?.pending = nil
            action()
        }
    }

    public func cancel() {
        pending?.cancel()
        pending = nil
    }
}
