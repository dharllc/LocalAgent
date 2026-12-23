import AppCore
import Darwin
import Foundation
import System

/// The MCP servers, kept in one JSON file (`mcp.json`) that a person or a coding agent can
/// edit as well as the app. See docs/spec/mcp.md, "Storage".
///
/// - **The file is the only store.** The app reads it, and every change the app makes
///   rewrites it: atomically, indented, each entry in its place, with what the app does
///   not understand kept as it was.
/// - **A file that is not there means no servers.** The first server saved creates it.
/// - **A file that cannot be read loses nothing.** The servers of the last good read stay
///   in effect, ``list()`` says what is wrong and where, and the app does not write the
///   file until it reads again.
/// - **Changes made outside the app** are picked up by ``reload()``, which the app calls
///   when the file's folder changes.
///
/// The file can hold secrets (a variable's value in `env`). It is written readable by the
/// user only, is never logged, and is removed by "Delete everything".
///
/// **It is also the app's store of "always allow" for servers' tools**, over the rows it
/// is given (the database's). That is what lets one rule hold: a grant is saved only for a
/// server the file defines at that moment, and, when it answers a prompt, only if the
/// server still starts what it started when the prompt was put. A server's identifier is
/// made from its name, so a grant left behind for a server that is gone would pass to the
/// next server given that name.
///
/// **Changes are made one at a time, each from start to finish**: adding, replacing and
/// removing a server, removing everything, and saving a grant. A change to the file and
/// the rows that go with it are therefore never interleaved with another's. A grant is
/// saved wholly before a removal, which then takes it away, or wholly after, when it is
/// refused.
public actor ServerFileStore: MCPServerStore, ServerToolPermissionCatalog {
    static let cannotOpen = "The file could not be opened."

    public nonisolated let fileURL: URL?
    private let url: URL
    private let permissions: any ServerToolPermissionCatalog
    private let signal = ChangeBroadcaster()
    /// Whether a change is being made. The next waits in ``waiting``.
    private var isChanging = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// The file as last read without a problem.
    private var document = ServerFileDocument()
    private var current = MCPServerList()
    private var hasRead = false
    /// Whatever watches the file's folder for the app, kept for as long as the store is.
    private var watcher: (any Sendable)?

    /// - Parameters:
    ///   - fileURL: Where `mcp.json` is, or will be.
    ///   - permissions: The rows of "always allow" for servers' tools: the database's. A
    ///     server that is removed or renamed takes its tools' rows with it. Left out, they
    ///     are held in memory.
    public init(fileURL: URL, permissions: (any ServerToolPermissionCatalog)? = nil) {
        self.fileURL = fileURL
        url = fileURL
        self.permissions = permissions ?? InMemoryMCPServerStore()
    }

    // MARK: One change at a time

    /// Waits for the change that is being made, and for those that asked before this one,
    /// and then holds the turn until ``finishChange()``.
    private func beginChange() async {
        guard isChanging else {
            isChanging = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the turn to the next change that is waiting, if one is.
    private func finishChange() {
        if waiting.isEmpty {
            isChanging = false
        } else {
            waiting.removeFirst().resume()
        }
    }

    /// Keeps `watcher` alive with the store. The watcher is the caller's: it watches the
    /// file's folder and calls ``reload()`` when something there changes.
    public func retain(_ watcher: any Sendable) {
        self.watcher = watcher
    }

    // MARK: Reading

    public func list() -> MCPServerList {
        if !hasRead { read() }
        return current
    }

    public func reload() {
        let before = current
        read()
        if current != before { signal.notify() }
    }

    /// Reads the file. A file that is missing, or empty, holds no servers. One that cannot
    /// be read leaves the last good read in place and notes the problem.
    private func read() {
        hasRead = true
        guard let data = FileManager.default.contents(atPath: url.path(percentEncoded: false)) else {
            // Missing is not a problem. Something else at that path, or a file the app may
            // not read, is.
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                current.problem = MCPServerFileProblem(message: Self.cannotOpen)
            } else {
                accept(ServerFileDocument())
            }
            return
        }
        let text = String(decoding: data, as: UTF8.self)
        guard !text.allSatisfy(\.isWhitespace) else { return accept(ServerFileDocument()) }
        do throws(MCPServerFileProblem) {
            accept(try ServerFileDocument(text: text))
        } catch {
            current.problem = error
        }
    }

    private func accept(_ read: ServerFileDocument) {
        document = read
        current = MCPServerList(entries: read.entries)
    }

    // MARK: Writing

    public func saveServer(_ server: MCPServerConfiguration) async throws {
        if let problem = server.problem { throw MCPServerStoreError.invalid(problem) }
        await beginChange()
        defer { finishChange() }
        try change { document throws(MCPServerStoreError) in
            if document.entries.contains(where: { $0.name == server.name }) {
                try document.replace(server.name, with: server)
            } else {
                try document.add(server)
            }
        }
    }

    public func addServers(_ additions: [MCPServerAddition]) async throws -> [MCPServerAddition.Outcome] {
        if let problem = additions.lazy.compactMap(\.server.problem).first {
            throw MCPServerStoreError.invalid(problem)
        }
        await beginChange()
        defer { finishChange() }
        var outcomes: [MCPServerAddition.Outcome] = []
        // One edit of the document, and so one write of the file: all of them, or none.
        try change { document throws(MCPServerStoreError) in
            for addition in additions {
                let name = addition.server.name
                let outcome = addition.outcome(over: document.entries.first { $0.name == name })
                outcomes.append(outcome)
                switch outcome {
                case .added: try document.add(addition.server)
                case .replaced: try document.replace(name, with: addition.server)
                case .alreadyThere, .nameTaken: break
                }
            }
        }
        return outcomes
    }

    public func replaceServer(named name: String, with server: MCPServerConfiguration) async throws {
        if let problem = server.problem { throw MCPServerStoreError.invalid(problem) }
        await beginChange()
        defer { finishChange() }
        try change { document throws(MCPServerStoreError) in try document.replace(name, with: server) }
        if server.name != name {
            // Another name is another server: the old one's tools ask again.
            try? await permissions.removePermissions(ofServer: MCPServerIdentity.id(forName: name))
        }
    }

    public func removeServer(_ id: UUID) async throws {
        await beginChange()
        defer { finishChange() }
        try change { document throws(MCPServerStoreError) in _ = document.remove(id) }
        try? await permissions.removePermissions(ofServer: id)
    }

    /// Removes the file, readable or not: it may hold secrets, and "Delete everything"
    /// means everything.
    ///
    /// It takes its turn among the changes. One that was being made is finished first,
    /// and its file removed with the rest; a grant that asks afterwards finds no server.
    public func removeAll() async throws {
        await beginChange()
        defer { finishChange() }
        let path = url.path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: path) {
            do {
                try FileManager.default.removeItem(atPath: path)
            } catch {
                throw MCPServerStoreError.writeFailed
            }
        }
        let before = current
        hasRead = true
        accept(ServerFileDocument())
        if current != before { signal.notify() }
    }

    /// Reads the file as it is now, makes one change to it, and writes it back.
    ///
    /// The file is read first so that a change made outside the app since the last read is
    /// not written over, and a file that cannot be read is never written at all.
    private func change(
        _ edit: (inout ServerFileDocument) throws(MCPServerStoreError) -> Void
    ) throws(MCPServerStoreError) {
        let before = current
        read()
        defer { if current != before { signal.notify() } }
        if let problem = current.problem { throw .fileUnreadable(problem) }
        var edited = document
        try edit(&edited)
        guard edited != document else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Self.writePrivately(to: url) { file in
                _ = try file.writeAll(edited.text.utf8)
            }
        } catch {
            throw .writeFailed
        }
        accept(edited)
    }

    /// Writes into an owner-only temporary file beside the destination, then atomically
    /// renames it into place. Even the first byte of an environment value stays private.
    static func writePrivately(to url: URL, _ write: (FileDescriptor) throws -> Void) throws {
        let template = url.deletingLastPathComponent().appending(path: ".mcp-XXXXXX")
        var path = Array(template.path(percentEncoded: false).utf8CString)
        let raw = mkostemp(&path, O_CLOEXEC)
        guard raw >= 0 else { throw MCPServerStoreError.writeFailed }
        let file = FileDescriptor(rawValue: raw)
        do {
            try file.closeAfter {
                // mkostemp creates at most 0600. Restore the owner's access even under a restrictive umask.
                guard fchmod(raw, 0o600) == 0 else { throw MCPServerStoreError.writeFailed }
                try write(file)
            }
            guard rename(path, url.path(percentEncoded: false)) == 0 else { throw MCPServerStoreError.writeFailed }
        } catch {
            unlink(path)
            throw error
        }
    }

    public nonisolated func serverChanges() -> AsyncStream<Void> {
        signal.stream()
    }

    // MARK: "Always allow"

    public func permissionMode(forTool tool: MCPToolDescriptor.ID) async throws -> PermissionMode {
        try await permissions.permissionMode(forTool: tool)
    }

    /// Revoking is always done. "Always allow" is saved only for a tool whose server the
    /// file defines now; otherwise this throws ``MCPServerStoreError/grantRefused``.
    public func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) async throws {
        switch mode {
        case .ask: try await permissions.setPermissionMode(.ask, forTool: tool)
        case .alwaysAllow: try await grant(tool, launching: nil)
        }
    }

    /// Saved only if the tool's server is defined now and starts what it started when the
    /// user was asked; otherwise this throws ``MCPServerStoreError/grantRefused``.
    public func allowAlways(_ tool: MCPToolDescriptor.ID, ofServerLaunching launch: String) async throws {
        try await grant(tool, launching: launch)
    }

    public func allowAlways(
        _ tool: MCPToolDescriptor.ID,
        ofServerLaunching launch: String,
        whileCurrent: @Sendable () -> Bool
    ) async throws {
        try await grant(tool, launching: launch, whileCurrent: whileCurrent)
    }

    /// Saves "always allow" for a tool of a server that is defined, as one change.
    ///
    /// The file is read as it is at this moment, so that an edit made outside the app,
    /// which the app may not have noticed yet, counts. It is read once more after the row
    /// is saved: if the server was taken out of the file, or given another program,
    /// while the row was being written, the row is taken back. An edit that comes later
    /// still is noticed like any other, and whoever follows the store then removes the
    /// rows of servers that are gone or changed.
    ///
    /// - Parameter launch: What the server started when the user was asked. `nil` when the
    ///   grant is not the answer to a prompt (Settings): then the server need only be defined.
    private func grant(
        _ tool: MCPToolDescriptor.ID,
        launching launch: String?,
        whileCurrent: @Sendable () -> Bool = { true }
    ) async throws {
        await beginChange()
        defer { finishChange() }
        guard whileCurrent(), isDefined(tool.serverID, launching: launch) else {
            throw MCPServerStoreError.grantRefused
        }
        try await permissions.setPermissionMode(.alwaysAllow, forTool: tool)
        guard whileCurrent(), isDefined(tool.serverID, launching: launch) else {
            try? await permissions.setPermissionMode(.ask, forTool: tool)
            throw MCPServerStoreError.grantRefused
        }
    }

    /// Whether the file, read now, defines this server as one the app can start, and, when
    /// `launch` is given, as one that starts exactly that. A file that cannot be read
    /// defines nothing for this purpose: what cannot be checked is not granted.
    private func isDefined(_ serverID: UUID, launching launch: String?) -> Bool {
        let before = current
        read()
        if current != before { signal.notify() }
        guard current.problem == nil, let server = current.servers.first(where: { $0.id == serverID }) else {
            return false
        }
        return launch.map { $0 == server.launchFingerprint } ?? true
    }

    public func toolsWithAlwaysAllow() async throws -> Set<MCPToolDescriptor.ID> {
        try await permissions.toolsWithAlwaysAllow()
    }

    public func removePermissions(ofServer serverID: UUID) async throws {
        await beginChange()
        defer { finishChange() }
        try await permissions.removePermissions(ofServer: serverID)
    }

    public nonisolated func toolPermissionChanges() -> AsyncStream<Void> {
        permissions.toolPermissionChanges()
    }
}

/// The deletion commands over everything the app stores: the database's, and for "Delete
/// everything" the servers file and the skills as well. The file can hold secrets, and it
/// names what the user works with; a skill is text the user, or a model in a chat, wrote.
public struct AppDataEraser: DataEraser {
    let database: any DataEraser
    let servers: any MCPServerStore
    let skills: (any SkillStore)?
    /// What else "Delete everything" removes that this module knows nothing of: a task's
    /// settings and saved runs.
    let also: @Sendable () async throws -> Void

    public init(
        database: any DataEraser,
        servers: any MCPServerStore,
        skills: (any SkillStore)? = nil,
        also: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.database = database
        self.servers = servers
        self.skills = skills
        self.also = also
    }

    public func deleteAllChats() async throws {
        try await database.deleteAllChats()
    }

    public func deleteAllAnalytics() async throws {
        try await database.deleteAllAnalytics()
    }

    /// The servers file first, then the database's rows.
    ///
    /// The order is what keeps a grant from surviving the deletion. A grant is saved as
    /// one change of the servers' store, as removing the file is. One that was under way
    /// is saved before the file goes, and its row is then deleted with the others; one
    /// that asks after the file has gone finds no server and is refused. With the rows
    /// deleted first, a grant saved between the two steps would be left behind.
    ///
    /// The skills go first of all, and what the tasks keep. They are files of their own
    /// and nothing else refers to them, so where they come in the order does not matter to
    /// the rest.
    public func deleteEverything() async throws {
        try await also()
        try await skills?.removeAll()
        try await servers.removeAll()
        try await database.deleteEverything()
    }
}
