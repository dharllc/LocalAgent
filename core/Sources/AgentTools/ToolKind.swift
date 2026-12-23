import AppCore

/// The six basic tools, in the order docs/spec/agent-tools.md lists them. Raw values are
/// the names the model calls them by.
public enum ToolKind: String, CaseIterable, Hashable, Sendable {
    case listFiles = "list_files"
    case readFile = "read_file"
    case search
    case writeFile = "write_file"
    case editFile = "edit_file"
    case runCommand = "run_command"

    /// Whether the tool can change anything, and so goes through the permission gate.
    /// `run_command` always does: the app cannot know what a command will do.
    public var modifies: Bool {
        switch self {
        case .listFiles, .readFile, .search: false
        case .writeFile, .editFile, .runCommand: true
        }
    }

    /// The tool as it is described to the model, with every tool on.
    public var spec: ToolSpec { spec(among: ToolKind.allCases) }

    /// The tool as it is described to a model that is offered `offered`. The description
    /// names another tool only when that tool is offered too, so following it cannot lead
    /// the model to call one that is turned off.
    func spec(among offered: [ToolKind]) -> ToolSpec {
        ToolSpec(name: rawValue, description: summary(among: offered), parameters: ToolArgument.schema(for: arguments))
    }

    /// What the tool call acts on, for its row in the transcript: the path, the search
    /// pattern or the command. `nil` when the call does not name a known tool or has no
    /// such argument.
    public static func target(of call: ToolCall) -> String? {
        switch ToolKind(rawValue: call.name) {
        case .listFiles: call.arguments["path"]?.stringValue ?? "."
        case .readFile, .writeFile, .editFile: call.arguments["path"]?.stringValue
        case .search: call.arguments["regex"]?.stringValue ?? call.arguments["glob"]?.stringValue
        case .runCommand: call.arguments["command"]?.stringValue
        case nil: nil
        }
    }

    /// What the tool does. The model reads this, so it says what a small model most often
    /// gets wrong. A sentence that sends the model to another tool is left out when that
    /// tool is not among `offered`.
    func summary(among offered: [ToolKind]) -> String {
        switch self {
        case .listFiles:
            "List the files and folders in a folder of the working folder. Folders end with a slash."
                + " Paths in the result are relative to the working folder."
        case .readFile:
            "Read a text file in the working folder. Each line of the result starts with its line number"
                + " and a tab; they are not part of the file. A long file is cut off with a notice: use"
                + " start_line and end_line to read the rest."
        case .search:
            "Search the working folder. Give glob to find files by name, regex to find lines of text that"
                + " match a regular expression, or both to look for text only in files whose name matches."
                + " The result is a list of file paths, or of lines in the form path:line: text."
        case .writeFile:
            "Create a file, or replace the whole content of an existing file. Missing folders are created."
                + (offered.contains(.editFile) ? " To change part of an existing file, use edit_file instead." : "")
                + " The user may be asked to approve the change first."
        case .editFile:
            "Replace exact text in an existing file."
                + (offered.contains(.readFile) ? " Read the file first." : "")
                + " old_text must match the file exactly, including spaces and line breaks,"
                + (offered.contains(.readFile) ? " without the line numbers read_file shows," : "")
                + " and must occur exactly once unless replace_all is true. The user may be asked to approve"
                + " the change first."
        case .runCommand:
            "Run a shell command (zsh) with the working folder as the current directory. The result is the"
                + " exit status and everything the command wrote. The command gets no input, so it must not"
                + " wait for one, and it is stopped at its time limit. The user may be asked to approve the"
                + " command first."
        }
    }

    /// The arguments the tool takes, required ones first.
    var arguments: [ToolArgument] {
        switch self {
        case .listFiles: [.listPath, .recursive, .maxDepth]
        case .readFile: [.readPath, .startLine, .endLine]
        case .search: [.glob, .regex, .searchPath, .ignoreCase]
        case .writeFile: [.writePath, .content]
        case .editFile: [.editPath, .oldText, .newText, .replaceAll]
        case .runCommand: [.command, .timeoutSeconds]
        }
    }

    /// One line naming every argument, for the error returned to the model when a call is malformed.
    var usage: String { ToolArgument.usage(of: rawValue, arguments) }
}

/// One argument of a tool: what the schema says about it, and what the parser checks.
struct ToolArgument: Hashable, Sendable {
    /// The JSON Schema type names.
    enum ValueType: String, Sendable {
        case string
        case integer
        /// Any number, whole or not: the length of a video.
        case number
        case boolean
    }

    let name: String
    let type: ValueType
    let isRequired: Bool
    /// Whether a string argument may be empty.
    var allowsEmpty = false
    /// The only values a string argument may have. Empty when it may have any.
    var choices: [String] = []
    let description: String

    /// The JSON Schema object for a tool that takes `arguments`:
    /// `{"type": "object", "properties": {...}, "required": [...]}`.
    static func schema(for arguments: [ToolArgument]) -> [String: JSONValue] {
        var properties: [String: JSONValue] = [:]
        for argument in arguments {
            var property: [String: JSONValue] = [
                "type": .string(argument.type.rawValue),
                "description": .string(argument.description),
            ]
            if !argument.choices.isEmpty { property["enum"] = .array(argument.choices.map { .string($0) }) }
            properties[argument.name] = .object(property)
        }
        return [
            "type": "object",
            "properties": .object(properties),
            "required": .array(arguments.filter(\.isRequired).map { .string($0.name) }),
        ]
    }

    /// One line naming every argument of the tool called `name`, for the error returned to
    /// the model when a call is malformed.
    static func usage(of name: String, _ arguments: [ToolArgument]) -> String {
        let described = arguments.map { argument in
            "\(argument.name) (\(argument.type.rawValue), \(argument.isRequired ? "required" : "optional"))"
        }
        return "Arguments of \(name): \(described.joined(separator: ", "))."
    }

    // MARK: list_files

    static let listPath = ToolArgument(
        name: "path",
        type: .string,
        isRequired: false,
        description: "Folder to list, relative to the working folder. Defaults to the working folder itself."
    )
    static let recursive = ToolArgument(
        name: "recursive",
        type: .boolean,
        isRequired: false,
        description: "Also list what is inside subfolders. Defaults to false."
    )
    static let maxDepth = ToolArgument(
        name: "max_depth",
        type: .integer,
        isRequired: false,
        description: "With recursive, how many levels of folders to list, from 1 to 10. Defaults to 3."
    )

    // MARK: read_file

    static let readPath = ToolArgument(
        name: "path",
        type: .string,
        isRequired: true,
        description: "File to read, relative to the working folder."
    )
    static let startLine = ToolArgument(
        name: "start_line",
        type: .integer,
        isRequired: false,
        description: "First line to return, counting from 1. Defaults to 1."
    )
    static let endLine = ToolArgument(
        name: "end_line",
        type: .integer,
        isRequired: false,
        description: "Last line to return. Defaults to as many lines as fit."
    )

    // MARK: search

    static let glob = ToolArgument(
        name: "glob",
        type: .string,
        isRequired: false,
        description: "File name pattern such as *.swift or Sources/**/*.json. A pattern with no slash"
            + " matches the file name in any folder."
    )
    static let regex = ToolArgument(
        name: "regex",
        type: .string,
        isRequired: false,
        description: "Regular expression to look for in the text of files, one line at a time."
    )
    static let searchPath = ToolArgument(
        name: "path",
        type: .string,
        isRequired: false,
        description: "Folder or file to search in, relative to the working folder. Defaults to the whole"
            + " working folder."
    )
    static let ignoreCase = ToolArgument(
        name: "ignore_case",
        type: .boolean,
        isRequired: false,
        description: "Ignore the difference between capital and small letters in regex. Defaults to false."
    )

    // MARK: write_file

    static let writePath = ToolArgument(
        name: "path",
        type: .string,
        isRequired: true,
        description: "File to create or replace, relative to the working folder."
    )
    static let content = ToolArgument(
        name: "content",
        type: .string,
        isRequired: true,
        allowsEmpty: true,
        description: "The complete new content of the file."
    )

    // MARK: edit_file

    static let editPath = ToolArgument(
        name: "path",
        type: .string,
        isRequired: true,
        description: "File to edit, relative to the working folder."
    )
    static let oldText = ToolArgument(
        name: "old_text",
        type: .string,
        isRequired: true,
        description: "The exact text to replace, copied from the file."
    )
    static let newText = ToolArgument(
        name: "new_text",
        type: .string,
        isRequired: true,
        allowsEmpty: true,
        description: "The text to put in its place. Empty to delete old_text."
    )
    static let replaceAll = ToolArgument(
        name: "replace_all",
        type: .boolean,
        isRequired: false,
        description: "Replace every occurrence of old_text instead of requiring exactly one. Defaults to false."
    )

    // MARK: run_command

    static let command = ToolArgument(
        name: "command",
        type: .string,
        isRequired: true,
        description: "The command line to run."
    )
    static let timeoutSeconds = ToolArgument(
        name: "timeout_seconds",
        type: .integer,
        isRequired: false,
        description: "Time limit in seconds, from 1 to 600. Defaults to 120."
    )
}
