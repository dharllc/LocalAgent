import Foundation

/// Errors thrown by both `ChatStore` implementations. They carry identifiers only, never
/// conversation text.
public enum ChatStoreError: Error, Equatable, Sendable {
    /// `updateChat` was given a chat whose id is not the store's chat.
    case chatIDMismatch
    /// `append` was given a message whose id is already stored.
    case duplicateMessage(UUID)
    /// `update` or `removeMessages(startingAt:)` named a message this chat does not have.
    case messageNotFound(UUID)
}
