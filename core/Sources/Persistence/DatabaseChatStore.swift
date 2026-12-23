import AppCore
import Foundation
import GRDB
import Synchronization

/// A persisted chat, backed by the database. Get one from `DatabaseChatLibrary`.
///
/// The `chats` row is created by the first `append`. Until then the chat's metadata is
/// held here in memory, so opening a chat, or choosing a model in it, writes nothing.
/// Once the row exists the database is the only source of truth, and several stores for
/// the same chat (two windows) see the same data.
public final class DatabaseChatStore: ChatStore {
    public let privacyMode: PrivacyMode = .persisted
    public let chatID: UUID

    private let database: AppDatabase
    /// The chat's metadata while it has no row. Only touched inside database accesses,
    /// which are serialized, so it cannot race with the row being created.
    private let unsavedChat: Mutex<Chat>

    init(chatID: UUID, database: AppDatabase) {
        self.chatID = chatID
        self.database = database
        unsavedChat = Mutex(Chat(id: chatID))
    }

    public func chat() async throws -> Chat {
        try await database.read { db in
            try self.savedOrUnsavedChat(db)
        }
    }

    /// Before the first `append` this only changes the in-memory chat, which the first
    /// `append` then saves. After it, the row is updated.
    public func updateChat(_ chat: Chat) async throws {
        guard chat.id == chatID else { throw ChatStoreError.chatIDMismatch }
        let isSaved = try await database.write { db in
            let isSaved = try ChatRecord.exists(db, key: chat.id)
            if isSaved {
                try ChatRecord(chat).update(db)
            } else {
                self.unsavedChat.withLock { $0 = chat }
            }
            return isSaved
        }
        if isSaved { database.changes.notify() }
    }

    public func messages() async throws -> [ChatMessage] {
        let chatID = chatID
        return try await database.read { db in
            let records = try MessageRecord.fetchAll(
                db,
                sql: "SELECT * FROM messages WHERE chat_id = ? ORDER BY seq",
                arguments: [chatID]
            )
            let generations = try GenerationRow.fetchAll(
                db,
                sql: "SELECT * FROM generations WHERE id IN (SELECT generation_id FROM messages WHERE chat_id = ?)",
                arguments: [chatID]
            )
            let metricsByID = Dictionary(uniqueKeysWithValues: generations.map { ($0.id, $0.metrics) })
            let attachments = try AttachmentRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM message_attachments
                    WHERE message_id IN (SELECT id FROM messages WHERE chat_id = ?)
                    ORDER BY seq
                    """,
                arguments: [chatID]
            )
            let attachmentsByMessage = Dictionary(grouping: attachments, by: \.messageID)
            return try records.map { record in
                try record.message(
                    metrics: record.generationID.flatMap { metricsByID[$0] },
                    attachments: attachmentsByMessage[record.id, default: []].map(\.attachment)
                )
            }
        }
    }

    /// Saves the message at the end of the chat, creating the chat's row if this is its
    /// first message. `updatedAt` moves forward to the message's `createdAt`.
    /// `message.metrics` is not stored; metrics reach disk only through `MetricsRecorder`.
    /// The message's tool calls, tool result and attachments are saved with it.
    public func append(_ message: ChatMessage) async throws {
        let chatID = chatID
        try await database.write { db in
            if try MessageRecord.exists(db, key: message.id) {
                throw ChatStoreError.duplicateMessage(message.id)
            }
            var chat = try self.savedOrUnsavedChat(db)
            chat.updatedAt = max(chat.updatedAt, message.createdAt)
            try ChatRecord(chat).save(db)
            // NULL, read as nil, when the chat has no messages yet.
            let lastSeq = try Int.fetchOne(
                db,
                sql: "SELECT MAX(seq) FROM messages WHERE chat_id = ?",
                arguments: [chatID]
            )
            try MessageRecord(message, chatID: chatID, seq: (lastSeq ?? -1) + 1).insert(db)
            for attachment in AttachmentRecord.records(for: message) {
                try attachment.insert(db)
            }
        }
        database.changes.notify()
    }

    /// Replaces the message's stored fields, keeping its position. Does not change the
    /// chat's `updatedAt` and does not signal `changes()`, so it is cheap to call while a
    /// response streams.
    ///
    /// The message's attachments are replaced with it: the rows it had are deleted (their
    /// content zeroed in the file at commit) and the ones it has now are written.
    public func update(_ message: ChatMessage) async throws {
        let chatID = chatID
        try await database.write { db in
            let seq = try Self.seq(ofMessage: message.id, inChat: chatID, db)
            try MessageRecord(message, chatID: chatID, seq: seq).update(db)
            try db.execute(sql: "DELETE FROM message_attachments WHERE message_id = ?", arguments: [message.id])
            for attachment in AttachmentRecord.records(for: message) {
                try attachment.insert(db)
            }
        }
    }

    /// The removed messages' attachments go with them, by the table's foreign key.
    public func removeMessages(startingAt messageID: UUID) async throws {
        let chatID = chatID
        try await database.write { db in
            let seq = try Self.seq(ofMessage: messageID, inChat: chatID, db)
            try db.execute(sql: "DELETE FROM messages WHERE chat_id = ? AND seq >= ?", arguments: [chatID, seq])
        }
        database.changes.notify()
    }

    private func savedOrUnsavedChat(_ db: Database) throws -> Chat {
        try ChatRecord.fetchOne(db, key: chatID)?.chat ?? unsavedChat.withLock { $0 }
    }

    private static func seq(ofMessage messageID: UUID, inChat chatID: UUID, _ db: Database) throws -> Int {
        let seq = try Int.fetchOne(
            db,
            sql: "SELECT seq FROM messages WHERE id = ? AND chat_id = ?",
            arguments: [messageID, chatID]
        )
        guard let seq else { throw ChatStoreError.messageNotFound(messageID) }
        return seq
    }
}
