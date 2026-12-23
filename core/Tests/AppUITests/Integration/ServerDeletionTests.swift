import AgentTools
import AppCore
import Foundation
import MCPClient
import MCPTestSupport
import Persistence
import Synchronization
import Testing

@testable import AppUI

/// A servers store with places to stop. A change (adding, saving, replacing, removing)
/// can be held before it reaches the store behind, which is a save on its way to the
/// file. A reading can be held after it has read, which is a reading that holds servers
/// in its hands and has not acted on them yet.
final class GatedServerStore: MCPServerStore {
    private struct State {
        var holdsChanges = false
        var holdsReadings = false
        var held: [CheckedContinuation<Void, Never>] = []
    }

    let inner: any MCPServerStore
    private let state = Mutex(State())

    init(_ inner: any MCPServerStore) {
        self.inner = inner
    }

    func holdChanges() {
        state.withLock { $0.holdsChanges = true }
    }

    /// Holds the next reading, and only that one: the ones after it pass.
    func holdNextReading() {
        state.withLock { $0.holdsReadings = true }
    }

    /// How many changes and readings are waiting at the gate.
    var waiting: Int { state.withLock { $0.held.count } }

    /// Lets everything that is waiting go on, and holds nothing from now on.
    func release() {
        let held = state.withLock { state in
            defer { state.held = [] }
            state.holdsChanges = false
            state.holdsReadings = false
            return state.held
        }
        for waiting in held { waiting.resume() }
    }

    private func gate(reading: Bool) async {
        await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
            let holds = state.withLock { state in
                let holds = reading ? state.holdsReadings : state.holdsChanges
                if holds { state.held.append(waiting) }
                if reading { state.holdsReadings = false }
                return holds
            }
            if !holds { waiting.resume() }
        }
    }

    var fileURL: URL? { inner.fileURL }

    func list() async -> MCPServerList {
        let list = await inner.list()
        await gate(reading: true)
        return list
    }

    func saveServer(_ server: MCPServerConfiguration) async throws {
        await gate(reading: false)
        try await inner.saveServer(server)
    }

    func addServers(_ additions: [MCPServerAddition]) async throws -> [MCPServerAddition.Outcome] {
        await gate(reading: false)
        return try await inner.addServers(additions)
    }

    func replaceServer(named name: String, with server: MCPServerConfiguration) async throws {
        await gate(reading: false)
        try await inner.replaceServer(named: name, with: server)
    }

    func removeServer(_ id: UUID) async throws {
        await gate(reading: false)
        try await inner.removeServer(id)
    }

    func removeAll() async throws { try await inner.removeAll() }
    func reload() async { await inner.reload() }
    func serverChanges() -> AsyncStream<Void> { inner.serverChanges() }
}

/// "Delete everything" against whatever was on its way to the servers file when it was
/// confirmed: the real file, the real database and real preferences, with the windows'
/// own view models making the changes. What is checked is what is on disk afterwards.
///
/// See docs/spec/privacy-and-storage.md, "Deleting data", and docs/spec/mcp.md, "Deleting".
@MainActor
@Suite("Delete everything and what was under way", .hangBackstop)
struct ServerDeletionTests {
    static let oldSecret = "K9X2-OLD-SECRET-VALUE"
    static let importSecret = "N7Q1-IMPORT-SECRET-VALUE"
    static let formSecret = "F3W8-FORM-SECRET-VALUE"
    static let pasteSecret = "P5T6-PASTE-SECRET-VALUE"

    static let old = MCPServerConfiguration(
        name: "Vault-K9X2",
        command: "vault-server-k9x2",
        arguments: ["--root", "K9X2 ARGUMENT"],
        environment: ["VAULT_KEY": oldSecret]
    )
    static let imported =
        #"{"mcpServers": {"Notes-N7Q1": {"command": "notes-server-n7q1", "env": {"TOKEN": "N7Q1-IMPORT-SECRET-VALUE"}}}}"#
    static let pasted = "env PASTE_KEY=P5T6-PASTE-SECRET-VALUE paste-server-p5t6 --stdio"

    /// Everything of a server that must not be on disk afterwards.
    static let needles = [
        oldSecret, importSecret, formSecret, pasteSecret, "Vault-K9X2", "vault-server-k9x2", "K9X2 ARGUMENT",
        "Notes-N7Q1", "notes-server-n7q1", "Form-F3W8", "form-server-f3w8", "paste-server-p5t6",
    ]

    /// The app's parts that matter here, real: the servers file and the database in one
    /// data folder, the preferences, the directory and Settings. The servers' store is
    /// reached through a gate.
    @MainActor
    struct Fixture {
        let sandbox: LiveSandbox
        let harness = Harness()
        let defaults: UserDefaults
        let file: ServerFileStore
        let gated: GatedServerStore
        let directory: ServerDirectory
        let session: AppSession
        let settings: SettingsViewModel

        init() async throws {
            sandbox = try LiveSandbox()
            defaults = InMemoryDefaults(suite: sandbox.suiteName)
            let database = try await AppDatabase.open(at: sandbox.databaseURL)
            file = ServerFileStore(fileURL: sandbox.serverFile, permissions: database.toolPermissions)
            gated = GatedServerStore(file)
            directory = ServerDirectory(
                store: gated,
                permissions: file,
                manager: .scripted(harness.launcher),
                launchRecords: .defaults(defaults)
            )
            var environment = harness.environment
            environment.servers = directory
            environment.eraser = AppDataEraser(database: database.eraser, servers: file)
            session = AppSession(environment: environment, pasteboard: harness.pasteboard)
            settings = session.makeSettings()
            await settings.load()

            // What is there before: a server with a secret, one of its tools set to always
            // allow, and the hash of what it starts in preferences.
            try await directory.add(ServerDeletionTests.old)
            try await file.setPermissionMode(.alwaysAllow, forTool: ServerDeletionTests.tool("echo"))
            #expect(try sandbox.filesContaining(ServerDeletionTests.oldSecret) == ["Database/mcp.json"])
            #expect(try sandbox.count("mcp_tool_permissions") == 1)
            #expect(try sandbox.preferencesDump().contains(ServerDeletionTests.old.launchFingerprint))
        }

        /// What is wrong with the disk as a place that holds nothing of any server.
        func leftovers() throws -> [String] {
            var found: [String] = []
            for needle in ServerDeletionTests.needles {
                found += try sandbox.filesContaining(needle).map { "\(needle) in \($0)" }
            }
            let preferences = try sandbox.preferencesDump()
            found += ServerDeletionTests.needles.filter { preferences.contains($0) }.map { "\($0) in preferences" }
            if preferences.contains("mcpServerLaunchFingerprints") { found.append("hashes in preferences") }
            if try sandbox.files().contains(where: { $0.contains("mcp.json") }) { found.append("the servers file") }
            if try sandbox.count("mcp_tool_permissions") != 0 { found.append("a tool's permission") }
            return found
        }

        func deleteEverything() {
            settings.request(.deleteEverything)
            settings.confirmPendingAction()
        }
    }

    static func tool(_ name: String) -> MCPToolDescriptor.ID {
        MCPToolDescriptor.ID(serverID: old.id, name: name)
    }

    @Test(
        "A save held on its way to the file, and everything waiting behind it, leaves nothing after Delete everything"
    )
    func saveUnderWay() async throws {
        let fixture = try await Fixture()
        let servers = fixture.settings.servers

        // An import is on its way to the file: it has reached the store, and waits there.
        fixture.gated.holdChanges()
        servers.beginImport()
        servers.importText = Self.imported
        servers.runImport()
        await eventually("the import reached the store") { fixture.gated.waiting == 1 }

        // Behind it, in this window: the form, a switch, a tool set to always allow.
        servers.beginAdding()
        servers.draft.name = "Form-F3W8"
        servers.draft.command = "form-server-f3w8"
        servers.draft.addVariable()
        servers.draft.variables[0].name = "FORM_KEY"
        servers.draft.variables[0].value = Self.formSecret
        servers.saveDraft()
        servers.setEnabled(false, for: Self.old.id)
        servers.setPermission(.alwaysAllow, for: Self.tool("search"))
        // And in a second Settings window: a pasted command line.
        let second = fixture.session.makeSettings().servers
        second.beginImport()
        second.importText = Self.pasted
        second.runImport()
        #expect(second.isImporting)

        fixture.deleteEverything()
        // The deletion waits for the save that is under way. Nothing has been deleted,
        // and nothing more has been written.
        for _ in 0..<200 { await Task.yield() }
        #expect(fixture.settings.isDeleting)
        #expect(try fixture.sandbox.filesContaining(Self.oldSecret) == ["Database/mcp.json"])
        #expect(try fixture.sandbox.filesContaining(Self.importSecret).isEmpty)

        fixture.gated.release()
        await fixture.settings.deleteTask?.value
        #expect(fixture.settings.statusMessage == PrivacyAction.deleteEverything.doneMessage)
        #expect(try fixture.leftovers() == [])

        // Every change that was asked for has had its turn by now, and none wrote.
        await servers.saveTask?.value
        await second.saveTask?.value
        #expect(try fixture.leftovers() == [])
        #expect(fixture.directory.entries.isEmpty)
        #expect(fixture.directory.alwaysAllowed.isEmpty)
        #expect(await fixture.directory.manager.configurations.isEmpty)
        // The ones that were dropped say so, and nothing is left saying it is being saved.
        #expect(!servers.isImporting)
        #expect(!second.isImporting)
        #expect(second.errorMessage == MCPSettingsViewModel.deletedMeanwhile)
        #expect(servers.errorMessage == MCPSettingsViewModel.deletedMeanwhile)
        #expect(servers.isEditorPresented, "the form that was not saved is still open")

        // What the user does after the deletion is done as usual.
        second.runImport()
        await second.saveTask?.value
        #expect(second.errorMessage == nil)
        #expect(fixture.directory.servers.map(\.command) == ["paste-server-p5t6"])
        #expect(try fixture.sandbox.filesContaining(Self.pasteSecret) == ["Database/mcp.json"])
        #expect(try fixture.sandbox.filesContaining(Self.oldSecret).isEmpty)
    }

    @Test("A reading of the file that was under way does not bring the servers, or their hashes, back")
    func readingUnderWay() async throws {
        let fixture = try await Fixture()
        // The file's folder changed (an edit made outside the app), and the directory is
        // reading: it has the servers in its hands, and has not acted on them yet.
        fixture.gated.holdNextReading()
        let reading = Task { await fixture.directory.reload() }
        await eventually("the reading has read") { fixture.gated.waiting == 1 }

        fixture.deleteEverything()
        // The deletion removes the file and the rows, and then waits for that reading.
        await eventually("the file is gone") {
            !FileManager.default.fileExists(atPath: fixture.sandbox.serverFile.path(percentEncoded: false))
        }
        for _ in 0..<200 { await Task.yield() }
        #expect(fixture.settings.isDeleting)

        fixture.gated.release()
        await reading.value
        await fixture.settings.deleteTask?.value
        #expect(fixture.settings.statusMessage == PrivacyAction.deleteEverything.doneMessage)
        // What the older reading read was read again after it, and is gone everywhere:
        // from Settings, from the manager, and from preferences.
        #expect(fixture.directory.entries.isEmpty)
        #expect(fixture.directory.grantsRevoked.isEmpty)
        #expect(await fixture.directory.manager.configurations.isEmpty)
        #expect(try fixture.leftovers() == [])
    }

    @Test("A change asked for while the deletion runs is not made")
    func askedDuringTheDeletion() async throws {
        let fixture = try await Fixture()
        let servers = fixture.settings.servers
        // The deletion is held at its last step, reading the servers again.
        fixture.gated.holdNextReading()
        fixture.deleteEverything()
        await eventually("the deletion is reading") { fixture.gated.waiting == 1 }
        #expect(fixture.settings.isDeleting)

        servers.beginImport()
        servers.importText = Self.imported
        servers.runImport()
        #expect(servers.isImporting)

        fixture.gated.release()
        await fixture.settings.deleteTask?.value
        await servers.saveTask?.value
        #expect(!servers.isImporting)
        #expect(servers.errorMessage == MCPSettingsViewModel.deletedMeanwhile)
        #expect(servers.importReport == nil)
        #expect(try fixture.leftovers() == [])
        // The text is still in the sheet: adding it now, after the deletion, adds it.
        servers.runImport()
        await servers.saveTask?.value
        #expect(servers.importReport?.summary == "Added 1 server: Notes-N7Q1.")
        #expect(try fixture.sandbox.filesContaining(Self.importSecret) == ["Database/mcp.json"])
    }

    @Test("Always Allow answered as everything is deleted is not left behind, in either order")
    func grantAndDeletion() async throws {
        // Answered just before: saved, and deleted with the rest.
        var fixture = try await Fixture()
        try await fixture.directory.permissions.allowAlways(
            Self.tool("add"),
            ofServerLaunching: Self.old.launchFingerprint
        )
        #expect(try fixture.sandbox.count("mcp_tool_permissions") == 2)
        fixture.deleteEverything()
        await fixture.settings.deleteTask?.value
        #expect(try fixture.leftovers() == [])

        // Answered just after: there is no server to grant to.
        fixture = try await Fixture()
        fixture.deleteEverything()
        await fixture.settings.deleteTask?.value
        await #expect(throws: MCPServerStoreError.grantRefused) {
            try await fixture.directory.permissions.allowAlways(
                Self.tool("add"),
                ofServerLaunching: Self.old.launchFingerprint
            )
        }
        #expect(try fixture.leftovers() == [])
    }
}
