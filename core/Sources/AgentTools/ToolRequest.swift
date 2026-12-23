import AppCore
import Foundation

/// A tool call whose name and arguments have been checked.
enum ToolRequest: Hashable, Sendable {
    case listFiles(path: String, recursive: Bool, maxDepth: Int?)
    case readFile(path: String, startLine: Int?, endLine: Int?)
    case search(glob: String?, regex: String?, path: String, ignoreCase: Bool)
    case writeFile(path: String, content: String)
    case editFile(path: String, oldText: String, newText: String, replaceAll: Bool)
    case runCommand(command: String, timeoutSeconds: Int)

    /// Checks a call against the tools a session offers.
    ///
    /// A call a model got wrong is not a fault in the app: the failure names every problem
    /// and lists the tool's arguments, so that the model can correct the call and try again.
    ///
    /// - Parameter otherNames: The names of the tools the session offers besides the
    ///   built-in ones (the tools of MCP servers), so that the failure for an unknown name
    ///   lists every tool there is.
    static func parse(
        _ call: ToolCall,
        offered: [ToolKind],
        otherNames: [String] = [],
        limits: ToolLimits
    ) throws(ToolFailure) -> ToolRequest {
        guard let tool = ToolKind(rawValue: call.name), offered.contains(tool) else {
            throw unknownTool(call, offered: offered.map(\.rawValue) + otherNames)
        }

        var reader = ArgumentReader(tool: tool, values: call.arguments)
        let request: ToolRequest?
        switch tool {
        case .listFiles:
            let path = reader.string(.listPath) ?? "."
            let recursive = reader.boolean(.recursive)
            let maxDepth = reader.integer(.maxDepth, in: 1...limits.listMaxDepth)
            // Asking for a depth is asking for a recursive listing.
            request = .listFiles(path: path, recursive: recursive ?? (maxDepth != nil), maxDepth: maxDepth)

        case .readFile:
            let path = reader.string(.readPath)
            let startLine = reader.integer(.startLine, in: 1...Int.max)
            let endLine = reader.integer(.endLine, in: 1...Int.max)
            if let startLine, let endLine, endLine < startLine {
                reader.reject("end_line (\(endLine)) must not be less than start_line (\(startLine)).")
            }
            request = path.map { .readFile(path: $0, startLine: startLine, endLine: endLine) }

        case .search:
            let glob = reader.string(.glob)
            let regex = reader.string(.regex)
            let path = reader.string(.searchPath) ?? "."
            let ignoreCase = reader.boolean(.ignoreCase) ?? false
            if glob == nil, regex == nil {
                reader.reject("Give glob to find files by name, regex to find text, or both.")
            }
            request = .search(glob: glob, regex: regex, path: path, ignoreCase: ignoreCase)

        case .writeFile:
            let path = reader.string(.writePath)
            let content = reader.string(.content)
            request = path.flatMap { path in content.map { .writeFile(path: path, content: $0) } }

        case .editFile:
            let path = reader.string(.editPath)
            let oldText = reader.string(.oldText)
            let newText = reader.string(.newText)
            let replaceAll = reader.boolean(.replaceAll) ?? false
            if let oldText, oldText == newText {
                reader.reject("old_text and new_text are the same, so there is nothing to change.")
            }
            request = path.flatMap { path in
                oldText.flatMap { oldText in
                    newText.map { .editFile(path: path, oldText: oldText, newText: $0, replaceAll: replaceAll) }
                }
            }

        case .runCommand:
            let command = reader.string(.command)
            let timeout = reader.integer(.timeoutSeconds, in: 1...limits.commandMaxTimeoutSeconds)
            request = command.map {
                .runCommand(command: $0, timeoutSeconds: timeout ?? limits.commandDefaultTimeoutSeconds)
            }
        }
        return try reader.finish(request)
    }

    /// The failure for a call that names no tool the session offers.
    static func unknownTool(_ call: ToolCall, offered names: [String]) -> ToolFailure {
        ToolFailure(
            names.isEmpty
                ? "There is no tool named \"\(call.name)\". This chat has no tools."
                : "There is no tool named \"\(call.name)\". The tools are: \(names.joined(separator: ", "))."
        )
    }
}

/// Reads a tool call's arguments, collecting every problem instead of stopping at the first.
///
/// Small local models are loose with types, so a number or a boolean written as a string
/// is accepted, and `null` counts as leaving the argument out.
struct ArgumentReader {
    /// The tool's name, its arguments and the line that lists them, for the failure.
    let toolName: String
    let arguments: [ToolArgument]
    let usage: String
    let values: [String: JSONValue]
    private(set) var problems: [String] = []

    init(tool: ToolKind, values: [String: JSONValue]) {
        self.init(name: tool.rawValue, arguments: tool.arguments, usage: tool.usage, values: values)
    }

    init(name: String, arguments: [ToolArgument], usage: String, values: [String: JSONValue]) {
        self.toolName = name
        self.arguments = arguments
        self.usage = usage
        self.values = values
    }

    mutating func reject(_ problem: String) {
        problems.append(problem)
    }

    /// The argument's value, or `nil` if it was left out. A required argument that was
    /// left out is a problem.
    private mutating func value(_ argument: ToolArgument) -> JSONValue? {
        guard let value = values[argument.name], !value.isNull else {
            if argument.isRequired { reject("Missing required argument \"\(argument.name)\".") }
            return nil
        }
        return value
    }

    mutating func string(_ argument: ToolArgument) -> String? {
        guard let value = value(argument) else { return nil }
        guard let text = value.stringValue else {
            reject("\"\(argument.name)\" must be a string.")
            return nil
        }
        guard !text.isEmpty || argument.allowsEmpty else {
            reject("\"\(argument.name)\" must not be empty.")
            return nil
        }
        return text
    }

    /// A string argument that must be one of the argument's choices. Capital letters and
    /// spaces around it are let through, as a model is loose with both.
    mutating func choice(_ argument: ToolArgument) -> String? {
        guard let text = string(argument) else { return nil }
        let written = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard argument.choices.contains(written) else {
            reject("\"\(argument.name)\" must be one of: \(argument.choices.joined(separator: ", ")).")
            return nil
        }
        return written
    }

    mutating func integer(_ argument: ToolArgument, in range: ClosedRange<Int>) -> Int? {
        guard let value = value(argument) else { return nil }
        let text = value.stringValue?.trimmingCharacters(in: .whitespaces)
        guard let number = value.intValue ?? text.flatMap({ Int($0) }) else {
            reject("\"\(argument.name)\" must be a whole number.")
            return nil
        }
        guard range.contains(number) else {
            reject(
                range.upperBound == .max
                    ? "\"\(argument.name)\" must be at least \(range.lowerBound), but is \(number)."
                    : "\"\(argument.name)\" must be from \(range.lowerBound) to \(range.upperBound), but is \(number)."
            )
            return nil
        }
        return number
    }

    mutating func boolean(_ argument: ToolArgument) -> Bool? {
        guard let value = value(argument) else { return nil }
        switch value.stringValue?.lowercased() {
        case "true": return true
        case "false": return false
        default: break
        }
        guard let flag = value.boolValue else {
            reject("\"\(argument.name)\" must be true or false.")
            return nil
        }
        return flag
    }

    /// The request, if nothing was wrong with the call.
    func finish<Request>(_ request: Request?) throws(ToolFailure) -> Request {
        let known = Set(arguments.map(\.name))
        let unknown = values.keys.filter { !known.contains($0) }.sorted().map { "Unknown argument \"\($0)\"." }
        let all = problems + unknown
        guard all.isEmpty, let request else {
            let list = all.map { "- \($0)" }.joined(separator: "\n")
            throw ToolFailure("The call to \(toolName) is not valid:\n\(list)\n\(usage)")
        }
        return request
    }
}
