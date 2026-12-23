import AppCore
import Foundation
import MCPClient

// How the tools of MCP servers are named and described to the model. See docs/spec/mcp.md,
// "In a chat". Nothing here speaks to a server.

/// A tool of an MCP server as one chat offers it to the model.
public struct OfferedServerTool: Hashable, Sendable {
    /// The name the model calls it by: `<server>__<tool>`, unique within the chat.
    public let offeredName: String
    /// The server's name, as the user wrote it.
    public let serverName: String
    /// The tool as its server described it.
    public let tool: MCPToolDescriptor
    /// The configured program that supplied this tool when the turn prepared its list.
    var definition: MCPServerManager.Definition?

    /// The tool as it is described to the model: the server's own description and schema
    /// under the offered name.
    public var spec: ToolSpec {
        ToolSpec(name: offeredName, description: tool.description, parameters: tool.inputSchema)
    }

    /// What a call to this tool is marked with, so its row can name the server and the tool.
    public var reference: ToolCallServer {
        ToolCallServer(serverID: tool.serverID, serverName: serverName, toolName: tool.name, toolTitle: tool.title)
    }

    /// The properties the tool's input schema lists under `required`.
    var requiredArguments: [String] {
        tool.inputSchema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    /// The tool in a few words, for the list in the system prompt: the start of its
    /// description, up to the end of its first sentence or line. The definitions are in
    /// the prompt already, so this is kept short.
    func brief(maxLength: Int) -> String {
        let words = tool.description.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var text = Self.oneLine(words)
        if let end = text.range(of: ". ") { text = String(text[..<end.lowerBound]) }
        if text.hasSuffix(".") { text.removeLast() }
        // The title and the server's name are a server's and a user's words too: whatever
        // goes into the app's own instructions is one line.
        if text.isEmpty { text = Self.oneLine(tool.title ?? "") }
        if text.isEmpty { text = "a tool of " + Self.oneLine(serverName) }
        return text.count > maxLength ? text.prefix(maxLength).trimmingCharacters(in: .whitespaces) + "…" : text
    }

    /// Text as one line: every run of spaces, line breaks and control characters is one space.
    static func oneLine(_ text: String) -> String {
        text.split { character in
            character.isWhitespace || character.unicodeScalars.allSatisfy { $0.properties.generalCategory == .control }
        }.joined(separator: " ")
    }

    /// Checks that a call gives every argument the tool's schema requires, and that it can
    /// be sent at all. Nothing else about the arguments is checked: the server is the judge
    /// of its own input.
    func check(_ call: ToolCall) throws(ToolFailure) {
        var problems = requiredArguments.filter { call.arguments[$0] == nil }.map {
            "- Missing required argument \"\($0)\"."
        }
        // JSON has no way to write infinity or not-a-number, so such a call cannot be
        // shown to the user as it would be sent, or sent.
        if JSONValue.object(call.arguments).hasNonFiniteNumber {
            problems.append("- A number in the arguments is infinite or not a number, which cannot be sent.")
        }
        guard !problems.isEmpty else { return }
        let list = problems.joined(separator: "\n")
        throw ToolFailure("The call to \(offeredName) is not valid:\n\(list)\n\(usage)")
    }

    /// One line naming the tool's arguments, required ones first, for the error returned to
    /// the model when a call leaves one out.
    var usage: String {
        let required = requiredArguments
        let properties = tool.inputSchema["properties"]?.objectValue ?? [:]
        let optional = properties.keys.filter { !required.contains($0) }.sorted()
        let described = (required + optional).map { name in
            let type = properties[name]?.objectValue?["type"]?.stringValue
            let kind = required.contains(name) ? "required" : "optional"
            return "\(name) (\(type.map { "\($0), " } ?? "")\(kind))"
        }
        return described.isEmpty
            ? "\(offeredName) takes no arguments."
            : "Arguments of \(offeredName): \(described.joined(separator: ", "))."
    }
}

/// The server tools a turn offers, each under a name that is unique within the chat.
///
/// A name is `<server>__<tool>`: a short form of the server's name, two underscores, and
/// the tool's name. The whole is limited to letters, digits, underscore and hyphen and to
/// 64 characters, which is what chat templates and models handle reliably. Which server
/// and tool a name stands for is looked up here and never worked out from the name.
public struct ServerToolTable: Hashable, Sendable {
    /// One server's part: its name and the tools it offers.
    public struct Server: Hashable, Sendable {
        public var id: UUID
        public var name: String
        public var tools: [MCPToolDescriptor]
        var definition: MCPServerManager.Definition?

        public init(id: UUID, name: String, tools: [MCPToolDescriptor], definition: MCPServerManager.Definition? = nil)
        {
            self.id = id
            self.name = name
            self.tools = tools
            self.definition = definition
        }
    }

    static let separator = "__"
    static let maxNameLength = 64
    static let maxServerLength = 24

    /// Every tool, in the order of the servers and of each server's own list.
    public let tools: [OfferedServerTool]
    private let indexByName: [String: Int]

    /// - Parameter servers: In the order the names are to be given out. Two servers whose
    ///   names shorten to the same thing are told apart by a number on the later one, and
    ///   so are two tools of one server whose names do.
    public init(servers: [Server]) {
        var tools: [OfferedServerTool] = []
        var prefixes = Set<String>()
        for server in servers {
            let prefix = Self.unused(Self.slug(server.name), among: &prefixes, limit: Self.maxServerLength + 4)
            let room = Self.maxNameLength - prefix.count - Self.separator.count
            var names = Set<String>()
            for tool in server.tools {
                let name = Self.unused(Self.cleaned(tool.name), among: &names, limit: room)
                tools.append(
                    OfferedServerTool(
                        offeredName: prefix + Self.separator + name,
                        serverName: server.name,
                        tool: tool,
                        definition: server.definition
                    )
                )
            }
        }
        self.tools = tools
        indexByName = Dictionary(uniqueKeysWithValues: tools.enumerated().map { ($1.offeredName, $0) })
    }

    /// The tool offered under this name, if one is.
    public subscript(offeredName: String) -> OfferedServerTool? {
        indexByName[offeredName].map { tools[$0] }
    }

    /// A server's name as the first part of its tools' names: its letters and digits (and
    /// hyphens), with everything else between them as one underscore. It never contains
    /// two underscores in a row, and never begins or ends with one.
    static func slug(_ name: String) -> String {
        var slug = ""
        for character in name {
            if character.isASCII, character.isLetter || character.isNumber || character == "-" {
                slug.append(character)
            } else if !slug.isEmpty, !slug.hasSuffix("_") {
                slug.append("_")
            }
        }
        slug = String(slug.prefix(maxServerLength))
        while slug.hasSuffix("_") { slug.removeLast() }
        return slug.isEmpty ? "server" : slug
    }

    /// A tool's name with every character a tool name may not have made an underscore.
    static func cleaned(_ name: String) -> String {
        let cleaned = String(
            name.map { character in
                character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
                    ? character : "_"
            }
        )
        return cleaned.isEmpty ? "tool" : cleaned
    }

    /// `name` cut to `limit`, or, when that is taken, cut further and numbered: `_2`, `_3`
    /// and so on. The result is noted as taken.
    private static func unused(_ name: String, among taken: inout Set<String>, limit: Int) -> String {
        var candidate = String(name.prefix(limit))
        var number = 1
        while !taken.insert(candidate).inserted {
            number += 1
            let suffix = "_\(number)"
            candidate = String(name.prefix(limit - suffix.count)) + suffix
        }
        return candidate
    }

    // MARK: Context cost

    /// Bytes of a tool's definition that make one token, roughly. See ``approximateTokens(of:)``.
    static let bytesPerToken = 3.5

    /// About how many tokens these tools' definitions add to every prompt.
    ///
    /// It is an estimate from the size of the text: each definition as the JSON a chat
    /// template is given (name, description and input schema), counted in UTF-8 bytes and
    /// divided by ``bytesPerToken``. The exact number depends on the model's tokenizer and
    /// its template, which only a loaded model has. See docs/spec/mcp.md, "Settings".
    public static func approximateTokens(of tools: [MCPToolDescriptor]) -> Int {
        let bytes = tools.reduce(0) { total, tool in
            let spec = ToolSpec(name: tool.name, description: tool.description, parameters: tool.inputSchema)
            return total + spec.functionSchema.jsonString().utf8.count
        }
        return Int((Double(bytes) / bytesPerToken).rounded(.up))
    }
}

extension JSONValue {
    /// Whether the value holds, anywhere in it, a number JSON cannot write.
    var hasNonFiniteNumber: Bool {
        switch self {
        case .double(let number): !number.isFinite
        case .array(let elements): elements.contains(where: \.hasNonFiniteNumber)
        case .object(let members): members.values.contains(where: \.hasNonFiniteNumber)
        case .null, .bool, .int, .string: false
        }
    }
}
