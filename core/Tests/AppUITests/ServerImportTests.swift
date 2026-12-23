import AppCore
import Foundation
import Testing

@testable import AppUI

/// Reading servers from pasted JSON, and what the report says about it.
@Suite("Server import", .hangBackstop)
struct ServerImportTests {
    typealias Entry = ServerImport.Entry
    typealias Skipped = ServerImport.Skipped

    @Test("The common form is read, in the order the text has it")
    func commonForm() {
        let text = """
            {
              "globalShortcut": "Cmd+Space",
              "mcpServers": {
                "zeta files": {
                  "command": "npx",
                  "args": ["-y", "@example/server", "/path with space"],
                  "env": {"API_KEY": "secret", "DEBUG": "1"}
                },
                "alpha": {"command": "/usr/local/bin/alpha", "type": "stdio"},
                "middle": {"command": "uvx", "args": [], "env": {}, "transport": "stdio", "url": null}
              }
            }
            """
        let parsed = ServerImport.parse(text)
        #expect(parsed.failure == nil)
        #expect(parsed.skipped.isEmpty)
        // Not sorted by name: "zeta files" is first because the text has it first.
        #expect(
            parsed.entries == [
                Entry(
                    name: "zeta files",
                    command: "npx",
                    arguments: ["-y", "@example/server", "/path with space"],
                    environment: ["API_KEY": "secret", "DEBUG": "1"]
                ),
                Entry(name: "alpha", command: "/usr/local/bin/alpha"),
                Entry(name: "middle", command: "uvx"),
            ]
        )

        let report = parsed.report(existingNames: [])
        #expect(report.summary == "Imported 3 servers: zeta files, alpha, middle.")
        #expect(report.notes.isEmpty)
    }

    @Test("The inner map by itself is read the same way")
    func innerMap() {
        let text = #"{"second": {"command": "b"}, "first": {"command": "a", "args": ["x y"]}}"#
        let parsed = ServerImport.parse(text)
        #expect(parsed.failure == nil)
        #expect(
            parsed.entries == [
                Entry(name: "second", command: "b"), Entry(name: "first", command: "a", arguments: ["x y"]),
            ]
        )
        #expect(parsed.report(existingNames: []).summary == "Imported 2 servers: second, first.")
        #expect(
            ServerImport.parse(#"{"only": {"command": "a"}}"#).report(existingNames: []).summary
                == "Imported 1 server: only."
        )
    }

    @Test("The order survives names and values that look like JSON themselves")
    func orderWithAwkwardText() {
        let text = #"""
            {"mcpServers": {
              "b \"quoted\" \\ {name}": {"command": "one", "args": ["{\"a\": [1, 2]}", "x,y", "\"z\": {"]},
              "café, [x]": {"command": "two", "env": {"mcpServers": "{", "K": "a\\"}},
              "a": {"command": "three", "nested": {"mcpServers": {"inner": {"command": "no"}}, "list": [{"k": 1}, "s"]}}
            }, "other": {"zzz": {"command": "outside"}}, "list": ["mcpServers", {"q": 1}]}
            """#
        let parsed = ServerImport.parse(text)
        #expect(parsed.entries.map(\.name) == [#"b "quoted" \ {name}"#, "café, [x]", "a"])
        #expect(parsed.entries.map(\.command) == ["one", "two", "three"])
        #expect(parsed.entries[0].arguments == [#"{"a": [1, 2]}"#, "x,y", #""z": {"#])
        #expect(parsed.entries[1].environment == ["mcpServers": "{", "K": "a\\"])
    }

    @Test("A name the walk of the text does not find comes last, sorted, and the walk ends on any text")
    func orderFallback() {
        let map: [String: JSONValue] = ["b": [:], "a": [:], "c": [:]]
        #expect(ServerImport.names(of: map, in: #"{"c": {}}"#, isWrapped: false) == ["c", "a", "b"])
        #expect(ServerImport.names(of: map, in: #"{"c": {}, "c": {}, "x": 1}"#, isWrapped: false) == ["c", "a", "b"])
        // Not JSON at all: nothing is found, and nothing goes wrong.
        for text in ["", "}]", ",", #""c"#, #"{"c\"#, #"{"a": "\"#, #"{"mcpServers": {"b""#] {
            #expect(ServerImport.names(of: map, in: text, isWrapped: true).sorted() == ["a", "b", "c"])
        }
        #expect(ServerImport.names(of: map, in: #"{"mcpServers": {"b""#, isWrapped: true) == ["b", "a", "c"])
    }

    @Test("Entries that are not local programs are named as not supported, and the rest are imported")
    func unsupportedEntries() {
        let text = """
            {"mcpServers": {
              "remote": {"url": "example.test/mcp"},
              "files": {"command": "npx", "args": ["-y", "server"]},
              "sse": {"type": "sse", "command": "npx"},
              "streaming": {"transport": "streamable-http", "command": "npx"},
              "typed": {"type": 3, "command": "npx"},
              "both": {"command": "npx", "url": "example.test"},
              "nothing": {},
              "nulled": {"command": null}
            }}
            """
        let parsed = ServerImport.parse(text)
        #expect(parsed.failure == nil)
        #expect(parsed.entries == [Entry(name: "files", command: "npx", arguments: ["-y", "server"])])
        #expect(
            parsed.skipped
                == ["remote", "sse", "streaming", "typed", "both", "nothing", "nulled"].map {
                    Skipped(name: $0, reason: .notSupported)
                }
        )

        let report = parsed.report(existingNames: [])
        #expect(report.summary == "Imported 1 server: files.")
        #expect(
            report.notes == [
                "Not supported, and skipped: remote, sse, streaming, typed, both, nothing, nulled. "
                    + "LocalAgent starts servers as local programs and does not connect to web addresses."
            ]
        )
        #expect(report.notes[0].hasSuffix(ServerImport.notSupportedExplanation))
    }

    @Test("Numbers and truth values become text; anything else makes the entry invalid")
    func nonStringValues() {
        let text = """
            {"mcpServers": {
              "good": {"command": "run", "args": [8080, 1.5, true, false, "text", -3],
                       "env": {"PORT": 8080, "RATIO": 0.25, "DEBUG": true, "OFF": false, "NAME": "x"}},
              "null argument": {"command": "run", "args": ["a", null]},
              "list argument": {"command": "run", "args": [["a"]]},
              "object argument": {"command": "run", "args": ["a", "b", {"c": 1}]},
              "args not a list": {"command": "run", "args": "-y server"},
              "null variable": {"command": "run", "env": {"A": "1", "KEY": null}},
              "list variable": {"command": "run", "env": {"KEY": [1]}},
              "env not a map": {"command": "run", "env": ["A=1"]},
              "number command": {"command": 12},
              "empty command": {"command": "  "},
              "a string": "npx",
              "  ": {"command": "run"},
              "nulls": {"command": "run", "args": null, "env": null}
            }}
            """
        let parsed = ServerImport.parse(text)
        #expect(
            parsed.entries == [
                Entry(
                    name: "good",
                    command: "run",
                    arguments: ["8080", "1.5", "true", "false", "text", "-3"],
                    environment: ["PORT": "8080", "RATIO": "0.25", "DEBUG": "true", "OFF": "false", "NAME": "x"]
                ),
                Entry(name: "nulls", command: "run"),
            ]
        )
        #expect(
            parsed.skipped == [
                Skipped(name: "null argument", reason: .invalid("argument 2 is not text, a number, true or false")),
                Skipped(name: "list argument", reason: .invalid("argument 1 is not text, a number, true or false")),
                Skipped(name: "object argument", reason: .invalid("argument 3 is not text, a number, true or false")),
                Skipped(name: "args not a list", reason: .invalid("its arguments are not a list")),
                Skipped(
                    name: "null variable",
                    reason: .invalid("the environment variable KEY is not text, a number, true or false")
                ),
                Skipped(
                    name: "list variable",
                    reason: .invalid("the environment variable KEY is not text, a number, true or false")
                ),
                Skipped(name: "env not a map", reason: .invalid("its environment is not a set of names and values")),
                Skipped(name: "number command", reason: .invalid("its command is not text")),
                Skipped(name: "empty command", reason: .invalid("its command is empty")),
                Skipped(name: "a string", reason: .invalid("it is not a server's settings")),
                Skipped(name: "  ", reason: .invalid("it has no name")),
            ]
        )

        let report = parsed.report(existingNames: [])
        #expect(report.summary == "Imported 2 servers: good, nulls.")
        #expect(report.notes.count == 11)
        #expect(report.notes[0] == "\"null argument\" was skipped: argument 2 is not text, a number, true or false.")
        #expect(report.notes[3] == "\"args not a list\" was skipped: its arguments are not a list.")
    }

    @Test("When every entry is left out, the report says that nothing was imported and why")
    func nothingImported() {
        let parsed = ServerImport.parse(#"{"mcpServers": {"remote": {"url": "example.test"}, "bad": {"command": 1}}}"#)
        #expect(parsed.failure == nil)
        #expect(parsed.entries.isEmpty)
        let report = parsed.report(existingNames: [])
        #expect(report.summary == "No server was imported.")
        #expect(
            report.notes == [
                "Not supported, and skipped: remote. " + ServerImport.notSupportedExplanation,
                "\"bad\" was skipped: its command is not text.",
            ]
        )
    }

    @Test(
        "Text that is not JSON, or JSON of another shape, imports nothing",
        arguments: [
            ("", ServerImport.Failure.notJSON),
            ("npx -y server", .notJSON),
            (#"{"mcpServers": {"a": {"command": "x"}}"#, .notJSON),
            (#"{'a': {'command': 'x'}}"#, .notJSON),
            ("[]", .wrongShape),
            (#"[{"command": "npx"}]"#, .wrongShape),
            (#""npx""#, .wrongShape),
            ("12", .wrongShape),
            (#"{"mcpServers": ["a"]}"#, .wrongShape),
            (#"{"mcpServers": null}"#, .wrongShape),
            (#"{"mcpServers": "a"}"#, .wrongShape),
            // No entry is a server's settings.
            (#"{"a": 1, "b": "two"}"#, .wrongShape),
            (#"{"mcpServers": {"a": 1}}"#, .wrongShape),
            // One server's own settings, without a name.
            (#"{"command": "npx", "args": ["-y"], "env": {"A": "1"}}"#, .wrongShape),
            (#"{"url": "example.test", "headers": {"A": "1"}}"#, .wrongShape),
            ("{}", .noServers),
            (#"{"mcpServers": {}}"#, .noServers),
        ]
    )
    func failures(text: String, failure: ServerImport.Failure) {
        let parsed = ServerImport.parse(text)
        #expect(parsed.failure == failure)
        #expect(parsed.entries.isEmpty)
        #expect(parsed.skipped.isEmpty)
        let report = parsed.report(existingNames: ["a"])
        #expect(report.summary == failure.message)
        #expect(report.summary.hasSuffix("Nothing was imported."))
        #expect(report.notes.isEmpty)
    }

    @Test("Each failure has its own wording, and a server may be called \"command\"")
    func failureWording() {
        #expect(ServerImport.Failure.notJSON.message == "The text is not valid JSON. Nothing was imported.")
        #expect(ServerImport.Failure.noServers.message == "The JSON lists no servers. Nothing was imported.")
        #expect(
            ServerImport.Failure.wrongShape.message
                == "The JSON does not list servers in the form {\"mcpServers\": {\"name\": {\"command\": \"…\"}}}. "
                + "Nothing was imported."
        )
        let parsed = ServerImport.parse(#"{"command": {"command": "npx"}, "url": {"command": "uvx"}}"#)
        #expect(parsed.entries == [Entry(name: "command", command: "npx"), Entry(name: "url", command: "uvx")])
    }

    @Test("Only an exact name in the JSON matches a server already in use")
    func duplicateNames() {
        let parsed = ServerImport.parse(
            #"{" files ": {"command": "a"}, "git": {"command": "b"}, "new": {"command": "c"}}"#
        )
        #expect(parsed.entries.map(\.name) == [" files ", "git", "new"])
        let report = parsed.report(existingNames: ["files", "git", "other"])
        #expect(report.summary == "Imported 3 servers:  files , git, new.")
        #expect(
            report.notes == [
                "There was already a server named \"git\". The imported one was added beside it."
            ]
        )
    }
}
