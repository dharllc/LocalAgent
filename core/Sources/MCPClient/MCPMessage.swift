import AppCore
import Foundation

/// One line from a server, read as a JSON-RPC 2.0 message.
enum IncomingMessage: Hashable {
    /// What a response carries.
    enum Outcome: Hashable {
        case result([String: JSONValue])
        case error(code: Int, message: String, data: JSONValue?)
        /// A response with neither an error nor a result that is an object.
        case malformed
    }

    /// An answer to a request of the client's. The client only ever sends whole numbers
    /// as identifiers, so an answer to anything else is not read as a response at all.
    case response(id: Int, outcome: Outcome)
    /// A request from the server. Only servers of the legacy era send them.
    case request(id: JSONValue, method: String)
    case notification(method: String)

    /// `nil` when the line is not a message: not JSON, not an object (a batch is not
    /// accepted), or an object that is none of the three kinds above.
    init?(line: String) {
        guard let fields = JSONValue(jsonString: line)?.objectValue else { return nil }
        let id = fields["id"] ?? .null
        if let method = fields["method"]?.stringValue {
            self = id.isNull ? .notification(method: method) : .request(id: id, method: method)
        } else if let number = id.intValue {
            if let error = fields["error"]?.objectValue {
                self = .response(
                    id: number,
                    outcome: .error(
                        code: error["code"]?.intValue ?? 0,
                        message: error["message"]?.stringValue ?? "",
                        data: error["data"]
                    )
                )
            } else if let result = fields["result"]?.objectValue {
                self = .response(id: number, outcome: .result(result))
            } else {
                self = .response(id: number, outcome: .malformed)
            }
        } else {
            return nil
        }
    }
}

/// The lines the client writes. Each is one JSON object with no line break in it: the
/// encoder writes a line break inside a string as an escape.
enum OutgoingMessage {
    static func request(id: Int, method: String, params: [String: JSONValue]) -> String {
        JSONValue.object(["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": .object(params)])
            .jsonString()
    }

    static func notification(method: String, params: [String: JSONValue]? = nil) -> String {
        var fields: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        fields["params"] = params.map { .object($0) }
        return JSONValue.object(fields).jsonString()
    }

    /// The empty result that answers a legacy server's `ping`.
    static func emptyResult(id: JSONValue) -> String {
        JSONValue.object(["jsonrpc": "2.0", "id": id, "result": [:]]).jsonString()
    }

    static func error(id: JSONValue, code: Int, message: String) -> String {
        JSONValue.object([
            "jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)],
        ])
        .jsonString()
    }

    /// What every request of the modern era carries in `params._meta`: the revision it is
    /// written in, the client's capabilities (none), and the client's name.
    static func requestMetadata(version: String, client: MCPClientInfo) -> JSONValue {
        [
            "io.modelcontextprotocol/protocolVersion": .string(version),
            "io.modelcontextprotocol/clientCapabilities": [:],
            "io.modelcontextprotocol/clientInfo": ["name": .string(client.name), "version": .string(client.version)],
        ]
    }
}

/// JSON-RPC error codes the client knows by number.
enum ErrorCode {
    /// The standard "method not found", which answers a legacy server's requests.
    static let methodNotFound = -32601
    /// The modern era's `MissingRequiredClientCapability`.
    static let missingClientCapability = -32021
    /// The modern era's `UnsupportedProtocolVersion`. Its data lists what is supported.
    static let unsupportedProtocolVersion = -32022
}

/// Reading a tool list and a tool result out of a server's answers.
enum ToolPayload {
    /// The tools on one page of a `tools/list` result. An entry without a name is left out.
    static func tools(in result: [String: JSONValue], serverID: UUID) throws(MCPError) -> [MCPToolDescriptor] {
        guard let entries = result["tools"]?.arrayValue else {
            throw .invalidResponse(detail: "the tool list held no tools")
        }
        return entries.compactMap { entry in
            guard let fields = entry.objectValue, let name = fields["name"]?.stringValue, !name.isEmpty else {
                return nil
            }
            let annotations = fields["annotations"]?.objectValue ?? [:]
            return MCPToolDescriptor(
                serverID: serverID,
                name: name,
                title: fields["title"]?.stringValue ?? annotations["title"]?.stringValue,
                description: fields["description"]?.stringValue ?? "",
                inputSchema: fields["inputSchema"]?.objectValue ?? ["type": "object"],
                readOnlyHint: annotations["readOnlyHint"]?.boolValue,
                destructiveHint: annotations["destructiveHint"]?.boolValue,
                idempotentHint: annotations["idempotentHint"]?.boolValue,
                openWorldHint: annotations["openWorldHint"]?.boolValue
            )
        }
    }

    /// How long a modern server says a page of its tool list stays fresh. Absent, negative
    /// or not a whole number all mean "not at all", as the specification says.
    static func freshness(of result: [String: JSONValue]) -> Duration {
        .milliseconds(max(0, result["ttlMs"]?.intValue ?? 0))
    }

    /// The strings in a JSON array of strings; `nil` when the value is not an array.
    static func strings(_ value: JSONValue?) -> [String]? {
        value?.arrayValue?.compactMap(\.stringValue)
    }

    /// A `tools/call` result as text for the model.
    ///
    /// - Text blocks are joined by line breaks, in order.
    /// - An embedded resource that is text is included under a line naming its URI.
    /// - An image, an audio clip, an embedded binary resource and content of an unknown
    ///   kind are each replaced by one bracketed note, and counted.
    /// - A resource link is one line.
    /// - `structuredContent` is added as JSON when the result has no text block.
    static func flatten(_ result: [String: JSONValue]) -> MCPToolCallResult {
        var flattened = MCPToolCallResult(text: "", isError: result["isError"]?.boolValue ?? false)
        var parts: [String] = []
        var hasText = false
        for block in result["content"]?.arrayValue ?? [] {
            let fields = block.objectValue ?? [:]
            let type = fields["mimeType"]?.stringValue ?? "unknown type"
            switch fields["type"]?.stringValue {
            case "text":
                hasText = true
                parts.append(fields["text"]?.stringValue ?? "")
            case "image":
                flattened.imageCount += 1
                parts.append("[The tool returned an image (\(type)). It is not shown.]")
            case "audio":
                flattened.audioCount += 1
                parts.append("[The tool returned audio (\(type)). It is not included.]")
            case "resource_link":
                flattened.resourceLinkCount += 1
                let name = fields["title"]?.stringValue ?? fields["name"]?.stringValue ?? "resource"
                parts.append("[Link to \(name): \(fields["uri"]?.stringValue ?? "no address given")]")
            case "resource":
                let resource = fields["resource"]?.objectValue ?? [:]
                let uri = resource["uri"]?.stringValue ?? "no address given"
                if let text = resource["text"]?.stringValue {
                    parts.append("[Resource: \(uri)]\n\(text)")
                } else {
                    flattened.binaryResourceCount += 1
                    let type = resource["mimeType"]?.stringValue ?? "unknown type"
                    parts.append("[The tool returned a binary resource, \(uri) (\(type)). It is not included.]")
                }
            default:
                flattened.unknownContentCount += 1
                parts.append("[The tool returned content of a kind this app does not know. It is not included.]")
            }
        }
        if !hasText, let structured = result["structuredContent"], !structured.isNull {
            parts.append(structured.jsonString())
        }
        let text = parts.joined(separator: "\n")
        flattened.text = text.isEmpty ? "[The tool returned no content.]" : text
        return flattened
    }
}
