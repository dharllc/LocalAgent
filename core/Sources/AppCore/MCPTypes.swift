import Foundation

// Value types for Model Context Protocol (MCP) servers that storage and the UI need
// without importing the client. See docs/spec/mcp.md.

/// An MCP server the user added: a program the app starts as a child process and speaks
/// to over the process's input and output.
///
/// A server is told apart by its name: `id` is made from the name
/// (``MCPServerIdentity/id(forName:)``), and storage gives every server it reads that
/// identifier, whatever one a configuration was saved with.
public struct MCPServerConfiguration: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    /// What the user calls the server. Shown in the UI; not sent to the server.
    public var name: String
    /// The program to run: a name found on the user's `PATH`, or a full path. It is not
    /// shell syntax: it reaches the system as one word, exactly as written.
    public var command: String
    /// The program's arguments, each passed exactly as written.
    public var arguments: [String]
    /// Set over the app's own environment for this server. May hold secrets.
    public var environment: [String: String]
    /// A server that is switched off is never started, and is stopped if it is running.
    public var isEnabled: Bool
    /// Tools of this server the user switched off for good, by the tool's own name.
    public var disabledTools: Set<String>

    /// - Parameter id: Left out, the identifier the name gives.
    public init(
        id: UUID? = nil,
        name: String,
        command: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        isEnabled: Bool = true,
        disabledTools: Set<String> = []
    ) {
        self.id = id ?? MCPServerIdentity.id(forName: name)
        self.name = name
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.isEnabled = isEnabled
        self.disabledTools = disabledTools
    }

    /// Whether `other` starts the same process: the same command, arguments and
    /// environment. A change to anything else (the name, the switches) does not need the
    /// server to be restarted.
    public func launchesSameProcess(as other: MCPServerConfiguration) -> Bool {
        // The process receives UTF-8 bytes, including the exact Unicode form of each argument.
        launchFingerprint == other.launchFingerprint
    }
}

/// A tool an MCP server offers, as the server described it.
///
/// Everything here is the server's own word. The hints in particular are untrusted: they
/// are for display, and never decide whether a call needs permission.
public struct MCPToolDescriptor: Identifiable, Hashable, Codable, Sendable {
    /// Unique among all servers' tools: the server and the tool's name.
    public struct ID: Hashable, Codable, Sendable {
        public var serverID: UUID
        public var name: String

        public init(serverID: UUID, name: String) {
            self.serverID = serverID
            self.name = name
        }
    }

    public var serverID: UUID
    /// The tool's own name, unique within its server. This is what a call names.
    public var name: String
    /// A name for people, when the server gives one.
    public var title: String?
    /// What the tool does. The model reads this. Empty when the server gives none.
    public var description: String
    /// A JSON Schema object describing the arguments.
    public var inputSchema: [String: JSONValue]
    /// The server says the tool does not modify its environment.
    public var readOnlyHint: Bool?
    /// The server says the tool may make destructive changes.
    public var destructiveHint: Bool?
    /// The server says calling the tool again with the same arguments changes nothing more.
    public var idempotentHint: Bool?
    /// The server says the tool reaches things outside itself, such as the web.
    public var openWorldHint: Bool?

    public var id: ID { ID(serverID: serverID, name: name) }

    public init(
        serverID: UUID,
        name: String,
        title: String? = nil,
        description: String = "",
        inputSchema: [String: JSONValue] = ["type": "object"],
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.serverID = serverID
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

/// What a call to an MCP server's tool produced, made into text for the model.
public struct MCPToolCallResult: Hashable, Codable, Sendable {
    /// The result as text: the tool's text, and one short note for each piece of content
    /// that is not text.
    public var text: String
    /// The tool, or the call, failed. The text says how.
    public var isError: Bool
    /// Images in the result. Each is a note in the text, not shown.
    public var imageCount: Int
    /// Audio clips in the result. Each is a note in the text.
    public var audioCount: Int
    /// Embedded resources that were binary data. Each is a note in the text.
    public var binaryResourceCount: Int
    /// Links to resources. Each is one line in the text.
    public var resourceLinkCount: Int
    /// Content of a kind the app does not know. Each is a note in the text.
    public var unknownContentCount: Int

    public init(
        text: String,
        isError: Bool = false,
        imageCount: Int = 0,
        audioCount: Int = 0,
        binaryResourceCount: Int = 0,
        resourceLinkCount: Int = 0,
        unknownContentCount: Int = 0
    ) {
        self.text = text
        self.isError = isError
        self.imageCount = imageCount
        self.audioCount = audioCount
        self.binaryResourceCount = binaryResourceCount
        self.resourceLinkCount = resourceLinkCount
        self.unknownContentCount = unknownContentCount
    }

    /// Pieces of content the model was told about but not given: images, audio, binary
    /// resources and unknown kinds.
    public var omittedContentCount: Int {
        imageCount + audioCount + binaryResourceCount + unknownContentCount
    }
}

/// Which of the protocol's two forms a server speaks. See docs/spec/mcp.md, "The two eras".
public enum MCPProtocolEra: String, Hashable, Codable, Sendable, CaseIterable {
    /// Revision 2026-07-28 and later: no handshake, every request says its version.
    case modern
    /// Revision 2025-11-25 and earlier: an `initialize` handshake first.
    case legacy
}

/// What a server's process is doing now.
public enum MCPServerStatus: Hashable, Codable, Sendable {
    /// Not running. It starts when it is next used.
    case stopped
    /// The process has been started and has not yet answered.
    case starting
    /// Answering. `toolCount` is every tool the server offers, switched off or not.
    case running(toolCount: Int, era: MCPProtocolEra, protocolVersion: String)
    /// It could not be started, or it stopped by itself. The reason is written by the app
    /// and is safe to show; it holds nothing from a conversation. It starts again when it
    /// is next used.
    case failed(reason: String)

    public var isRunning: Bool {
        if case .running = self { true } else { false }
    }
}
