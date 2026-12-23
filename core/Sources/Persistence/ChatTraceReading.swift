import AppCore
import Foundation
import GRDB

/// Everything saved about one persisted chat, read at one moment: what its trace is made of
/// (docs/spec/trace-export.md).
public struct ChatTraceSource: Hashable, Sendable {
    public var chat: Chat
    /// Every saved message, oldest first, with its tool calls, its tool result and its
    /// attachments, exactly as a chat loads them, except that no attachment's bytes are
    /// read: `data` is `nil` for every kind, and `byteCount` says how large each one is.
    /// An assistant message's `metrics` are its response's, when its row still exists.
    public var messages: [ChatMessage]
    /// The `generations` rows the messages point to, by id: each response's model, engine
    /// and app versions beside its numbers. A message whose row was deleted ("Delete all
    /// analytics") has none here.
    public var generations: [UUID: GenerationRecord]

    public init(chat: Chat, messages: [ChatMessage], generations: [UUID: GenerationRecord]) {
        self.chat = chat
        self.messages = messages
        self.generations = generations
    }
}

/// Reads a persisted chat whole, for its trace. The app's one implementation is the
/// database's (`DatabaseChatLibrary`); tests replace it.
///
/// Only saved chats can be read: an anonymous chat has nothing in the database, so asking
/// for one answers `nil` like asking for a chat that was never saved.
public protocol ChatTraceReading: Sendable {
    /// The chat's saved history, read in one database access so that no message is added or
    /// removed halfway through. `nil` when the chat has no saved message: it was never saved,
    /// is anonymous, was deleted, or had every message removed. Throws when the database
    /// cannot be read, or a message's tool columns are not in their stored form.
    func traceSource(forChatID id: UUID) async throws -> ChatTraceSource?
}

extension DatabaseChatLibrary: ChatTraceReading {
    public func traceSource(forChatID id: UUID) async throws -> ChatTraceSource? {
        try await database.cancellableRead { db in
            guard let chat = try ChatRecord.fetchOne(db, key: id)?.chat else { return nil }
            let records = try MessageRecord.fetchAll(
                db,
                sql: "SELECT * FROM messages WHERE chat_id = ? ORDER BY seq",
                arguments: [id]
            )
            guard !records.isEmpty else { return nil }
            let generations = try GenerationRow.fetchAll(
                db,
                sql: "SELECT * FROM generations WHERE id IN (SELECT generation_id FROM messages WHERE chat_id = ?)",
                arguments: [id]
            ).map(\.record)
            // Every column but the bytes: an image or a video is described, never read.
            let attachments = try AttachmentRecord.fetchAll(
                db,
                sql: """
                    SELECT id, message_id, seq, kind, file_name, text, NULL AS data, media_type, byte_count, hidden
                    FROM message_attachments
                    WHERE message_id IN (SELECT id FROM messages WHERE chat_id = ?)
                    ORDER BY seq
                    """,
                arguments: [id]
            )
            let byID = Dictionary(uniqueKeysWithValues: generations.map { ($0.id, $0) })
            let attachmentsByMessage = Dictionary(grouping: attachments, by: \.messageID)
            let messages = try records.map { record in
                try record.message(
                    metrics: record.generationID.flatMap { byID[$0]?.metrics },
                    attachments: attachmentsByMessage[record.id, default: []].map(\.attachment)
                )
            }
            return ChatTraceSource(chat: chat, messages: messages, generations: byID)
        }
    }
}
