import AppCore
import Foundation

/// The context window in effect, in one place: the service fits every request to it and
/// records it (`generations.context_window`), and the composer's context meter shows it.
public enum ContextWindow {
    /// The model's stated maximum, or the settings' context window if that is lower. `nil`
    /// when neither states one: nothing is counted, trimmed or bounded then.
    public static func inEffect(settings: GenerationSettings, modelContextLength: Int?) -> Int? {
        [settings.contextWindow, modelContextLength].compactMap { $0 }.filter { $0 > 0 }.min()
    }
}

/// How one request may use the context window. See docs/spec/inference.md, "Context
/// overflow".
///
/// The window is shared by the prompt and the response. A part of it, the reserve, is kept
/// for the response; the rest is the room a prompt has. A prompt that needs more than that
/// has its oldest turns dropped (`ContextTrimmer`), and not just until it fits: down to
/// `trimTarget`, half the room, so that several turns pass before the next trim. Every trim
/// costs the conversation its prompt cache, and the model has to process what is left again.
struct ContextBudget: Hashable, Sendable {
    /// Tokens kept for the response when the settings set no limit of their own.
    static let defaultResponseReserve = 1024
    /// The reserve is never more than this share of the window (a quarter), so a small
    /// window, or a large response limit, still leaves most of it to the conversation.
    static let largestReserveDivisor = 4
    /// After a trim the prompt is at most this share of its room (a half).
    static let trimTargetDivisor = 2

    /// The context window in effect: the model's stated maximum, or the settings' context
    /// window if that is lower.
    let window: Int
    /// Tokens of the window kept for the response.
    let responseReserve: Int
    /// The response limit the settings ask for, if any.
    private let requestedResponseTokens: Int?

    /// - Returns: `nil` when neither the settings nor the model states a context window.
    ///   Nothing is trimmed or bounded then, because there is nothing to measure against.
    init?(settings: GenerationSettings, modelContextLength: Int?) {
        guard let window = ContextWindow.inEffect(settings: settings, modelContextLength: modelContextLength) else {
            return nil
        }
        self.window = window
        requestedResponseTokens = settings.maxTokens.flatMap { $0 > 0 ? $0 : nil }
        let wanted = requestedResponseTokens ?? Self.defaultResponseReserve
        responseReserve = max(1, min(wanted, window / Self.largestReserveDivisor))
    }

    /// The most tokens a prompt may have. A longer one is trimmed.
    var promptLimit: Int { window - responseReserve }

    /// What a trim brings the prompt down to, when dropping whole turns can reach it.
    var trimTarget: Int { promptLimit / Self.trimTargetDivisor }

    /// The response limit to give the engine: what the settings ask for, and never more
    /// than the window has left after the prompt. With no limit in the settings, a response
    /// can run to the end of the window and no further.
    func responseLimit(afterPromptTokens promptTokens: Int) -> Int {
        max(1, min(requestedResponseTokens ?? .max, window - promptTokens))
    }
}
