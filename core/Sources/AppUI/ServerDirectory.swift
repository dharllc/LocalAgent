import AgentTools
import AppCore
import Foundation
import MCPClient
import Observation
import Persistence

/// The MCP servers as the whole app sees them: what the servers file holds, what each
/// server's process is doing, and the tools each is known to offer. One for the app, shared
/// by every chat and by Settings. See docs/spec/mcp.md.
///
/// It is what keeps the server manager's configurations the same as the file's: at launch,
/// and after every change, whoever made it. It is also what checks servers without being
/// asked, so that the mark beside a server says whether the server works: a server that is
/// switched on is started when the app launches, when it is added, and when what starts it
/// changes ("When servers are checked" in the spec).
///
/// Nothing here is saved by this object, and nothing is logged. A server's configuration
/// is saved by the store; statuses, tool lists and error output are in memory only.
///
/// **Every change the app makes to the servers goes through ``change(_:ifDeleted:)``**, one
/// after another in the order they were asked for, and "Delete everything" goes through
/// ``eraseEverything(using:)``, which takes its turn in the same line. That is what makes
/// the deletion final: see there.
@MainActor
@Observable
public final class ServerDirectory {
    /// A request to show Settings > MCP Servers, counted so that asking twice is seen twice.
    struct SettingsRequest: Hashable {
        var count = 0
        /// The server to select there, if one is meant.
        var serverID: UUID?
    }

    /// Where the fingerprint of what each server starts is kept between launches, so that a
    /// change made while the app was not running is noticed too. The app keeps them in
    /// its preferences, by server identifier. An empty value marks a failed revocation
    /// that must be retried, and every other value is a hash (`launchFingerprint`).
    public struct LaunchRecords: Sendable {
        public var load: @Sendable () -> [String: String]
        public var save: @Sendable ([String: String]) -> Void

        public init(
            load: @escaping @Sendable () -> [String: String],
            save: @escaping @Sendable ([String: String]) -> Void
        ) {
            self.load = load
            self.save = save
        }

        /// Kept in user defaults, under one key.
        public static func defaults(_ defaults: UserDefaults, key: String = "mcpServerLaunchFingerprints")
            -> LaunchRecords
        {
            // `UserDefaults` is safe to use from any thread; the type is not marked so.
            nonisolated(unsafe) let defaults = defaults
            return LaunchRecords(
                load: { defaults.dictionary(forKey: key)?.compactMapValues { $0 as? String } ?? [:] },
                save: { defaults.set($0.isEmpty ? nil : $0, forKey: key) }
            )
        }
    }

    /// The owner of every server's process.
    public nonisolated let manager: MCPServerManager
    /// Private, so that nothing outside this file can write a server's definition: the
    /// app's changes are made by a ``ServerChanges``, which only ``change(_:ifDeleted:)``
    /// hands out.
    private nonisolated let store: any MCPServerStore
    nonisolated let permissions: any ServerToolPermissionCatalog
    /// Whether servers are checked without being asked. The app's are. Tests that are
    /// about something else leave it off, so that nothing starts behind their backs.
    nonisolated let checksAutomatically: Bool

    /// Every entry of the servers file, usable or not, in the file's order.
    private(set) var entries: [MCPServerEntry] = []
    /// What is wrong with the servers file, when it cannot be read. The entries are then
    /// those of the last good read, and stay in effect.
    private(set) var fileProblem: MCPServerFileProblem?
    /// What each server's process is doing. A server with no entry is stopped.
    private(set) var statuses: [UUID: MCPServerStatus] = [:]
    /// The tools each server last listed, switched off or not. Known once the server has
    /// run since the app was launched.
    private(set) var tools: [UUID: [MCPToolDescriptor]] = [:]
    /// What a server that failed had written to its error stream. In memory only: it is
    /// whatever the server chose to write, and must not be stored or logged.
    private(set) var errorOutputs: [UUID: String] = [:]
    /// The tools saved as "always allow". Persisted chats' settings only.
    private(set) var alwaysAllowed: Set<MCPToolDescriptor.ID> = []
    private(set) var hasLoaded = false
    /// The servers whose command, arguments or environment changed since their tools were
    /// given "always allow": the grants were taken back, and the server's row says so.
    private(set) var grantsRevoked: Set<UUID> = []
    private(set) var settingsRequest = SettingsRequest()
    @ObservationIgnored private var launchRecords: LaunchRecords?
    /// The fingerprints as last read, when they are not kept anywhere else.
    @ObservationIgnored private var knownFingerprints: [String: String] = [:]
    /// A row from an earlier program may still exist. Until its deletion succeeds,
    /// persisted chats ask for each call and Settings shows the tool as asking.
    @ObservationIgnored private var pendingGrantRevocations: Set<UUID> = []

    /// The last request that Settings acted on. Kept here, and not by the Settings window,
    /// because the window may be given a new view model each time it is opened, and a
    /// request that was acted on must not move it a second time.
    @ObservationIgnored private var handledSettingsRequest = 0
    @ObservationIgnored private var firstLoad: Task<Void, Never>?
    @ObservationIgnored private var following: [Task<Void, Never>] = []
    /// The last reading of the store that was asked for. Each waits for the one before.
    @ObservationIgnored private var lastReload: Task<Void, Never>?
    /// The last change, or deletion of everything, that was asked for. Each waits for the
    /// one before.
    @ObservationIgnored private(set) var lastChange: Task<Void, Never>?
    /// Moved on when "Delete everything" begins and again when it has ended. A change
    /// remembers the number it was asked under, and is made only if that is still the
    /// number when its turn comes.
    @ObservationIgnored private var erasures = 0
    /// The checks under way, by server, so that a server is not checked twice at once.
    @ObservationIgnored private(set) var checks: [UUID: Task<Void, Never>] = [:]
    /// Numbers the checks, so that one that ends does not take a later one off the list.
    @ObservationIgnored private var checkNumbers: [UUID: Int] = [:]
    @ObservationIgnored private var lastCheckNumber = 0

    public nonisolated init(
        store: any MCPServerStore,
        permissions: any ServerToolPermissionCatalog,
        manager: MCPServerManager,
        checksAutomatically: Bool = false,
        launchRecords: LaunchRecords? = nil
    ) {
        self.store = store
        self.permissions = permissions
        self.manager = manager
        self.checksAutomatically = checksAutomatically
        self.launchRecords = launchRecords
    }

    /// A directory with no servers and nowhere to save one: what an environment has when it
    /// is given none.
    public nonisolated static func empty() -> ServerDirectory {
        let store = InMemoryMCPServerStore()
        return ServerDirectory(
            store: store,
            permissions: store,
            manager: MCPServerManager(client: MCPClientInfo(name: "LocalAgent", version: "0"))
        )
    }

    /// What a tool session is given to use servers' tools.
    nonisolated var access: ServerToolAccess {
        ServerToolAccess(manager: manager, permissions: permissions) { id in
            await self.acceptsSavedGrants(for: id)
        }
    }

    fileprivate func acceptsSavedGrants(for id: UUID) async -> Bool {
        if pendingGrantRevocations.contains(id) { await reload() }
        return !pendingGrantRevocations.contains(id)
    }

    /// The servers file, for showing in the Finder and for copying its path. `nil` when
    /// the servers are not kept in a file.
    nonisolated var fileURL: URL? { store.fileURL }

    // MARK: Following

    /// Reads the servers, hands them to the manager, and from then on follows the store,
    /// the saved permissions and the manager's statuses. Does nothing the second time.
    public func start() {
        guard firstLoad == nil else { return }
        // Subscribed before the first read, so a change made in between is not missed.
        let serverChanges = store.serverChanges()
        let permissionChanges = permissions.toolPermissionChanges()
        let manager = manager
        let first = Task { await reload() }
        firstLoad = first
        following = [
            Task { [weak self] in
                await first.value
                for await _ in serverChanges { await self?.reload() }
            },
            Task { [weak self] in
                for await _ in permissionChanges { await self?.reloadPermissions() }
            },
            Task { [weak self] in
                for await statuses in await manager.statusUpdates() { await self?.statusesChanged(statuses) }
            },
        ]
    }

    /// Waits until the servers have been read once, starting to follow if need be.
    public func loaded() async {
        start()
        await firstLoad?.value
    }

    isolated deinit {
        following.forEach { $0.cancel() }
    }

    /// Reads the servers again and makes the manager's the same. A server that was
    /// removed, switched off, or given another command is stopped by the manager. With
    /// automatic checks, a server that is new, or whose command, arguments or environment
    /// changed, is then checked.
    ///
    /// One reading at a time, each after the one asked for before it. A reading takes
    /// several steps (the store, the manager, the grants, the hashes kept in preferences),
    /// and two of them interleaved could leave what the older one read in place: servers
    /// that are gone shown as there, and their hashes written back to preferences. In a
    /// line, the last one asked for is the last to write, and it read last.
    func reload() async {
        let previous = lastReload
        let reading = Task {
            await previous?.value
            await self.read()
        }
        lastReload = reading
        await reading.value
    }

    private func read() async {
        let list = await store.list()
        var before: [UUID: MCPServerConfiguration] = [:]
        for server in servers { before[server.id] = server }
        let wasLoaded = hasLoaded
        // The grants before the manager: an entry that now starts another program has
        // its tools' grants taken back before that program can be started, so that no
        // call reaches it on a grant given to the program before it.
        if list.problem == nil {
            await reconcileGrants(with: list)
        } else if !hasLoaded {
            pendingGrantRevocations = Set(list.servers.map(\.id))
        }
        // The manager before the list shown here, so that whatever sees a server here can
        // already use it.
        await manager.setConfigurations(list.servers)
        entries = list.entries
        fileProblem = list.problem
        let known = Set(list.entries.map(\.id))
        tools = tools.filter { known.contains($0.key) }
        errorOutputs = errorOutputs.filter { known.contains($0.key) }
        await reloadPermissions()
        hasLoaded = true
        // The first read is the launch, which checks every server (`checkAll`), not this.
        guard checksAutomatically, wasLoaded else { return }
        for server in list.servers where server.isEnabled {
            if before[server.id].map({ !$0.launchesSameProcess(as: server) || !$0.isEnabled }) ?? true {
                check(server.id)
            }
        }
    }

    /// Keeps "always allow" with the program it was given to.
    ///
    /// A grant is saved under the server's identifier, which is its name. So when an entry
    /// now starts another program (its command, arguments or environment changed, in
    /// Settings or in the file, while the app ran or not), its tools' grants are taken
    /// back and its row says so; and when an entry is gone, its grants go with it, so that
    /// a later server of the same name starts from asking.
    private func reconcileGrants(with list: MCPServerList) async {
        let known = launchRecords?.load() ?? knownFingerprints
        let saved = try? await permissions.toolsWithAlwaysAllow()
        let withGrants = saved.map { Set($0.map(\.serverID)) }
        let servers = list.servers
        var current: [String: String] = [:]
        for server in servers { current[server.id.uuidString] = server.launchFingerprint }
        let ids = Set(servers.map(\.id)).union(known.keys.compactMap(UUID.init(uuidString:))).union(withGrants ?? [])
        var pending = Set<UUID>()
        for id in ids {
            let key = id.uuidString
            if let before = known[key] {
                guard before != current[key] else { continue }
            } else if withGrants?.contains(id) == false {
                continue  // A first read with no saved grants.
            }
            if current[key] != nil, known[key] != nil || withGrants?.contains(id) == true { grantsRevoked.insert(id) }
            do {
                try await permissions.removePermissions(ofServer: id)
            } catch {
                // Retry after a relaunch too, including if the original command returns.
                // An empty string can never be a launch fingerprint.
                current[key] = ""
                pending.insert(id)
            }
        }
        pendingGrantRevocations = pending
        if current != known {
            knownFingerprints = current
            launchRecords?.save(current)
        }
        grantsRevoked.formIntersection(list.entries.map(\.id))
    }

    func reloadPermissions() async {
        // If the settings cannot be read, every tool shows as asking, which is also what
        // a tool session does then.
        let saved = (try? await permissions.toolsWithAlwaysAllow()) ?? []
        alwaysAllowed = saved.filter { !pendingGrantRevocations.contains($0.serverID) }
    }

    private func statusesChanged(_ statuses: [UUID: MCPServerStatus]) async {
        self.statuses = statuses
        for (id, status) in statuses {
            switch status {
            case .running: await noteTools(of: id)
            case .failed: errorOutputs[id] = await manager.errorOutput(of: id)
            case .starting, .stopped: break
            }
        }
    }

    /// Takes a running server's tool list from the manager, which does not start anything.
    func noteTools(of serverID: UUID) async {
        if let known = await manager.knownTools(of: serverID) {
            tools[serverID] = known
            errorOutputs[serverID] = nil
        }
    }

    // MARK: Changing

    /// Makes one change to the servers or to their tools' permissions, after every change
    /// asked for before it. Whatever in the app writes a server's definition does it here:
    /// the form, a paste, the switches, a removal.
    ///
    /// - Parameters:
    ///   - work: The change. It is given the only thing that can write.
    ///   - dropped: Called in place of `work` when "Delete everything" was confirmed after
    ///     this was asked for, or was under way when it was. The change is then not made:
    ///     nothing asked for before a deletion has ended is written after it.
    /// - Returns: The task that makes the change, or drops it.
    @discardableResult
    func change(
        _ work: @escaping @MainActor (ServerChanges) async -> Void,
        ifDeleted dropped: (@MainActor () -> Void)? = nil
    ) -> Task<Void, Never> {
        let asked = erasures
        let previous = lastChange
        let changing = Task {
            await previous?.value
            guard asked == self.erasures else {
                dropped?()
                return
            }
            await work(ServerChanges(directory: self, store: self.store))
        }
        lastChange = changing
        return changing
    }

    /// "Delete everything": every chat, every metric and every setting, and with them the
    /// servers file, the tools' permissions, and the hashes of what each server started.
    ///
    /// **Nothing that was under way can write a server back afterwards.**
    ///
    /// - It takes its turn after the changes asked for before it. The one being made is
    ///   finished first, so what it writes is there to be deleted. The ones still waiting
    ///   are dropped when their turn comes: they were asked for before the deletion.
    /// - A change asked for while it runs is dropped too.
    /// - The servers are then read again, after any reading that was under way, which
    ///   has the manager stop and forget them and leaves no hash of them in preferences.
    /// - "Always allow" for a tool is saved by the servers' store, as one change, and only
    ///   for a server that is defined. A grant that was being saved is deleted with the
    ///   rest; one that comes later finds no server and is refused (`ServerFileStore`,
    ///   `AppDataEraser`).
    ///
    /// - Throws: What the deletion threw. The servers are read again all the same.
    func eraseEverything(using eraser: any DataEraser) async throws {
        erasures += 1
        let previous = lastChange
        let erasing = Task { () -> (any Error)? in
            await previous?.value
            var failure: (any Error)?
            do {
                try await eraser.deleteEverything()
                // The hashes are of what each server started. They go whatever the
                // reading below finds.
                self.knownFingerprints = [:]
                self.launchRecords?.save([:])
                self.grantsRevoked = []
            } catch {
                failure = error
            }
            await self.reload()
            self.erasures += 1
            return failure
        }
        lastChange = Task { _ = await erasing.value }
        if let failure = await erasing.value { throw failure }
    }

    // MARK: Checking

    /// Starts a server, as Settings' Test does, and leaves it running, so that its status
    /// says whether it works. A server that is switched off, not usable, running, or being
    /// started already is left alone.
    func check(_ id: UUID) {
        guard checks[id] == nil, let server = server(id), server.isEnabled else { return }
        let status = status(of: id)
        guard !status.isRunning, status != .starting else { return }
        run(id, restarting: false)
    }

    /// Starts, or stops and starts, a server in a task of its own, after any check of the
    /// same server that is still under way.
    private func run(_ id: UUID, restarting: Bool) {
        let manager = manager
        let previous = checks[id]
        lastCheckNumber += 1
        let number = lastCheckNumber
        checkNumbers[id] = number
        checks[id] = Task { [weak self] in
            await previous?.value
            let result = restarting ? await manager.restart(id) : await manager.start(id)
            var output: String?
            if case .failed = result { output = await manager.errorOutput(of: id) }
            await self?.checked(id, result, errorOutput: output, number: number)
        }
    }

    private func checked(_ id: UUID, _ status: MCPServerStatus, errorOutput: String?, number: Int) async {
        if checkNumbers[id] == number {
            checks[id] = nil
            checkNumbers[id] = nil
        }
        // The status stream brings this too, a moment later. Taking it here means that
        // whoever waited for the check sees its outcome at once.
        // (Not for a server that was removed meanwhile.)
        if server(id) != nil { statuses[id] = status }
        errorOutputs[id] = errorOutput
        await noteTools(of: id)
    }

    /// Checks every server that is switched on and not running: at launch, and when
    /// Settings > MCP Servers is opened.
    func checkAll() {
        for server in enabledServers { check(server.id) }
    }

    /// Checks every server at launch, when the directory checks automatically. Called once
    /// the servers have been read; it returns at once and the checks go on by themselves.
    func checkAtLaunch() {
        if checksAutomatically { checkAll() }
    }

    /// Stops a server and checks it again: "Try Again" on a server that failed. It waits
    /// for a check of the same server that is still under way.
    func recheck(_ id: UUID) {
        guard server(id)?.isEnabled == true else { return }
        run(id, restarting: true)
    }

    // MARK: Reading

    /// Every server the app can start, in the file's order.
    var servers: [MCPServerConfiguration] {
        entries.compactMap(\.configuration)
    }

    func server(_ id: UUID) -> MCPServerConfiguration? {
        servers.first { $0.id == id }
    }

    func entry(_ id: UUID) -> MCPServerEntry? {
        entries.first { $0.id == id }
    }

    func status(of id: UUID) -> MCPServerStatus {
        statuses[id] ?? .stopped
    }

    /// Whether a server's process is up or being started, as last reported: what the app
    /// stops before it quits (`AppSession.workBeforeQuitting`).
    var hasLiveServer: Bool {
        statuses.values.contains { $0 == .starting || $0.isRunning }
    }

    /// The servers a chat may use: the ones that are switched on.
    var enabledServers: [MCPServerConfiguration] {
        servers.filter(\.isEnabled)
    }

    /// The mark beside a server: whether it works, in a word, a symbol and a colour.
    func mark(of id: UUID) -> ServerMark? {
        entry(id).map { ServerMark($0, status: status(of: id), errorOutput: errorOutputs[id] ?? "") }
    }

    /// Every server's mark, in the file's order.
    var marks: [ServerMark] {
        entries.map { ServerMark($0, status: status(of: $0.id), errorOutput: errorOutputs[$0.id] ?? "") }
    }

    /// The tools of a server that are offered to a model: the known ones that are not
    /// switched off. `nil` until the server has run.
    func offeredTools(of id: UUID) -> [MCPToolDescriptor]? {
        guard let known = tools[id], let server = server(id) else { return nil }
        return known.filter { !server.disabledTools.contains($0.name) }
    }

    /// For example "3 tools, about 450 tokens". `nil` until the server has run.
    func toolSummary(of id: UUID) -> String? {
        offeredTools(of: id).map(Self.summary)
    }

    static func summary(of tools: [MCPToolDescriptor]) -> String {
        let count = "\(tools.count) \(tools.count == 1 ? "tool" : "tools")"
        guard !tools.isEmpty else { return count }
        let tokens = ServerToolTable.approximateTokens(of: tools)
        return "\(count), about \(tokens.formatted(.number)) tokens"
    }

    // MARK: Settings

    /// Asks for Settings > MCP Servers to be shown, on this server's entry if one is given.
    /// The window is opened by the view that asked; this says where it should be.
    func requestSettings(for serverID: UUID? = nil) {
        settingsRequest = SettingsRequest(count: settingsRequest.count + 1, serverID: serverID)
    }

    /// Whether this request is new to Settings. Asking marks it as acted on.
    func take(_ request: SettingsRequest) -> Bool {
        guard request.count != handledSettingsRequest else { return false }
        handledSettingsRequest = request.count
        return true
    }
}

/// The ways the app changes the servers and their tools' permissions.
///
/// Only ``ServerDirectory/change(_:ifDeleted:)`` makes one, and hands it to a change
/// whose turn has come. So there is no way to write a server's definition from the app
/// except in that line, where "Delete everything" can wait for it or drop it.
///
/// Each change is read back by the directory before it returns, so that the manager has
/// it before any chat's next turn.
@MainActor
struct ServerChanges {
    private let directory: ServerDirectory
    private let store: any MCPServerStore

    fileprivate init(directory: ServerDirectory, store: any MCPServerStore) {
        self.directory = directory
        self.store = store
    }

    /// Adds servers, all or none. See `MCPServerStore.addServers`.
    func add(_ additions: [MCPServerAddition]) async throws -> [MCPServerAddition.Outcome] {
        let outcomes = try await store.addServers(additions)
        await directory.reload()
        return outcomes
    }

    /// Saves a server that is there over itself: its switches.
    func save(_ server: MCPServerConfiguration) async throws {
        try await store.saveServer(server)
        await directory.reload()
    }

    /// Puts `server` in the place of the server called `name`: an edit, or a rename.
    func replace(named name: String, with server: MCPServerConfiguration) async throws {
        try await store.replaceServer(named: name, with: server)
        await directory.reload()
    }

    func remove(_ id: UUID) async throws {
        try await store.removeServer(id)
        await directory.reload()
    }

    /// Sets a tool to "ask" or "always allow".
    func setPermission(_ mode: PermissionMode, for tool: MCPToolDescriptor.ID) async throws {
        struct PendingGrantRevocation: Error {}
        if mode == .alwaysAllow, !(await directory.acceptsSavedGrants(for: tool.serverID)) {
            throw PendingGrantRevocation()
        }
        try await directory.permissions.setPermissionMode(mode, forTool: tool)
        await directory.reloadPermissions()
    }
}
