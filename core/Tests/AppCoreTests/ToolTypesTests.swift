import AppCore
import Foundation
import Testing

@Suite struct ToolTypesTests {
    static let spec = ToolSpec(
        name: "read_file",
        description: "Read a file.",
        parameters: [
            "type": "object",
            "properties": ["path": ["type": "string", "description": "File to read."]],
            "required": ["path"],
        ]
    )

    static let call = ToolCall(id: "call-7", name: "read_file", arguments: ["path": "a.txt", "start_line": 3])

    // MARK: ToolSpec

    @Test func specRoundTripsWithItsFieldNames() throws {
        #expect(try roundTrip(Self.spec) == Self.spec)
        let object = try jsonObject(Self.spec)
        #expect(Set(object.keys) == ["name", "description", "parameters"])
        #expect(object["name"] as? String == "read_file")
        let parameters = try #require(object["parameters"] as? [String: Any])
        #expect(parameters["type"] as? String == "object")
        #expect(parameters["required"] as? [String] == ["path"])
    }

    /// The form chat templates and the engine library take: the spec wrapped as a function.
    @Test func functionSchemaWrapsTheSpec() {
        #expect(
            Self.spec.functionSchema == [
                "type": "function",
                "function": [
                    "name": "read_file",
                    "description": "Read a file.",
                    "parameters": [
                        "type": "object",
                        "properties": ["path": ["type": "string", "description": "File to read."]],
                        "required": ["path"],
                    ],
                ],
            ]
        )
        #expect(
            Self.spec.functionSchema.objectValue?["function"]?.objectValue?["parameters"]
                == .object(Self.spec.parameters)
        )
    }

    @Test func specIsMutableAndHashable() {
        var other = Self.spec
        #expect(other == Self.spec)
        other.description = "Changed."
        #expect(other != Self.spec)
        other.name = "x"
        other.parameters = [:]
        #expect(Set([Self.spec, other, Self.spec]).count == 2)
    }

    // MARK: ToolCall

    @Test func callRoundTripsWithItsFieldNames() throws {
        #expect(try roundTrip(Self.call) == Self.call)
        let object = try jsonObject(Self.call)
        #expect(Set(object.keys) == ["id", "name", "arguments"])
        #expect(object["id"] as? String == "call-7")
        #expect((object["arguments"] as? [String: Any])?["start_line"] as? Int == 3)
        #expect(
            try decode(ToolCall.self, from: #"{"id": "x", "name": "search", "arguments": {"glob": "*.md"}}"#)
                == ToolCall(id: "x", name: "search", arguments: ["glob": "*.md"])
        )
    }

    /// An engine that gives a call no identifier still gets one, so the result can be tied to it.
    @Test func callGetsAFreshIdentifierAndNoArgumentsByDefault() {
        let first = ToolCall(name: "list_files")
        let second = ToolCall(name: "list_files")
        #expect(first.arguments.isEmpty)
        #expect(!first.id.isEmpty)
        #expect(first.id != second.id)
        #expect(UUID(uuidString: first.id) != nil)
        #expect(Self.call.id == "call-7")
    }

    @Test func callIsHashable() {
        var changed = Self.call
        changed.arguments["start_line"] = 4
        #expect(Set([Self.call, Self.call, changed]).count == 2)
    }

    // MARK: ToolResult

    @Test func resultRoundTripsWithItsFieldNames() throws {
        let result = ToolResult(
            callID: "call-7",
            toolName: "write_file",
            content: "denied",
            isError: true,
            wasDenied: true
        )
        #expect(try roundTrip(result) == result)
        let object = try jsonObject(result)
        #expect(Set(object.keys) == ["callID", "toolName", "content", "isError", "wasDenied", "attachments"])
        #expect(object["callID"] as? String == "call-7")
        #expect(object["wasDenied"] as? Bool == true)
    }

    /// What `generate_image` made is kept with the result, beside the text the model reads.
    @Test func resultKeepsWhatTheCallMadeForTheUser() throws {
        let picture = Attachment(
            kind: .image,
            fileName: "image.png",
            data: Data([1, 2, 3]),
            mediaType: "image/png",
            byteCount: 3
        )
        let result = ToolResult(callID: "c", toolName: "generate_image", content: "made", attachments: [picture])
        #expect(result.attachments == [picture])
        #expect(try roundTrip(result) == result)
        #expect(ToolResult(callID: "c", toolName: "generate_image", content: "made").attachments.isEmpty)
        #expect(result != ToolResult(callID: "c", toolName: "generate_image", content: "made"))
    }

    @Test func resultDefaultsToSuccess() {
        let result = ToolResult(callID: "c", toolName: "read_file", content: "1\ttext")
        #expect(result.isError == false)
        #expect(result.wasDenied == false)
        #expect(result.content == "1\ttext")
        var failed = result
        failed.isError = true
        #expect(failed != result)
        #expect(Set([result, failed, result]).count == 2)
    }

    // MARK: RejectedToolCall

    @Test func rejectionRoundTripsWithItsFieldNames() throws {
        let rejection = RejectedToolCall(id: "call-9", reason: .unknownTool, toolName: "open_file")
        #expect(try roundTrip(rejection) == rejection)
        let object = try jsonObject(rejection)
        #expect(Set(object.keys) == ["id", "reason", "toolName"])
        #expect(object["reason"] as? String == "unknown_tool")
        #expect(object["toolName"] as? String == "open_file")
    }

    /// A rejection holds nothing the model wrote except, at most, a tool name.
    @Test func rejectionGetsAFreshIdentifierAndNoToolNameByDefault() {
        let first = RejectedToolCall(reason: .malformed)
        let second = RejectedToolCall(reason: .malformed)
        #expect(first.toolName == nil)
        #expect(!first.id.isEmpty)
        #expect(first.id != second.id)
        #expect(first != second)
        #expect(Mirror(reflecting: first).children.compactMap(\.label).sorted() == ["id", "reason", "toolName"])
    }

    @Test(arguments: [
        (RejectedToolCall.Reason.malformed, "malformed"),
        (.incomplete, "incomplete"),
        (.missingName, "missing_name"),
        (.unknownTool, "unknown_tool"),
        (.invalidArguments, "invalid_arguments"),
        (.tooLarge, "too_large"),
    ])
    func rejectionReasonRawValue(reason: RejectedToolCall.Reason, raw: String) {
        #expect(reason.rawValue == raw)
        #expect(RejectedToolCall.Reason(rawValue: raw) == reason)
        #expect(RejectedToolCall.Reason.allCases.count == 6)
    }

    // MARK: Permissions

    /// The raw values are the `folder_permissions.mode` column values in
    /// docs/spec/privacy-and-storage.md.
    @Test func permissionModeRawValuesAreTheColumnValues() throws {
        #expect(PermissionMode.allCases.map(\.rawValue) == ["ask", "always_allow"])
        #expect(try roundTrip(PermissionMode.alwaysAllow) == .alwaysAllow)
        #expect(try decode([PermissionMode].self, from: #"["ask", "always_allow"]"#) == [.ask, .alwaysAllow])
        #expect(throws: (any Error).self) { try decode([PermissionMode].self, from: #"["sometimes"]"#) }
    }

    /// A store is whatever keeps a mode per folder; this is the smallest thing that conforms.
    @Test func aStoreKeepsOneModePerFolder() async throws {
        actor Store: PermissionStore {
            var modes: [String: PermissionMode] = [:]
            func permissionMode(forWorkingFolder path: String) -> PermissionMode { modes[path] ?? .ask }
            func setPermissionMode(_ mode: PermissionMode, forWorkingFolder path: String) { modes[path] = mode }
        }
        let store: any PermissionStore = Store()
        #expect(try await store.permissionMode(forWorkingFolder: "/a") == .ask)
        try await store.setPermissionMode(.alwaysAllow, forWorkingFolder: "/a")
        #expect(try await store.permissionMode(forWorkingFolder: "/a") == .alwaysAllow)
        #expect(try await store.permissionMode(forWorkingFolder: "/b") == .ask)
    }
}
