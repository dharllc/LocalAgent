import AgentTools
import AppCore
import Foundation
import MCPClient
import MCPTestSupport
import Persistence
import Synchronization
import Testing

@testable import AppUI

/// The app-wide view of the MCP servers: it follows the store, keeps the manager's
/// configurations the same, and starts nothing by itself.
@MainActor
@Suite("Server directory", .hangBackstop)
struct ServerDirectoryTests {
    @Test("It reads the stored servers, hands them to the manager, and starts none")
    func loading() async throws {
        let harness = Harness()
        let notes = MCPServerConfiguration(name: "Notes", command: "notes")
        let off = MCPServerConfiguration(name: "Off", command: "off", isEnabled: false)
        try await harness.serverStore.saveServer(notes)
        try await harness.serverStore.saveServer(off)
        let directory = harness.servers
        #expect(!directory.hasLoaded)
        #expect(directory.servers.isEmpty)

        await directory.loaded()
        #expect(directory.hasLoaded)
        #expect(directory.servers == [notes, off])
        #expect(directory.enabledServers == [notes])
        #expect(directory.server(off.id) == off)
        #expect(directory.server(UUID()) == nil)
        #expect(directory.fileProblem == nil)
        #expect(directory.entries.map(\.name) == ["Notes", "Off"])
        #expect(Set(await directory.manager.configurations) == [notes, off])
        #expect(directory.status(of: notes.id) == .stopped)
        #expect(directory.status(of: UUID()) == .stopped)
        #expect(directory.offeredTools(of: notes.id) == nil)
        #expect(directory.toolSummary(of: notes.id) == nil)
        #expect(harness.launcher.launches.isEmpty)

        // Asking again changes nothing, and what a tool session is given is this manager.
        directory.start()
        await directory.loaded()
        #expect(directory.access.manager === directory.manager)
        // Launch hands the stored servers over through the environment.
        await harness.environment.applyPreferences()
        #expect(harness.launcher.launches.isEmpty)
    }

    @Test("It follows the store: a server saved or removed elsewhere reaches the manager")
    func followingTheStore() async throws {
        let harness = Harness()
        let directory = harness.servers
        await directory.loaded()

        var notes = MCPServerConfiguration(name: "Notes", command: "notes")
        try await harness.serverStore.saveServer(notes)
        await eventually("the new server is listed") { directory.servers == [notes] }
        #expect(await directory.manager.configurations == [notes])

        // Running, its status and its tools are known.
        await directory.manager.start(notes.id)
        await eventually("the server is seen running") { directory.status(of: notes.id).isRunning }
        await eventually("its tools are known") { directory.tools[notes.id]?.map(\.name) == ["echo"] }
        #expect(directory.offeredTools(of: notes.id)?.map(\.name) == ["echo"])
        let summary = try #require(directory.toolSummary(of: notes.id))
        #expect(
            summary == "1 tool, about \(ServerToolTable.approximateTokens(of: directory.tools[notes.id] ?? [])) tokens"
        )

        // A tool switched off is not offered, and costs nothing.
        notes.disabledTools = ["echo"]
        try await harness.serverStore.saveServer(notes)
        await eventually("the switch is seen") { directory.server(notes.id)?.disabledTools == ["echo"] }
        #expect(directory.offeredTools(of: notes.id) == [])
        #expect(directory.toolSummary(of: notes.id) == "0 tools")
        #expect(directory.tools[notes.id]?.count == 1)
        #expect(directory.status(of: notes.id).isRunning, "switching a tool off does not restart the server")

        // Removed (or everything deleted): the manager stops and forgets it.
        await harness.serverStore.removeServer(notes.id)
        await eventually("the server is gone") { directory.servers.isEmpty }
        #expect(await directory.manager.configurations.isEmpty)
        #expect(directory.tools.isEmpty)
        #expect(harness.launcher.transport(for: "notes")?.closeCount == 1)
        await eventually("its status is gone") { directory.statuses[notes.id] == nil }
    }

    @Test("A tool list that changes without changing in number reaches Settings and the chat's menu, with its cost")
    func toolsFollowAnyChange() async throws {
        let harness = Harness()
        let directory = harness.servers
        let notes = await harness.addServer("Notes")
        let settings = MCPSettingsViewModel(environment: harness.environment, locale: Locale(identifier: "en_US"))
        settings.select(notes.id)
        await directory.manager.start(notes.id)
        await eventually("its tools are known") { directory.tools[notes.id]?.map(\.name) == ["echo"] }
        let before = try #require(directory.toolSummary(of: notes.id))
        let costBefore = try #require(settings.contextCost)
        #expect(settings.toolRows?.map(\.name) == ["echo"])

        // The server now offers one other tool in place of the one it had: as many as
        // before, so its status, which counts them, is what it was. A chat's turn asks for
        // the list, as every turn does.
        let replacement = ScriptedServer.tool(
            "delete_note",
            title: "Delete a Note",
            description: "Deletes the note with this title, for good.",
            properties: ["title": ["type": "string"], "really": ["type": "boolean"]],
            required: ["title"]
        )
        let transport = try #require(harness.launcher.transport(for: "notes"))
        transport.updateScript { $0.tools = [replacement] }
        let status = directory.status(of: notes.id)
        let listed = await directory.manager.tools(of: [notes.id], refresh: true).first?.tools ?? []
        #expect(listed.map(\.name) == ["delete_note"])
        #expect(await directory.manager.status(of: notes.id) == status)

        // Nobody opened or refreshed anything: the directory was told.
        await eventually("the new tool is shown") { directory.tools[notes.id] == listed }
        // The servers in the chat's Tools menu, with what the tools cost.
        let tokens = ServerToolTable.approximateTokens(of: listed)
        #expect(directory.toolSummary(of: notes.id) == "1 tool, about \(tokens) tokens")
        #expect(directory.toolSummary(of: notes.id) != before)
        // Settings: the server's tools, and their cost.
        #expect(settings.toolRows?.map(\.name) == ["delete_note"])
        #expect(settings.toolRows?.map(\.title) == ["Delete a Note"])
        #expect(settings.toolRows?.map(\.description) == ["Deletes the note with this title, for good."])
        #expect(settings.contextCost == "About \(tokens) tokens in every prompt (approximate)")
        #expect(settings.contextCost != costBefore)

        // The same name with another schema is a change too: the cost follows it.
        let wider = ScriptedServer.tool(
            "delete_note",
            title: "Delete a Note",
            description: "Deletes the note with this title, for good.",
            properties: [
                "title": ["type": "string"], "really": ["type": "boolean"],
                "folder": [
                    "type": "string", "description": "The folder the note is in, if it is not the default one.",
                ],
            ],
            required: ["title", "folder"]
        )
        transport.updateScript { $0.tools = [wider] }
        let widened = await directory.manager.tools(of: [notes.id], refresh: true).first?.tools ?? []
        await eventually("the new schema is known") { directory.tools[notes.id] == widened }
        let more = ServerToolTable.approximateTokens(of: widened)
        #expect(more > tokens)
        #expect(settings.contextCost == "About \(more) tokens in every prompt (approximate)")
        #expect(directory.toolSummary(of: notes.id) == "1 tool, about \(more) tokens")
    }

    @Test("Changes are made one after another, in the order they were asked for")
    func changesInOrder() async throws {
        let harness = Harness()
        let directory = harness.servers
        await directory.loaded()
        let order = Collected()
        let first = AsyncStream<Void>.makeStream()

        // The first is held; the second, asked for after it, does not overtake it.
        directory.change { _ in
            for await _ in first.stream {}
            order.note("first")
        }
        let last = directory.change { changes in
            order.note("second")
            _ = try? await changes.add([MCPServerAddition(MCPServerConfiguration(name: "Notes", command: "notes"))])
        }
        #expect(directory.lastChange == last)
        for _ in 0..<50 { await Task.yield() }
        #expect(order.all.isEmpty)
        first.continuation.finish()
        await last.value
        #expect(order.all == ["first", "second"])
        // The change was read back before it returned: the manager has the server.
        #expect(directory.servers.map(\.name) == ["Notes"])
        #expect(await directory.manager.configurations.map(\.name) == ["Notes"])

        // Each kind of change, through the one thing that can make it.
        let notes = try #require(directory.servers.first)
        let tool = MCPToolDescriptor.ID(serverID: notes.id, name: "echo")
        await directory.change { changes in
            var off = notes
            off.isEnabled = false
            try? await changes.save(off)
            try? await changes.setPermission(.alwaysAllow, for: tool)
            var renamed = off
            renamed.name = "Notebook"
            try? await changes.replace(named: "Notes", with: renamed)
        }.value
        #expect(directory.servers.map(\.name) == ["Notebook"])
        #expect(directory.servers.first?.isEnabled == false)
        await directory.change { changes in
            try? await changes.remove(MCPServerIdentity.id(forName: "Notebook"))
        }.value
        #expect(directory.servers.isEmpty)
    }

    @Test("A deletion that fails still drops what was asked for before it, and reads the servers again")
    func deletionThatFails() async throws {
        struct Failing: DataEraser {
            struct Failed: Error {}
            func deleteAllChats() async throws {}
            func deleteAllAnalytics() async throws {}
            func deleteEverything() async throws { throw Failed() }
        }
        let harness = Harness()
        let directory = harness.servers
        let notes = await harness.addServer("Notes")
        let order = Collected()
        let gate = AsyncStream<Void>.makeStream()
        directory.change { _ in
            for await _ in gate.stream {}
            order.note("under way")
        }
        let waiting = directory.change { _ in
            order.note("made")
        } ifDeleted: {
            order.note("dropped")
        }
        let erasing = Task { try await directory.eraseEverything(using: Failing()) }
        for _ in 0..<50 { await Task.yield() }
        gate.continuation.finish()
        await #expect(throws: Failing.Failed.self) { try await erasing.value }
        await waiting.value
        #expect(order.all == ["under way", "dropped"])
        // Nothing was deleted, and the directory says what is there.
        #expect(directory.servers == [notes])
        // A change asked for afterwards is made.
        await directory.change { _ in order.note("afterwards") }.value
        #expect(order.all.last == "afterwards")
    }

    @Test("It follows the saved permissions of tools")
    func followingPermissions() async throws {
        let harness = Harness()
        let directory = harness.servers
        await directory.loaded()
        let tool = MCPToolDescriptor.ID(serverID: UUID(), name: "add")
        #expect(directory.alwaysAllowed.isEmpty)

        await harness.serverStore.setPermissionMode(.alwaysAllow, forTool: tool)
        await eventually("the grant is seen") { directory.alwaysAllowed == [tool] }
        await harness.serverStore.setPermissionMode(.ask, forTool: tool)
        await eventually("the revocation is seen") { directory.alwaysAllowed.isEmpty }
    }

    @Test("A store that cannot be read says so, and keeps what was known")
    func unreadableStore() async throws {
        let store = FailingServerStore()
        let directory = ServerDirectory(store: store, permissions: store, manager: .scripted(ScriptedLauncher()))
        await directory.loaded()
        #expect(directory.hasLoaded)
        #expect(directory.fileProblem?.description == "Line 3, column 7: A comma was expected here.")
        #expect(directory.fileURL?.lastPathComponent == "mcp.json")
        #expect(directory.servers.isEmpty)
        // Permissions that cannot be read show as asking, which is what a session does too.
        #expect(directory.alwaysAllowed.isEmpty)
    }

    @Test("Without servers an environment has an empty directory that saves nowhere")
    func emptyDirectory() async throws {
        let directory = ServerDirectory.empty()
        await directory.loaded()
        #expect(directory.servers.isEmpty)
        #expect(directory.statuses.isEmpty)
        #expect(await directory.manager.configurations.isEmpty)
        // Asked about a server it does not know, it has nothing and starts nothing.
        await directory.noteTools(of: UUID())
        #expect(directory.tools.isEmpty)
    }

    @Test("Quitting stops every server the app started, for good: nothing is started afterwards")
    func stoppingAtQuit() async throws {
        let harness = Harness()
        let notes = await harness.addServer("Notes")
        let files = await harness.addServer("Files")
        await harness.servers.manager.start(notes.id)
        await harness.servers.manager.start(files.id)

        await harness.environment.stopServers()
        #expect(harness.launcher.launches.map(\.transport.closeCount) == [1, 1])
        #expect(await harness.servers.manager.statuses.values.allSatisfy { $0 == .stopped })

        // A tool turn that is still running cannot bring one back while the app quits.
        #expect(await harness.servers.manager.start(notes.id) == .stopped)
        #expect(await harness.servers.manager.tools(of: [notes.id]).first?.failure == .shutDown)
        await #expect(throws: MCPError.shutDown) {
            try await harness.servers.manager.callTool(serverID: files.id, name: "echo", arguments: [:])
        }
        #expect(harness.launcher.launches.count == 2)
    }
}

/// A store whose every read and write fails.
struct FailingServerStore: MCPServerStore, ServerToolPermissionCatalog {
    struct Unavailable: Error {}

    let fileURL: URL? = URL(filePath: "/nowhere/mcp.json")
    func list() async -> MCPServerList {
        MCPServerList(problem: MCPServerFileProblem(message: "A comma was expected here.", line: 3, column: 7))
    }
    func saveServer(_ server: MCPServerConfiguration) async throws { throw Unavailable() }
    func addServers(_ additions: [MCPServerAddition]) async throws -> [MCPServerAddition.Outcome] {
        throw Unavailable()
    }
    func replaceServer(named name: String, with server: MCPServerConfiguration) async throws { throw Unavailable() }
    func removeServer(_ id: UUID) async throws { throw Unavailable() }
    func removeAll() async throws { throw Unavailable() }
    func reload() async {}
    func removePermissions(ofServer serverID: UUID) async throws { throw Unavailable() }
    func serverChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func permissionMode(forTool tool: MCPToolDescriptor.ID) async throws -> PermissionMode { throw Unavailable() }
    func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) async throws {
        throw Unavailable()
    }
    func toolsWithAlwaysAllow() async throws -> Set<MCPToolDescriptor.ID> { throw Unavailable() }
    func toolPermissionChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

/// What happened, in order, for a test to read.
final class Collected: Sendable {
    private let notes = Mutex<[String]>([])

    func note(_ text: String) {
        notes.withLock { $0.append(text) }
    }

    var all: [String] { notes.withLock { $0 } }
}
