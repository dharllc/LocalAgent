// The imports below are the whole privacy argument for this file, and a test pins them:
// no database module, and from Foundation only the `UUID` value type. With nothing that
// can open a file or a database in scope, this store cannot write a conversation to disk.
import AppCore
import struct Foundation.UUID

/// An anonymous chat, held in memory only. See docs/spec/privacy-and-storage.md,
/// "How zero retention chats are held".
///
/// Releasing the store releases the conversation. Its only link to disk is the metrics
/// recorder the caller uses separately, whose input type cannot carry text.
///
/// Behaves like `DatabaseChatStore`, except that it keeps `ChatMessage.metrics` exactly as
/// given, since it has no `generations` table to read them from.
///
/// A message's attachments (M6) are part of the message value, so they are held here with
/// it and go when it goes. Nothing in this file names them.
public actor InMemoryChatStore: ChatStore {
    public nonisolated let privacyMode: PrivacyMode = .anonymous

    private var storedChat: Chat
    private var storedMessages: [ChatMessage] = []

    public init(chat: Chat = Chat()) {
        storedChat = chat
    }

    public func chat() -> Chat {
        storedChat
    }

    public func updateChat(_ chat: Chat) throws {
        guard chat.id == storedChat.id else { throw ChatStoreError.chatIDMismatch }
        storedChat = chat
    }

    public func messages() -> [ChatMessage] {
        storedMessages
    }

    /// Adds the message at the end. `updatedAt` moves forward to the message's `createdAt`.
    public func append(_ message: ChatMessage) throws {
        if storedMessages.contains(where: { $0.id == message.id }) {
            throw ChatStoreError.duplicateMessage(message.id)
        }
        storedChat.updatedAt = max(storedChat.updatedAt, message.createdAt)
        storedMessages.append(message)
    }

    public func update(_ message: ChatMessage) throws {
        storedMessages[try index(ofMessage: message.id)] = message
    }

    public func removeMessages(startingAt messageID: UUID) throws {
        storedMessages.removeSubrange(try index(ofMessage: messageID)...)
    }

    private func index(ofMessage messageID: UUID) throws -> Int {
        guard let index = storedMessages.firstIndex(where: { $0.id == messageID }) else {
            throw ChatStoreError.messageNotFound(messageID)
        }
        return index
    }
}
