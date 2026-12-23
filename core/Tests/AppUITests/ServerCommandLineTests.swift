import AppCore
import Foundation
import Testing

@testable import AppUI

/// Splitting a command line typed into a server's command field, and the sheet's fields
/// as they are saved.
@Suite("Server command lines and drafts", .hangBackstop)
struct ServerCommandLineTests {
    // MARK: Splitting

    static let splits: [(String, [String])] = [
        // Plain words.
        ("npx -y some-server", ["npx", "-y", "some-server"]),
        // A lone program, and a path that needs no quoting.
        ("npx", ["npx"]),
        ("/usr/local/bin/server", ["/usr/local/bin/server"]),
        ("", []),
        ("   \t ", []),
        // Double quotes.
        (#"npx -y some-server "/path with space""#, ["npx", "-y", "some-server", "/path with space"]),
        (#"run "a 'b' c""#, ["run", "a 'b' c"]),
        (#"run "say \"hi\" \\ \$HOME \`x\` \n""#, ["run", #"say "hi" \ $HOME `x` \n"#]),
        // Single quotes: everything is itself, a backslash too.
        ("run 'a b' 'c\"d' 'e\\f'", ["run", "a b", "c\"d", "e\\f"]),
        // Quotes join what they touch into one word.
        (#"run --name="My Server" a'b c'd"#, ["run", "--name=My Server", "ab cd"]),
        // Escaped spaces and quotes outside quotes.
        (
            #"/Applications/My\ App/bin/server \"quoted\" it\'s a\\b"#,
            ["/Applications/My App/bin/server", "\"quoted\"", "it's", "a\\b"]
        ),
        // An empty quoted argument is an argument.
        (#"run "" '' end"#, ["run", "", "", "end"]),
        (#""""#, [""]),
        // Tabs, repeated spaces, and space at the ends.
        ("  npx\t\t-y   server  ", ["npx", "-y", "server"]),
        // Line breaks separate words; a backslash before one joins the lines.
        ("npx -y\nserver\r\n--flag", ["npx", "-y", "server", "--flag"]),
        ("npx -y \\\n  server --fl\\\nag", ["npx", "-y", "server", "--flag"]),
        ("run \"a\\\nb\"", ["run", "ab"]),
        // A backslash at the very end is itself.
        ("run a\\", ["run", "a\\"]),
        ("run \\", ["run", "\\"]),
        // Nothing is expanded.
        ("run $HOME ~/x *.txt #not-a-comment a;b", ["run", "$HOME", "~/x", "*.txt", "#not-a-comment", "a;b"]),
    ]

    @Test("A command line is split into words like a shell's", arguments: splits)
    func split(line: String, words: [String]) throws {
        #expect(try ServerCommandLine.split(line) == words)
    }

    @Test(
        "A quote that is not closed is an error",
        arguments: [
            (#"npx "unfinished"#, Character("\"")), ("npx 'unfinished", Character("'")),
            (#"npx "ends with a backslash\"#, Character("\"")), ("npx \"a\" 'b", Character("'")),
        ]
    )
    func unterminated(line: String, quote: Character) {
        #expect(throws: ServerCommandLine.SplitError.unterminatedQuote(quote)) {
            try ServerCommandLine.split(line)
        }
    }

    @Test(
        "A word is quoted only when it needs it, and splitting gives it back",
        arguments: [
            ("npx", "npx"), ("/usr/bin/env", "/usr/bin/env"), ("$HOME/x", "$HOME/x"),
            ("/Applications/My App/server", "'/Applications/My App/server'"), ("", "''"),
            ("it's", #"'it'\''s'"#), ("a\"b", "'a\"b'"), ("a\\b", "'a\\b'"), ("a\tb\nc", "'a\tb\nc'"),
        ]
    )
    func quoted(word: String, written: String) throws {
        #expect(ServerCommandLine.quoted(word) == written)
        #expect(try ServerCommandLine.split(written) == [word])
    }

    // MARK: Drafts

    @Test("A new draft is empty; one for a server shows its fields, the command quoted if it must be")
    func draftFields() {
        let empty = ServerDraft()
        #expect(empty.isNew)
        #expect(empty.title == "Add Server")
        #expect(empty.name.isEmpty && empty.command.isEmpty && empty.arguments.isEmpty && empty.variables.isEmpty)

        let server = MCPServerConfiguration(
            name: "Files",
            command: "/Applications/My App/server",
            arguments: ["--root", "/path with space", ""],
            environment: ["ZED": "26", "API_KEY": "secret"]
        )
        let draft = ServerDraft(editing: server)
        #expect(!draft.isNew)
        #expect(draft.title == "Edit Server")
        #expect(draft.serverID == server.id)
        #expect(draft.name == "Files")
        #expect(draft.command == "'/Applications/My App/server'")
        #expect(draft.arguments.map(\.text) == ["--root", "/path with space", ""])
        #expect(draft.variables.map(\.name) == ["API_KEY", "ZED"])
        #expect(draft.variables.map(\.value) == ["secret", "26"])
    }

    @Test("A server saved again without a change is the same server")
    func roundTrip() throws {
        let server = MCPServerConfiguration(
            name: "Files",
            command: "/Applications/My App/it's here/server",
            arguments: ["a b", "", "line one\nline two", "\"quoted\""],
            environment: ["A": " spaced ", "B": ""]
        )
        let resolved = try ServerDraft(editing: server).resolved()
        #expect(resolved.name == server.name)
        #expect(resolved.command == server.command)
        #expect(resolved.arguments == server.arguments)
        #expect(resolved.environment == server.environment)
        #expect(resolved.splitArgumentCount == 0)
        #expect(resolved.splitNote == nil)
    }

    @Test("A command line in the command field becomes the program and the first arguments")
    func commandLineIsSplit() throws {
        var draft = ServerDraft()
        draft.name = "  Files \n"
        draft.command = #"  npx -y @example/server "/path with space"  "#
        draft.addArgument()
        draft.addArgument()
        draft.arguments[0].text = "--verbose mode"
        draft.arguments[1].text = ""
        let resolved = try draft.resolved()
        #expect(resolved.name == "Files")
        #expect(resolved.command == "npx")
        #expect(resolved.arguments == ["-y", "@example/server", "/path with space", "--verbose mode", ""])
        #expect(resolved.splitArgumentCount == 3)
        #expect(resolved.splitNote == "The command line was split into a program and 3 arguments.")

        draft.command = "uvx server"
        #expect(try draft.resolved().splitNote == "The command line was split into a program and 1 argument.")

        draft.removeArgument(draft.arguments[0].id)
        #expect(draft.arguments.map(\.text) == [""])
    }

    @Test("Variables: names lose the space around them, values are kept, an empty row is dropped")
    func variables() throws {
        var draft = ServerDraft()
        draft.name = "Files"
        draft.command = "npx"
        for _ in 0..<4 { draft.addVariable() }
        draft.variables[0].name = " API_KEY "
        draft.variables[0].value = " secret value "
        draft.variables[2].name = "EMPTY"
        draft.variables[3].name = "   "
        #expect(try draft.resolved().environment == ["API_KEY": " secret value ", "EMPTY": ""])

        draft.removeVariable(draft.variables[0].id)
        #expect(try draft.resolved().environment == ["EMPTY": ""])
    }

    @Test("What is wrong with a draft is said, the first thing first")
    func problems() {
        func problem(_ change: (inout ServerDraft) -> Void) -> ServerDraft.Problem? {
            var draft = ServerDraft()
            draft.name = "Files"
            draft.command = "npx"
            change(&draft)
            do {
                _ = try draft.resolved()
                return nil
            } catch {
                return error
            }
        }
        #expect(problem { _ in } == nil)
        #expect(problem { $0.name = " \n " } == .emptyName)
        #expect(problem { $0.command = "   " } == .emptyCommand)
        #expect(problem { $0.command = #""" -y"# } == .emptyCommand)
        #expect(problem { $0.command = #"npx "unfinished"# } == .unterminatedQuote)
        #expect(problem { $0.variables = [.init(name: " ", value: "orphan")] } == .unnamedVariable)
        #expect(problem { $0.variables = [.init(name: "A=B", value: "")] } == .invalidVariableName("A=B"))
        #expect(
            problem { $0.variables = [.init(name: "KEY", value: "1"), .init(name: " KEY", value: "2")] }
                == .repeatedVariable("KEY")
        )
        // The name is asked for before the command is looked at.
        #expect(
            problem {
                $0.name = ""
                $0.command = ""
            } == .emptyName
        )

        #expect(ServerDraft.Problem.emptyName.message == "Give the server a name.")
        #expect(ServerDraft.Problem.emptyCommand.message == "Enter the command that starts the server.")
        #expect(ServerDraft.Problem.unterminatedQuote.message == "The command has a quote that is not closed.")
        #expect(ServerDraft.Problem.unnamedVariable.message == "An environment variable has a value but no name.")
        #expect(
            ServerDraft.Problem.invalidVariableName("A=B").message
                == "The name of the environment variable A=B cannot contain \"=\"."
        )
        #expect(
            ServerDraft.Problem.repeatedVariable("KEY").message == "The environment variable KEY is entered twice."
        )
    }
}
