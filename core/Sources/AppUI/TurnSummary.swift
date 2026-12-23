import AppCore
import Foundation

/// What one turn of a tool chat came to: how many times the model answered, how many tool
/// calls it made, how long it spent generating, and how long its tools ran. Shown as one
/// line under the turn's last response, for example
/// `4 steps · 6 tool calls · 38 s generating · 12 s in tools`.
///
/// A turn is a user message and everything up to the next one: every response the model
/// gave to it and every tool result. The summary is worked out from what those messages
/// already hold (each response's metrics, each result's duration), so it is the same for a
/// turn that just ended and for one in a saved chat that was reopened, and nothing is
/// stored for it. See docs/spec/agent-tools.md, "In the chat".
struct TurnSummary: Hashable, Sendable {
    /// Model responses in the turn. Each is one step of the tool loop.
    var steps: Int
    /// Tool calls the model made in the turn, whether or not they were run.
    var toolCalls: Int
    /// Time the model spent generating, over the responses that were measured.
    var generationMs: Double
    /// Time the tools ran, over the calls that have a duration. `nil` when none has: no
    /// call ran, or the turn was saved before calls were timed.
    var toolMs: Double?

    /// - Parameter turn: The messages after a user message, up to the next one.
    /// - Returns: `nil` for a turn in which the model called no tool: a plain exchange has
    ///   its stats line and needs no summary.
    init?(turn: some Sequence<ChatMessage>) {
        var steps = 0
        var toolCalls = 0
        var generationMs = 0.0
        var toolMs: Double?
        for message in turn {
            switch message.role {
            case .assistant:
                steps += 1
                toolCalls += message.toolCalls.count
                generationMs += message.metrics?.generationMs ?? 0
            case .tool:
                if let duration = message.toolResult?.durationMs {
                    toolMs = (toolMs ?? 0) + duration
                }
            case .user, .system:
                break
            }
        }
        guard toolCalls > 0 else { return nil }
        self.steps = steps
        self.toolCalls = toolCalls
        self.generationMs = generationMs
        self.toolMs = toolMs
    }

    /// `4 steps · 6 tool calls · 38 s generating · 12 s in tools`. The last part is left
    /// out when no call of the turn has a duration.
    func line(locale: Locale) -> String {
        let formatter = StatsFormatter(locale: locale)
        var parts = [
            "\(formatter.integer(steps)) \(steps == 1 ? "step" : "steps")",
            "\(formatter.integer(toolCalls)) \(toolCalls == 1 ? "tool call" : "tool calls")",
            "\(formatter.span(milliseconds: generationMs)) generating",
        ]
        if let toolMs {
            parts.append("\(formatter.span(milliseconds: toolMs)) in tools")
        }
        return parts.joined(separator: StatsFormatter.separator)
    }
}
