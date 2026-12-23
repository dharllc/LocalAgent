import AppCore
import Foundation
import Testing

@testable import AgentTools

/// Malformed tool calls are errors the model can retry (docs/spec/agent-tools.md, "Model
/// support"): each one names what is wrong and lists the tool's arguments.
@Suite("Tool call validation")
struct ToolRequestTests {
    static let all = ToolKind.allCases

    func parse(_ tool: String, _ arguments: [String: JSONValue], offered: [ToolKind] = all) throws(ToolFailure)
        -> ToolRequest
    {
        try ToolRequest.parse(
            ToolCall(id: "c", name: tool, arguments: arguments),
            offered: offered,
            limits: ToolLimits()
        )
    }

    /// The message of the failure, or `nil` if the call was accepted.
    func problem(_ tool: String, _ arguments: [String: JSONValue], offered: [ToolKind] = all) -> String? {
        do {
            _ = try parse(tool, arguments, offered: offered)
            return nil
        } catch {
            return error.message
        }
    }

    // MARK: Well-formed calls

    @Test("Each tool's arguments are read, with defaults for the ones left out")
    func wellFormed() throws {
        #expect(try parse("list_files", [:]) == .listFiles(path: ".", recursive: false, maxDepth: nil))
        #expect(
            try parse("list_files", ["path": "src", "recursive": true, "max_depth": 2])
                == .listFiles(path: "src", recursive: true, maxDepth: 2)
        )
        #expect(try parse("list_files", ["max_depth": 4]) == .listFiles(path: ".", recursive: true, maxDepth: 4))

        #expect(try parse("read_file", ["path": "a"]) == .readFile(path: "a", startLine: nil, endLine: nil))
        #expect(
            try parse("read_file", ["path": "a", "start_line": 3, "end_line": 3])
                == .readFile(path: "a", startLine: 3, endLine: 3)
        )

        #expect(try parse("search", ["glob": "*.c"]) == .search(glob: "*.c", regex: nil, path: ".", ignoreCase: false))
        #expect(
            try parse("search", ["regex": "x", "glob": "*.c", "path": "src", "ignore_case": true])
                == .search(glob: "*.c", regex: "x", path: "src", ignoreCase: true)
        )

        #expect(try parse("write_file", ["path": "a", "content": ""]) == .writeFile(path: "a", content: ""))
        #expect(
            try parse("edit_file", ["path": "a", "old_text": "x", "new_text": ""])
                == .editFile(path: "a", oldText: "x", newText: "", replaceAll: false)
        )
        #expect(
            try parse("edit_file", ["path": "a", "old_text": "x", "new_text": "y", "replace_all": true])
                == .editFile(path: "a", oldText: "x", newText: "y", replaceAll: true)
        )

        #expect(try parse("run_command", ["command": "ls"]) == .runCommand(command: "ls", timeoutSeconds: 120))
        #expect(
            try parse("run_command", ["command": "ls", "timeout_seconds": 600])
                == .runCommand(command: "ls", timeoutSeconds: 600)
        )
    }

    @Test("Small models are loose with types: numbers and booleans as strings are accepted, and null means left out")
    func looseTypes() throws {
        #expect(
            try parse("read_file", ["path": "a", "start_line": "12", "end_line": 20.0])
                == .readFile(path: "a", startLine: 12, endLine: 20)
        )
        #expect(
            try parse("read_file", ["path": "a", "start_line": " 7 "])
                == .readFile(path: "a", startLine: 7, endLine: nil)
        )
        #expect(
            try parse("list_files", ["recursive": "TRUE", "path": nil, "max_depth": nil])
                == .listFiles(path: ".", recursive: true, maxDepth: nil)
        )
        #expect(
            try parse("list_files", ["recursive": "false"]) == .listFiles(path: ".", recursive: false, maxDepth: nil)
        )
        #expect(
            try parse("search", ["regex": "x", "glob": nil, "ignore_case": nil])
                == .search(glob: nil, regex: "x", path: ".", ignoreCase: false)
        )
    }

    // MARK: Malformed calls

    @Test("An unknown tool is named, with the tools there are")
    func unknownTool() {
        #expect(
            problem("delete_file", ["path": "a"])
                == "There is no tool named \"delete_file\". The tools are: list_files, read_file, search, write_file,"
                + " edit_file, run_command."
        )
        #expect(problem("", [:])?.hasPrefix("There is no tool named \"\".") == true)
        // A real tool that this session does not offer is as unknown as any other.
        #expect(
            problem("run_command", ["command": "ls"], offered: [.readFile])
                == "There is no tool named \"run_command\". The tools are: read_file."
        )
        #expect(
            problem("read_file", ["path": "a"], offered: [])
                == "There is no tool named \"read_file\". This chat has no tools."
        )
    }

    @Test("A missing required argument is named, with the tool's arguments")
    func missingArguments() {
        #expect(
            problem("read_file", [:])
                == """
                The call to read_file is not valid:
                - Missing required argument "path".
                Arguments of read_file: path (string, required), start_line (integer, optional), end_line (integer, optional).
                """
        )
        #expect(
            problem("edit_file", ["path": nil])
                == """
                The call to edit_file is not valid:
                - Missing required argument "path".
                - Missing required argument "old_text".
                - Missing required argument "new_text".
                Arguments of edit_file: path (string, required), old_text (string, required), new_text (string, required), replace_all (boolean, optional).
                """
        )
        #expect(problem("write_file", ["path": "a"])?.contains("- Missing required argument \"content\".") == true)
        #expect(problem("write_file", ["content": "a"])?.contains("- Missing required argument \"path\".") == true)
        #expect(problem("run_command", [:])?.contains("- Missing required argument \"command\".") == true)
        #expect(problem("edit_file", ["path": "a", "new_text": "b"])?.contains("\"old_text\"") == true)
        #expect(problem("edit_file", ["path": "a", "old_text": "b"])?.contains("\"new_text\"") == true)
    }

    @Test("An argument the tool does not have is named, which catches a misspelt one")
    func unknownArguments() {
        #expect(
            problem("read_file", ["file_path": "a", "zzz": 1])
                == """
                The call to read_file is not valid:
                - Missing required argument "path".
                - Unknown argument "file_path".
                - Unknown argument "zzz".
                Arguments of read_file: path (string, required), start_line (integer, optional), end_line (integer, optional).
                """
        )
        #expect(problem("list_files", ["depth": 2])?.contains("- Unknown argument \"depth\".") == true)
    }

    @Test("An argument of the wrong type says what it must be")
    func wrongTypes() {
        #expect(problem("read_file", ["path": 42])?.contains("- \"path\" must be a string.") == true)
        #expect(
            problem("write_file", ["path": "a", "content": ["k": "v"]])?.contains("- \"content\" must be a string.")
                == true
        )
        #expect(
            problem("read_file", ["path": "a", "start_line": "two"])?.contains(
                "- \"start_line\" must be a whole number."
            ) == true
        )
        #expect(
            problem("read_file", ["path": "a", "start_line": 1.5])?.contains("- \"start_line\" must be a whole number.")
                == true
        )
        #expect(
            problem("read_file", ["path": "a", "end_line": true])?.contains("- \"end_line\" must be a whole number.")
                == true
        )
        #expect(problem("list_files", ["recursive": "yes"])?.contains("- \"recursive\" must be true or false.") == true)
        #expect(problem("list_files", ["recursive": 1])?.contains("- \"recursive\" must be true or false.") == true)
        #expect(
            problem("edit_file", ["path": "a", "old_text": "x", "new_text": "y", "replace_all": []])?.contains(
                "\"replace_all\" must be true or false."
            ) == true
        )
    }

    @Test("Empty text is refused where it cannot mean anything")
    func emptyStrings() {
        #expect(problem("read_file", ["path": ""])?.contains("- \"path\" must not be empty.") == true)
        #expect(problem("run_command", ["command": ""])?.contains("- \"command\" must not be empty.") == true)
        #expect(
            problem("edit_file", ["path": "a", "old_text": "", "new_text": "y"])?.contains(
                "- \"old_text\" must not be empty."
            ) == true
        )
        #expect(problem("search", ["glob": ""])?.contains("- \"glob\" must not be empty.") == true)
        #expect(problem("list_files", ["path": ""])?.contains("- \"path\" must not be empty.") == true)
    }

    @Test("Numbers out of range say what the range is")
    func ranges() {
        #expect(
            problem("read_file", ["path": "a", "start_line": 0])?.contains(
                "- \"start_line\" must be at least 1, but is 0."
            ) == true
        )
        #expect(
            problem("read_file", ["path": "a", "end_line": -3])?.contains(
                "- \"end_line\" must be at least 1, but is -3."
            ) == true
        )
        #expect(
            problem("list_files", ["max_depth": 11])?.contains("- \"max_depth\" must be from 1 to 10, but is 11.")
                == true
        )
        #expect(
            problem("list_files", ["max_depth": 0])?.contains("- \"max_depth\" must be from 1 to 10, but is 0.") == true
        )
        #expect(
            problem("run_command", ["command": "ls", "timeout_seconds": 601])?.contains(
                "- \"timeout_seconds\" must be from 1 to 600, but is 601."
            ) == true
        )
        #expect(
            problem("run_command", ["command": "ls", "timeout_seconds": 0])?.contains("must be from 1 to 600") == true
        )
        #expect(
            problem("read_file", ["path": "a", "start_line": 9, "end_line": 3])?
                .contains("- end_line (3) must not be less than start_line (9).") == true
        )
    }

    @Test("Calls that cannot do anything say why")
    func pointlessCalls() {
        #expect(
            problem("search", [:])?.contains("- Give glob to find files by name, regex to find text, or both.") == true
        )
        #expect(problem("search", ["path": "src"])?.contains("Give glob") == true)
        #expect(
            problem("edit_file", ["path": "a", "old_text": "same", "new_text": "same"])?
                .contains("- old_text and new_text are the same, so there is nothing to change.") == true
        )
    }

    // MARK: Through a session

    @Test("A malformed call is an error result, never a thrown error, and nothing runs")
    func throughASession() async throws {
        let sandbox = try Sandbox()
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let calls: [ToolCall] = [
            ToolCall(id: "1", name: "write_file", arguments: ["path": "a.txt"]),
            ToolCall(id: "2", name: "run_command", arguments: ["cmd": "echo ran > ran.txt"]),
            ToolCall(id: "3", name: "launch_missiles", arguments: [:]),
            ToolCall(id: "4", name: "read_file", arguments: ["path": ["nested": "object"]]),
        ]
        for call in calls {
            let result = await session.execute(call)
            #expect(result.isError, "\(call.name)")
            #expect(result.wasDenied == false)
            #expect(result.callID == call.id)
            #expect(result.toolName == call.name)
            // `validate` gives the same answer without running anything.
            #expect(session.validate(call) == result.untimed)
        }
        #expect(prompter.requests.isEmpty)
        #expect(try sandbox.snapshot() == ["outside", "work"])

        // A well-formed call validates clean, even one that will fail or be denied when run.
        #expect(session.validate(ToolCall(name: "read_file", arguments: ["path": "missing.txt"])) == nil)
        #expect(session.validate(ToolCall(name: "run_command", arguments: ["command": "false"])) == nil)
    }
}
