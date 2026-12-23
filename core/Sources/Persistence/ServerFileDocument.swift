import AppCore
import Foundation

/// The contents of the servers file (`mcp.json`): what the app reads from it, and the
/// changes the app makes to it. See docs/spec/mcp.md, "Storage".
///
/// The file is the form other apps keep their MCP servers in:
///
///     {"mcpServers": {"<name>": {"command": "…", "args": […], "env": {…}}}}
///
/// with two keys of the app's own in an entry: `"disabled": true` for a server that is
/// switched off, and `"disabledTools": […]` for the tools switched off for good.
///
/// The whole document is kept as it was read, in its order, so that writing it back
/// changes only what was changed: keys the app does not know, at the top and in an entry,
/// and entries it cannot use, stay where they are.
struct ServerFileDocument: Hashable, Sendable {
    static let serversKey = "mcpServers"
    /// The keys the app reads in an entry, in the order it writes a new entry.
    static let entryKeys = ["command", "args", "env", "disabled", "disabledTools"]
    private static let transportKeys = ["type", "transport"]
    static let wrongShape =
        "The file must hold a JSON object like {\"mcpServers\": {\"name\": {\"command\": \"…\"}}}."
    static let serversNotAnObject = "\"mcpServers\" must be an object with one entry for each server, by name."

    /// The members of the file's top-level object, in the file's order.
    private(set) var members: [OrderedJSON.Member] = []

    /// What a file that does not exist comes to: no servers, and nothing else.
    init() {}

    /// Reads the file's text.
    init(text: String) throws(MCPServerFileProblem) {
        let json: OrderedJSON
        do throws(OrderedJSON.Failure) {
            json = try OrderedJSON.parse(text)
        } catch {
            throw MCPServerFileProblem(message: error.message, line: error.line, column: error.column)
        }
        guard let members = json.members else { throw MCPServerFileProblem(message: Self.wrongShape) }
        guard json[Self.serversKey].map({ $0.members != nil }) ?? true else {
            throw MCPServerFileProblem(message: Self.serversNotAnObject)
        }
        self.members = members
    }

    /// The file's text: indented, members in the document's order.
    var text: String {
        OrderedJSON.object(members).serialized()
    }

    // MARK: Entries

    /// The members of `mcpServers`, in the file's order.
    private var servers: [OrderedJSON.Member] {
        get { OrderedJSON.object(members)[Self.serversKey]?.members ?? [] }
        set {
            var top = OrderedJSON.object(members)
            // A file without the key gets it at the end.
            top.set(Self.serversKey, to: .object(newValue), after: members.map(\.name))
            if case .object(let updated) = top { members = updated }
        }
    }

    /// Every entry, usable or not, in the file's order.
    var entries: [MCPServerEntry] {
        servers.map { Self.entry(named: $0.name, $0.value) }
    }

    private enum Unusable: Error {
        case notSupported
        case invalid(String)
    }

    static func entry(named name: String, _ value: OrderedJSON) -> MCPServerEntry {
        do throws(Unusable) {
            let server = try configuration(named: name, value)
            // The check every route into the file shares (`MCPServerConfiguration.problem`).
            if let problem = server.problem { return MCPServerEntry(name: name, invalid: problem) }
            return MCPServerEntry(server)
        } catch {
            switch error {
            case .notSupported: return MCPServerEntry(name: name)
            case .invalid(let reason): return MCPServerEntry(name: name, invalid: reason)
            }
        }
    }

    /// Reads one entry. A key with the value `null` counts as a key that is not there.
    private static func configuration(
        named name: String,
        _ value: OrderedJSON
    ) throws(Unusable) -> MCPServerConfiguration {
        // A server reached at a web address (docs/decisions.md, 0009).
        guard value["url"] == nil else { throw .notSupported }
        var malformedTransport: String?
        for key in transportKeys {
            switch value[key] {
            case nil, .string("stdio"): continue
            case .string: throw .notSupported
            default: malformedTransport = malformedTransport ?? key
            }
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .invalid("The entry has no name.")
        }
        guard value.members != nil else { throw .invalid("The entry is not a JSON object.") }
        if let key = malformedTransport { throw .invalid("\"\(key)\" must be text.") }
        guard let command = value["command"] else { throw .invalid("The entry has no \"command\".") }
        guard case .string(let program) = command else { throw .invalid("\"command\" must be text.") }
        guard !program.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .invalid("\"command\" is empty.")
        }
        var server = MCPServerConfiguration(name: name, command: program)
        if let arguments = value["args"] {
            guard case .array(let items) = arguments, let texts = plainTexts(items) else {
                throw .invalid("\"args\" must be a list of text values.")
            }
            server.arguments = texts
        }
        if let environment = value["env"] {
            guard let variables = environment.members, let texts = plainTexts(variables.map(\.value)) else {
                throw .invalid("\"env\" must be an object of names and text values.")
            }
            // The reader refuses a name written twice, so each is there once.
            for (variable, text) in zip(variables, texts) { server.environment[variable.name] = text }
        }
        if let disabled = value["disabled"] {
            guard case .bool(let isDisabled) = disabled else { throw .invalid("\"disabled\" must be true or false.") }
            server.isEnabled = !isDisabled
        }
        if let tools = value["disabledTools"] {
            guard case .array(let items) = tools, let names = plainTexts(items, onlyStrings: true) else {
                throw .invalid("\"disabledTools\" must be a list of tool names.")
            }
            server.disabledTools = Set(names)
        }
        return server
    }

    /// Text as it is and, unless only strings will do, a number or `true`/`false` as it is
    /// written. `nil` when a value is anything else.
    private static func plainTexts(_ values: [OrderedJSON], onlyStrings: Bool = false) -> [String]? {
        var texts: [String] = []
        for value in values {
            switch value {
            case .string(let text): texts.append(text)
            case .number(let digits) where !onlyStrings: texts.append(digits)
            case .bool(let flag) where !onlyStrings: texts.append(String(flag))
            default: return nil
            }
        }
        return texts
    }

    // MARK: Changes

    private func index(of name: String, in servers: [OrderedJSON.Member]) -> Int? {
        servers.firstIndex { $0.name == name }
    }

    /// Adds a server after the others.
    mutating func add(_ server: MCPServerConfiguration) throws(MCPServerStoreError) {
        var servers = servers
        guard index(of: server.name, in: servers) == nil else { throw .nameTaken(server.name) }
        servers.append(OrderedJSON.Member(name: server.name, value: Self.written(server, over: .object([]))))
        self.servers = servers
    }

    /// Puts `server` in the place of the entry called `name`, which keeps its position and
    /// every key the app does not write. With another name in `server`, the entry is renamed.
    ///
    /// An entry that was invalid becomes this server. One that is not a local server is
    /// left alone: its other keys would still say it is reached at a web address.
    mutating func replace(_ name: String, with server: MCPServerConfiguration) throws(MCPServerStoreError) {
        var servers = servers
        guard let index = index(of: name, in: servers) else { throw .serverNotFound(name) }
        let entry = Self.entry(named: name, servers[index].value)
        if case .notSupported = entry.status { throw .notSupported(name) }
        let isRenamed = server.name != name
        guard !isRenamed || self.index(of: server.name, in: servers) == nil else { throw .nameTaken(server.name) }
        var value = servers[index].value.members == nil ? OrderedJSON.object([]) : servers[index].value
        // A malformed transport field makes an entry invalid even after its command is repaired.
        for key in Self.transportKeys where value[key] != nil && value[key] != .string("stdio") {
            value.set(key, to: nil)
        }
        servers[index].value = Self.written(server, over: value, read: entry.configuration)
        if isRenamed { servers[index].name = server.name }
        self.servers = servers
    }

    /// Removes the entry whose name gives this identifier. Returns whether there was one.
    mutating func remove(_ id: UUID) -> Bool {
        var servers = servers
        guard let index = servers.firstIndex(where: { MCPServerIdentity.id(forName: $0.name) == id }) else {
            return false
        }
        servers.remove(at: index)
        self.servers = servers
        return true
    }

    /// An entry's JSON with `server` written over it.
    ///
    /// Only what differs from `read`, the server the entry was read as, is written, so a
    /// value that was not changed stays exactly as the file had it. A value that is empty,
    /// and `disabled` for a server that is on, is written by leaving the key out.
    private static func written(
        _ server: MCPServerConfiguration,
        over value: OrderedJSON,
        read: MCPServerConfiguration? = nil
    ) -> OrderedJSON {
        var value = value
        func set(_ key: String, _ new: OrderedJSON?) {
            value.set(key, to: new, after: Array(entryKeys.prefix { $0 != key }))
        }
        if read?.command != server.command {
            set("command", .string(server.command))
        }
        if read?.arguments != server.arguments {
            set("args", server.arguments.isEmpty ? nil : .array(server.arguments.map { .string($0) }))
        }
        if read?.environment != server.environment {
            let names = ordered(Array(server.environment.keys), as: value["env"]?.members?.map(\.name))
            var variables: [OrderedJSON.Member] = []
            for name in names {
                if let text = server.environment[name] { variables.append(.init(name: name, value: .string(text))) }
            }
            set("env", variables.isEmpty ? nil : .object(variables))
        }
        if read?.isEnabled != server.isEnabled {
            set("disabled", server.isEnabled ? nil : .bool(true))
        }
        if read?.disabledTools != server.disabledTools {
            var written: [String] = []
            if case .array(let items)? = value["disabledTools"], let texts = plainTexts(items, onlyStrings: true) {
                written = texts
            }
            let names = ordered(Array(server.disabledTools), as: written)
            set("disabledTools", names.isEmpty ? nil : .array(names.map { .string($0) }))
        }
        return value
    }

    /// `names` in the order the file has them, then the ones it does not have, sorted.
    private static func ordered(_ names: [String], as written: [String]?) -> [String] {
        let wanted = Set(names)
        var seen: Set<String> = []
        let kept = (written ?? []).filter { wanted.contains($0) && seen.insert($0).inserted }
        return kept + names.filter { !seen.contains($0) }.sorted()
    }
}
