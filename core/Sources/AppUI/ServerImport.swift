import AppCore
import Foundation

/// Servers read from pasted JSON in the form other apps keep them in:
/// `{"mcpServers": {"<name>": {"command": "…", "args": […], "env": {…}}}}`, or the inner
/// map by itself. See docs/spec/mcp.md, "Settings".
///
/// Reading is all this does: nothing is saved here, and nothing is started.
///
/// - An entry's `command` is taken as one program, as it is in that form. It is not split.
/// - Only local programs are taken (docs/decisions.md, 0009). An entry
///   with a `url`, with a `type` or `transport` other than `stdio`, or with no `command`,
///   is reported as not supported and left out.
/// - In `args` and `env`, a number or `true`/`false` is taken as its text. Anything else
///   that is not text makes the entry invalid, and it is left out.
/// - The two keys the app's own `mcp.json` adds are read when an entry has them:
///   `"disabled"` (true or false) and `"disabledTools"` (a list of tool names). Written any
///   other way they make the entry invalid.
/// - The entries are kept in the order the text has them.
struct ServerImport: Hashable {
    /// A server to add.
    struct Entry: Hashable {
        var name: String
        var command: String
        var arguments: [String] = []
        var environment: [String: String] = [:]
        /// `"disabled"`, when the entry has it: a server that is kept and not started.
        var isDisabled: Bool?
        /// `"disabledTools"`, when the entry has it: tools never offered to a model.
        var disabledTools: [String]?
    }

    /// Why an entry was left out.
    enum Reason: Error, Hashable {
        /// It is not a program to start: it is reached at a web address, or has no command.
        case notSupported
        /// It is not written as a server is. The text finishes "… was skipped: ".
        case invalid(String)
    }

    struct Skipped: Hashable {
        var name: String
        var reason: Reason
    }

    /// Why nothing at all could be read.
    enum Failure: Hashable {
        case notJSON
        case wrongShape
        case noServers

        var message: String {
            switch self {
            case .notJSON: "The text is not valid JSON. Nothing was imported."
            case .wrongShape:
                "The JSON does not list servers in the form {\"mcpServers\": {\"name\": {\"command\": \"…\"}}}. "
                    + "Nothing was imported."
            case .noServers: "The JSON lists no servers. Nothing was imported."
            }
        }
    }

    /// What is said once when entries were left out as not supported: decision 0009.
    static let notSupportedExplanation =
        "LocalAgent starts servers as local programs and does not connect to web addresses."
    static let serversKey = "mcpServers"

    var entries: [Entry] = []
    var skipped: [Skipped] = []
    var failure: Failure?

    // MARK: Reading

    static func parse(_ text: String) -> ServerImport {
        guard let json = JSONValue(jsonString: text) else { return ServerImport(failure: .notJSON) }
        guard let top = json.objectValue else { return ServerImport(failure: .wrongShape) }
        let wrapped = top[serversKey]
        guard let map = wrapped == nil ? top : wrapped?.objectValue else { return ServerImport(failure: .wrongShape) }
        guard !map.isEmpty else { return ServerImport(failure: .noServers) }
        // A map none of whose values is an object is something else: a single server's own
        // settings without a name, for one. So is a map with a server's own keys in it.
        let isOneServer = wrapped == nil && isUnnamedServer(map)
        guard map.values.contains(where: { $0.objectValue != nil }), !isOneServer else {
            return ServerImport(failure: .wrongShape)
        }
        var result = ServerImport()
        for name in names(of: map, in: text, isWrapped: wrapped != nil) {
            do {
                result.entries.append(try entry(named: name, from: map[name]))
            } catch {
                result.skipped.append(Skipped(name: name, reason: error))
            }
        }
        return result
    }

    /// Whether a JSON object is one server's own settings and not a map of servers: it has
    /// a `command` or a `url` that is text. A map may still name a server "command".
    private static func isUnnamedServer(_ fields: [String: JSONValue]) -> Bool {
        fields["command"]?.stringValue != nil || fields["url"]?.stringValue != nil
    }

    /// One server's own settings with no name around them, as a README often shows them:
    /// `{"command": "…", "args": […], "env": {…}}`. The entry's name is empty, for the
    /// caller to fill in. `nil` when the text is not that. An entry that is, and is not
    /// supported or not valid, throws the reason as it would in a map.
    static func parseUnnamed(_ text: String) throws(Reason) -> Entry? {
        guard let fields = JSONValue(jsonString: text)?.objectValue, isUnnamedServer(fields) else { return nil }
        return try settings(fields)
    }

    private static func entry(named name: String, from value: JSONValue?) throws(Reason) -> Entry {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw .invalid("it has no name") }
        guard let fields = value?.objectValue else { throw .invalid("it is not a server's settings") }
        var entry = try settings(fields)
        entry.name = name
        return entry
    }

    /// A server's settings, without its name.
    private static func settings(_ fields: [String: JSONValue]) throws(Reason) -> Entry {
        guard (fields["url"] ?? .null) == .null else { throw .notSupported }
        for key in ["type", "transport"] {
            let kind = fields[key] ?? .null
            guard kind == .null || kind == .string("stdio") else { throw .notSupported }
        }
        guard let command = fields["command"], command != .null else { throw .notSupported }
        guard let program = command.stringValue else { throw .invalid("its command is not text") }
        guard !program.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .invalid("its command is empty")
        }
        var entry = Entry(name: "", command: program)
        if let arguments = fields["args"], arguments != .null {
            guard let list = arguments.arrayValue else { throw .invalid("its arguments are not a list") }
            for (index, argument) in list.enumerated() {
                guard let text = plainText(of: argument) else {
                    throw .invalid("argument \(index + 1) is not text, a number, true or false")
                }
                entry.arguments.append(text)
            }
        }
        if let environment = fields["env"], environment != .null {
            guard let variables = environment.objectValue else {
                throw .invalid("its environment is not a set of names and values")
            }
            for (key, value) in variables.sorted(by: { $0.key < $1.key }) {
                guard let text = plainText(of: value) else {
                    throw .invalid("the environment variable \(key) is not text, a number, true or false")
                }
                entry.environment[key] = text
            }
        }
        if let disabled = fields["disabled"], disabled != .null {
            guard let flag = disabled.boolValue else { throw .invalid("its \"disabled\" is not true or false") }
            entry.isDisabled = flag
        }
        if let tools = fields["disabledTools"], tools != .null {
            let names = tools.arrayValue?.compactMap(\.stringValue)
            guard let names, names.count == tools.arrayValue?.count else {
                throw .invalid("its \"disabledTools\" is not a list of tool names")
            }
            entry.disabledTools = names
        }
        return entry
    }

    /// Text as it is, and a number or a truth value as its text. `nil` for anything else.
    private static func plainText(of value: JSONValue) -> String? {
        switch value {
        case .string(let text): text
        case .int(let number): String(number)
        case .double(let number): String(number)
        case .bool(let flag): String(flag)
        case .null, .array, .object: nil
        }
    }

    // MARK: Order

    /// The names in the servers map, in the order the text has them.
    ///
    /// A parsed JSON object has no order, so the order is read from the text: its strings
    /// and brackets are walked, and the keys of the one object that is the map are noted.
    /// The text has already been parsed, so it is valid JSON; the walk would still end, and
    /// not fail, on text that is not. A name it did not find would come after the others,
    /// sorted.
    static func names(of map: [String: JSONValue], in text: String, isWrapped: Bool) -> [String] {
        struct Level {
            var isObject: Bool
            /// The next string is a key of this object.
            var awaitsKey: Bool
            var key: String?
        }
        var found: [String] = []
        var levels: [Level] = []
        let bytes = Array(text.utf8)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "{"):
                levels.append(Level(isObject: true, awaitsKey: true))
            case UInt8(ascii: "["):
                levels.append(Level(isObject: false, awaitsKey: false))
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                _ = levels.popLast()
            case UInt8(ascii: ","):
                if let last = levels.indices.last { levels[last].awaitsKey = levels[last].isObject }
            case UInt8(ascii: "\""):
                let start = index - 1
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                index = min(index + 1, bytes.count)
                if let last = levels.indices.last, levels[last].awaitsKey {
                    let key = JSONValue(jsonString: String(decoding: bytes[start..<index], as: UTF8.self))?.stringValue
                    levels[last].key = key
                    levels[last].awaitsKey = false
                    let isInMap = isWrapped ? levels.count == 2 && levels[0].key == serversKey : levels.count == 1
                    if isInMap, let key, map[key] != nil, !found.contains(key) { found.append(key) }
                }
            default:
                break
            }
        }
        return found + map.keys.filter { !found.contains($0) }.sorted()
    }

    // MARK: Reporting

    /// What the import came to, for the user.
    struct Report: Hashable {
        /// One sentence: what was imported, or why nothing was.
        var summary: String
        /// What else there is to say, one sentence or two each: entries that are not
        /// supported, entries that are invalid, names that were already in use.
        var notes: [String] = []
    }

    /// - Parameter existingNames: The names of the servers there were before the import.
    func report(existingNames: Set<String>) -> Report {
        if let failure { return Report(summary: failure.message) }
        var report = Report(summary: "No server was imported.")
        if !entries.isEmpty {
            let names = entries.map(\.name).joined(separator: ", ")
            report.summary = "Imported \(entries.count) \(entries.count == 1 ? "server" : "servers"): \(names)."
        }
        let unsupported = skipped.filter { $0.reason == .notSupported }.map(\.name)
        if !unsupported.isEmpty {
            report.notes.append(
                "Not supported, and skipped: \(unsupported.joined(separator: ", ")). \(Self.notSupportedExplanation)"
            )
        }
        for entry in skipped {
            if case .invalid(let reason) = entry.reason {
                report.notes.append("\"\(entry.name)\" was skipped: \(reason).")
            }
        }
        for entry in entries where existingNames.contains(entry.name) {
            report.notes.append(
                "There was already a server named \"\(entry.name)\". The imported one was added beside it."
            )
        }
        return report
    }
}
