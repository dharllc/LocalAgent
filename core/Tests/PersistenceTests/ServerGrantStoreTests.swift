import AppCore
import Foundation
import Synchronization
import Testing

@testable import Persistence

/// The rows of "always allow" with a place to stop: saving a grant waits there until the
/// test lets it go, or does something of the test's first. Everything else passes through.
final class HeldRows: ServerToolPermissionCatalog {
    private struct State {
        var isHolding = false
        var arrived = 0
        var held: [CheckedContinuation<Void, Never>] = []
        var whileSaving: (@Sendable () async -> Void)?
    }

    let rows: any ServerToolPermissionCatalog
    private let state = Mutex(State())

    init(_ rows: any ServerToolPermissionCatalog = InMemoryMCPServerStore()) {
        self.rows = rows
    }

    /// From now on a grant waits, after it has been saved, until ``release()``.
    func hold() {
        state.withLock { $0.isHolding = true }
    }

    /// Lets every grant that is waiting go on, and holds none from now on.
    func release() {
        let held = state.withLock { state in
            defer { state.held = [] }
            state.isHolding = false
            return state.held
        }
        for waiting in held { waiting.resume() }
    }

    /// Something to do each time a grant has been saved and before the store hears of it.
    func whileSaving(_ work: @escaping @Sendable () async -> Void) {
        state.withLock { $0.whileSaving = work }
    }

    /// How many grants have got as far as being saved.
    var arrived: Int { state.withLock { $0.arrived } }

    func permissionMode(forTool tool: MCPToolDescriptor.ID) async throws -> PermissionMode {
        try await rows.permissionMode(forTool: tool)
    }

    func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) async throws {
        try await rows.setPermissionMode(mode, forTool: tool)
        guard mode == .alwaysAllow else { return }
        await state.withLock { $0.whileSaving }?()
        await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
            let isHeld = state.withLock { state in
                state.arrived += 1
                if state.isHolding { state.held.append(waiting) }
                return state.isHolding
            }
            if !isHeld { waiting.resume() }
        }
    }

    func toolsWithAlwaysAllow() async throws -> Set<MCPToolDescriptor.ID> {
        try await rows.toolsWithAlwaysAllow()
    }

    func removePermissions(ofServer serverID: UUID) async throws {
        try await rows.removePermissions(ofServer: serverID)
    }

    func toolPermissionChanges() -> AsyncStream<Void> { rows.toolPermissionChanges() }
}

/// "Always allow" as the app saves it: through the servers file's store, which saves a
/// grant only for a server the file defines. See docs/spec/mcp.md, "Always allow".
@Suite("Grants and the servers file")
struct ServerGrantStoreTests {
    let folder: ServerFolder
    let rows = HeldRows()
    let store: ServerFileStore
    let notes = MCPServerConfiguration(
        name: "Notes",
        command: "notes-server",
        arguments: ["--vault", "a"],
        environment: ["KEY": "1"]
    )

    init() throws {
        folder = try ServerFolder()
        store = ServerFileStore(fileURL: folder.file, permissions: rows)
    }

    var search: MCPToolDescriptor.ID { ServerSamples.tool(notes, "search") }

    func saved() async throws -> Set<MCPToolDescriptor.ID> {
        try await rows.rows.toolsWithAlwaysAllow()
    }

    /// The file as someone other than the app would write it.
    func writeFile(_ servers: [String: String]) throws {
        let entries = servers.sorted { $0.key < $1.key }.map { "\"\($0.key)\": {\"command\": \"\($0.value)\"}" }
        try folder.write("{\"mcpServers\": {\(entries.joined(separator: ", "))}}")
    }

    // MARK: Only for a server that is defined

    @Test("A grant is saved for a tool of a server the file defines, and read back; revoking is always done")
    func definedServer() async throws {
        try await store.saveServer(notes)
        let counter = SignalCounter()
        await counter.follow(store.toolPermissionChanges())
        await Task.yield()

        #expect(try await store.permissionMode(forTool: search) == .ask)
        try await store.setPermissionMode(.alwaysAllow, forTool: search)
        #expect(try await store.permissionMode(forTool: search) == .alwaysAllow)
        #expect(try await store.toolsWithAlwaysAllow() == [search])
        #expect(await counter.settled() == 1)

        try await store.setPermissionMode(.ask, forTool: search)
        #expect(try await saved().isEmpty)
        // Revoking what is not there, also for a server that is not there, is not an error.
        try await store.setPermissionMode(.ask, forTool: MCPToolDescriptor.ID(serverID: UUID(), name: "x"))

        try await store.setPermissionMode(.alwaysAllow, forTool: search)
        try await store.removePermissions(ofServer: notes.id)
        #expect(try await saved().isEmpty)
    }

    @Test("No grant is saved for a server that is not defined: never added, removed, renamed, or not usable")
    func undefinedServer() async throws {
        #expect(
            MCPServerStoreError.grantRefused.message
                == "The server is not set up as it was when this was asked, so Always Allow was not saved. "
                + "Its tool asks again."
        )
        // There is no file at all.
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }
        // Another server is defined; this one is not.
        try await store.saveServer(MCPServerConfiguration(name: "Other", command: "other"))
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.allowAlways(search, ofServerLaunching: notes.launchFingerprint)
        }

        // Defined, then removed in the app.
        try await store.saveServer(notes)
        try await store.removeServer(notes.id)
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }

        // Renamed: the old name's identifier is no server's.
        try await store.saveServer(notes)
        var renamed = notes
        renamed.name = "Notebook"
        try await store.replaceServer(named: "Notes", with: renamed)
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }

        // An entry of that name that the app does not start is not a server either.
        try folder.write(#"{"mcpServers": {"Notes": {"url": "example.invalid/mcp"}}}"#)
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }
        #expect(try await saved().isEmpty)
    }

    // MARK: The answer to a prompt

    @Test("An answer to a prompt is saved only while the server starts what it started when the prompt was put")
    func launchMustMatch() async throws {
        try await store.saveServer(notes)
        let asked = notes.launchFingerprint

        // The switches are not what a server starts: changing them leaves the answer good.
        var switched = notes
        switched.disabledTools = ["purge"]
        try await store.saveServer(switched)
        try await store.allowAlways(search, ofServerLaunching: asked)
        #expect(try await saved() == [search])
        try await store.setPermissionMode(.ask, forTool: search)

        // Each part of what it starts: the command, an argument, a variable.
        for change in 0..<3 {
            var changed = notes
            switch change {
            case 0: changed.command = "another-program"
            case 1: changed.arguments = ["--vault", "b"]
            default: changed.environment["KEY"] = "2"
            }
            try await store.saveServer(changed)
            await #expect(throws: MCPServerStoreError.grantRefused, "\(change)") {
                try await store.allowAlways(search, ofServerLaunching: asked)
            }
            #expect(try await saved().isEmpty)
            // Asked about the program that is there now, the answer is saved.
            try await store.allowAlways(search, ofServerLaunching: changed.launchFingerprint)
            #expect(try await saved() == [search])
            try await store.setPermissionMode(.ask, forTool: search)
        }
    }

    @Test("An edit of the file made outside the app counts at once, before the app has been told of it")
    func outsideEditCounts() async throws {
        try await store.saveServer(notes)
        let counter = SignalCounter()
        await counter.follow(store.serverChanges())
        await Task.yield()

        // Someone gives the entry another program. Nobody has told the store to reload.
        try writeFile(["Notes": "another-program"])
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.allowAlways(search, ofServerLaunching: notes.launchFingerprint)
        }
        // The store has seen the edit in passing, and whoever follows it is told.
        #expect(await store.servers().map(\.command) == ["another-program"])
        #expect(await counter.settled() == 1)

        // Someone takes the entry out.
        try writeFile(["Other": "other"])
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.allowAlways(search, ofServerLaunching: notes.launchFingerprint)
        }
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }
        #expect(try await saved().isEmpty)

        // A later server of the same name starts from asking: nothing was left for it.
        try writeFile(["Notes": "a-third-program", "Other": "other"])
        await store.reload()
        #expect(try await store.permissionMode(forTool: search) == .ask)
    }

    @Test("While the file cannot be read, nothing can be checked, so nothing is granted")
    func unreadableFile() async throws {
        try await store.saveServer(notes)
        try folder.write("{\"mcpServers\": {\"Notes\": {\"command\": \"notes-server\",}}}")
        // The server of the last good read is still in effect, and still not granted to.
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }
        #expect(await store.list().problem != nil)
        #expect(await store.servers().map(\.name) == ["Notes"])
        #expect(try await saved().isEmpty)
    }

    @Test("A server taken out of the file while its grant is being saved does not keep the grant")
    func removedWhileSaving() async throws {
        try await store.saveServer(notes)
        // The row is written; before the store hears of it, the entry is edited away.
        let folder = folder
        rows.whileSaving {
            try? folder.write(#"{"mcpServers": {"Notes": {"command": "another-program"}}}"#)
        }
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.allowAlways(search, ofServerLaunching: notes.launchFingerprint)
        }
        // The row was taken back.
        #expect(rows.arrived == 1)
        #expect(try await saved().isEmpty)
    }

    // MARK: One change at a time

    @Test("A prompt's definition must still be current when its grant reaches the store and when the write ends")
    func definitionExpiresWhileSaving() async throws {
        try await store.saveServer(notes)
        let current = Mutex(true)
        rows.whileSaving { current.withLock { $0 = false } }
        for _ in 0..<2 {
            await #expect(throws: MCPServerStoreError.grantRefused) {
                try await store.allowAlways(search, ofServerLaunching: notes.launchFingerprint) {
                    current.withLock { $0 }
                }
            }
            #expect(try await saved().isEmpty)
        }
        #expect(rows.arrived == 1)
    }

    @Test("A grant and a removal do not interleave: the removal waits, and takes the grant with it")
    func grantThenRemoval() async throws {
        try await store.saveServer(notes)
        rows.hold()
        let granting = Task { try await store.setPermissionMode(.alwaysAllow, forTool: search) }
        try await waitUntilTrue { rows.arrived == 1 }
        // The grant's row is written and the grant has not returned. The server is removed.
        let removing = Task { try await store.removeServer(notes.id) }
        let renaming = Task {
            try? await store.replaceServer(named: "Notes", with: MCPServerConfiguration(name: "Late", command: "x"))
        }
        // The removal has not touched the file: it is waiting its turn.
        try await Task.sleep(for: .milliseconds(20))
        #expect(await store.servers().map(\.name) == ["Notes"])
        #expect(try await saved() == [search])

        rows.release()
        try await granting.value
        try await removing.value
        await renaming.value
        // The removal came after the whole grant, and so removed it.
        #expect(await store.servers().isEmpty)
        #expect(try await saved().isEmpty)
        // And a grant that comes after the removal is refused.
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }
    }

    @Test("Delete everything waits for a grant that is being saved, and then deletes it with the rest")
    func grantThenDeleteEverything() async throws {
        let disk = try await DiskDatabase()
        let file = disk.url.deletingLastPathComponent().appending(path: "mcp.json")
        let rows = HeldRows(disk.database.toolPermissions)
        let store = ServerFileStore(fileURL: file, permissions: rows)
        let eraser = AppDataEraser(database: disk.database.eraser, servers: store)
        try await store.saveServer(notes)

        rows.hold()
        let granting = Task { try await store.allowAlways(search, ofServerLaunching: notes.launchFingerprint) }
        try await waitUntilTrue { rows.arrived == 1 }
        #expect(try disk.count("mcp_tool_permissions") == 1)
        let erasing = Task { try await eraser.deleteEverything() }
        // The deletion begins with the file, which waits for the grant: nothing is gone yet.
        try await Task.sleep(for: .milliseconds(20))
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(try disk.count("mcp_tool_permissions") == 1)

        rows.release()
        try await granting.value
        try await erasing.value
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(try disk.count("mcp_tool_permissions") == 0)
        #expect(try disk.directory.filesContaining("notes-server").isEmpty)

        // The same answer, given a moment later, finds no server and saves nothing.
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.allowAlways(search, ofServerLaunching: notes.launchFingerprint)
        }
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await store.setPermissionMode(.alwaysAllow, forTool: search)
        }
        #expect(try disk.count("mcp_tool_permissions") == 0)
    }

    @Test("A grant given in the middle of Delete everything, after the rows have gone, is not left behind")
    func grantDuringDeleteEverything() async throws {
        /// The database's deletion, with something that happens just after it.
        struct ThenGranting: DataEraser {
            let rows: any DataEraser
            let then: @Sendable () async -> Void
            func deleteAllChats() async throws { try await rows.deleteAllChats() }
            func deleteAllAnalytics() async throws { try await rows.deleteAllAnalytics() }
            func deleteEverything() async throws {
                try await rows.deleteEverything()
                await then()
            }
        }
        let disk = try await DiskDatabase()
        let file = disk.url.deletingLastPathComponent().appending(path: "mcp.json")
        let store = ServerFileStore(fileURL: file, permissions: disk.database.toolPermissions)
        try await store.saveServer(notes)
        let (tool, launch) = (search, notes.launchFingerprint)
        // The user answers a prompt with Always Allow at the worst moment: the rows have
        // just been deleted, and the deletion has not returned.
        let eraser = AppDataEraser(
            database: ThenGranting(rows: disk.database.eraser) {
                try? await store.allowAlways(tool, ofServerLaunching: launch)
                try? await store.setPermissionMode(.alwaysAllow, forTool: tool)
            },
            servers: store
        )
        try await eraser.deleteEverything()
        // The file went first, so the answer found no server to grant to.
        #expect(try disk.count("mcp_tool_permissions") == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    @Test("Delete everything removes the servers file before the database's rows")
    func deletionOrder() async throws {
        let order = Mutex<[String]>([])
        struct Rows: DataEraser {
            let note: @Sendable (String) -> Void
            func deleteAllChats() async throws { note("chats") }
            func deleteAllAnalytics() async throws { note("analytics") }
            func deleteEverything() async throws { note("rows") }
        }
        try await store.saveServer(notes)
        let folder = folder
        let eraser = AppDataEraser(
            database: Rows { step in
                // When the rows go, the file has gone already.
                order.withLock { $0.append(folder.exists ? "\(step), file still there" : step) }
            },
            servers: store
        )
        // The other two commands leave the file where it is.
        try await eraser.deleteAllChats()
        try await eraser.deleteAllAnalytics()
        try await eraser.deleteEverything()
        #expect(order.withLock { $0 } == ["chats, file still there", "analytics, file still there", "rows"])
    }

    // MARK: Additions

    @Test("Additions are judged against the file as it is, and written in one go: all of them, or none")
    func additions() async throws {
        let other = MCPServerConfiguration(name: "Other", command: "other")
        let counter = SignalCounter()
        await counter.follow(store.serverChanges())
        await Task.yield()

        #expect(try await store.addServers([MCPServerAddition(notes), MCPServerAddition(other)]) == [.added, .added])
        #expect(await store.servers() == [notes, other])
        #expect(await counter.settled() == 1)
        let written = try #require(folder.text)

        // The same again changes nothing: not the file, and nobody is told.
        #expect(
            try await store.addServers([MCPServerAddition(notes), MCPServerAddition(other)])
                == [.alreadyThere, .alreadyThere]
        )
        #expect(folder.text == written)
        #expect(await counter.settled() == 1)

        // A name that has a different server is not written over unseen.
        var changed = notes
        changed.command = "another-program"
        let third = MCPServerConfiguration(name: "Third", command: "third")
        #expect(
            try await store.addServers([MCPServerAddition(changed), MCPServerAddition(third)]) == [.nameTaken, .added]
        )
        #expect(await store.servers() == [notes, other, third])

        // It is, when the user was shown that very server being replaced.
        #expect(
            try await store.addServers([MCPServerAddition(changed, replacing: MCPServerEntry(notes))]) == [.replaced]
        )
        #expect(await store.servers() == [changed, other, third])
        // Shown one server and finding another there, it is not.
        var again = notes
        again.command = "a-third-program"
        #expect(
            try await store.addServers([MCPServerAddition(again, replacing: MCPServerEntry(notes))]) == [.nameTaken]
        )
        #expect(await store.servers().first == changed)

        // The same name twice in one go: the first is added, the second finds it there.
        let twin = MCPServerConfiguration(name: "Twin", command: "one")
        let rival = MCPServerConfiguration(name: "Twin", command: "two")
        #expect(
            try await store.addServers([MCPServerAddition(twin), MCPServerAddition(twin), MCPServerAddition(rival)])
                == [.added, .alreadyThere, .nameTaken]
        )

        // One that cannot be written at all means none is: all or none.
        let before = try #require(folder.text)
        await #expect(throws: MCPServerStoreError.invalid("The command is empty.")) {
            try await store.addServers([
                MCPServerAddition(MCPServerConfiguration(name: "Fine", command: "fine")),
                MCPServerAddition(MCPServerConfiguration(name: "Broken", command: " ")),
            ])
        }
        #expect(folder.text == before)
        #expect(try await store.addServers([]) == [])
    }

    @Test("An entry that is not valid is replaced when the user was shown it; one the app does not start never is")
    func additionsOverUnusableEntries() async throws {
        try folder.write(
            #"{"mcpServers": {"Broken": {"args": ["x"]}, "Remote": {"url": "example.invalid/mcp"}}}"#
        )
        let entries = await store.list().entries
        let broken = MCPServerConfiguration(name: "Broken", command: "fixed")
        let remote = MCPServerConfiguration(name: "Remote", command: "local")
        // Not shown: left as it is.
        #expect(try await store.addServers([MCPServerAddition(broken)]) == [.nameTaken])
        #expect(try await store.addServers([MCPServerAddition(broken, replacing: entries[0])]) == [.replaced])
        #expect(await store.servers() == [broken])

        let before = try #require(folder.text)
        await #expect(throws: MCPServerStoreError.notSupported("Remote")) {
            try await store.addServers([
                MCPServerAddition(MCPServerConfiguration(name: "New", command: "new")),
                MCPServerAddition(remote, replacing: entries[1]),
            ])
        }
        // All or none: the one before it in the same go was not written either.
        #expect(folder.text == before)
    }

    @Test("The in-memory store judges additions the same way")
    func additionsInMemory() async throws {
        let memory = InMemoryMCPServerStore(servers: [notes])
        let counter = SignalCounter()
        await counter.follow(memory.serverChanges())
        await Task.yield()
        var changed = notes
        changed.command = "another-program"
        let other = MCPServerConfiguration(name: "Other", command: "other")

        #expect(
            try await memory.addServers([
                MCPServerAddition(notes), MCPServerAddition(changed), MCPServerAddition(other),
            ])
                == [.alreadyThere, .nameTaken, .added]
        )
        #expect(await memory.servers() == [notes, other])
        #expect(await counter.settled() == 1)
        #expect(try await memory.addServers([MCPServerAddition(notes), MCPServerAddition(other)]).count == 2)
        #expect(await counter.settled() == 1)
        #expect(
            try await memory.addServers([MCPServerAddition(changed, replacing: MCPServerEntry(notes))]) == [.replaced]
        )
        #expect(await memory.servers() == [changed, other])
        await #expect(throws: MCPServerStoreError.invalid("The command is empty.")) {
            try await memory.addServers([MCPServerAddition(MCPServerConfiguration(name: "Broken", command: ""))])
        }
    }
}

/// Waits, checking every few milliseconds, until `condition` holds, and gives up after a
/// minute so that a broken test fails instead of hanging.
func waitUntilTrue(_ condition: @Sendable () async -> Bool) async throws {
    for _ in 0..<30_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("The condition never held")
}
