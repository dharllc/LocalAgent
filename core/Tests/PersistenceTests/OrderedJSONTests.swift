import AppCore
import Foundation
import Testing

@testable import Persistence

/// The JSON reader and writer under the servers file: it must give back what it read, in
/// its order, and say where text stops being JSON.
@Suite("Ordered JSON")
struct OrderedJSONTests {
    static func failure(_ text: String) -> OrderedJSON.Failure? {
        do {
            _ = try OrderedJSON.parse(text)
            return nil
        } catch {
            return error
        }
    }

    @Test("Every kind of value is read, and written back as it was")
    func roundTrip() throws {
        let text = """
            {
              "null": null,
              "yes": true,
              "no": false,
              "numbers": [
                0,
                -1,
                2.50,
                1e9,
                -3.25E-2,
                6.02e+23
              ],
              "text": "plain / slash, é, 日本語, 😀",
              "escapes": "quote \\" backslash \\\\ newline \\n return \\r tab \\t backspace \\b feed \\f bell \\u0007 unit \\u001f",
              "empty": {},
              "none": [],
              "nested": {
                "b": 1,
                "a": [
                  {
                    "z": null
                  }
                ]
              }
            }

            """
        let json = try OrderedJSON.parse(text)
        #expect(json.serialized() == text)
        #expect(
            json.members?.map(\.name) == ["null", "yes", "no", "numbers", "text", "escapes", "empty", "none", "nested"]
        )
        #expect(json["yes"] == .bool(true))
        #expect(
            json["numbers"]
                == .array([
                    .number("0"), .number("-1"), .number("2.50"), .number("1e9"), .number("-3.25E-2"),
                    .number("6.02e+23"),
                ])
        )
        #expect(json["missing"] == nil)
        #expect(OrderedJSON.string("x")["anything"] == nil)
        #expect(OrderedJSON.string("x").members == nil)
        #expect(OrderedJSON.number("5").serialized() == "5\n")
    }

    @Test("Escapes in a string are read, pairs included; a slash may be escaped")
    func escapes() throws {
        // Written in pieces, so that this file holds the escapes and not the characters.
        let u = "\\" + "u"
        let text = "\"a\\/b \(u)00e9 \(u)D83D\(u)DE00 \\\" \\\\ \\b\\f\\n\\r\\t\""
        #expect(try OrderedJSON.parse(text) == .string("a/b \u{E9} \u{1F600} \" \\ \u{08}\u{0C}\n\r\t"))
        // A byte order mark at the start, and space around the value, are passed over.
        #expect(try OrderedJSON.parse("\u{FEFF} \n\t[1] \r\n") == .array([.number("1")]))
        let bad = [
            "\\x", "\(u)12", "\(u)12G4", "\(u)D83D", "\(u)D83Dx", "\(u)D83D\(u)0041", "\(u)DE00",
        ]
        for escape in bad {
            let failure = Self.failure("\"" + escape + "\"")
            #expect(failure?.message == "An escape in a string is not valid.", "\(escape)")
        }
    }

    @Test(
        "Text that is not JSON is refused, with the place",
        arguments: [
            ("", 1, 1, "The text ends before the JSON is complete."),
            ("tru", 1, 1, "A value was expected here."),
            ("nil", 1, 1, "A value was expected here."),
            ("[1, 2", 1, 6, "The text ends before the JSON is complete."),
            ("[1 2]", 1, 4, "A comma or a closing bracket was expected here."),
            ("[1,]", 1, 4, "A comma must be followed by another value. Remove the comma before the bracket."),
            ("{\"a\" 1}", 1, 6, "A colon was expected after the name."),
            ("{a: 1}", 1, 2, "A name in quotes was expected here."),
            ("{\"a\": 1 \"b\": 2}", 1, 9, "A comma or a closing brace was expected here."),
            ("\"open", 1, 1, "A string is not closed."),
            // Wherever the string is: alone, a value, a name, in a list, on a later line,
            // and ending in a quote that is escaped.
            ("\"", 1, 1, "A string is not closed."),
            ("{\"a\": \"open", 1, 7, "A string is not closed."),
            ("{\"name", 1, 2, "A string is not closed."),
            ("[\"x\", \"y", 1, 7, "A string is not closed."),
            ("[\"a\", [\"b", 1, 8, "A string is not closed."),
            ("[\n  \"open", 2, 3, "A string is not closed."),
            ("\"ends in an escaped quote\\\"", 1, 1, "A string is not closed."),
            ("\"日本語", 1, 1, "A string is not closed."),
            ("01", 1, 1, "A number is not written correctly."),
            ("-", 1, 1, "A number is not written correctly."),
            ("1.", 1, 1, "A number is not written correctly."),
            ("[\n  2e\n]", 2, 3, "A number is not written correctly."),
            ("1 2", 1, 3, "There is text after the end of the JSON."),
        ]
    )
    func failures(text: String, line: Int, column: Int, message: String) {
        let failure = Self.failure(text)
        #expect(failure?.message == message)
        #expect(failure?.line == line)
        #expect(failure?.column == column)
    }

    @Test("A line break inside a string, a name written twice, and nesting too deep are refused")
    func otherFailures() {
        let broken = Self.failure("{\"a\": \"one\ntwo\"}")
        #expect(broken?.message.hasPrefix("A string has a line break or a control character in it.") == true)
        #expect(broken?.line == 1)
        #expect(broken?.column == 11)
        // The column counts characters, not bytes.
        #expect(Self.failure("[\"日本語\", x]")?.column == 9)
        #expect(Self.failure("{\"a\": 1, \"a\": 2}")?.message == "The name \"a\" is written twice in one object.")

        let deep = String(repeating: "[", count: OrderedJSON.maximumDepth + 1)
        #expect(Self.failure(deep)?.message == "The JSON is nested too deeply.")
        let allowed =
            String(repeating: "[", count: OrderedJSON.maximumDepth)
            + String(repeating: "]", count: OrderedJSON.maximumDepth)
        #expect(Self.failure(allowed) == nil)
    }

    @Test("A member is set in its place, added after the ones that come before it, or removed")
    func settingMembers() throws {
        var json = try OrderedJSON.parse(#"{"command": "x", "other": 1, "env": {}}"#)
        json.set("command", to: .string("y"))
        json.set("args", to: .array([]), after: ["command"])
        json.set("first", to: .null)
        json.set("disabled", to: .bool(true), after: ["command", "args", "env"])
        json.set("other", to: nil)
        json.set("absent", to: nil)
        #expect(json.members?.map(\.name) == ["first", "command", "args", "env", "disabled"])
        #expect(json["command"] == .string("y"))
        // Anything but an object has no members to set.
        var text = OrderedJSON.string("x")
        text.set("a", to: .null)
        #expect(text == .string("x"))
    }

    @Test("A document adds a server once, and makes one of an entry that was not an object")
    func document() throws {
        var document = try ServerFileDocument(
            text: #"{"mcpServers": {"text": "npx", "odd": {"command": "x", "disabledTools": [1], "env": {"A": "1"}}}}"#
        )
        let server = MCPServerConfiguration(name: "new", command: "y")
        try document.add(server)
        var again = document
        do {
            try again.add(server)
            Issue.record("A name was added twice")
        } catch {
            #expect(error == .nameTaken("new"))
        }
        // An entry that was just text becomes the server saved under its name.
        try document.replace(
            "text",
            with: MCPServerConfiguration(
                name: "text",
                command: "npx",
                environment: ["K": "v"],
                disabledTools: ["b", "a"]
            )
        )
        // One whose list of tools was not names gets the list as the app writes it.
        try document.replace(
            "odd",
            with: MCPServerConfiguration(
                name: "odd",
                command: "x",
                environment: ["A": "1", "B": "2"],
                disabledTools: ["wipe"]
            )
        )
        let entries = document.entries
        #expect(entries.map(\.name) == ["text", "odd", "new"])
        #expect(entries[0].configuration?.environment == ["K": "v"])
        #expect(entries[0].configuration?.disabledTools == ["a", "b"])
        #expect(entries[1].configuration?.disabledTools == ["wipe"])
        #expect(entries[1].configuration?.environment == ["A": "1", "B": "2"])
        let removedNothing = document.remove(UUID())
        let removedOdd = document.remove(MCPServerIdentity.id(forName: "odd"))
        #expect(!removedNothing)
        #expect(removedOdd)
        #expect(ServerFileDocument().text == "{}\n")
    }

    @Test("A file that cannot be removed says so")
    func removalFailure() async throws {
        let folder = try ServerFolder()
        let store = ServerFileStore(fileURL: folder.file)
        try await store.saveServer(MCPServerConfiguration(name: "a", command: "b"))
        // The folder may not be changed, so the file in it cannot be removed.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: folder.url.path(percentEncoded: false)
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: folder.url.path(percentEncoded: false)
            )
        }
        await #expect(throws: MCPServerStoreError.writeFailed) { try await store.removeAll() }
        #expect(folder.exists)
    }
}
