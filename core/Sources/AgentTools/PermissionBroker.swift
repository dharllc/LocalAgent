import AppCore
import Synchronization

/// Carries a tool session's permission questions to whoever answers them, and the answers
/// back.
///
/// A `ToolSession` asks through a closure and waits for it to return. A window cannot
/// answer inside a closure: it shows the request and the user clicks a button some time
/// later. The broker is the piece between the two. The session's closure parks here; the
/// request is announced (the tool loop turns it into an event); and ``answer(_:to:)``
/// lets the session carry on.
///
/// Stopping needs nothing extra: when the task running the call is cancelled the question
/// is withdrawn, and the session ignores whatever answer a withdrawn question got.
final class PermissionBroker: Sendable {
    private struct Waiting {
        let request: PermissionRequest
        let decision: CheckedContinuation<PermissionDecision, Never>
    }

    private struct State {
        /// Oldest first. A session runs one call at a time, so there is at most one.
        var waiting: [Waiting] = []
        var announce: (@Sendable (PermissionRequest) -> Void)?
    }

    private let state = Mutex(State())

    /// What to give `ToolSession` as its `askPermission`.
    var prompt: PermissionPrompt {
        { request in await self.ask(request) }
    }

    /// The requests waiting for an answer, oldest first.
    var pending: [PermissionRequest] {
        state.withLock { $0.waiting.map(\.request) }
    }

    /// Sets what is told about each new request. It is called once per request, before the
    /// request can be answered.
    func onRequest(_ announce: @escaping @Sendable (PermissionRequest) -> Void) {
        state.withLock { $0.announce = announce }
    }

    /// Answers the request for a call.
    ///
    /// - Returns: False when no request for that call is waiting: it was answered already,
    ///   or withdrawn because the call was stopped.
    @discardableResult
    func answer(_ decision: PermissionDecision, to callID: String) -> Bool {
        let waiting = state.withLock { state -> Waiting? in
            guard let index = state.waiting.firstIndex(where: { $0.request.callID == callID }) else { return nil }
            return state.waiting.remove(at: index)
        }
        waiting?.decision.resume(returning: decision)
        return waiting != nil
    }

    private func ask(_ request: PermissionRequest) async -> PermissionDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { decision in
                let announce = state.withLock { state -> (@Sendable (PermissionRequest) -> Void)? in
                    // Stopped before the question could be put: there is nobody to wait for.
                    // (A stop that comes later finds the question below and withdraws it.)
                    if Task.isCancelled {
                        decision.resume(returning: .deny)
                        return nil
                    }
                    state.waiting.append(Waiting(request: request, decision: decision))
                    return state.announce
                }
                announce?(request)
            }
        } onCancel: {
            // The answer does not matter: the session does not act on it once stopped.
            answer(.deny, to: request.callID)
        }
    }
}
