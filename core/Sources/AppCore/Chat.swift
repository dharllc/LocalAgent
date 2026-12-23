import Foundation

/// Chosen when a chat is created and fixed for its lifetime. See docs/spec/privacy-and-storage.md.
public enum PrivacyMode: String, Codable, Sendable, CaseIterable {
    /// Conversation, settings and metrics are saved to the local database.
    case persisted
    /// Only content-free metrics are saved. Nothing about the conversation touches disk.
    case anonymous
}

/// What the model can do in a chat. Raw values are the `chats.session_type` column values.
public enum SessionType: String, Codable, Sendable, CaseIterable {
    /// The model answers. It has no tools.
    case chat
    /// The model has tools and works in a folder the user chose.
    case agent

    /// What the one tool type was saved as while there were two of them, "chat with
    /// tools" and "coding agent". A database with these is rewritten when it is opened
    /// (`Schema`), and a step limit saved under one is carried over (`Preferences`).
    public static let formerToolRawValues = ["chat_with_tools", formerCodingAgentRawValue]

    /// The one of the two the agent is the successor of: it has that type's system prompt
    /// and step limit.
    public static let formerCodingAgentRawValue = "coding_agent"
}

public enum MessageRole: String, Codable, Sendable, CaseIterable {
    case system
    case user
    case assistant
    case tool
}

/// How an assistant message ended.
public enum MessageStatus: String, Codable, Sendable, CaseIterable {
    /// Finished normally (including hitting the token limit).
    case complete
    /// The user stopped it. The partial text is kept.
    case cancelled
    /// Generation failed mid-stream. The partial text is kept and marked as interrupted.
    case interrupted
}

/// One message in a conversation.
public struct ChatMessage: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var role: MessageRole
    /// The visible text. For assistant messages this is the answer with thinking removed.
    public var content: String
    /// Reasoning the model emitted before the answer. Empty when there was none.
    public var thinking: String
    public var createdAt: Date
    public var status: MessageStatus
    /// A plain explanation when `status` is `.interrupted`.
    public var errorDescription: String?
    /// Assistant messages only: the `generations` row for this response. The link is one-way.
    public var generationID: UUID?
    /// Assistant messages only: the metrics for this response. Stores fill this in when
    /// loading; it is never written to the `messages` table.
    public var metrics: GenerationMetrics?
    /// Assistant messages only: the tool calls the model made in this turn (M3). Empty for
    /// an ordinary reply.
    public var toolCalls: [ToolCall]
    /// `.tool` messages only: the result returned to the model for one tool call (M3).
    public var toolResult: ToolResult?
    /// User messages only: the files attached to this message (M6), in the order they were
    /// attached. The model is shown them with the text: see ``promptText``.
    public var attachments: [Attachment]

    public init(
        id: UUID = UUID(),
        role: MessageRole,
        content: String,
        thinking: String = "",
        createdAt: Date = Date(),
        status: MessageStatus = .complete,
        errorDescription: String? = nil,
        generationID: UUID? = nil,
        metrics: GenerationMetrics? = nil,
        toolCalls: [ToolCall] = [],
        toolResult: ToolResult? = nil,
        attachments: [Attachment] = []
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.thinking = thinking
        self.createdAt = createdAt
        self.status = status
        self.errorDescription = errorDescription
        self.generationID = generationID
        self.metrics = metrics
        self.toolCalls = toolCalls
        self.toolResult = toolResult
        self.attachments = attachments
    }
}

/// A conversation's metadata. Its messages are held by a `ChatStore`.
public struct Chat: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var sessionType: SessionType
    /// The model selected for this chat. `nil` until one is chosen.
    public var modelRef: ModelRef?
    /// This chat's own system prompt. Blank inherits the model's or the user's default one.
    public var systemPrompt: String
    /// No system prompt in this chat, even though a default one exists.
    public var systemPromptOff: Bool
    /// Per-chat generation overrides.
    public var settings: GenerationSettingsOverrides
    /// Working folder of an agent chat (M3).
    public var workingDirectory: String?
    /// Set once the conversation has outgrown the context window: the first message the
    /// model is still shown. Earlier messages stay in the transcript but are no longer sent.
    /// `nil` means the whole conversation is sent. See docs/spec/inference.md, "Context overflow".
    public var contextStartMessageID: UUID?
    /// The MCP servers switched on in this chat (M5), in the order they were switched on.
    /// `nil` until the choice is made: by the user, or by the first message of a tool chat,
    /// which fixes it at every server then enabled. A plain chat has none. A tool chat that
    /// is read back with messages and `nil` here is opened as having chosen none. See
    /// docs/spec/mcp.md, "In a chat".
    public var servers: [ChatServer]?

    public init(
        id: UUID = UUID(),
        title: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        sessionType: SessionType = .chat,
        modelRef: ModelRef? = nil,
        systemPrompt: String = "",
        systemPromptOff: Bool = false,
        settings: GenerationSettingsOverrides = .init(),
        workingDirectory: String? = nil,
        contextStartMessageID: UUID? = nil,
        servers: [ChatServer]? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sessionType = sessionType
        self.modelRef = modelRef
        self.systemPrompt = systemPrompt
        self.systemPromptOff = systemPromptOff
        self.settings = settings
        self.workingDirectory = workingDirectory
        self.contextStartMessageID = contextStartMessageID
        self.servers = servers
    }

    /// The chat's say on the system prompt, as one layer of `SystemPromptLayers`.
    public var systemPromptOverride: SystemPromptOverride {
        get { SystemPromptOverride(text: systemPrompt, isOff: systemPromptOff) }
        set {
            systemPrompt = newValue.text
            systemPromptOff = newValue.isOff
        }
    }
}

/// An MCP server switched on in a chat. The name is kept beside the identifier so that a
/// server that has since been removed can still be named in the chat's menu.
public struct ChatServer: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    /// The server's name when it was switched on.
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

/// A sidebar entry for a persisted chat.
public struct ChatSummary: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var title: String
    public var updatedAt: Date
    /// What kind of chat it is, so the sidebar can mark tool chats.
    public var sessionType: SessionType

    public init(id: UUID, title: String, updatedAt: Date, sessionType: SessionType = .chat) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.sessionType = sessionType
    }
}
