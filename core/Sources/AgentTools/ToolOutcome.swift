import AppCore

/// How a tool call turned out, for its row in the transcript.
public enum ToolOutcome: String, Hashable, Sendable, CaseIterable {
    /// The call did what was asked.
    case succeeded
    /// The call did not do what was asked: it was malformed, it failed, or a command
    /// exited with a non-zero status or ran out of time.
    case failed
    /// The user refused permission.
    case denied
    /// The user pressed Stop before the call was run, or while it was running.
    case stopped
}

extension ToolRunOutcome {
    /// The word a `tool_runs` row has for an outcome. `malformed` is not among them: only
    /// the loop knows that a call was not run because it was not valid.
    init(_ outcome: ToolOutcome) {
        self =
            switch outcome {
            case .succeeded: .done
            case .failed: .error
            case .denied: .denied
            case .stopped: .stopped
            }
    }
}

extension ToolResult {
    /// How the call this result answers turned out.
    ///
    /// A result carries two flags, error and denied. Whether the call was stopped is read
    /// from its text, which only this module writes: the same constants are used to write
    /// it and to recognise it here, also for a result loaded from a saved chat.
    public var outcome: ToolOutcome {
        if wasDenied { return .denied }
        guard isError else { return .succeeded }
        let wasStopped = content.hasPrefix(ToolFailure.stopped.message) || content == ToolLoop.stoppedResult
        return wasStopped ? .stopped : .failed
    }
}
