import Foundation

/// A tool the model may call: its name, what it does, and the arguments it takes.
///
/// Engine-agnostic. The MLX adapter hands ``functionSchema`` to the chat template.
public struct ToolSpec: Hashable, Codable, Sendable {
    public var name: String
    /// What the tool does and when to use it. The model reads this.
    public var description: String
    /// A JSON Schema object describing the arguments:
    /// `{"type": "object", "properties": {...}, "required": [...]}`.
    public var parameters: [String: JSONValue]

    public init(name: String, description: String, parameters: [String: JSONValue]) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }

    /// The function-calling form chat templates expect:
    /// `{"type": "function", "function": {"name", "description", "parameters"}}`.
    public var functionSchema: JSONValue {
        [
            "type": "function",
            "function": [
                "name": .string(name),
                "description": .string(description),
                "parameters": .object(parameters),
            ],
        ]
    }
}

/// A tool call the model made.
public struct ToolCall: Identifiable, Hashable, Codable, Sendable {
    /// Ties the call to its ``ToolResult``. Engines that give calls no identifier get a
    /// fresh one here, so every call can be answered.
    public var id: String
    /// The tool's name as the model wrote it. It may name a tool that does not exist.
    public var name: String
    /// The arguments as the model wrote them. They are validated when the call is executed.
    public var arguments: [String: JSONValue]
    /// Set by the tool loop when ``name`` is the name an MCP server's tool was offered
    /// under: which server and which of its tools the call was for. `nil` for a built-in
    /// tool, and for a name that was not offered. It is kept with the call so that a saved
    /// chat can show the server and the tool without asking a server anything.
    public var server: ToolCallServer?

    public init(
        id: String = UUID().uuidString,
        name: String,
        arguments: [String: JSONValue] = [:],
        server: ToolCallServer? = nil
    ) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.server = server
    }
}

/// The MCP server's tool a ``ToolCall`` was for. See docs/spec/mcp.md, "In a chat".
public struct ToolCallServer: Hashable, Codable, Sendable {
    public var serverID: UUID
    /// The server's name when the call was made.
    public var serverName: String
    /// The tool's own name, as the server lists it.
    public var toolName: String
    /// The tool's name for people, when the server gives one.
    public var toolTitle: String?

    public init(serverID: UUID, serverName: String, toolName: String, toolTitle: String? = nil) {
        self.serverID = serverID
        self.serverName = serverName
        self.toolName = toolName
        self.toolTitle = toolTitle
    }
}

/// A tool call the model is still writing: the tool it is for, and its arguments as far as
/// they have been written. See docs/spec/agent-tools.md, "Display".
///
/// For display only. Nothing is run from a draft and nothing keeps one: the call the model
/// finishes, or the refusal of what it wrote, takes its place. A draft has no identifier,
/// because the call it becomes has not been made yet.
public struct ToolCallDraft: Hashable, Sendable {
    /// The tool's name as the model wrote it. It may name a tool that does not exist.
    public var name: String
    /// The arguments written so far. Every member is whole except, when the model stopped
    /// inside a string, that string, which ends where the model has got to. A member whose
    /// value has not begun is not there.
    public var arguments: [String: JSONValue]

    public init(name: String, arguments: [String: JSONValue] = [:]) {
        self.name = name
        self.arguments = arguments
    }
}

/// Something the model wrote that was shaped like a tool call but could not be made into
/// one. It carries nothing the model wrote beyond a tool name: why it was refused is
/// enough to tell the model what to correct.
public struct RejectedToolCall: Identifiable, Hashable, Codable, Sendable {
    /// Why the engine library refused it.
    public enum Reason: String, Hashable, Codable, Sendable, CaseIterable {
        /// The call was complete but could not be parsed.
        case malformed
        /// The response ended before the call was complete.
        case incomplete
        /// The call did not say which tool it was for.
        case missingName = "missing_name"
        /// The call named a tool that was not offered.
        case unknownTool = "unknown_tool"
        /// The arguments were not a JSON object.
        case invalidArguments = "invalid_arguments"
        /// The call was too large to parse safely.
        case tooLarge = "too_large"
    }

    /// Stands in for a call identifier, so the rejection can be answered like a call.
    public var id: String
    public var reason: Reason
    /// The tool the call was for, when that much could be read.
    public var toolName: String?

    public init(id: String = UUID().uuidString, reason: Reason, toolName: String? = nil) {
        self.id = id
        self.reason = reason
        self.toolName = toolName
    }
}

/// What a tool call produced. The text goes back to the model as the tool message.
public struct ToolResult: Hashable, Codable, Sendable {
    /// The ``ToolCall/id`` this answers.
    public var callID: String
    public var toolName: String
    /// The output, or an explanation of what went wrong, written for the model to read.
    public var content: String
    /// The call did not do what was asked: it was malformed, it failed, a command exited
    /// with a non-zero status or ran out of time, it was stopped, or it was denied.
    public var isError: Bool
    /// The user refused permission. Implies ``isError``.
    public var wasDenied: Bool
    /// How long the tool ran, in milliseconds, as the tool session measured it: from when
    /// the call began to run to when it had this result, without the time spent waiting
    /// for the user's answer to a permission prompt. `nil` when nothing ran (the call was
    /// denied, malformed, or never started), and for a result saved before calls were
    /// timed. It is shown in the call's row and is not part of what the model is sent.
    public var durationMs: Double?
    /// What the call made for the user to look at, beside the text: the image
    /// `generate_image` made, as a PNG. It is shown in the call's row and kept with the
    /// tool message (in `message_attachments` for a persisted chat, in memory for an
    /// anonymous one). It is not part of what the model is sent: the model reads
    /// ``content``. Empty for every other tool.
    public var attachments: [Attachment]

    public init(
        callID: String,
        toolName: String,
        content: String,
        isError: Bool = false,
        wasDenied: Bool = false,
        durationMs: Double? = nil,
        attachments: [Attachment] = []
    ) {
        self.callID = callID
        self.toolName = toolName
        self.content = content
        self.isError = isError
        self.wasDenied = wasDenied
        self.durationMs = durationMs
        self.attachments = attachments
    }
}
