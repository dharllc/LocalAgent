import AppCore
import Foundation

/// Where a conversation that outgrew the context window now begins, as far as the model is
/// concerned. See docs/spec/inference.md, "Context overflow".
///
/// The inference service decides what to leave out and reports the first message it kept.
/// The chat stores that message's id (`Chat.contextStartMessageID`), shows a marker row
/// above it, and from then on sends only the messages from there. Nothing is deleted: the
/// earlier messages stay in the transcript and in the store.
enum ContextMarker {
    static let text = "Earlier messages are no longer in the model's context"
    static let explanation =
        "This conversation is longer than the model's context window. "
        + "The messages above this line are kept here, but are no longer sent to the model."

    /// The first message still sent to the model, or `nil` when the whole conversation is.
    ///
    /// Normally this is `marked`. If that message is gone (it was the last user message and
    /// has been edited and resent), what came before it is still out of context, so the
    /// context now begins at the last user message.
    static func resolve(_ marked: UUID?, in messages: [ChatMessage]) -> UUID? {
        resolve(marked, among: messages.lazy.map { (id: $0.id, role: $0.role) })
    }

    /// The same rule, given only what it needs of each message: its id and its role. The
    /// context meter asks this way, so that it reads nothing else of the transcript.
    static func resolve(
        _ marked: UUID?,
        among messages: some BidirectionalCollection<(id: UUID, role: MessageRole)>
    ) -> UUID? {
        guard let marked else { return nil }
        if messages.contains(where: { $0.id == marked }) { return marked }
        return messages.last { $0.role == .user }?.id
    }

    /// The messages to send: the one that starts the context, and everything after it.
    static func history(from start: UUID?, in messages: [ChatMessage]) -> [ChatMessage] {
        guard let index = messages.firstIndex(where: { $0.id == start }) else { return messages }
        return Array(messages[index...])
    }

    /// The message the marker row is shown above. `nil` when nothing was trimmed, and when
    /// the marked message is the first one, since then nothing is hidden from the model.
    static func row(for marked: UUID?, in messageIDs: [UUID]) -> UUID? {
        guard let marked, let index = messageIDs.firstIndex(of: marked), index > 0 else { return nil }
        return marked
    }
}
