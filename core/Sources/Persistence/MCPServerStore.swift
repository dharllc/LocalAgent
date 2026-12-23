import AppCore
import Foundation

/// Why a change to the servers could not be made.
public enum MCPServerStoreError: Error, Hashable, Sendable {
    /// Another server already has this name. Names tell servers apart.
    case nameTaken(String)
    /// There is no server of this name.
    case serverNotFound(String)
    /// The entry is a server the app does not start, and is left as it is in the file.
    case notSupported(String)
    /// The file cannot be read as it is, so the app does not write it.
    case fileUnreadable(MCPServerFileProblem)
    /// The file could not be written.
    case writeFailed
    /// The server is not one that can be started as written. The reason is the app's.
    case invalid(String)
    /// "Always allow" was not saved: the tool's server is not defined now, or is not the
    /// program it was when the user was asked.
    case grantRefused

    /// A sentence for the user. It quotes nothing but a server's name.
    public var message: String {
        switch self {
        case .nameTaken(let name): "There is already a server named \"\(name)\"."
        case .serverNotFound(let name): "There is no server named \"\(name)\"."
        case .notSupported(let name):
            "\"\(name)\" is not a local server, so LocalAgent leaves its entry as it is."
        case .fileUnreadable(let problem):
            "mcp.json cannot be read, so it was not changed. \(problem.description)"
        case .writeFailed: "mcp.json could not be written."
        case .invalid(let reason): reason
        case .grantRefused:
            "The server is not set up as it was when this was asked, so Always Allow was not saved. Its tool asks again."
        }
    }
}

/// A server to be added from a paste or from the form, with what the user was shown about
/// its name before they said yes.
public struct MCPServerAddition: Hashable, Sendable {
    /// What became of an addition.
    public enum Outcome: Hashable, Sendable {
        /// There was no server of that name. It was added after the others.
        case added
        /// It took the place of the server the user was shown it would replace.
        case replaced
        /// The same server was there already, under that name. Nothing was written, so
        /// adding the same thing twice adds it once.
        case alreadyThere
        /// Another server has that name, and it is not one the user was shown this would
        /// replace. Nothing was written: a server is never overwritten unseen.
        case nameTaken
    }

    public var server: MCPServerConfiguration
    /// The entry of the same name that the user was shown this one would replace: a
    /// server set up differently, or an entry that is not valid. `nil` when they were
    /// shown that the name was free.
    public var replacing: MCPServerEntry?

    public init(_ server: MCPServerConfiguration, replacing: MCPServerEntry? = nil) {
        self.server = server
        self.replacing = replacing
    }

    /// What adding this comes to when `existing` is the entry there now under its name.
    func outcome(over existing: MCPServerEntry?) -> Outcome {
        guard let existing else { return .added }
        if existing == MCPServerEntry(server) { return .alreadyThere }
        if let replacing, existing == replacing { return .replaced }
        return .nameTaken
    }
}

/// The MCP servers the user added, as configured. See docs/spec/mcp.md, "Storage".
///
/// The app's store is one file, `mcp.json` (``ServerFileStore``), which a person or a
/// coding agent can edit as well as the app. A server is told apart by its name; its
/// identifier is made from the name (`MCPServerIdentity`).
///
/// A configuration can hold secrets: an environment variable's value may be an API key.
/// It is stored with the rest, unencrypted, and removed by "Delete everything"
/// (docs/decisions.md, 0009).
///
/// These are settings, not conversations: nothing here refers to a chat, and a chat never
/// writes here. An anonymous chat reads the servers like any other chat.
public protocol MCPServerStore: Sendable {
    /// The file the servers are kept in. `nil` for a store that has none.
    var fileURL: URL? { get }

    /// Every entry, usable or not, in the file's order, and what is wrong with the file if
    /// it cannot be read. With a problem, the entries are those of the last good read.
    func list() async -> MCPServerList

    /// Adds a server after the others, or, when there is one of the same name, puts this
    /// one in its place. The entry keeps its position and whatever else it holds.
    func saveServer(_ server: MCPServerConfiguration) async throws

    /// Adds servers, all of them in one write of the file or none of them.
    ///
    /// Each is judged against the file as it is at that moment, not as it was when the
    /// user looked: a server whose name is free is added; one that is there already, the
    /// same, is left alone; one whose name has the very server the user was shown it would
    /// replace takes its place; and one whose name has anything else is not written. The
    /// outcomes are in the order of `additions`.
    ///
    /// So doing the same addition twice changes nothing the second time, and an addition
    /// never writes over a server the user did not see.
    @discardableResult
    func addServers(_ additions: [MCPServerAddition]) async throws -> [MCPServerAddition.Outcome]

    /// Puts `server` in the place of the entry called `name`. With another name in
    /// `server` the entry is renamed, which makes it another server: the old one's tools'
    /// permissions are removed.
    func replaceServer(named name: String, with server: MCPServerConfiguration) async throws

    /// Removes a server, and with it every "always allow" given to its tools. Removing a
    /// server that is not there is not an error.
    func removeServer(_ id: UUID) async throws

    /// Removes every server and the file itself. Part of "Delete everything".
    func removeAll() async throws

    /// Reads the file again now. The app calls this when the file's folder changed.
    func reload() async

    /// Signals when the servers have changed, by the app or from outside. It carries no
    /// data; read again to see what changed. It does not emit an initial value. Each
    /// subscription buffers at most one pending signal.
    func serverChanges() -> AsyncStream<Void>
}

extension MCPServerStore {
    /// The servers the app can start, in the file's order.
    public func servers() async -> [MCPServerConfiguration] {
        await list().servers
    }
}

/// "Always allow" for the tools of MCP servers, as Settings lists and changes it. See
/// docs/spec/mcp.md, "Permissions".
///
/// `ServerToolPermissionStore` (in AppCore) answers for one tool, which is all a tool
/// session needs. This adds the view across tools. Both are the same saved settings.
///
/// Like the store, this holds persisted chats' settings only. An anonymous chat's "always
/// allow" is never saved, so it is never listed here.
public protocol ServerToolPermissionCatalog: ServerToolPermissionStore {
    /// The tools set to "always allow". Includes tools their server no longer offers.
    func toolsWithAlwaysAllow() async throws -> Set<MCPToolDescriptor.ID>

    /// Removes every "always allow" given to one server's tools.
    func removePermissions(ofServer serverID: UUID) async throws

    /// Signals when a tool's setting has changed: granted, revoked, or removed with its
    /// server or by "Delete everything". It carries no data and emits no initial value.
    func toolPermissionChanges() -> AsyncStream<Void>
}

/// Servers and their tools' permissions held in memory only: what tests and previews use
/// in place of the file and the database. It behaves like them where they overlap, with
/// one difference: its permissions are plain rows, as the database's table is, and are not
/// checked against its servers. The rule that a grant is saved only for a server that is
/// defined is ``ServerFileStore``'s.
public actor InMemoryMCPServerStore: MCPServerStore, ServerToolPermissionCatalog {
    public nonisolated let fileURL: URL? = nil
    private var entries: [MCPServerEntry]
    private var allowed: Set<MCPToolDescriptor.ID> = []
    private let serverSignal = ChangeBroadcaster()
    private let permissionSignal = ChangeBroadcaster()

    public init(servers: [MCPServerConfiguration] = []) {
        entries = servers.map { MCPServerEntry($0) }
    }

    public func list() -> MCPServerList {
        MCPServerList(entries: entries)
    }

    public func saveServer(_ server: MCPServerConfiguration) throws {
        if let problem = server.problem { throw MCPServerStoreError.invalid(problem) }
        let entry = MCPServerEntry(server)
        if let index = entries.firstIndex(where: { $0.name == server.name }) {
            guard entries[index] != entry else { return }
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        serverSignal.notify()
    }

    public func addServers(_ additions: [MCPServerAddition]) throws -> [MCPServerAddition.Outcome] {
        if let problem = additions.lazy.compactMap(\.server.problem).first {
            throw MCPServerStoreError.invalid(problem)
        }
        var edited = entries
        var outcomes: [MCPServerAddition.Outcome] = []
        for addition in additions {
            let index = edited.firstIndex { $0.name == addition.server.name }
            let outcome = addition.outcome(over: index.map { edited[$0] })
            outcomes.append(outcome)
            switch (outcome, index) {
            case (.replaced, let index?): edited[index] = MCPServerEntry(addition.server)
            case (.added, _): edited.append(MCPServerEntry(addition.server))
            default: break
            }
        }
        guard edited != entries else { return outcomes }
        entries = edited
        serverSignal.notify()
        return outcomes
    }

    public func replaceServer(named name: String, with server: MCPServerConfiguration) throws {
        if let problem = server.problem { throw MCPServerStoreError.invalid(problem) }
        guard let index = entries.firstIndex(where: { $0.name == name }) else {
            throw MCPServerStoreError.serverNotFound(name)
        }
        if server.name != name {
            guard !entries.contains(where: { $0.name == server.name }) else {
                throw MCPServerStoreError.nameTaken(server.name)
            }
            removePermissions(ofServer: entries[index].id)
        }
        let entry = MCPServerEntry(server)
        guard entries[index] != entry else { return }
        entries[index] = entry
        serverSignal.notify()
    }

    public func removeServer(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries.remove(at: index)
        serverSignal.notify()
        removePermissions(ofServer: id)
    }

    public func removeAll() {
        guard !entries.isEmpty else { return }
        entries = []
        serverSignal.notify()
    }

    public func reload() {}

    public nonisolated func serverChanges() -> AsyncStream<Void> {
        serverSignal.stream()
    }

    public func permissionMode(forTool tool: MCPToolDescriptor.ID) -> PermissionMode {
        allowed.contains(tool) ? .alwaysAllow : .ask
    }

    public func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) {
        let changed =
            switch mode {
            case .alwaysAllow: allowed.insert(tool).inserted
            case .ask: allowed.remove(tool) != nil
            }
        if changed { permissionSignal.notify() }
    }

    public func toolsWithAlwaysAllow() -> Set<MCPToolDescriptor.ID> {
        allowed
    }

    public func removePermissions(ofServer serverID: UUID) {
        let remaining = allowed.filter { $0.serverID != serverID }
        guard remaining != allowed else { return }
        allowed = remaining
        permissionSignal.notify()
    }

    public nonisolated func toolPermissionChanges() -> AsyncStream<Void> {
        permissionSignal.stream()
    }
}
