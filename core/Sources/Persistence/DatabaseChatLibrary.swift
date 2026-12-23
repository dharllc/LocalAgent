import AppCore
import Foundation
import GRDB

/// The persisted chats in the database. Get it from `AppDatabase.chatLibrary`.
public struct DatabaseChatLibrary: ChatLibrary {
    let database: AppDatabase

    /// Chats that have at least one message, most recently updated first.
    ///
    /// A non-empty `query` keeps chats whose title, or any message's text or thinking,
    /// contains it. Matching uses SQLite `LIKE`, which ignores case for ASCII letters
    /// only. `%` and `_` in the query are matched literally.
    ///
    /// Tool activity is not searched: not a tool call's arguments, not a tool result, and
    /// not the text of a `tool` message. A chat does not match because of what was in a
    /// file the agent read. Attachments are not searched either, neither their text nor
    /// their names: the query never reads `message_attachments`.
    public func summaries(matching query: String) async throws -> [ChatSummary] {
        // An empty query gives the pattern `%%`, which every title matches.
        let pattern = Self.likePattern(containing: query)
        return try await database.cancellableRead { db in
            let rows = try Row.fetchAll(
                db,
                sql: #"""
                    SELECT id, title, updated_at, session_type FROM chats
                    WHERE EXISTS (SELECT 1 FROM messages WHERE chat_id = chats.id)
                      AND (
                        title LIKE :pattern ESCAPE '\'
                        OR EXISTS (
                            SELECT 1 FROM messages
                            WHERE chat_id = chats.id
                              AND role <> 'tool'
                              AND (content LIKE :pattern ESCAPE '\' OR thinking LIKE :pattern ESCAPE '\')
                        )
                      )
                    ORDER BY updated_at DESC, id
                    """#,
                arguments: ["pattern": pattern]
            )
            return rows.map { row in
                ChatSummary(
                    id: row["id"],
                    title: row["title"],
                    updatedAt: Date(timeIntervalSinceReferenceDate: row["updated_at"]),
                    // A type this version does not know is listed as a plain chat.
                    sessionType: SessionType(rawValue: row["session_type"]) ?? .chat
                )
            }
        }
    }

    /// Always a `DatabaseChatStore`. Each call returns a new store; stores for the same
    /// chat share its saved state through the database.
    public func store(forChatID id: UUID) -> any ChatStore {
        DatabaseChatStore(chatID: id, database: database)
    }

    /// Deletes the chat and its messages, their attachments with them, and compacts the
    /// database. Deleting a chat that does not exist is not an error. The chat's
    /// `generations` rows are analytics and stay.
    public func deleteChat(_ id: UUID) async throws {
        try await database.deleteThenCompact { db in
            try db.execute(sql: "DELETE FROM messages WHERE chat_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM chats WHERE id = ?", arguments: [id])
        }
    }

    /// Emits after a chat is created, renamed or otherwise updated, gains or loses
    /// messages, or is deleted, and after every `DataEraser` command. It does not emit an
    /// initial value, and not when a message is replaced with `ChatStore.update`.
    public func changes() -> AsyncStream<Void> {
        database.changes.stream()
    }

    /// A `LIKE` pattern (for use with `ESCAPE '\'`) matching text that contains `query`.
    static func likePattern(containing query: String) -> String {
        var pattern = "%"
        for character in query {
            if character == "\\" || character == "%" || character == "_" {
                pattern.append("\\")
            }
            pattern.append(character)
        }
        pattern.append("%")
        return pattern
    }
}
