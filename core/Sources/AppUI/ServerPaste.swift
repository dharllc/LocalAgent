import AppCore
import Foundation
import Persistence

/// What a piece of pasted text says about servers, for Paste in Settings > MCP Servers.
/// See docs/spec/mcp.md, "Settings".
///
/// Reading is all this does: nothing is saved here, and nothing is started. The text may be
/// any of the things a person copies from a server's README or from a chat:
///
/// - JSON, read by ``ServerImport``: a whole `{"mcpServers": {…}}` object, also inside a
///   larger configuration; the map inside it; or that map's entries without the braces
///   around them (`"name": {"command": …}`).
/// - One server's own settings, `{"command": "…", "args": […], "env": {…}}`. It has no name,
///   so one is derived.
/// - One command line, `npx -y @scope/server-name /some/path`, split into words by
///   ``ServerCommandLine``. Leading `NAME=value` words, with or without `env` in front,
///   become environment variables. It has no name either.
/// - Any of these inside one Markdown code fence.
///
/// Anything else is not understood, and the result says what is accepted. JSON is not dug
/// out of prose.
struct ServerPaste: Hashable {
    /// A server the text describes.
    struct Server: Hashable {
        var name: String
        /// Whether the text gave no name and this one was made from the command, so the
        /// user should be offered the chance to change it.
        var isNameDerived = false
        /// For a made name that had to be numbered: the name it would have had, which a
        /// different server has.
        var nameTakenBy: String?
        var command: String
        var arguments: [String] = []
        var environment: [String: String] = [:]
        /// `"disabled"`, when the text has it.
        var isDisabled: Bool?
        /// `"disabledTools"`, when the text has it.
        var disabledTools: [String]?

        /// The sheet's fields for this server, to show what was understood before it is
        /// saved. The command is written so that the sheet does not split a path with a
        /// space in it. The two switches are not fields of the sheet.
        func draft() -> ServerDraft {
            var draft = ServerDraft()
            draft.name = name
            draft.command = ServerCommandLine.quoted(command)
            draft.arguments = arguments.map { ServerDraft.Argument(text: $0) }
            draft.variables = environment.sorted { $0.key < $1.key }
                .map { ServerDraft.Variable(name: $0.key, value: $0.value) }
            return draft
        }

        /// The server as it would be saved, switches included.
        func configuration(id: UUID = UUID()) -> MCPServerConfiguration {
            MCPServerConfiguration(
                id: id,
                name: name,
                command: command,
                arguments: arguments,
                environment: environment,
                isEnabled: isDisabled != true,
                disabledTools: Set(disabledTools ?? [])
            )
        }
    }

    /// An entry of pasted JSON that was left out.
    struct Skipped: Hashable {
        var name: String
        var reason: ServerImport.Reason

        /// One sentence for the user.
        var message: String {
            switch reason {
            case .notSupported: ServerImport.notSupportedExplanation
            case .invalid(let reason): "It was skipped: \(reason)."
            }
        }
    }

    /// Why nothing at all was understood.
    enum Problem: Hashable {
        case empty
        /// Prose, JSON of another shape, or anything else that is not a server.
        case notUnderstood
        /// It begins as JSON does and is not valid JSON.
        case invalidJSON
        case noServers
        case moreThanOneLine
        case unterminatedQuote
        /// A web address, or one server's settings that are not a local program's.
        case notSupported
        /// One server's settings, not written as a server's are. The text finishes
        /// "The server was not understood: ".
        case invalid(String)

        var message: String {
            switch self {
            case .empty: "There is nothing to read. \(ServerPaste.accepted)"
            case .notUnderstood: "This was not understood as a server. \(ServerPaste.accepted)"
            case .invalidJSON:
                "This looks like JSON but is not valid JSON. Check that it was copied whole, with its closing brackets."
            case .noServers: "The JSON lists no servers."
            case .moreThanOneLine: "This is more than one line. Paste one command line, or JSON."
            case .unterminatedQuote: "The command line has a quote that is not closed."
            case .notSupported: "This server is not supported. \(ServerImport.notSupportedExplanation)"
            case .invalid(let reason): "The server was not understood: \(reason)."
            }
        }
    }

    /// What is accepted, in one sentence.
    static let accepted =
        "Paste one command line, such as \"npx -y some-server /some/folder\", or the JSON from a server's README: "
        + "{\"mcpServers\": {…}}, the map of servers inside it, or one server's {\"command\": \"…\"}."

    /// The servers understood, in the order the text has them.
    var servers: [Server] = []
    var skipped: [Skipped] = []
    /// Set when nothing was understood. `servers` and `skipped` are then empty.
    var problem: Problem?
    /// What adding each server would do to the servers there are, by the server's name,
    /// said under it before anything is saved. Filled in by ``planned(over:)``.
    var remarks: [String: String] = [:]

    /// One line for the user: "1 server understood", "2 servers understood, 1 skipped", or
    /// why nothing was understood.
    var summary: String {
        if let problem { return problem.message }
        let understood =
            switch servers.count {
            case 0: "No server understood"
            case 1: "1 server understood"
            default: "\(servers.count) servers understood"
            }
        return skipped.isEmpty ? understood : "\(understood), \(skipped.count) skipped"
    }

    // MARK: What adding would do

    /// What adding one understood server would do, judged against the servers there are.
    enum Effect: Hashable {
        /// No server has its name: it is added.
        case add
        /// The entry of its name, which is set up differently, is replaced by it. The
        /// user is told so before they add.
        case replace(MCPServerEntry)
        /// The same server is there already. Adding changes nothing.
        case alreadyThere
        /// It is not added, and why: the shared check refuses it, or its name belongs to
        /// an entry the app leaves alone.
        case leftOut(String)
    }

    /// One understood server with what adding it would do.
    struct Planned: Hashable {
        var server: Server
        /// The server as it would be saved.
        var configuration: MCPServerConfiguration
        var effect: Effect

        /// What the store is asked to do, when it is asked anything.
        var addition: MCPServerAddition? {
            switch effect {
            case .add: MCPServerAddition(configuration)
            case .replace(let entry): MCPServerAddition(configuration, replacing: entry)
            case .alreadyThere, .leftOut: nil
            }
        }

        /// Said under the server before anything is saved. `nil` for a plain addition.
        var remark: String? {
            switch effect {
            case .add:
                nil
            case .replace(let entry):
                entry.isUsable
                    ? "There is already a server named \"\(server.name)\", set up differently. "
                        + "Adding puts this one in its place."
                    : "There is an entry named \"\(server.name)\" that is not valid. Adding puts this server in its place."
            case .alreadyThere:
                "Already there, set up the same. Adding changes nothing."
            case .leftOut(let reason):
                reason
            }
        }
    }

    /// What adding each understood server would do, given the entries of the servers file.
    ///
    /// A server is the same as the one there when it starts the same program with the same
    /// arguments and variables and has the same switches. The two switches (`disabled`,
    /// `disabledTools`) are the user's own in Settings, so where the text does not mention
    /// one, the server that is there keeps its own. Pasting what was pasted before is
    /// therefore "already there", whatever was switched since.
    func plan(over entries: [MCPServerEntry]) -> [Planned] {
        servers.map { server in
            let existing = entries.first { $0.name == server.name }
            // A server's identifier is the one its name gives.
            var configuration = server.configuration(id: MCPServerIdentity.id(forName: server.name))
            if let there = existing?.configuration {
                if server.isDisabled == nil { configuration.isEnabled = there.isEnabled }
                if server.disabledTools == nil { configuration.disabledTools = there.disabledTools }
            }
            return Planned(
                server: server,
                configuration: configuration,
                effect: Self.effect(of: configuration, over: existing)
            )
        }
    }

    private static func effect(of configuration: MCPServerConfiguration, over existing: MCPServerEntry?) -> Effect {
        // The check every route into the file shares.
        if let problem = configuration.problem { return .leftOut(problem) }
        guard let existing else { return .add }
        if case .notSupported = existing.status {
            return .leftOut(MCPServerStoreError.notSupported(existing.name).message + " This server was not added.")
        }
        return existing == MCPServerEntry(configuration) ? .alreadyThere : .replace(existing)
    }

    /// The same, with what adding would do said under each server (``remarks``).
    func planned(over entries: [MCPServerEntry]) -> ServerPaste {
        var paste = self
        for item in plan(over: entries) {
            var remark = item.remark
            if item.server.isNameDerived, let taken = item.server.nameTakenBy {
                // A made name that had to be numbered: say why, so that a second server of
                // the same kind is not added without being noticed.
                let numbered =
                    "There is already a different server named \"\(taken)\", so this one is named "
                    + "\"\(item.server.name)\"."
                remark = [numbered, remark].compactMap { $0 }.joined(separator: " ")
            }
            paste.remarks[item.server.name] = remark
        }
        return paste
    }

    // MARK: Reading

    /// - Parameters:
    ///   - existingNames: The names of the servers there are. A derived name avoids
    ///     them. A name the text itself gives is kept as it is, taken or not.
    ///   - existingServers: The servers there are. A server that comes without a name, and
    ///     that one of these already is (the same program, arguments and variables), is
    ///     given that one's name instead of a new one: pasting a command line twice names
    ///     the same server twice, not a second server under a numbered name.
    static func parse(
        _ text: String,
        existingNames: Set<String> = [],
        existingServers: [MCPServerConfiguration] = []
    ) -> ServerPaste {
        let naming = Naming(names: existingNames.union(existingServers.map(\.name)), servers: existingServers)
        let body = withoutFence(text)
        guard !body.isEmpty else { return ServerPaste(problem: .empty) }
        if body.hasPrefix("{") || body.hasPrefix("[") {
            return json(body, existingNames: naming)
        }
        // Entries copied from inside a map, without the braces around them.
        if body.hasPrefix("\"") {
            let wrapped = "{" + (body.hasSuffix(",") ? String(body.dropLast()) : body) + "}"
            if JSONValue(jsonString: wrapped)?.objectValue != nil {
                return json(wrapped, existingNames: naming)
            }
        }
        return commandLine(body, existingNames: naming)
    }

    /// What a name is made against: the names that are taken, and the servers there are.
    struct Naming {
        var names: Set<String>
        var servers: [MCPServerConfiguration]
    }

    /// The text without the Markdown code fence around it, if there is one, and without
    /// space or backquotes at its ends.
    static func withoutFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if let first = lines.first, lines.count > 1, isFence(first, opening: true) {
            lines.removeFirst()
            if let last = lines.last, isFence(last, opening: false) { lines.removeLast() }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: ends)
    }

    private static let ends = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`"))

    /// A line that opens a fence (the marks, then perhaps a language) or closes one (the
    /// marks alone).
    private static func isFence(_ line: Substring, opening: Bool) -> Bool {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard let marks = ["```", "~~~"].first(where: { line.hasPrefix($0) }) else { return false }
        return opening ? !line.dropFirst(marks.count).contains(" ") : line == marks
    }

    // MARK: JSON

    private static func json(_ text: String, existingNames: Naming) -> ServerPaste {
        let parsed = ServerImport.parse(text)
        switch parsed.failure {
        case .notJSON: return ServerPaste(problem: .invalidJSON)
        case .noServers: return ServerPaste(problem: .noServers)
        case .wrongShape: return unnamedServer(text, existingNames: existingNames)
        case nil:
            return ServerPaste(
                servers: parsed.entries.map { server(from: $0) },
                skipped: parsed.skipped.map { Skipped(name: $0.name, reason: $0.reason) }
            )
        }
    }

    /// One server's own settings, which have no name.
    private static func unnamedServer(_ text: String, existingNames: Naming) -> ServerPaste {
        do {
            guard let entry = try ServerImport.parseUnnamed(text) else { return ServerPaste(problem: .notUnderstood) }
            return ServerPaste(servers: [named(server(from: entry), existingNames: existingNames)])
        } catch {
            switch error {
            case .notSupported: return ServerPaste(problem: .notSupported)
            case .invalid(let reason): return ServerPaste(problem: .invalid(reason))
            }
        }
    }

    private static func server(from entry: ServerImport.Entry) -> Server {
        Server(
            name: entry.name,
            command: entry.command,
            arguments: entry.arguments,
            environment: entry.environment,
            isDisabled: entry.isDisabled,
            disabledTools: entry.disabledTools
        )
    }

    // MARK: A command line

    private static func commandLine(_ text: String, existingNames: Naming) -> ServerPaste {
        let lines = commandLines(in: text)
        guard lines.count == 1 else { return ServerPaste(problem: .moreThanOneLine) }
        guard let split = try? ServerCommandLine.split(lines[0]) else {
            // An apostrophe in a sentence opens a quote too.
            let rough = ArraySlice(lines[0].split(whereSeparator: \.isWhitespace).map(String.init))
            return ServerPaste(problem: isProse(rough) ? .notUnderstood : .unterminatedQuote)
        }
        var words = ArraySlice(split)
        // A web address on its own. One among a program's arguments is the program's business.
        if words.count == 1, words[0].contains("://") { return ServerPaste(problem: .notSupported) }
        // The prompt mark of a copied terminal line, then `env`, then the assignments.
        if words.first == "$" { words.removeFirst() }
        if words.first == "env" { words.removeFirst() }
        var environment: [String: String] = [:]
        while let word = words.first, let (name, value) = assignment(word) {
            environment[name] = value
            words.removeFirst()
        }
        guard let program = words.first, !program.isEmpty, !program.hasPrefix("-"), !isProse(words) else {
            return ServerPaste(problem: .notUnderstood)
        }
        let server = Server(name: "", command: program, arguments: Array(words.dropFirst()), environment: environment)
        return ServerPaste(servers: [named(server, existingNames: existingNames)])
    }

    /// The command lines in the text: its lines that are not blank, with a line that ends
    /// in a backslash joined to the one after it, as a shell joins them.
    static func commandLines(in text: String) -> [String] {
        var lines: [String] = []
        var isContinued = false
        for line in text.split(whereSeparator: \.isNewline) {
            var line = String(line)
            while let last = line.last, last.isWhitespace { line.removeLast() }
            guard !line.isEmpty else { continue }
            let continues = line.hasSuffix("\\")
            if continues { line.removeLast() }
            if isContinued {
                lines[lines.count - 1] += line
            } else {
                lines.append(line)
            }
            isContinued = continues
        }
        return lines
    }

    /// `NAME=value` as a shell reads it in front of a command: a name of ASCII letters,
    /// digits and underscores that does not begin with a digit. The value may be empty.
    private static func assignment(_ word: String) -> (name: String, value: String)? {
        guard let equals = word.firstIndex(of: "="), let first = word.first, first != "=" else { return nil }
        let name = word[..<equals]
        let isName = !first.isNumber && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        return isName ? (String(name), String(word[word.index(after: equals)...])) : nil
    }

    /// Sentence punctuation or a sentence opener distinguishes ordinary prose from a
    /// bare program with alphabetic subcommands, such as `docker mcp gateway run`.
    /// Ambiguous command lines are shown in the preview before they can be added.
    private static func isProse(_ words: ArraySlice<String>) -> Bool {
        var isPunctuated = false
        for word in words {
            let letters = word.trimmingCharacters(in: sentencePunctuation)
            guard !letters.isEmpty, letters.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" }) else { return false }
            if letters != word { isPunctuated = true }
        }
        return isPunctuated || (words.count > 2 && sentenceOpeners.contains(words[words.startIndex].lowercased()))
    }

    private static let sentencePunctuation = CharacterSet(charactersIn: ".,;:!?()")
    private static let sentenceOpeners: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "i", "we", "you", "it", "they", "please",
        "what", "which", "who", "where", "when", "why", "how", "can", "could", "would", "should", "is", "are",
    ]

    // MARK: Names

    /// Programs that run another program or a package, with the words that may stand
    /// between them and what they run.
    private static let runners: [String: Set<String>] = [
        "npx": ["-y", "--yes"],
        "bunx": ["-y", "--yes"],
        "uvx": [],
        "pnpm": ["dlx"],
        "node": [],
        "python": ["-m"],
        "python3": ["-m"],
    ]

    private static let scriptExtensions: Set<String> = ["js", "mjs", "cjs", "ts", "py", "sh", "rb"]
    private static let namePrefixes = ["mcp-server-", "mcp_server_", "server-", "server_", "mcp-", "mcp_"]
    private static let nameSuffixes = ["-mcp-server", "_mcp_server", "-server", "_server", "-mcp", "_mcp"]

    private static func named(_ server: Server, existingNames naming: Naming) -> Server {
        var server = server
        server.isNameDerived = true
        // The same server is there already, under whatever name: this is that one.
        let same = naming.servers.first {
            $0.command == server.command && $0.arguments == server.arguments && $0.environment == server.environment
        }
        if let same {
            server.name = same.name
            return server
        }
        let plain = derivedName(command: server.command, arguments: server.arguments, existingNames: [])
        server.name = derivedName(command: server.command, arguments: server.arguments, existingNames: naming.names)
        if server.name != plain { server.nameTakenBy = plain }
        return server
    }

    /// A name for a server that came without one, from the package or the program it runs:
    /// `npx -y @modelcontextprotocol/server-filesystem /tmp` gives "filesystem",
    /// `uvx mcp-server-git` gives "git", `/usr/local/bin/notes-server` gives "notes".
    ///
    /// After a runner (`npx`, `uvx`, `bunx`, `pnpm dlx`, `node`, `python -m`) the name is
    /// taken from what it runs. When that is not the next word (the runner has other flags)
    /// the name is the runner's own. A name that is taken gets " 2", " 3" and so on. The
    /// name is never empty.
    static func derivedName(command: String, arguments: [String], existingNames: Set<String>) -> String {
        let program = lastPathComponent(command)
        var subject = program
        if let between = runners[program], let run = arguments.first(where: { !between.contains($0) }),
            !run.hasPrefix("-")
        {
            subject = run
        }
        let candidates = [shortName(subject), program.trimmingCharacters(in: .whitespacesAndNewlines)]
        let base = candidates.first { !$0.isEmpty } ?? "server"
        guard existingNames.contains(base) else { return base }
        var number = 2
        while existingNames.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }

    /// A package, a script or a program as a short name: without its scope, its version,
    /// its folders and its script extension; without a leading `mcp-server-`, `server-` or
    /// `mcp-`; and without a trailing `-mcp-server`, `-server` or `-mcp`. A package called
    /// only that (`@scope/mcp`) is named for its scope.
    private static func shortName(_ subject: String) -> String {
        var name = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        var scope = ""
        if name.hasPrefix("@"), let slash = name.firstIndex(of: "/") {
            scope = String(name[..<slash].dropFirst())
            name = String(name[name.index(after: slash)...])
        }
        name = lastPathComponent(name)
        if let version = name.firstIndex(of: "@") { name = String(name[..<version]) }
        if let dot = name.lastIndex(of: "."), scriptExtensions.contains(String(name[dot...].dropFirst())) {
            name = String(name[..<dot])
        }
        if let prefix = namePrefixes.first(where: { name.hasPrefix($0) }) { name.removeFirst(prefix.count) }
        if let suffix = nameSuffixes.first(where: { name.hasSuffix($0) }) { name.removeLast(suffix.count) }
        return ["mcp", "server", ""].contains(name) && !scope.isEmpty ? scope : name
    }

    private static func lastPathComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}
