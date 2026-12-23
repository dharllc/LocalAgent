import AppCore
import Foundation
import Persistence
import Testing

@testable import AppUI

/// Reading whatever was pasted into Settings > MCP Servers: JSON in each of its forms, one
/// server's settings, a command line, and text that is none of them.
@Suite("Server paste", .hangBackstop)
struct ServerPasteTests {
    typealias Server = ServerPaste.Server
    typealias Skipped = ServerPaste.Skipped
    typealias Problem = ServerPaste.Problem

    /// The official filesystem reference server, as every form below writes it.
    static let filesystem = Server(
        name: "filesystem",
        command: "npx",
        arguments: ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents"]
    )
    static var derivedFilesystem: Server {
        var server = filesystem
        server.isNameDerived = true
        return server
    }
    static let filesystemJSON =
        #"{"command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents"]}"#

    // MARK: Every accepted form

    static let accepted: [(String, [Server])] = [
        // The whole object.
        (#"{"mcpServers": {"filesystem": \#(filesystemJSON)}}"#, [filesystem]),
        // Inside a larger configuration, with the optional keys and an environment.
        (
            """
            {
              "theme": "dark",
              "mcpServers": {
                "notes": {
                  "command": "/usr/local/bin/notes",
                  "args": ["--folder", "/Users/me/My Notes"],
                  "env": {"API_KEY": "secret", "PORT": 8080},
                  "disabled": true,
                  "disabledTools": ["delete_note", "rename"]
                },
                "filesystem": \(filesystemJSON)
              },
              "window": {"width": 800}
            }
            """,
            [
                Server(
                    name: "notes",
                    command: "/usr/local/bin/notes",
                    arguments: ["--folder", "/Users/me/My Notes"],
                    environment: ["API_KEY": "secret", "PORT": "8080"],
                    isDisabled: true,
                    disabledTools: ["delete_note", "rename"]
                ),
                filesystem,
            ]
        ),
        // The inner map, in the order the text has it.
        (
            #"{"zeta": {"command": "uvx", "args": ["zeta-server"]}, "alpha": {"command": "a", "disabled": false}}"#,
            [
                Server(name: "zeta", command: "uvx", arguments: ["zeta-server"]),
                Server(name: "alpha", command: "a", isDisabled: false),
            ]
        ),
        // Entries copied from inside the map, without the braces around them.
        (#""filesystem": \#(filesystemJSON)"#, [filesystem]),
        (
            #""filesystem": \#(filesystemJSON), "git": {"command": "uvx", "args": ["mcp-server-git"]},"#,
            [filesystem, Server(name: "git", command: "uvx", arguments: ["mcp-server-git"])]
        ),
        (#""mcpServers": {"filesystem": \#(filesystemJSON)}"#, [filesystem]),
        // One server's own settings: the name is derived.
        (filesystemJSON, [derivedFilesystem]),
        (
            #"{"command": "uvx", "args": ["mcp-server-git"], "env": {"A": "1"}, "disabledTools": []}"#,
            [
                Server(
                    name: "git",
                    isNameDerived: true,
                    command: "uvx",
                    arguments: ["mcp-server-git"],
                    environment: ["A": "1"],
                    disabledTools: []
                )
            ]
        ),
        (
            #"{"command": "/usr/local/bin/notes-server", "type": "stdio"}"#,
            [
                Server(name: "notes", isNameDerived: true, command: "/usr/local/bin/notes-server")
            ]
        ),
        // A command line.
        ("npx -y @modelcontextprotocol/server-filesystem /Users/me/Documents", [derivedFilesystem]),
        ("  npx -y @modelcontextprotocol/server-filesystem /Users/me/Documents\n", [derivedFilesystem]),
        ("$ npx -y @modelcontextprotocol/server-filesystem /Users/me/Documents", [derivedFilesystem]),
        ("uvx some-server", [Server(name: "some", isNameDerived: true, command: "uvx", arguments: ["some-server"])]),
        ("notes-server", [Server(name: "notes", isNameDerived: true, command: "notes-server")]),
        ("node server", [Server(name: "server", isNameDerived: true, command: "node", arguments: ["server"])]),
        (
            "docker mcp gateway run",
            [Server(name: "docker", isNameDerived: true, command: "docker", arguments: ["mcp", "gateway", "run"])]
        ),
        (
            "env TAG=one relay tools serve",
            [
                Server(
                    name: "relay",
                    isNameDerived: true,
                    command: "relay",
                    arguments: ["tools", "serve"],
                    environment: ["TAG": "one"]
                )
            ]
        ),
        // A web address among a program's arguments is the program's business.
        (
            "npx -y bridge-server https://example.test/mcp",
            [
                Server(
                    name: "bridge",
                    isNameDerived: true,
                    command: "npx",
                    arguments: ["-y", "bridge-server", "https://example.test/mcp"]
                )
            ]
        ),
    ]

    @Test("What adding would do is worked out against the entries there are")
    func plan() throws {
        let notes = MCPServerConfiguration(
            name: "notes",
            command: "notes-server",
            arguments: ["--vault", "a"],
            isEnabled: false,
            disabledTools: ["purge"]
        )
        let entries = [
            MCPServerEntry(notes),
            MCPServerEntry(name: "remote"),
            MCPServerEntry(name: "broken", invalid: "The entry has no \"command\"."),
        ]
        let paste = ServerPaste.parse(
            """
            {"mcpServers": {
              "notes": {"command": "notes-server", "args": ["--vault", "a"]},
              "fresh": {"command": "fresh-server"},
              "remote": {"command": "local"},
              "broken": {"command": "fixed"},
              "bad": {"command": "x", "env": {"A=B": "1"}}
            }}
            """
        )
        let plan = paste.plan(over: entries)
        #expect(plan.map(\.server.name) == ["notes", "fresh", "remote", "broken", "bad"])
        // The switches the text does not mention are the ones the server has.
        #expect(plan[0].configuration == notes)
        #expect(plan[0].effect == .alreadyThere)
        #expect(plan[0].addition == nil)
        #expect(plan[1].effect == .add)
        #expect(plan[1].addition == MCPServerAddition(MCPServerConfiguration(name: "fresh", command: "fresh-server")))
        #expect(plan[1].remark == nil)
        #expect(plan[2].addition == nil)
        #expect(plan[2].remark?.contains("is not a local server") == true)
        #expect(plan[3].effect == .replace(entries[2]))
        #expect(plan[3].addition?.replacing == entries[2])
        #expect(plan[3].remark?.contains("that is not valid") == true)
        #expect(plan[4].effect == .leftOut("The environment variable name \"A=B\" has \"=\" in it."))

        // Set up differently: replaced, with the server that is there named to the store.
        let other = ServerPaste.parse(#"{"notes": {"command": "another", "disabledTools": []}}"#)
        let replacing = try #require(other.plan(over: entries).first)
        #expect(replacing.effect == .replace(entries[0]))
        #expect(replacing.configuration.disabledTools.isEmpty, "a switch the text mentions is the text's")
        #expect(replacing.configuration.isEnabled == false, "one it does not mention is the server's")
        #expect(replacing.addition?.replacing == entries[0])

        // The remarks are the plan's, by name; nothing is said of a plain addition.
        let remarks = paste.planned(over: entries).remarks
        #expect(Set(remarks.keys) == ["notes", "remote", "broken", "bad"])
        #expect(paste.planned(over: []).remarks == ["bad": "The environment variable name \"A=B\" has \"=\" in it."])
        #expect(paste.remarks.isEmpty)
    }

    @Test(
        "A server that comes without a name and is there already is that server; a different one is numbered, and says so"
    )
    func derivedNamesAgainstServers() {
        let there = MCPServerConfiguration(
            name: "My Vault",
            command: "/opt/tools/vault-server",
            arguments: ["--root", "/a"],
            environment: ["KEY": "1"]
        )
        let same = ServerPaste.parse("KEY=1 /opt/tools/vault-server --root /a", existingServers: [there])
        #expect(same.servers.map(\.name) == ["My Vault"])
        #expect(same.servers.first?.isNameDerived == true)
        #expect(same.servers.first?.nameTakenBy == nil)
        #expect(
            same.planned(over: [MCPServerEntry(there)]).remarks == [
                "My Vault": "Already there, set up the same. Adding changes nothing."
            ]
        )
        // The same as one server's own object.
        let object = ServerPaste.parse(
            #"{"command": "/opt/tools/vault-server", "args": ["--root", "/a"], "env": {"KEY": "1"}}"#,
            existingServers: [there]
        )
        #expect(object.servers.map(\.name) == ["My Vault"])

        // Another variable is another server. Its made name is free here.
        let different = ServerPaste.parse("KEY=2 /opt/tools/vault-server --root /a", existingServers: [there])
        #expect(different.servers.map(\.name) == ["vault"])
        #expect(different.planned(over: [MCPServerEntry(there)]).remarks.isEmpty)

        // Where a different server has the made name, the name is numbered and says why.
        let named = MCPServerConfiguration(name: "vault", command: "something-else")
        let numbered = ServerPaste.parse("/opt/tools/vault-server --root /b", existingServers: [named])
        #expect(numbered.servers.map(\.name) == ["vault 2"])
        #expect(numbered.servers.first?.nameTakenBy == "vault")
        #expect(
            numbered.planned(over: [MCPServerEntry(named)]).remarks
                == ["vault 2": "There is already a different server named \"vault\", so this one is named \"vault 2\"."]
        )
        // Names alone still count, as before: an entry that is no server has its name too.
        #expect(
            ServerPaste.parse("/opt/tools/vault-server", existingNames: ["vault"]).servers.map(\.name) == ["vault 2"]
        )
    }

    @Test("Every accepted form is understood", arguments: accepted)
    func acceptedForms(text: String, servers: [Server]) {
        let paste = ServerPaste.parse(text)
        #expect(paste.problem == nil)
        #expect(paste.skipped.isEmpty)
        #expect(paste.servers == servers)
        #expect(paste.summary == (servers.count == 1 ? "1 server understood" : "\(servers.count) servers understood"))
        // The names already there do not matter to it unless a name is derived.
        #expect(ServerPaste.parse(text, existingNames: ["other"]) == paste)
    }

    // MARK: Rubbish

    static let rubbish: [(String, Problem)] = [
        ("", .empty),
        (" \n\t ", .empty),
        ("```\n```", .empty),
        ("``", .empty),
        // Sentences.
        ("Please add the filesystem server.", .notUnderstood),
        ("what is this", .notUnderstood),
        ("please add this server", .notUnderstood),
        ("Add it.", .notUnderstood),
        ("I don't know (yet): which one?", .notUnderstood),
        // JSON of another shape.
        ("[]", .notUnderstood),
        (#"[{"command": "npx"}]"#, .notUnderstood),
        (#"{"a": 1, "b": "two"}"#, .notUnderstood),
        (#"{"mcpServers": ["a"]}"#, .notUnderstood),
        (#"{"command": 12}"#, .notUnderstood),
        (#""name": "value""#, .notUnderstood),
        // Not a program.
        ("env", .notUnderstood),
        ("API_KEY=abc", .notUnderstood),
        ("env -i npx -y some-server", .notUnderstood),
        ("--flag value", .notUnderstood),
        ("$", .notUnderstood),
        ("\\", .notUnderstood),
        (#""""#, .notUnderstood),
        // JSON that is not valid.
        (#"{"mcpServers": {"a": {"command": "x"}}"#, .invalidJSON),
        (#"{'a': {'command': 'x'}}"#, .invalidJSON),
        (#"{"a": {"command": "x"} "b": {"command": "y"}}"#, .invalidJSON),
        ("[1, 2", .invalidJSON),
        ("{}", .noServers),
        (#"{"mcpServers": {}}"#, .noServers),
        // More than one command.
        ("npx -y server-a\nuvx server-b", .moreThanOneLine),
        ("npm install -g some-server\n\nsome-server --stdio", .moreThanOneLine),
        // Prose around a fence is not dug into.
        ("Add this:\n```json\n{\"mcpServers\": {\"a\": {\"command\": \"x\"}}}\n```", .moreThanOneLine),
        ("``` not a fence\nnpx -y server-a", .moreThanOneLine),
        (#"npx -y "unclosed"#, .unterminatedQuote),
        ("uvx 'unclosed", .unterminatedQuote),
        // Not a local program.
        ("https://example.test/mcp", .notSupported),
        ("  wss://example.test/socket\n", .notSupported),
        ("```\nhttps://example.test/mcp\n```", .notSupported),
        (#"{"url": "https://example.test/mcp"}"#, .notSupported),
        (#"{"url": "https://example.test/mcp", "headers": {"Authorization": "x"}}"#, .notSupported),
        (#"{"command": "npx", "url": "https://example.test/mcp"}"#, .notSupported),
        (#"{"command": "npx", "type": "sse"}"#, .notSupported),
        (#"{"command": "npx", "transport": "streamable-http"}"#, .notSupported),
        // One server's settings, written wrongly.
        (#"{"command": "npx", "args": "-y server"}"#, .invalid("its arguments are not a list")),
        (#"{"command": "  "}"#, .invalid("its command is empty")),
        (#"{"command": "npx", "disabled": "yes"}"#, .invalid(#"its "disabled" is not true or false"#)),
    ]

    @Test("Text that is not a server is not understood, and the result says why", arguments: rubbish)
    func notUnderstood(text: String, problem: Problem) {
        let paste = ServerPaste.parse(text, existingNames: ["a"])
        #expect(paste.problem == problem)
        #expect(paste.servers.isEmpty)
        #expect(paste.skipped.isEmpty)
        #expect(paste.summary == problem.message)
    }

    @Test("Each problem has its own sentence, and the general ones say what is accepted")
    func problemWording() {
        #expect(
            ServerPaste.accepted
                == #"Paste one command line, such as "npx -y some-server /some/folder", or the JSON from a server's "#
                + #"README: {"mcpServers": {…}}, the map of servers inside it, or one server's {"command": "…"}."#
        )
        #expect(Problem.empty.message == "There is nothing to read. " + ServerPaste.accepted)
        #expect(Problem.notUnderstood.message == "This was not understood as a server. " + ServerPaste.accepted)
        #expect(
            Problem.invalidJSON.message
                == "This looks like JSON but is not valid JSON. Check that it was copied whole, with its closing brackets."
        )
        #expect(Problem.noServers.message == "The JSON lists no servers.")
        #expect(Problem.moreThanOneLine.message == "This is more than one line. Paste one command line, or JSON.")
        #expect(Problem.unterminatedQuote.message == "The command line has a quote that is not closed.")
        // The reason the import already gives.
        #expect(
            Problem.notSupported.message
                == "This server is not supported. "
                + "LocalAgent starts servers as local programs and does not connect to web addresses."
        )
        #expect(Problem.notSupported.message.hasSuffix(ServerImport.notSupportedExplanation))
        #expect(
            Problem.invalid("its command is empty").message == "The server was not understood: its command is empty."
        )
        let all: [Problem] = [
            .empty, .notUnderstood, .invalidJSON, .noServers, .moreThanOneLine, .unterminatedQuote, .notSupported,
            .invalid("x"),
        ]
        #expect(Set(all.map(\.message)).count == all.count)
    }

    // MARK: Skipped entries

    @Test("Entries that are left out are named with the reason, and the summary counts them")
    func skippedEntries() {
        let text = """
            {"mcpServers": {
              "remote": {"url": "https://example.test/mcp"},
              "files": {"command": "npx", "args": ["-y", "server-files"]},
              "sse": {"type": "sse", "command": "npx"},
              "bad": {"command": 12},
              "git": {"command": "uvx", "args": ["mcp-server-git"]},
              "tools": {"command": "a", "disabledTools": ["one", 2]},
              "list": {"command": "a", "disabledTools": "one"}
            }}
            """
        let paste = ServerPaste.parse(text)
        #expect(paste.problem == nil)
        #expect(
            paste.servers == [
                Server(name: "files", command: "npx", arguments: ["-y", "server-files"]),
                Server(name: "git", command: "uvx", arguments: ["mcp-server-git"]),
            ]
        )
        let toolsReason = #"its "disabledTools" is not a list of tool names"#
        #expect(
            paste.skipped == [
                Skipped(name: "remote", reason: .notSupported),
                Skipped(name: "sse", reason: .notSupported),
                Skipped(name: "bad", reason: .invalid("its command is not text")),
                Skipped(name: "tools", reason: .invalid(toolsReason)),
                Skipped(name: "list", reason: .invalid(toolsReason)),
            ]
        )
        #expect(paste.skipped[0].message == ServerImport.notSupportedExplanation)
        #expect(paste.skipped[2].message == "It was skipped: its command is not text.")
        #expect(paste.summary == "2 servers understood, 5 skipped")

        let one = ServerPaste.parse(#"{"a": {"command": "x"}, "b": {"url": "https://example.test"}}"#)
        #expect(one.summary == "1 server understood, 1 skipped")
        let none = ServerPaste.parse(#"{"a": {"command": 1}, "b": {"url": "https://example.test"}}"#)
        #expect(none.problem == nil)
        #expect(none.servers.isEmpty)
        #expect(none.summary == "No server understood, 2 skipped")
    }

    // MARK: Names

    static let names: [(String, String)] = [
        ("npx -y @modelcontextprotocol/server-filesystem /tmp", "filesystem"),
        ("uvx mcp-server-git", "git"),
        ("/usr/local/bin/notes-server", "notes"),
        // Each runner, and the words between it and what it runs.
        ("npx --yes some-mcp", "some"),
        ("npx weather-server", "weather"),
        ("bunx -y @scope/thing-mcp-server --port 1", "thing"),
        ("pnpm dlx @scope/server-search", "search"),
        ("node /Users/me/tools/weather.js", "weather"),
        ("node ./dist/mcp-notes.mjs", "notes"),
        ("python -m mcp_server_time", "time"),
        ("python3 -m notes_server --verbose", "notes"),
        ("python3 /Users/me/tools/calendar_mcp.py", "calendar"),
        ("/opt/homebrew/bin/npx -y server-memory", "memory"),
        // A version goes, and a package that is called only "mcp" is named for its scope.
        ("npx -y some-server@1.2.3", "some"),
        ("npx -y @scope/server-maps@latest", "maps"),
        ("npx @playwright/mcp@latest", "playwright"),
        ("npx -y @acme/mcp-server", "acme"),
        ("npx -y mcp-server", "server"),
        ("uvx mcp", "mcp"),
        // Only a known script ending goes.
        ("uvx tool.v2", "tool.v2"),
        ("node .hidden/.js", "node"),
        // More varied: the program's own name.
        ("npx --package=some-server run", "npx"),
        ("npx -y", "npx"),
        ("uvx --from some-package tool", "uvx"),
        ("python -u server.py", "python"),
        ("docker run -i --rm mcp/fetch", "docker"),
        ("npx -y @scope", "npx"),
        ("my-tool --stdio", "my-tool"),
        ("/Applications/Some\\ App.app/Contents/MacOS/some-app-mcp", "some-app"),
        // Never empty.
        ("npx -y -server", "npx"),
        ("server- x", "server-"),
        ("' ' x", "server"),
        ("/ x", "/"),
    ]

    @Test("A server without a name is named for its package or its program", arguments: names)
    func derivedNames(line: String, name: String) throws {
        let paste = ServerPaste.parse(line)
        let server = try #require(paste.servers.first)
        #expect(server.name == name)
        #expect(server.isNameDerived)
        #expect(!server.name.isEmpty)
        // The same from one server's settings as from its command line.
        let words = try ServerCommandLine.split(line)
        #expect(
            ServerPaste.derivedName(command: words[0], arguments: Array(words.dropFirst()), existingNames: []) == name
        )
    }

    @Test("A derived name that is taken is numbered, and a name the text gives is kept")
    func nameCollisions() {
        let line = "uvx mcp-server-git"
        #expect(ServerPaste.parse(line, existingNames: []).servers.map(\.name) == ["git"])
        #expect(ServerPaste.parse(line, existingNames: ["Git", "git 2", "other"]).servers.map(\.name) == ["git"])
        #expect(ServerPaste.parse(line, existingNames: ["git"]).servers.map(\.name) == ["git 2"])
        #expect(ServerPaste.parse(line, existingNames: ["git", "git 2", "git 3"]).servers.map(\.name) == ["git 4"])
        #expect(ServerPaste.parse(line, existingNames: ["git", "git 3"]).servers.map(\.name) == ["git 2"])

        // One server's settings are numbered the same way.
        let single = ServerPaste.parse(Self.filesystemJSON, existingNames: ["filesystem", "filesystem 2"])
        #expect(single.servers.map(\.name) == ["filesystem 3"])
        #expect(single.servers.map(\.isNameDerived) == [true])

        // A name that is written in the text is the server's identity: it is not changed.
        let named = ServerPaste.parse(#"{"git": {"command": "uvx"}}"#, existingNames: ["git"])
        #expect(named.servers.map(\.name) == ["git"])
        #expect(named.servers.map(\.isNameDerived) == [false])
    }

    // MARK: Environment

    static let environments: [(String, [String: String], String, [String])] = [
        ("env API_KEY=abc DEBUG=1 npx -y server-x", ["API_KEY": "abc", "DEBUG": "1"], "npx", ["-y", "server-x"]),
        ("API_KEY=abc npx -y server-x", ["API_KEY": "abc"], "npx", ["-y", "server-x"]),
        ("env npx -y server-x", [:], "npx", ["-y", "server-x"]),
        ("$ env A=1 uvx server-x", ["A": "1"], "uvx", ["server-x"]),
        // Quoted values, an empty value, and names with digits and underscores.
        (
            #"TOKEN="a b" EMPTY= _x1=y PATH_2='/a b:/c' uvx server-x"#,
            ["TOKEN": "a b", "EMPTY": "", "_x1": "y", "PATH_2": "/a b:/c"], "uvx", ["server-x"]
        ),
        ("URL=a=b=c uvx server-x", ["URL": "a=b=c"], "uvx", ["server-x"]),
        // The last one written wins.
        ("A=1 A=2 uvx server-x", ["A": "2"], "uvx", ["server-x"]),
        // Only in front of the program: after it, it is an argument.
        ("npx -y server-x KEY=value env", [:], "npx", ["-y", "server-x", "KEY=value", "env"]),
        // Not names: these are the program.
        ("1X=2 run", [:], "1X=2", ["run"]),
        ("=x run", [:], "=x", ["run"]),
        ("A-B=1 run", [:], "A-B=1", ["run"]),
        ("É=1 run", [:], "É=1", ["run"]),
    ]

    @Test("Leading assignments become environment variables, with or without env", arguments: environments)
    func environmentForms(line: String, environment: [String: String], command: String, arguments: [String]) throws {
        let server = try #require(ServerPaste.parse(line).servers.first)
        #expect(server.environment == environment)
        #expect(server.command == command)
        #expect(server.arguments == arguments)
        #expect(server.isDisabled == nil)
        #expect(server.disabledTools == nil)
    }

    // MARK: Quotes and lines

    @Test("Quoted arguments are one argument each, and a program's path may have a space")
    func quotedArguments() throws {
        let line = #""/Applications/My App/bin/notes" --root '/Users/me/My Documents' it\'s "" a\ b"#
        let server = try #require(ServerPaste.parse(line).servers.first)
        #expect(server.command == "/Applications/My App/bin/notes")
        #expect(server.arguments == ["--root", "/Users/me/My Documents", "it's", "", "a b"])
        #expect(server.name == "notes")

        let json = try #require(ServerPaste.parse(#"npx -y server-x --config '{"a": [1, 2]}'"#).servers.first)
        #expect(json.arguments == ["-y", "server-x", "--config", #"{"a": [1, 2]}"#])
    }

    @Test("A backslash at the end of a line joins it to the next, and blank lines are not lines")
    func continuations() {
        let text = "npx -y \\\n    @modelcontextprotocol/server-filesystem \\  \r\n    /Users/me/Documents\n\n"
        #expect(ServerPaste.parse(text).servers == [Self.derivedFilesystem])
        // Joined as a shell joins them: with nothing put between.
        #expect(ServerPaste.parse("uvx mcp-ser\\\nver-git").servers.map(\.arguments) == [["mcp-server-git"]])

        #expect(ServerPaste.commandLines(in: "a \\\n   \n b\nc  \n\nd\\") == ["a  b", "c", "d"])
        #expect(ServerPaste.commandLines(in: "one") == ["one"])
        #expect(ServerPaste.commandLines(in: "one\ntwo\r\nthree") == ["one", "two", "three"])
        #expect(ServerPaste.commandLines(in: " \n\n") == [])
    }

    // MARK: The code fence

    @Test("Text inside one Markdown code fence is read as if the fence were not there")
    func codeFence() {
        let json = #"{"mcpServers": {"filesystem": \#(Self.filesystemJSON)}}"#
        let line = "npx -y @modelcontextprotocol/server-filesystem /Users/me/Documents"
        let pretty = """
            {
              "mcpServers": {
                "filesystem": {
                  "command": "npx",
                  "args": ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents"]
                }
              }
            }
            """
        for text in [
            "```json\n\(json)\n```", "```\n\(json)\n```", "~~~json\n\(json)\n~~~", "\n\n```JSON\r\n\(json)\r\n```  \n",
            "```json\n\(pretty)\n```", "  ```json\n\(pretty)\n  ```",
            // Copied without its last line.
            "```json\n\(json)",
        ] {
            #expect(ServerPaste.parse(text) == ServerPaste.parse(json), "\(text)")
            #expect(ServerPaste.parse(text).servers == [Self.filesystem], "\(text)")
        }
        for text in ["```sh\n\(line)\n```", "```\n$ \(line)\n```", "`\(line)`", "```\(line)```"] {
            #expect(ServerPaste.parse(text).servers == [Self.derivedFilesystem], "\(text)")
        }
        #expect(ServerPaste.parse("```json\n\(Self.filesystemJSON)\n```").servers == [Self.derivedFilesystem])

        #expect(ServerPaste.withoutFence("```json\n{}\n```") == "{}")
        #expect(ServerPaste.withoutFence("  plain text \n") == "plain text")
        #expect(ServerPaste.withoutFence("a\n```\nb") == "a\n```\nb")
        // Two fences are not one: what is between them is kept, and is not understood.
        #expect(ServerPaste.parse("```\n\(json)\n```\nand\n```\n\(json)\n```").problem == .invalidJSON)
    }

    // MARK: The same reading as the import

    @Test(
        "The JSON forms give exactly what the import gives",
        arguments: [
            #"{"mcpServers": {"b": {"command": "x", "args": [1, true, "t"], "env": {"K": 2}}, "a": {"command": "y"}}}"#,
            #"{"second": {"command": "b"}, "first": {"command": "a", "args": ["x y"]}}"#,
            #"{"other": 1, "mcpServers": {"remote": {"url": "example.test"}, "bad": {"command": 1}, "ok": {"command": "z"}}}"#,
            #"{"command": {"command": "npx"}, "url": {"command": "uvx"}}"#,
            #"{"a": {"command": "x", "disabled": true, "disabledTools": ["t"]}, "b": {"command": "y", "disabled": null}}"#,
            #"{" spaced ": {"command": "a"}, "  ": {"command": "b"}, "text": "npx"}"#,
        ]
    )
    func sameAsImport(text: String) {
        let paste = ServerPaste.parse(text, existingNames: ["a", "b"])
        let imported = ServerImport.parse(text)
        #expect(imported.failure == nil)
        #expect(!imported.entries.isEmpty)
        #expect(
            paste.servers.map {
                ServerImport.Entry(
                    name: $0.name,
                    command: $0.command,
                    arguments: $0.arguments,
                    environment: $0.environment,
                    isDisabled: $0.isDisabled,
                    disabledTools: $0.disabledTools
                )
            } == imported.entries
        )
        #expect(paste.servers.allSatisfy { !$0.isNameDerived })
        #expect(paste.skipped.map { ServerImport.Skipped(name: $0.name, reason: $0.reason) } == imported.skipped)
    }

    @Test("One server's settings are read by the import's own rules")
    func unnamedThroughImport() throws {
        let text = #"{"command": "run", "args": [8080, true, "x"], "env": {"PORT": 1.5}, "disabled": false}"#
        let entry = try #require(try ServerImport.parseUnnamed(text))
        #expect(
            entry
                == ServerImport.Entry(
                    name: "",
                    command: "run",
                    arguments: ["8080", "true", "x"],
                    environment: ["PORT": "1.5"],
                    isDisabled: false
                )
        )
        let server = try #require(ServerPaste.parse(text).servers.first)
        #expect(server.name == "run")
        #expect(server.arguments == entry.arguments)
        #expect(server.environment == entry.environment)
        #expect(server.isDisabled == false)
        // The import itself still refuses it, as it has no name there.
        #expect(ServerImport.parse(text).failure == .wrongShape)

        // Not one server's settings.
        for other in ["", "npx", "[]", #"{"a": {"command": "x"}}"#, #"{"command": 12}"#, #"{"args": ["x"]}"#] {
            #expect(try ServerImport.parseUnnamed(other) == nil, "\(other)")
        }
        #expect(throws: ServerImport.Reason.notSupported) {
            try ServerImport.parseUnnamed(#"{"url": "example.test"}"#)
        }
        #expect(throws: ServerImport.Reason.invalid("its environment is not a set of names and values")) {
            try ServerImport.parseUnnamed(#"{"command": "x", "env": []}"#)
        }
    }

    // MARK: What the UI is given

    @Test("An understood server becomes the sheet's fields, and they save as what was understood")
    func draft() throws {
        let line = #"env B=2 A="one two" "/Applications/My App/notes-server" --root "/Users/me/My Documents" """#
        let server = try #require(ServerPaste.parse(line).servers.first)
        let draft = server.draft()
        #expect(draft.isNew)
        #expect(draft.title == "Add Server")
        #expect(draft.name == "notes")
        #expect(draft.command == "'/Applications/My App/notes-server'")
        #expect(draft.arguments.map(\.text) == ["--root", "/Users/me/My Documents", ""])
        #expect(draft.variables.map(\.name) == ["A", "B"])
        #expect(draft.variables.map(\.value) == ["one two", "2"])

        let resolved = try draft.resolved()
        #expect(resolved.name == server.name)
        #expect(resolved.command == server.command)
        #expect(resolved.arguments == server.arguments)
        #expect(resolved.environment == server.environment)
        #expect(resolved.splitNote == nil)

        // A plain command is left as it is.
        #expect(Self.filesystem.draft().command == "npx")
        #expect(try Self.filesystem.draft().resolved().arguments == Self.filesystem.arguments)
    }

    @Test("An understood server becomes a configuration, with its switches")
    func configuration() throws {
        let plain = Self.filesystem.configuration()
        #expect(plain.name == "filesystem")
        #expect(plain.command == "npx")
        #expect(plain.arguments == Self.filesystem.arguments)
        #expect(plain.environment.isEmpty)
        #expect(plain.isEnabled)
        #expect(plain.disabledTools.isEmpty)
        #expect(plain.id != Self.filesystem.configuration().id)

        let text =
            #"{"notes": {"command": "n", "env": {"K": "v"}, "disabled": true, "disabledTools": ["b", "a", "b"]}}"#
        let server = try #require(ServerPaste.parse(text).servers.first)
        let id = UUID()
        #expect(
            server.configuration(id: id)
                == MCPServerConfiguration(
                    id: id,
                    name: "notes",
                    command: "n",
                    environment: ["K": "v"],
                    isEnabled: false,
                    disabledTools: ["a", "b"]
                )
        )
        var enabled = server
        enabled.isDisabled = false
        #expect(enabled.configuration().isEnabled)
    }
}
