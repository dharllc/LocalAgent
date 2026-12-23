import AppCore
import Foundation

/// A server as it is being added or edited in Settings > MCP Servers: the sheet's fields,
/// and what they come to when the sheet is saved. See docs/spec/mcp.md, "Settings".
struct ServerDraft: Hashable {
    /// One argument. It may contain spaces and line breaks; it reaches the program as written.
    struct Argument: Identifiable, Hashable {
        var id = UUID()
        var text = ""
    }

    /// One environment variable.
    struct Variable: Identifiable, Hashable {
        var id = UUID()
        var name = ""
        var value = ""
    }

    /// Why the sheet cannot be saved as it is.
    enum Problem: Error, Hashable {
        case emptyName
        case emptyCommand
        case unterminatedQuote
        case unnamedVariable
        case invalidVariableName(String)
        case repeatedVariable(String)

        var message: String {
            switch self {
            case .emptyName: "Give the server a name."
            case .emptyCommand: "Enter the command that starts the server."
            case .unterminatedQuote: "The command has a quote that is not closed."
            case .unnamedVariable: "An environment variable has a value but no name."
            case .invalidVariableName(let name): "The name of the environment variable \(name) cannot contain \"=\"."
            case .repeatedVariable(let name): "The environment variable \(name) is entered twice."
            }
        }
    }

    /// The fields as they are saved.
    struct Resolved: Hashable {
        var name: String
        var command: String
        var arguments: [String]
        var environment: [String: String]
        /// How many words after the program the command field held. They are the first of
        /// `arguments`.
        var splitArgumentCount: Int

        /// For example "The command line was split into a program and 3 arguments.", when
        /// the command field held more than a program.
        var splitNote: String? {
            guard splitArgumentCount > 0 else { return nil }
            let arguments = splitArgumentCount == 1 ? "1 argument" : "\(splitArgumentCount) arguments"
            return "The command line was split into a program and \(arguments)."
        }
    }

    /// The server's identifier: the one being edited, or the one a new server will have, so
    /// that a sheet saved twice saves one server.
    var serverID = UUID()
    /// An existing JSON name may include leading or trailing whitespace.
    private let originalName: String?
    /// Whether the server is being added, not edited.
    var isNew: Bool { originalName == nil }
    var name = ""
    /// One program, or a whole command line, which is split when the sheet is saved.
    var command = ""
    var arguments: [Argument] = []
    var variables: [Variable] = []

    init() { originalName = nil }

    /// The sheet's fields for a server that exists. Its command is written so that saving
    /// it again gives the same program, also when it has a space in it.
    init(editing server: MCPServerConfiguration) {
        serverID = server.id
        originalName = server.name
        name = server.name
        command = ServerCommandLine.quoted(server.command)
        arguments = server.arguments.map { Argument(text: $0) }
        variables = server.environment.sorted { $0.key < $1.key }.map { Variable(name: $0.key, value: $0.value) }
    }

    var title: String { isNew ? "Add Server" : "Edit Server" }

    mutating func addArgument() {
        arguments.append(Argument())
    }

    mutating func removeArgument(_ id: UUID) {
        arguments.removeAll { $0.id == id }
    }

    mutating func addVariable() {
        variables.append(Variable())
    }

    mutating func removeVariable(_ id: UUID) {
        variables.removeAll { $0.id == id }
    }

    /// What the fields come to, or the first thing wrong with them.
    ///
    /// The command field is split like a command line (``ServerCommandLine``): its first
    /// word is the program, and any others go in front of the arguments entered below it.
    /// Arguments are kept exactly, an empty one too. A variable row left entirely empty is
    /// dropped; a variable's name loses the spaces around it, and its value is kept exactly.
    func resolved() throws(Problem) -> Resolved {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw .emptyName }
        let words: [String]
        do {
            words = try ServerCommandLine.split(command)
        } catch {
            throw .unterminatedQuote
        }
        guard let program = words.first, !program.isEmpty else { throw .emptyCommand }
        var environment: [String: String] = [:]
        for variable in variables {
            let key = variable.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty, variable.value.isEmpty { continue }
            guard !key.isEmpty else { throw .unnamedVariable }
            guard !key.contains("=") else { throw .invalidVariableName(key) }
            guard environment.updateValue(variable.value, forKey: key) == nil else { throw .repeatedVariable(key) }
        }
        return Resolved(
            name: name == originalName ? name : trimmedName,
            command: program,
            arguments: words.dropFirst() + arguments.map(\.text),
            environment: environment,
            splitArgumentCount: words.count - 1
        )
    }
}
