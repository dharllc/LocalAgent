import AppCore
import Foundation
import GRDB

// Row types for the tables. They exist so the shared types in AppCore stay free of
// database concerns, and so column names are spelled in one place.

struct ChatRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "chats"

    var id: UUID
    var title: String
    var createdAt: Double
    var updatedAt: Double
    var sessionType: SessionType
    /// Stored as JSON text.
    var modelRef: ModelRef?
    var systemPrompt: String
    var systemPromptOff: Bool
    /// Stored as JSON text.
    var settings: GenerationSettingsOverrides
    var workingDirectory: String?
    var contextStartMessageID: UUID?
    /// Stored as JSON text: `[{"id":"…","name":"…"}]`. NULL is `nil`, "not chosen yet",
    /// which is not the same as `[]`, "no servers".
    var servers: [ChatServer]?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case sessionType = "session_type"
        case modelRef = "model_ref"
        case systemPrompt = "system_prompt"
        case systemPromptOff = "system_prompt_off"
        case settings = "settings_json"
        case workingDirectory = "working_dir"
        case contextStartMessageID = "context_start_message_id"
        case servers = "mcp_servers_json"
    }

    init(_ chat: Chat) {
        id = chat.id
        title = chat.title
        createdAt = chat.createdAt.timeIntervalSinceReferenceDate
        updatedAt = chat.updatedAt.timeIntervalSinceReferenceDate
        sessionType = chat.sessionType
        modelRef = chat.modelRef
        systemPrompt = chat.systemPrompt
        systemPromptOff = chat.systemPromptOff
        settings = chat.settings
        workingDirectory = chat.workingDirectory
        contextStartMessageID = chat.contextStartMessageID
        servers = chat.servers
    }

    var chat: Chat {
        Chat(
            id: id,
            title: title,
            createdAt: Date(timeIntervalSinceReferenceDate: createdAt),
            updatedAt: Date(timeIntervalSinceReferenceDate: updatedAt),
            sessionType: sessionType,
            modelRef: modelRef,
            systemPrompt: systemPrompt,
            systemPromptOff: systemPromptOff,
            settings: settings,
            workingDirectory: workingDirectory,
            contextStartMessageID: contextStartMessageID,
            servers: servers
        )
    }
}

/// A `model_settings` row: what the user saved for one model.
struct ModelSettingsRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "model_settings"

    /// `ModelRef.settingsKey`.
    var modelKey: String
    /// Stored as JSON text.
    var settings: ModelSettings

    enum CodingKeys: String, CodingKey {
        case modelKey = "model_key"
        case settings = "settings_json"
    }
}

/// A `messages` row. `ChatMessage.metrics` has no column here: metrics live only in
/// `generations` and are joined in when a chat is loaded.
///
/// A message's tool calls and tool result are JSON text in the form `ToolStorage` defines,
/// and NULL when the message has none.
struct MessageRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "messages"

    var id: UUID
    var chatID: UUID
    var seq: Int
    var role: MessageRole
    var content: String
    var thinking: String
    var status: MessageStatus
    var errorDescription: String?
    var createdAt: Double
    var generationID: UUID?
    var toolCallsJSON: String?
    var toolResultJSON: String?

    enum CodingKeys: String, CodingKey {
        case id
        case chatID = "chat_id"
        case seq
        case role
        case content
        case thinking
        case status
        case errorDescription = "error_description"
        case createdAt = "created_at"
        case generationID = "generation_id"
        case toolCallsJSON = "tool_calls_json"
        case toolResultJSON = "tool_result_json"
    }

    init(_ message: ChatMessage, chatID: UUID, seq: Int) throws {
        id = message.id
        self.chatID = chatID
        self.seq = seq
        role = message.role
        content = message.content
        thinking = message.thinking
        status = message.status
        errorDescription = message.errorDescription
        createdAt = message.createdAt.timeIntervalSinceReferenceDate
        generationID = message.generationID
        toolCallsJSON = try ToolStorage.json(for: message.toolCalls)
        toolResultJSON = try ToolStorage.json(for: message.toolResult)
    }

    /// Throws if a tool column holds text that is not in the stored form: a message is
    /// never loaded with tool calls other than the ones that were saved.
    ///
    /// The rows of `message_attachments` are a user message's attachments, and for a tool
    /// message what its result holds: the image `generate_image` made
    /// (`AttachmentRecord.records(for:)`).
    func message(metrics: GenerationMetrics?, attachments: [Attachment]) throws -> ChatMessage {
        var toolResult = try ToolStorage.toolResult(from: toolResultJSON)
        toolResult?.attachments = attachments
        return ChatMessage(
            id: id,
            role: role,
            content: content,
            thinking: thinking,
            createdAt: Date(timeIntervalSinceReferenceDate: createdAt),
            status: status,
            errorDescription: errorDescription,
            generationID: generationID,
            metrics: metrics,
            toolCalls: try ToolStorage.toolCalls(from: toolCallsJSON),
            toolResult: toolResult,
            attachments: toolResult == nil ? attachments : []
        )
    }
}

/// A `message_attachments` row: one file attached to a message (M6). The row holds the
/// file's name and never its path. `data` and `mediaType` are NULL for a text file or a
/// PDF; they are for attachments that are not text (M7). `hidden` is set only on a picture
/// the image tool made, when the user has hidden it.
struct AttachmentRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "message_attachments"

    var id: UUID
    var messageID: UUID
    /// The attachment's place among its message's: 0, 1, 2 and so on.
    var seq: Int
    var kind: Attachment.Kind
    var fileName: String
    var text: String
    var data: Data?
    var mediaType: String?
    var byteCount: Int
    var hidden: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case messageID = "message_id"
        case seq
        case kind
        case fileName = "file_name"
        case text
        case data
        case mediaType = "media_type"
        case byteCount = "byte_count"
        case hidden
    }

    init(_ attachment: Attachment, messageID: UUID, seq: Int) {
        id = attachment.id
        self.messageID = messageID
        self.seq = seq
        kind = attachment.kind
        fileName = attachment.fileName
        text = attachment.text
        data = attachment.data
        mediaType = attachment.mediaType
        byteCount = attachment.byteCount
        hidden = attachment.isHidden
    }

    var attachment: Attachment {
        Attachment(
            id: id,
            kind: kind,
            fileName: fileName,
            text: text,
            data: data,
            mediaType: mediaType,
            byteCount: byteCount,
            isHidden: hidden
        )
    }

    /// The rows for a message's attachments, in order: the files attached to a user
    /// message, and for a tool message what its result holds for the user to look at (the
    /// image `generate_image` made). A message has one or the other, never both.
    static func records(for message: ChatMessage) -> [AttachmentRecord] {
        let kept = message.attachments + (message.toolResult?.attachments ?? [])
        return kept.enumerated().map { AttachmentRecord($1, messageID: message.id, seq: $0) }
    }
}

/// A `generations` row: `GenerationRecord` with its metrics flattened into columns.
/// Do not add a column that refers to a chat or holds anything derived from its text.
struct GenerationRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "generations"

    var id: UUID
    var createdAt: Double
    var modelRef: String
    var engineVersion: String
    var quantization: String?
    var anonymous: Bool
    var promptTokens: Int
    var promptTokensCached: Int
    var outputTokens: Int
    var loadMs: Double?
    var ttftMs: Double?
    var promptMs: Double?
    var generationMs: Double
    var promptTPS: Double?
    var generationTPS: Double?
    var peakMemoryBytes: Int64?
    var stopReason: StopReason
    var contextWindow: Int?
    var appVersion: String
    // Counts and one fixed word. None names a tool, a file or a chat.
    var toolsOffered: Int
    var toolCalls: Int
    var toolCallsRejected: Int
    var images: Int
    var origin: GenerationOrigin

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case modelRef = "model_ref"
        case engineVersion = "engine_version"
        case quantization
        case anonymous
        case promptTokens = "prompt_tokens"
        case promptTokensCached = "prompt_tokens_cached"
        case outputTokens = "output_tokens"
        case loadMs = "load_ms"
        case ttftMs = "ttft_ms"
        case promptMs = "prompt_ms"
        case generationMs = "generation_ms"
        case promptTPS = "prompt_tps"
        case generationTPS = "generation_tps"
        case peakMemoryBytes = "peak_memory_bytes"
        case stopReason = "stop_reason"
        case contextWindow = "context_window"
        case appVersion = "app_version"
        case toolsOffered = "tools_offered"
        case toolCalls = "tool_calls"
        case toolCallsRejected = "tool_calls_rejected"
        case images
        case origin
    }

    init(_ record: GenerationRecord) {
        id = record.id
        createdAt = record.createdAt.timeIntervalSinceReferenceDate
        modelRef = record.modelRef
        engineVersion = record.engineVersion
        quantization = record.quantization
        anonymous = record.anonymous
        promptTokens = record.metrics.promptTokens
        promptTokensCached = record.metrics.promptTokensCached
        outputTokens = record.metrics.outputTokens
        loadMs = record.metrics.loadMs
        ttftMs = record.metrics.ttftMs
        promptMs = record.metrics.promptMs
        generationMs = record.metrics.generationMs
        promptTPS = record.metrics.promptTPS
        generationTPS = record.metrics.generationTPS
        peakMemoryBytes = record.metrics.peakMemoryBytes
        stopReason = record.metrics.stopReason
        contextWindow = record.metrics.contextWindow
        appVersion = record.appVersion
        toolsOffered = record.metrics.toolsOffered
        toolCalls = record.metrics.toolCalls
        toolCallsRejected = record.metrics.toolCallsRejected
        images = record.metrics.images
        origin = record.metrics.origin
    }

    var metrics: GenerationMetrics {
        GenerationMetrics(
            promptTokens: promptTokens,
            promptTokensCached: promptTokensCached,
            outputTokens: outputTokens,
            loadMs: loadMs,
            ttftMs: ttftMs,
            promptMs: promptMs,
            generationMs: generationMs,
            promptTPS: promptTPS,
            generationTPS: generationTPS,
            peakMemoryBytes: peakMemoryBytes,
            stopReason: stopReason,
            contextWindow: contextWindow,
            toolsOffered: toolsOffered,
            toolCalls: toolCalls,
            toolCallsRejected: toolCallsRejected,
            images: images,
            origin: origin
        )
    }

    var record: GenerationRecord {
        GenerationRecord(
            id: id,
            createdAt: Date(timeIntervalSinceReferenceDate: createdAt),
            modelRef: modelRef,
            engineVersion: engineVersion,
            quantization: quantization,
            anonymous: anonymous,
            metrics: metrics,
            appVersion: appVersion
        )
    }
}

/// A `tool_runs` row: one tool call, as two fixed words and a number.
/// Do not add a column that names a tool, a server, a file or a chat, or that holds text.
struct ToolRunRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "tool_runs"

    var id: UUID
    var createdAt: Double
    var kind: ToolRunKind
    var durationMs: Double?
    var outcome: ToolRunOutcome
    var anonymous: Bool
    var appVersion: String

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case kind
        case durationMs = "duration_ms"
        case outcome
        case anonymous
        case appVersion = "app_version"
    }

    init(_ record: ToolRunRecord) {
        id = record.id
        createdAt = record.createdAt.timeIntervalSinceReferenceDate
        kind = record.run.kind
        durationMs = record.run.durationMs
        outcome = record.run.outcome
        anonymous = record.anonymous
        appVersion = record.appVersion
    }

    var record: ToolRunRecord {
        ToolRunRecord(
            id: id,
            createdAt: Date(timeIntervalSinceReferenceDate: createdAt),
            run: ToolRun(kind: kind, outcome: outcome, durationMs: durationMs),
            anonymous: anonymous,
            appVersion: appVersion
        )
    }
}
