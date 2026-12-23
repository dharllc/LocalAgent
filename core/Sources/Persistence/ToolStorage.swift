import AppCore
import Foundation

/// How a message's tool calls and tool result are written to the `messages` table: as JSON
/// text in `tool_calls_json` and `tool_result_json`.
///
/// The form is defined here, not by the `Codable` conformances of the shared types, so that
/// renaming a property in AppCore cannot change what is on disk, and so that a value read
/// back is exactly the value that was saved. Plain JSON cannot promise the second: it has
/// one number type, so `2.0` would come back as the integer `2`, and it has no way to write
/// infinity. Arguments are therefore stored with each value's kind written out:
///
///     [{"arguments":{"path":{"string":"notes.txt"},"start_line":{"int":3}},"id":"call-1","name":"read_file"}]
///
/// Keys are sorted, so the same value always gives the same text, and `/` is not escaped,
/// so a path is in the file as it is written.
///
/// A call to an MCP server's tool (M5) also says which server and which of its tools it was
/// for, in a `server` object beside the three keys above:
///
///     "server":{"id":"6F1C2D3E-…","name":"Notes","title":"Search notes","tool":"search"}
///
/// `id` is the server's identifier as a UUID string, `name` the server's name when the call
/// was made, `tool` the tool's own name, and `title` the tool's name for people, left out
/// when the server gives none. A call that was not for a server's tool has no `server` key
/// at all: its text is what it was before M5, and a call saved before M5 reads back with no
/// server.
///
/// A result says how long the tool ran, in milliseconds, under `duration_ms`:
///
///     {"call_id":"call-1","content":"3\tthird line","duration_ms":41.5,"is_error":false,
///      "tool_name":"read_file","was_denied":false}
///
/// The key is left out when the call has no duration: nothing ran (it was denied, malformed
/// or never started). A result saved before calls were timed has no such key either, reads
/// back with no duration, and its text is what it was.
enum ToolStorage {
    /// The `tool_calls_json` value for a message's calls. `nil` (NULL) when there are none.
    static func json(for calls: [ToolCall]) throws -> String? {
        guard !calls.isEmpty else { return nil }
        return try text(calls.map(StoredToolCall.init))
    }

    /// The calls a `tool_calls_json` value holds. NULL holds none.
    static func toolCalls(from json: String?) throws -> [ToolCall] {
        guard let json else { return [] }
        return try value([StoredToolCall].self, from: json).map(\.toolCall)
    }

    /// The `tool_result_json` value for a message's result. `nil` (NULL) when it has none.
    static func json(for result: ToolResult?) throws -> String? {
        guard let result else { return nil }
        return try text(StoredToolResult(result))
    }

    /// The result a `tool_result_json` value holds. NULL holds none.
    static func toolResult(from json: String?) throws -> ToolResult? {
        guard let json else { return nil }
        return try value(StoredToolResult.self, from: json).toolResult
    }

    // Infinity and not-a-number have no JSON spelling. Written as these strings, they are
    // saved like any other number instead of making the save fail.
    private static let infinity = "inf"
    private static let negativeInfinity = "-inf"
    private static let notANumber = "nan"

    private static func text(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: infinity,
            negativeInfinity: negativeInfinity,
            nan: notANumber
        )
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func value<Value: Decodable>(_ type: Value.Type, from json: String) throws -> Value {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: infinity,
            negativeInfinity: negativeInfinity,
            nan: notANumber
        )
        return try decoder.decode(type, from: Data(json.utf8))
    }
}

/// One element of `tool_calls_json`.
private struct StoredToolCall: Codable {
    var id: String
    var name: String
    var arguments: [String: StoredJSONValue]
    /// Left out of the text when the call was not for an MCP server's tool.
    var server: StoredToolCallServer?

    init(_ call: ToolCall) {
        id = call.id
        name = call.name
        arguments = call.arguments.mapValues(StoredJSONValue.init)
        server = call.server.map(StoredToolCallServer.init)
    }

    var toolCall: ToolCall {
        ToolCall(id: id, name: name, arguments: arguments.mapValues(\.value), server: server?.toolCallServer)
    }
}

/// The `server` object of an element of `tool_calls_json`.
private struct StoredToolCallServer: Codable {
    var serverID: UUID
    var serverName: String
    var toolName: String
    /// Left out of the text when the server gives the tool no title.
    var toolTitle: String?

    enum CodingKeys: String, CodingKey {
        case serverID = "id"
        case serverName = "name"
        case toolName = "tool"
        case toolTitle = "title"
    }

    init(_ server: ToolCallServer) {
        serverID = server.serverID
        serverName = server.serverName
        toolName = server.toolName
        toolTitle = server.toolTitle
    }

    var toolCallServer: ToolCallServer {
        ToolCallServer(serverID: serverID, serverName: serverName, toolName: toolName, toolTitle: toolTitle)
    }
}

/// The object in `tool_result_json`.
private struct StoredToolResult: Codable {
    var callID: String
    var toolName: String
    var content: String
    var isError: Bool
    var wasDenied: Bool
    /// Left out of the text when the call has no duration.
    var durationMs: Double?

    enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case toolName = "tool_name"
        case content
        case isError = "is_error"
        case wasDenied = "was_denied"
        case durationMs = "duration_ms"
    }

    init(_ result: ToolResult) {
        callID = result.callID
        toolName = result.toolName
        content = result.content
        isError = result.isError
        wasDenied = result.wasDenied
        durationMs = result.durationMs
    }

    var toolResult: ToolResult {
        ToolResult(
            callID: callID,
            toolName: toolName,
            content: content,
            isError: isError,
            wasDenied: wasDenied,
            durationMs: durationMs
        )
    }
}

/// A `JSONValue` as an object with one key that names its kind:
/// `{"null":null}`, `{"bool":true}`, `{"int":3}`, `{"double":0.5}`, `{"string":"…"}`,
/// `{"array":[…]}`, `{"object":{…}}`.
private struct StoredJSONValue: Codable {
    var value: JSONValue

    enum Kind: String, CodingKey {
        case null
        case bool
        case int
        case double
        case string
        case array
        case object
    }

    init(_ value: JSONValue) {
        self.value = value
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Kind.self)
        guard container.allKeys.count == 1, let kind = container.allKeys.first else {
            // The description names the problem only, never what was stored.
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [], debugDescription: "A stored tool argument has no single kind.")
            )
        }
        switch kind {
        case .null: value = .null
        case .bool: value = .bool(try container.decode(Bool.self, forKey: kind))
        case .int: value = .int(try container.decode(Int.self, forKey: kind))
        case .double: value = .double(try container.decode(Double.self, forKey: kind))
        case .string: value = .string(try container.decode(String.self, forKey: kind))
        case .array: value = .array(try container.decode([StoredJSONValue].self, forKey: kind).map(\.value))
        case .object:
            value = .object(try container.decode([String: StoredJSONValue].self, forKey: kind).mapValues(\.value))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Kind.self)
        switch value {
        case .null: try container.encodeNil(forKey: .null)
        case .bool(let value): try container.encode(value, forKey: .bool)
        case .int(let value): try container.encode(value, forKey: .int)
        case .double(let value): try container.encode(value, forKey: .double)
        case .string(let value): try container.encode(value, forKey: .string)
        case .array(let value): try container.encode(value.map(StoredJSONValue.init), forKey: .array)
        case .object(let value): try container.encode(value.mapValues(StoredJSONValue.init), forKey: .object)
        }
    }
}
