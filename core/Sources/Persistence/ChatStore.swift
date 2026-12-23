import AppCore
import Foundation

/// Holds one conversation. See docs/spec/privacy-and-storage.md, "How zero retention chats are held".
///
/// Persisted chats get the database-backed implementation. Anonymous chats get the
/// in-memory implementation, which has no database handle at all, so it cannot write a
/// conversation by mistake.
public protocol ChatStore: Sendable {
    var privacyMode: PrivacyMode { get }

    /// The chat's metadata. For a persisted chat that has not been saved yet, this is the
    /// fresh chat the store was created with.
    func chat() async throws -> Chat

    /// Save the chat's metadata (title, model, settings).
    func updateChat(_ chat: Chat) async throws

    /// All messages, oldest first. Assistant messages have `metrics` filled in when their
    /// `generations` row still exists. A message's tool calls, tool result and attachments
    /// come back exactly as they were given to `append` or `update`.
    func messages() async throws -> [ChatMessage]

    /// Add a message at the end. A persisted chat's row is created on first append, so a
    /// chat that was opened and never used leaves nothing behind.
    func append(_ message: ChatMessage) async throws

    /// Replace the stored message that has the same id, its attachments included.
    func update(_ message: ChatMessage) async throws

    /// Remove the message with this id and every message after it (regenerate,
    /// edit-and-resend), with their attachments.
    func removeMessages(startingAt messageID: UUID) async throws
}

/// The collection of persisted chats: what the sidebar shows.
public protocol ChatLibrary: Sendable {
    /// Persisted chats, most recently updated first. A non-empty `query` filters to chats
    /// whose title or message text contains it, case-insensitively. Tool calls, tool
    /// results, `tool` messages and attachments are not searched.
    func summaries(matching query: String) async throws -> [ChatSummary]

    /// The store for a persisted chat. If no chat with this id has been saved, the store
    /// starts as a fresh chat with this id and saves nothing until its first append.
    func store(forChatID id: UUID) -> any ChatStore

    /// Delete one chat and its messages, then compact the database.
    func deleteChat(_ id: UUID) async throws

    /// Emits whenever the set of chats or their titles or order may have changed.
    func changes() -> AsyncStream<Void>
}
