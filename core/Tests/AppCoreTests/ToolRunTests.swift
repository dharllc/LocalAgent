import AppCore
import Foundation
import Testing

/// The shape of the second thing an anonymous chat may write to disk: a tool call's row.
///
/// AGENTS.md hard rule 3 lets an anonymous chat leave a content-free metrics row and
/// nothing else, and hard rule 4 says such a row never contains or references content.
/// `ToolRunRecord` is what the metrics recorder is handed for a tool call, so its fields
/// are pinned here by name and type, as `PrivacyInvariantTests` pins a response's row. If
/// one of these fails because a field was added, check the field before updating the list:
///
/// - It must not be anything the model wrote or a tool returned, and not the name of a
///   server or of a server's tool: those are what the user configured and what was called.
/// - It must not identify or point to a chat, a message or a response.
/// - It needs a column in the table in docs/spec/analytics.md, "Tools".
@Suite struct ToolRunTests {
    static let run = ToolRun(kind: .runCommand, outcome: .error, durationMs: 1_250.5)
    static let record = ToolRunRecord(
        id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        createdAt: Fixture.date,
        run: run,
        anonymous: true,
        appVersion: "0.1.0"
    )

    static func fields(of value: Any) -> [String: String] {
        var result: [String: String] = [:]
        for child in Mirror(reflecting: value).children {
            result[child.label ?? "?"] = String(describing: type(of: child.value))
        }
        return result
    }

    // MARK: The shape

    @Test func aToolCallsRowHasExactlyTheContentFreeFields() throws {
        #expect(
            Self.fields(of: Self.record) == [
                "id": "UUID",  // The row's own identity.
                "createdAt": "Date",
                "run": "ToolRun",
                "anonymous": "Bool",
                "appVersion": "String",  // The app's own version. The only text there is.
            ]
        )
        #expect(
            Self.fields(of: Self.run) == [
                "kind": "ToolRunKind",
                "outcome": "ToolRunOutcome",
                "durationMs": "Optional<Double>",
            ]
        )
        // What is encoded is what is stored: no custom coding adds a key.
        let encoded = try jsonObject(Self.record)
        #expect(Set(encoded.keys) == ["id", "createdAt", "run", "anonymous", "appVersion"])
        #expect(Set(try #require(encoded["run"] as? [String: Any]).keys) == ["kind", "outcome", "durationMs"])
        #expect(try roundTrip(Self.record) == Self.record)
    }

    /// The fields are exactly the columns in docs/spec/analytics.md, "Tools".
    @Test func theFieldsAreExactlyTheColumnsInTheSpec() {
        let properties = Self.fields(of: Self.record).keys.filter { $0 != "run" } + Self.fields(of: Self.run).keys
        #expect(
            Set(properties.map(PrivacyInvariantTests.columnName))
                == ["id", "created_at", "kind", "duration_ms", "outcome", "anonymous", "app_version"]
        )
    }

    /// No field could say which tool of which server, with what, in which chat.
    @Test func noFieldIsNamedAfterAChatOrACallsContent() {
        let forbidden: Set<String> = [
            "chat", "message", "conversation", "generation", "content", "text", "title", "response", "name", "names",
            "server", "argument", "arguments", "result", "output", "file", "folder", "path", "command", "call",
        ]
        for name in Array(Self.fields(of: Self.record).keys) + Self.fields(of: Self.run).keys {
            let words = Set(PrivacyInvariantTests.columnName(name).split(separator: "_").map(String.init))
            #expect(words.isDisjoint(with: forbidden), "\(name)")
        }
        // The one string is the app's version, and the one identifier the row's own.
        let record = Self.fields(of: Self.record)
        #expect(record.filter { $0.value.contains("String") }.keys.sorted() == ["appVersion"])
        #expect(record.filter { $0.value.contains("UUID") }.keys.sorted() == ["id"])
        #expect(Self.fields(of: Self.run).values.allSatisfy { !$0.contains("String") && !$0.contains("UUID") })
    }

    // MARK: The fixed words

    @Test func theKindsAndTheOutcomesAreFixedVocabularies() throws {
        #expect(
            ToolRunKind.allCases.map(\.rawValue)
                == [
                    "list_files", "read_file", "search", "write_file", "edit_file", "run_command", "use_skill",
                    "save_skill", "remove_skill", "generate_image", "generate_video", "mcp", "unknown",
                ]
        )
        #expect(ToolRunOutcome.allCases.map(\.rawValue) == ["done", "error", "denied", "stopped", "malformed"])
        // Nothing else can be put in them, and a word outside the lists does not decode.
        #expect(ToolRunKind(rawValue: "Notes__search") == nil)
        #expect(ToolRunOutcome(rawValue: "a server said no") == nil)
        let encoded = try jsonObject(Self.run)
        #expect(encoded["kind"] as? String == "run_command")
        #expect(encoded["outcome"] as? String == "error")
    }

    /// The kind is taken from a call without taking anything the model or a server wrote.
    @Test func theKindOfACallNeverCarriesItsName() {
        for name in ["list_files", "read_file", "search", "write_file", "edit_file", "run_command"] {
            #expect(ToolRunKind(ToolCall(name: name, arguments: ["path": "SECRET.txt"])).rawValue == name)
        }
        // A server's tool is `mcp`, whatever the server and the tool are called, even when
        // it was offered under a name a built-in tool has.
        let server = ToolCallServer(serverID: UUID(), serverName: "SECRET-SERVER", toolName: "SECRET-TOOL")
        #expect(ToolRunKind(ToolCall(name: "SECRET-SERVER__SECRET-TOOL", server: server)) == .mcp)
        #expect(ToolRunKind(ToolCall(name: "read_file", server: server)) == .mcp)
        // A name that is no tool's is `unknown`, and so is a call that names itself after
        // one of the two words that are not tools.
        #expect(ToolRunKind(ToolCall(name: "open_the_SECRET_door")) == .unknown)
        #expect(ToolRunKind(ToolCall(name: "")) == .unknown)
        #expect(ToolRunKind(ToolCall(name: "mcp")) == .unknown)
        #expect(ToolRunKind(ToolCall(name: "unknown")) == .unknown)
        #expect(ToolRunKind(ToolCall(name: "Read_File")) == .unknown)
    }

    // MARK: Values

    @Test func aRunWithNoDurationIsACallThatDidNotRun() throws {
        let denied = ToolRun(kind: .writeFile, outcome: .denied)
        #expect(denied.durationMs == nil)
        #expect(try roundTrip(denied) == denied)
        #expect(denied != ToolRun(kind: .writeFile, outcome: .denied, durationMs: 0))
        let record = ToolRunRecord(run: denied, anonymous: false, appVersion: "0.1.0")
        #expect(record.id != ToolRunRecord(run: denied, anonymous: false, appVersion: "0.1.0").id)
        #expect(record.run == denied)
    }

    /// A tool result's duration is beside its text, and is not part of what the model reads.
    @Test func aResultMayCarryHowLongTheToolRan() throws {
        let plain = ToolResult(callID: "call-1", toolName: "read_file", content: "hi")
        #expect(plain.durationMs == nil)
        let timed = ToolResult(callID: "call-1", toolName: "read_file", content: "hi", durationMs: 41.5)
        #expect(timed.durationMs == 41.5)
        #expect(timed != plain)
        #expect(timed.content == plain.content)
        #expect(try roundTrip(timed) == timed)
        #expect(try roundTrip(plain) == plain)
    }
}
