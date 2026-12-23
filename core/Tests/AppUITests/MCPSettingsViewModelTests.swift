import AgentTools
import AppCore
import Foundation
import MCPClient
import MCPTestSupport
import Persistence
import Synchronization
import Testing

@testable import AppUI

/// A server store, and the saved permissions of servers' tools, that fail on request.
final class FlakyServerStore: MCPServerStore, ServerToolPermissionCatalog {
    let inner = InMemoryMCPServerStore()
    private let failing = Mutex<Set<String>>([])

    /// The operations that fail from now on: "servers", "save", "remove", "permission".
    func fail(_ operations: String...) {
        failing.withLock { $0 = Set(operations) }
    }

    private func check(_ operation: String) throws {
        if failing.withLock({ $0.contains(operation) }) { throw FakeFailure() }
    }

    let fileURL: URL? = nil

    func list() async -> MCPServerList { await inner.list() }

    func saveServer(_ server: MCPServerConfiguration) async throws {
        try check("save")
        try await inner.saveServer(server)
    }

    func addServers(_ additions: [MCPServerAddition]) async throws -> [MCPServerAddition.Outcome] {
        try check("save")
        return try await inner.addServers(additions)
    }

    func replaceServer(named name: String, with server: MCPServerConfiguration) async throws {
        try check("save")
        try await inner.replaceServer(named: name, with: server)
    }

    func removeAll() async throws { await inner.removeAll() }

    func reload() async {}

    func removePermissions(ofServer serverID: UUID) async throws {
        try check("revoke")
        await inner.removePermissions(ofServer: serverID)
    }

    func removeServer(_ id: UUID) async throws {
        try check("remove")
        await inner.removeServer(id)
    }

    func serverChanges() -> AsyncStream<Void> { inner.serverChanges() }

    func permissionMode(forTool tool: MCPToolDescriptor.ID) async throws -> PermissionMode {
        await inner.permissionMode(forTool: tool)
    }

    func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) async throws {
        try check("permission")
        await inner.setPermissionMode(mode, forTool: tool)
    }

    func toolsWithAlwaysAllow() async throws -> Set<MCPToolDescriptor.ID> {
        await inner.toolsWithAlwaysAllow()
    }

    func toolPermissionChanges() -> AsyncStream<Void> { inner.toolPermissionChanges() }
}

/// An eraser that does to the servers what the real one does: "Delete everything" removes
/// them, and the permissions of their tools with them.
struct ServerEraser: DataEraser {
    let store: InMemoryMCPServerStore

    func deleteAllChats() async throws {}
    func deleteAllAnalytics() async throws {}

    func deleteEverything() async throws {
        for server in await store.servers() {
            await store.removeServer(server.id)
        }
    }
}

@MainActor
@Suite("MCP server settings", .hangBackstop)
struct MCPSettingsViewModelTests {
    let harness = Harness()
    let model: MCPSettingsViewModel
    static let locale = Locale(identifier: "en_US")

    /// Two tools, as a scripted server lists them.
    static let twoTools = ScriptedServer(tools: [
        ScriptedServer.tool("read_note", title: "Read Note", description: "Reads a note by its title."),
        ScriptedServer.tool(
            "write_note",
            description: "Writes a note.",
            properties: ["title": ["type": "string"], "text": ["type": "string"]],
            required: ["title", "text"]
        ),
    ])

    init() {
        model = MCPSettingsViewModel(environment: harness.environment, locale: Self.locale)
    }

    private var manager: MCPServerManager { harness.servers.manager }

    /// Saves a server as configured and waits until the directory and the manager know it.
    private func seed(_ server: MCPServerConfiguration, script: ScriptedServer = ScriptedServer()) async {
        harness.launcher.setScript(script, for: server.command)
        try? await harness.serverStore.saveServer(server)
        await harness.servers.loaded()
        await harness.servers.reload()
    }

    /// Tests the server and waits until the list shows how that ended.
    private func test(_ id: UUID, until state: ServerMark.State) async {
        model.test(id)
        await model.testTasks[id]?.value
        await eventually { self.row(id)?.state == state }
    }

    private func row(_ id: UUID) -> MCPSettingsViewModel.ServerRow? {
        model.rows.first { $0.id == id }
    }

    private func stored(_ id: UUID) async -> MCPServerConfiguration? {
        await harness.serverStore.servers().first { $0.id == id }
    }

    // MARK: Adding and editing

    @Test("Adding a server saves it, hands it to the manager, and selects it")
    func add() async throws {
        await harness.servers.loaded()
        #expect(model.emptyMessage == MCPSettingsViewModel.emptyMessage)
        #expect(model.fileProblem == nil)
        #expect(model.rows.isEmpty)

        model.beginAdding()
        #expect(model.isEditorPresented)
        #expect(model.draft.title == "Add Server")
        model.draft.name = "  Files "
        model.draft.command = #"npx -y @example/server "/path with space""#
        model.draft.addArgument()
        model.draft.arguments[0].text = "--verbose mode"
        model.draft.addVariable()
        model.draft.variables[0].name = "API_KEY"
        model.draft.variables[0].value = " secret value "
        model.saveDraft()
        // Saving twice before the first has finished still saves one server.
        model.saveDraft()
        await model.saveTask?.value

        #expect(!model.isEditorPresented)
        #expect(model.editorMessage == nil)
        let saved = await harness.serverStore.servers()
        #expect(saved.count == 1)
        let server = try #require(saved.first)
        #expect(server.name == "Files")
        #expect(server.command == "npx")
        #expect(server.arguments == ["-y", "@example/server", "/path with space", "--verbose mode"])
        #expect(server.environment == ["API_KEY": " secret value "])
        #expect(server.isEnabled)
        #expect(server.disabledTools.isEmpty)

        // The directory has read it back, so the manager has it before any chat's next turn.
        #expect(harness.servers.servers == [server])
        #expect(await manager.configurations == [server])
        #expect(harness.launcher.launches.isEmpty, "Adding a server starts nothing")

        // It is selected, and the result of the split is there to see.
        #expect(model.selection == server.id)
        #expect(model.selectedServer == server)
        #expect(model.selectedSplitNote == "The command line was split into a program and 3 arguments.")
        #expect(model.selectedArguments == ["-y", "@example/server", "/path with space", "--verbose mode"])
        #expect(model.selectedVariableNames == ["API_KEY"])
        #expect(model.emptyMessage == nil)
        #expect(model.rows.map(\.name) == ["Files"])
        #expect(model.rows[0].statusText == "Not started")
        #expect(model.rows[0].state == .unchecked)
        #expect(model.rows[0].isEnabled)

        // With nothing selected, there is nothing to show.
        model.selection = nil
        #expect(model.selectedServer == nil)
        #expect(model.selectedArguments.isEmpty)
        #expect(model.selectedVariableNames.isEmpty)
        #expect(model.selectedSplitNote == nil)
    }

    @Test("Editing keeps the server's place, its switches and its command, also one with a space in it")
    func edit() async throws {
        let first = MCPServerConfiguration(
            name: "Notes",
            command: "/Applications/My App/notes-server",
            arguments: ["--root", "/path with space", ""],
            environment: ["ZED": "26", "API_KEY": "secret"],
            isEnabled: false,
            disabledTools: ["write_note"]
        )
        await seed(first)
        let second = await harness.addServer("Other")

        model.beginEditing(UUID())
        #expect(!model.isEditorPresented, "A server that is not there cannot be edited")

        model.beginEditing(first.id)
        #expect(model.isEditorPresented)
        #expect(model.draft.title == "Edit Server")
        #expect(model.draft.command == "'/Applications/My App/notes-server'")
        #expect(model.draft.arguments.map(\.text) == ["--root", "/path with space", ""])
        #expect(model.draft.variables.map(\.name) == ["API_KEY", "ZED"])
        model.cancelEditing()
        #expect(!model.isEditorPresented)
        #expect(model.saveTask == nil)

        // Only the name is changed: nothing else moves, and nothing was split.
        model.beginEditing(first.id)
        model.draft.name = "Notebook"
        model.saveDraft()
        await model.saveTask?.value
        // The name is the server's identity, so with another name it is another server,
        // in the same place.
        var expected = first
        expected.name = "Notebook"
        expected.id = MCPServerIdentity.id(forName: "Notebook")
        #expect(expected.id != first.id)
        #expect(await harness.serverStore.servers() == [expected, second])
        #expect(model.selection == expected.id)
        #expect(model.selectedSplitNote == nil)
        #expect(model.selectedArguments == ["--root", "/path with space", "\"\""])
        #expect(model.selectedVariableNames == ["API_KEY", "ZED"])

        // A command line typed over the command goes in front of the arguments.
        model.beginEditing(expected.id)
        model.draft.command = "uvx notes-server"
        model.draft.removeVariable(model.draft.variables[0].id)
        model.saveDraft()
        await model.saveTask?.value
        expected.command = "uvx"
        expected.arguments = ["notes-server", "--root", "/path with space", ""]
        expected.environment = ["ZED": "26"]
        #expect(await stored(expected.id) == expected)
        #expect(model.selectedSplitNote == "The command line was split into a program and 1 argument.")

        // The note is about that server, and goes when it is saved again without a split.
        model.select(second.id)
        #expect(model.selectedSplitNote == nil)
        model.select(expected.id)
        #expect(model.selectedSplitNote != nil)
        model.beginEditing(expected.id)
        model.saveDraft()
        await model.saveTask?.value
        #expect(await stored(expected.id) == expected)
        #expect(model.selectedSplitNote == nil)
    }

    @Test("A sheet with something wrong in it says what, stays open, and saves nothing")
    func validation() async {
        await harness.servers.loaded()
        model.beginAdding()
        model.saveDraft()
        #expect(model.draftProblem == "Give the server a name.")
        #expect(model.editorMessage == "Give the server a name.")

        model.draft.name = "Files"
        model.saveDraft()
        #expect(model.draftProblem == "Enter the command that starts the server.")

        model.draft.command = #"npx -y "unfinished"#
        model.saveDraft()
        #expect(model.draftProblem == "The command has a quote that is not closed.")

        model.draft.command = "npx"
        model.draft.addVariable()
        model.draft.variables[0].value = "orphan"
        model.saveDraft()
        #expect(model.draftProblem == "An environment variable has a value but no name.")

        #expect(model.isEditorPresented)
        #expect(model.saveTask == nil)
        #expect(await harness.serverStore.servers().isEmpty)

        // Opening the sheet again starts clean; a valid sheet clears the problem.
        model.beginAdding()
        #expect(model.draftProblem == nil)
        model.draft.name = "Files"
        model.draft.command = "npx"
        model.saveDraft()
        #expect(model.draftProblem == nil)
        await model.saveTask?.value
        #expect(await harness.serverStore.servers().map(\.name) == ["Files"])
        #expect(model.selectedSplitNote == nil)

        // What the sheet's own fields let through is still held to the check every way
        // into the file shares: a null character cannot be given to a command.
        model.beginAdding()
        model.draft.name = "Notes"
        model.draft.command = "notes-server"
        model.draft.addArgument()
        model.draft.arguments[0].text = "vault\0name"
        model.saveDraft()
        await model.saveTask?.value
        #expect(model.draftProblem == "A value has a null character in it, which a command cannot be given.")
        #expect(model.isEditorPresented)
        #expect(await harness.serverStore.servers().map(\.name) == ["Files"])
    }

    // MARK: Importing

    @Test("Importing adds the servers in the order of the JSON, selects the first, and reports")
    func importServers() async throws {
        let existing = await harness.addServer("git")
        model.beginImport()
        #expect(model.isImportPresented)
        #expect(model.importReport == nil)
        model.importText = """
            {"mcpServers": {
              "zeta": {"command": "npx", "args": ["-y", "@example/server", 8080], "env": {"DEBUG": true}},
              "remote": {"url": "example.test/mcp"},
              "git": {"command": "/Applications/My App/git server"},
              "broken": {"command": "run", "args": [null]}
            }}
            """
        // Before anything is saved, the sheet says that the pasted "git" would take the
        // place of the one there is. Nothing is said of a server whose name is free.
        #expect(
            model.pastePreview.remarks == [
                "git": "There is already a server named \"git\", set up differently. Adding puts this one in its place."
            ]
        )
        model.runImport()
        #expect(model.isImporting)
        // A second press while the first is being saved adds nothing more.
        model.runImport()
        await model.saveTask?.value
        #expect(!model.isImporting)

        let saved = await harness.serverStore.servers()
        // A name tells a server apart, so the pasted "git" takes the place of the one there was.
        #expect(saved.map(\.name) == ["git", "zeta"])
        let zeta = saved[1]
        #expect(zeta.command == "npx")
        #expect(zeta.arguments == ["-y", "@example/server", "8080"])
        #expect(zeta.environment == ["DEBUG": "true"])
        #expect(zeta.isEnabled)
        // An imported command is one program: it is not split.
        #expect(saved[0].command == "/Applications/My App/git server")
        #expect(saved[0].id == existing.id)
        #expect(Set(await manager.configurations) == Set(saved))

        let report = try #require(model.importReport)
        #expect(report.summary == "Added 2 servers: zeta, git.")
        #expect(report.notes.count == 3)
        #expect(report.notes[0] == "remote: " + ServerImport.notSupportedExplanation)
        #expect(report.notes[1].hasPrefix("broken: It was skipped: "))
        #expect(report.notes[2] == "\"git\" took the place of the server that had that name.")
        #expect(model.selection == zeta.id)
        #expect(model.importText.isEmpty, "The same text is not imported twice by pressing again")
        #expect(model.errorMessage == nil)

        // Pressing Import with nothing to read says so.
        model.runImport()
        #expect(model.importReport?.summary == ServerPaste.Problem.empty.message)
        #expect(await harness.serverStore.servers().count == 2)

        model.finishImport()
        #expect(!model.isImportPresented)
        // Opening the sheet again starts clean.
        model.importText = "left over"
        model.beginImport()
        #expect(model.importText.isEmpty)
        #expect(model.importReport == nil)
    }

    // MARK: Adding the same thing twice

    static let twoServers = """
        {"mcpServers": {
          "alpha": {"command": "alpha-server", "args": ["--stdio"], "env": {"ALPHA_KEY": "one"}},
          "beta": {"command": "beta-server"}
        }}
        """

    /// A model over a directory that reads the store only when the test says, so that the
    /// test can change the store behind what the sheet shows.
    private func makeUnfollowed() async -> (
        model: MCPSettingsViewModel, store: FlakyServerStore, servers: ServerDirectory
    ) {
        let store = FlakyServerStore()
        let servers = ServerDirectory(store: store, permissions: store, manager: .scripted(harness.launcher))
        var environment = harness.environment
        environment.servers = servers
        await servers.reload()
        return (MCPSettingsViewModel(environment: environment, locale: Self.locale), store, servers)
    }

    @Test("Adding the same text twice adds its servers once, and the sheet says beforehand that they are there")
    func importTwice() async throws {
        await harness.servers.loaded()
        model.beginImport()
        model.importText = Self.twoServers
        #expect(model.pastePreview.remarks.isEmpty)
        model.runImport()
        await model.saveTask?.value
        #expect(model.importReport?.summary == "Added 2 servers: alpha, beta.")
        let saved = await harness.serverStore.servers()
        #expect(saved.map(\.name) == ["alpha", "beta"])

        // The same text again. Before anything is pressed, the sheet says what adding would do.
        model.importText = Self.twoServers
        let there = "Already there, set up the same. Adding changes nothing."
        #expect(model.pastePreview.remarks == ["alpha": there, "beta": there])
        let before = model.saveTask
        model.runImport()
        // Nothing was asked of the store at all.
        #expect(model.saveTask == before)
        #expect(!model.isImporting)
        #expect(model.importReport?.summary == "No server was added.")
        #expect(
            model.importReport?.notes == [
                "\"alpha\" was already there, set up the same. Nothing was changed.",
                "\"beta\" was already there, set up the same. Nothing was changed.",
            ]
        )
        #expect(model.importText.isEmpty)
        #expect(await harness.serverStore.servers() == saved)

        // The switches are the user's own in Settings. Text that does not mention them
        // describes the same server, whatever was switched since.
        var alpha = saved[0]
        alpha.isEnabled = false
        alpha.disabledTools = ["purge"]
        try await harness.serverStore.saveServer(alpha)
        await eventually { self.harness.servers.server(alpha.id) == alpha }
        model.importText = Self.twoServers
        #expect(model.pastePreview.remarks["alpha"] == there)
        model.runImport()
        #expect(await harness.serverStore.servers().first == alpha)
        // Text that does mention one, differently, describes a different server.
        model.importText =
            #"{"alpha": {"command": "alpha-server", "args": ["--stdio"], "env": {"ALPHA_KEY": "one"}, "disabled": false}}"#
        #expect(model.pastePreview.remarks["alpha"]?.hasPrefix("There is already a server named \"alpha\"") == true)
        model.runImport()
        await model.saveTask?.value
        #expect(model.importReport?.summary == "Added 1 server: alpha.")
        #expect(model.importReport?.notes == ["\"alpha\" took the place of the server that had that name."])
        let replaced = await harness.serverStore.servers().first
        #expect(replaced?.isEnabled == true)
        #expect(replaced?.disabledTools == ["purge"], "the switch the text did not mention is kept")
    }

    @Test("An import that failed saved nothing, and trying again adds every server once")
    func importAgainAfterAFailure() async throws {
        let (model, store, servers) = await makeFlaky()
        model.beginImport()
        model.importText = Self.twoServers
        store.fail("save")
        model.runImport()
        await model.saveTask?.value
        #expect(model.errorMessage == MCPSettingsViewModel.importFailure)
        #expect(model.importReport == nil)
        #expect(!model.isImporting)
        #expect(model.importText == Self.twoServers, "the text stays, to be added again")
        // All or none: not the first of the two either.
        #expect(await store.inner.servers().isEmpty)

        store.fail()
        model.runImport()
        await model.saveTask?.value
        #expect(model.errorMessage == nil)
        #expect(model.importReport?.summary == "Added 2 servers: alpha, beta.")
        #expect(await store.inner.servers().map(\.name) == ["alpha", "beta"])
        #expect(servers.servers.map(\.name) == ["alpha", "beta"])

        // And once more, by mistake: still two.
        model.importText = Self.twoServers
        model.runImport()
        #expect(await store.inner.servers().map(\.name) == ["alpha", "beta"])
    }

    @Test("A command line pasted twice is the same server, not a second one under a numbered name")
    func pasteTwice() async throws {
        await harness.servers.loaded()
        let line = "env VAULT_KEY=abc /opt/tools/vault-server --root \"/My Vault\""
        model.beginImport()
        model.importText = line
        #expect(model.pastePreview.servers.map(\.name) == ["vault"])
        #expect(model.pastePreview.remarks.isEmpty)
        model.runImport()
        await model.saveTask?.value
        #expect(model.importReport?.summary == "Added 1 server: vault.")

        // Pasted again: it is the server that is there, under the name it has.
        model.importText = line
        #expect(model.pastePreview.servers.map(\.name) == ["vault"])
        #expect(model.pastePreview.remarks == ["vault": "Already there, set up the same. Adding changes nothing."])
        model.runImport()
        #expect(model.importReport?.summary == "No server was added.")
        #expect(await harness.serverStore.servers().map(\.name) == ["vault"])

        // Also when the user has since given it a name of their own.
        var renamed = try #require(await harness.serverStore.servers().first)
        renamed.name = "My Vault"
        try await harness.serverStore.replaceServer(named: "vault", with: renamed)
        await eventually { self.harness.servers.servers.map(\.name) == ["My Vault"] }
        model.importText = line
        #expect(model.pastePreview.servers.map(\.name) == ["My Vault"])
        model.runImport()
        #expect(await harness.serverStore.servers().map(\.name) == ["My Vault"])

        // Another server of the same kind, started differently, is another server. Its
        // made name is numbered, and the sheet says so before it is added.
        try await harness.serverStore.saveServer(MCPServerConfiguration(name: "vault", command: "something-else"))
        await eventually { self.harness.servers.servers.count == 2 }
        model.importText = "/opt/tools/vault-server --root /Another"
        #expect(model.pastePreview.servers.map(\.name) == ["vault 2"])
        #expect(
            model.pastePreview.remarks
                == ["vault 2": "There is already a different server named \"vault\", so this one is named \"vault 2\"."]
        )
        model.runImport()
        await model.saveTask?.value
        #expect(model.importReport?.summary == "Added 1 server: vault 2.")
        #expect(await harness.serverStore.servers().map(\.name) == ["My Vault", "vault", "vault 2"])
    }

    @Test("A server that appeared under a pasted name since the sheet was read is not written over")
    func importOverAServerNotSeen() async throws {
        let (model, store, servers) = await makeUnfollowed()
        model.beginImport()
        model.importText = Self.twoServers
        // The sheet shows two new servers.
        #expect(model.pastePreview.remarks.isEmpty)
        // Meanwhile a server called "beta" is written into the file by someone else, set
        // up differently. The sheet has not heard of it.
        let theirs = MCPServerConfiguration(name: "beta", command: "their-beta", environment: ["THEIR_KEY": "kept"])
        try await store.inner.saveServer(theirs)
        #expect(servers.entries.isEmpty)

        model.runImport()
        await model.saveTask?.value
        // "alpha" was added. "beta" is theirs, exactly as it was.
        #expect(await store.inner.servers().map(\.name) == ["beta", "alpha"])
        #expect(await store.inner.servers().first == theirs)
        #expect(model.importReport?.summary == "Added 1 server: alpha.")
        #expect(model.importReport?.notes.count == 1)
        #expect(
            model.importReport?.notes.first?.hasPrefix("A server named \"beta\" was added or changed since") == true
        )
        // The text is still there, and the sheet now shows what adding would do.
        #expect(model.importText == Self.twoServers)
        #expect(model.pastePreview.remarks["alpha"] == "Already there, set up the same. Adding changes nothing.")
        #expect(model.pastePreview.remarks["beta"]?.contains("Adding puts this one in its place.") == true)
        #expect(model.selection == MCPServerIdentity.id(forName: "alpha"))

        // Having been shown that, adding does replace it.
        model.runImport()
        await model.saveTask?.value
        #expect(await store.inner.servers().first?.command == "beta-server")
        #expect(model.importReport?.notes.contains("\"beta\" took the place of the server that had that name.") == true)
    }

    @Test(
        "The form refuses a name added directly to mcp.json while open",
        arguments: ["outside", "local"],
        [false, true]
    )
    func formWithExternalName(command: String, noticed: Bool) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "ServerForm-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ServerFileStore(fileURL: file)
        var environment = harness.environment
        environment.servers = ServerDirectory(store: store, permissions: store, manager: .scripted(harness.launcher))
        await environment.servers.reload()
        let model = MCPSettingsViewModel(environment: environment)
        model.beginAdding()
        model.draft.name = "Notes"
        model.draft.command = "local"

        let external = #"{"mcpServers":{"Notes":{"command":"\#(command)","custom":true}}}"#
        try Data(external.utf8).write(to: file)
        if noticed {
            await store.reload()
            await environment.servers.reload()
        }
        #expect(model.rows.isEmpty == !noticed)
        model.saveDraft()
        await model.saveTask?.value
        #expect(model.editorMessage == MCPServerStoreError.nameTaken("Notes").message)
        #expect(model.isEditorPresented)
        #expect(try String(contentsOf: file, encoding: .utf8) == external)
    }

    @Test("Pasting and then editing preserves explicit names, surrounding whitespace and server identities")
    func importNamesWithWhitespace() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "ServerNames-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ServerFileStore(fileURL: file)
        var environment = harness.environment
        environment.servers = ServerDirectory(store: store, permissions: store, manager: .scripted(harness.launcher))
        await environment.servers.reload()
        let model = MCPSettingsViewModel(environment: environment)
        model.beginImport()
        model.importText = #"{"notes":{"command":"one"}," notes ":{"command":"two"}}"#
        #expect(model.pastePreview.servers.map(\.name) == ["notes", " notes "])
        model.runImport()
        await model.saveTask?.value
        let plain = MCPServerConfiguration(name: "notes", command: "one")
        var padded = MCPServerConfiguration(name: " notes ", command: "two")
        #expect(await store.servers() == [plain, padded])
        #expect(plain.id != padded.id)

        model.beginEditing(padded.id)
        #expect(model.draft.name == padded.name)
        padded.command = "updated"
        model.draft.command = padded.command
        model.saveDraft()
        await model.saveTask?.value
        #expect(model.editorMessage == nil)
        #expect(model.selection == padded.id)
        #expect(await ServerFileStore(fileURL: file).servers() == [plain, padded])
    }

    @Test("The form only ever adds a new server: a name taken since it was checked is not written over")
    func formOverAServerNotSeen() async throws {
        let (model, store, _) = await makeUnfollowed()
        let theirs = MCPServerConfiguration(name: "Notes", command: "their-notes", environment: ["THEIR_KEY": "kept"])
        model.beginAdding()
        model.draft.name = "Notes"
        model.draft.command = "my-notes"
        // The name is free as far as the sheet knows. Then it is taken, outside the app.
        try await store.inner.saveServer(theirs)
        model.saveDraft()
        #expect(model.draftProblem == nil)
        await model.saveTask?.value
        #expect(model.editorMessage == "There is already a server named \"Notes\".")
        #expect(model.isEditorPresented)
        #expect(await store.inner.servers() == [theirs])

        // Saving a sheet again after it was saved is not a clash with itself: the server
        // is there once, and the sheet closes.
        model.beginAdding()
        model.draft.name = "Files"
        model.draft.command = "files-server"
        model.saveDraft()
        await model.saveTask?.value
        #expect(!model.isEditorPresented)
        model.beginAdding()
        model.draft.name = "Files"
        model.draft.command = "files-server"
        model.saveDraft()
        #expect(model.draftProblem == nil)
        await model.saveTask?.value
        #expect(!model.isEditorPresented)
        #expect(await store.inner.servers().map(\.name) == ["Notes", "Files"])
        // The same name with something else in the sheet is a clash, as before.
        model.beginAdding()
        model.draft.name = "Files"
        model.draft.command = "another-files-server"
        model.saveDraft()
        #expect(model.draftProblem == "There is already a server named \"Files\".")
    }

    @Test("A paste under the name of an entry the app leaves alone is left out, and one over a broken entry says so")
    func importOverUnusableEntries() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "ServerImportTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "mcp.json")
        let original = #"{"mcpServers": {"remote": {"url": "example.invalid/mcp"}, "broken": {"args": ["x"]}}}"#
        try Data(original.utf8).write(to: file)
        let store = ServerFileStore(fileURL: file)
        var environment = harness.environment
        environment.servers = ServerDirectory(store: store, permissions: store, manager: .scripted(harness.launcher))
        let model = MCPSettingsViewModel(environment: environment, locale: Self.locale)
        await model.run()

        model.beginImport()
        model.importText =
            #"{"remote": {"command": "local-remote"}, "broken": {"command": "fixed"}, "bad": {"command": "x", "env": {"A=B": "1"}}}"#
        let remarks = model.pastePreview.remarks
        #expect(
            remarks["remote"]
                == "\"remote\" is not a local server, so LocalAgent leaves its entry as it is. This server was not added."
        )
        #expect(
            remarks["broken"]
                == "There is an entry named \"broken\" that is not valid. Adding puts this server in its place."
        )
        #expect(remarks["bad"] == "The environment variable name \"A=B\" has \"=\" in it.")
        model.runImport()
        await model.saveTask?.value
        #expect(model.importReport?.summary == "Added 1 server: broken.")
        #expect(
            model.importReport?.notes == [
                "remote: " + (remarks["remote"] ?? ""),
                "\"broken\" took the place of the server that had that name.",
                "bad: The environment variable name \"A=B\" has \"=\" in it.",
            ]
        )
        #expect(await store.servers().map(\.command) == ["fixed"])
        #expect(try String(contentsOf: file, encoding: .utf8).contains("example.invalid/mcp"))
        // What could be added was, so the sheet is cleared; the report says what was not.
        #expect(model.importText.isEmpty)

        // Nothing but what is left out: nothing is asked of the store, and the text stays
        // to be corrected.
        model.importText = #"{"remote": {"command": "local-remote"}}"#
        model.runImport()
        #expect(model.importReport?.summary == "No server was added.")
        #expect(model.importReport?.notes == ["remote: " + (remarks["remote"] ?? "")])
        #expect(!model.importText.isEmpty)
    }

    @Test("JSON that cannot be read, or that lists nothing usable, imports nothing")
    func importNothing() async {
        await harness.servers.loaded()
        model.beginImport()
        model.importText = "{not json"
        model.runImport()
        #expect(model.importReport?.summary == ServerPaste.Problem.invalidJSON.message)
        #expect(model.importText == "{not json", "The text stays, to be corrected")

        model.importText = "[1, 2]"
        model.runImport()
        #expect(model.importReport?.summary == ServerPaste.parse("[1, 2]").problem?.message)
        #expect(model.importReport?.summary != nil)

        model.importText = #"{"mcpServers": {"remote": {"type": "http", "url": "example.test"}}}"#
        model.runImport()
        #expect(model.importReport?.summary == "No server understood, 1 skipped")
        #expect(model.importReport?.notes == ["remote: " + ServerImport.notSupportedExplanation])

        #expect(model.saveTask == nil)
        #expect(!model.isImporting)
        #expect(await harness.serverStore.servers().isEmpty)
        #expect(model.selection == nil)
    }

    // MARK: Switching a server on and off

    @Test("A server that is switched off is stopped by the manager, and cannot be tested")
    func enableAndDisable() async throws {
        let server = await harness.addServer("Notes", script: Self.twoTools)
        await test(server.id, until: .running)
        #expect(model.rows[0].isEnabled)

        model.setEnabled(false, for: server.id)
        await model.saveTask?.value
        #expect(await stored(server.id)?.isEnabled == false)
        #expect(await manager.status(of: server.id) == .stopped)
        await eventually { self.harness.servers.status(of: server.id) == .stopped }
        #expect(harness.launcher.transport(for: server.command)?.closeCount == 1)
        #expect(model.rows[0].isEnabled == false)
        #expect(model.rows[0].state == .off)
        #expect(model.rows[0].statusText == "Switched off")

        #expect(!model.canTest(server.id))
        model.test(server.id)
        #expect(!model.isTesting(server.id))
        #expect(harness.launcher.launches.count == 1)

        model.setEnabled(true, for: server.id)
        await model.saveTask?.value
        #expect(await stored(server.id)?.isEnabled == true)
        #expect(model.rows[0].statusText == "Not started")
        #expect(model.canTest(server.id))

        // A server that is not there is not saved into being.
        model.setEnabled(false, for: UUID())
        await model.saveTask?.value
        #expect(await harness.serverStore.servers() == [server])
        #expect(model.errorMessage == nil)
    }

    @Test("Changes are saved one after another, in the order they were made")
    func changesAreQueued() async {
        let server = await harness.addServer("Notes", script: Self.twoTools)
        model.setEnabled(false, for: server.id)
        model.setTool("write_note", isOffered: false, for: server.id)
        model.setTool("read_note", isOffered: false, for: server.id)
        model.setEnabled(true, for: server.id)
        model.setTool("read_note", isOffered: true, for: server.id)
        await model.saveTask?.value

        var expected = server
        expected.disabledTools = ["write_note"]
        #expect(await stored(server.id) == expected)
        #expect(harness.servers.servers == [expected])
    }

    // MARK: Test and Restart

    @Test("Test starts a stopped server; the list follows it to running, with its tool count")
    func testAndRestart() async throws {
        let server = await harness.addServer("Notes", script: Self.twoTools)
        let single = await harness.addServer("Single")
        model.select(server.id)
        #expect(model.testLabel(for: server.id) == "Test")
        #expect(model.canTest(server.id))
        #expect(model.toolRows == nil)
        #expect(model.toolsMessage == "Test the server to see its tools.")
        #expect(model.contextCost == nil)

        model.test(server.id)
        #expect(model.isTesting(server.id))
        #expect(!model.canTest(server.id), "One test at a time")
        model.test(server.id)
        await model.testTasks[server.id]?.value
        #expect(!model.isTesting(server.id))
        await eventually { self.row(server.id)?.state == .running }

        #expect(row(server.id)?.statusText == "Running · 2 tools")
        #expect(row(server.id)?.failureReason == nil)
        #expect(row(single.id)?.statusText == "Not started")
        #expect(harness.launcher.launches.count == 1)
        #expect(model.toolRows?.map(\.name) == ["read_note", "write_note"])
        #expect(model.toolsMessage == nil)
        #expect(model.testLabel(for: server.id) == "Restart")
        #expect(model.testLabel(for: single.id) == "Test")

        // Restart stops the process and starts another.
        let firstTransport = try #require(harness.launcher.transport(for: server.command))
        model.test(server.id)
        await model.testTasks[server.id]?.value
        #expect(harness.launcher.launches.count == 2)
        #expect(firstTransport.closeCount == 1)
        #expect(harness.launcher.transport(for: server.command) !== firstTransport)
        await eventually { self.row(server.id)?.state == .running }
        // Asking for the tools called none of them.
        #expect(harness.launcher.calls.isEmpty)

        await test(single.id, until: .running)
        #expect(row(single.id)?.statusText == "Running · 1 tool")
    }

    @Test("A server that has not answered yet shows as starting, and cannot be tested meanwhile")
    func starting() async {
        let server = await harness.addServer("Slow", script: ScriptedServer(isSilent: true))
        let manager = manager
        // A chat's turn starts it. It says nothing, so it stays starting.
        let start = Task { await manager.start(server.id) }
        await eventually { self.row(server.id)?.state == .starting }
        #expect(row(server.id)?.statusText == "Starting…")
        #expect(model.testLabel(for: server.id) == "Test")
        #expect(!model.canTest(server.id))
        model.test(server.id)
        #expect(!model.isTesting(server.id))
        #expect(model.testTasks[server.id] == nil)

        await manager.stop(server.id)
        #expect(await start.value == .stopped)
        await eventually { self.row(server.id)?.state == .unchecked }
        #expect(model.canTest(server.id))
    }

    @Test("A server that fails to start shows as failed, with the reason")
    func failedStart() async {
        let refusing = await harness.addServer("Refusing", script: ScriptedServer(startError: "No API key was given"))
        let missing = await harness.addServer("Missing")
        harness.launcher.setFailure(.launchFailed(reason: "no such program"), for: missing.command)

        await test(refusing.id, until: .failed)
        #expect(row(refusing.id)?.statusText == "Failed")
        #expect(row(refusing.id)?.failureReason == "The server refused the connection: No API key was given")
        #expect(row(refusing.id)?.errorOutput == nil, "It wrote nothing to its error stream")
        #expect(model.testLabel(for: refusing.id) == "Test")
        #expect(model.canTest(refusing.id))

        await test(missing.id, until: .failed)
        #expect(row(missing.id)?.failureReason == "The server could not be started: no such program.")

        // Tested again once the program is there, it runs.
        harness.launcher.setFailure(nil, for: missing.command)
        await test(missing.id, until: .running)
        #expect(row(missing.id)?.failureReason == nil)

        model.select(refusing.id)
        #expect(model.toolsMessage == MCPSettingsViewModel.toolsUnknownMessage)
    }

    @Test("A failed server's last lines of error output are shown while it is failed, and only then")
    func errorOutput() async throws {
        let server = await harness.addServer("Notes")
        let other = await harness.addServer("Other")
        let following = Task { await model.run() }
        await test(server.id, until: .running)
        #expect(row(server.id)?.errorOutput == nil)

        // The process writes to its error stream and ends.
        let transport = try #require(harness.launcher.transport(for: server.command))
        let lines = (1...15).map { "line \($0)" }
        transport.errorOutput = lines.joined(separator: "\n") + "\n\n"
        transport.end()
        await eventually { self.row(server.id)?.errorOutput != nil }
        #expect(row(server.id)?.state == .failed)
        #expect(row(server.id)?.failureReason == "The server's program exited by itself. What it wrote last is below.")
        #expect(row(server.id)?.errorOutput == lines.suffix(12).joined(separator: "\n"))
        #expect(row(other.id)?.errorOutput == nil)

        // Running again, it has nothing to show.
        await test(server.id, until: .running)
        await eventually { self.row(server.id)?.errorOutput == nil }

        // It fails again, and is then removed: what it wrote is forgotten with it.
        let second = try #require(harness.launcher.transport(for: server.command))
        second.errorOutput = "fatal: out of notes"
        second.end()
        await eventually { self.row(server.id)?.errorOutput == "fatal: out of notes" }
        model.requestRemoval(of: server.id)
        model.confirmRemoval()
        await model.saveTask?.value
        #expect(model.rows.map(\.id) == [other.id])

        following.cancel()
        await following.value
    }

    @Test("The last lines of a text, without the empty ones at its end")
    func lastLines() {
        #expect(ServerMark.lastLines(of: "", count: 12).isEmpty)
        #expect(ServerMark.lastLines(of: "\n \n", count: 12).isEmpty)
        #expect(ServerMark.lastLines(of: "one", count: 12) == "one")
        #expect(ServerMark.lastLines(of: "one\r\ntwo\n\nfour\n  \n", count: 12) == "one\ntwo\n\nfour")
        #expect(ServerMark.lastLines(of: "a\nb\nc\nd\n", count: 2) == "c\nd")
        #expect(ServerMark.errorOutputLineCount == 12)
    }

    // MARK: Tools

    @Test("A tool that is switched off is saved as such, and no longer counts towards the context cost")
    func toolSwitches() async throws {
        let server = await harness.addServer("Notes", script: Self.twoTools)
        model.select(server.id)
        await test(server.id, until: .running)

        let tools = try #require(harness.servers.tools[server.id])
        let rows = try #require(model.toolRows)
        #expect(rows.map(\.id) == tools.map(\.id))
        #expect(rows.map(\.title) == ["Read Note", nil])
        #expect(rows.map(\.description) == ["Reads a note by its title.", "Writes a note."])
        #expect(rows.map(\.isOffered) == [true, true])
        #expect(rows.map(\.permission) == [.ask, .ask])

        let all = ServerToolTable.approximateTokens(of: tools)
        let readOnly = ServerToolTable.approximateTokens(of: [tools[0]])
        #expect(readOnly < all)
        #expect(model.contextCost == "About \(all) tokens in every prompt (approximate)")

        model.setTool("write_note", isOffered: false, for: server.id)
        await model.saveTask?.value
        #expect(await stored(server.id)?.disabledTools == ["write_note"])
        #expect(model.toolRows?.map(\.isOffered) == [true, false])
        #expect(model.contextCost == "About \(readOnly) tokens in every prompt (approximate)")
        // The tool is still listed, and the process was left alone.
        #expect(model.toolRows?.count == 2)
        #expect(harness.launcher.launches.count == 1)
        #expect(await manager.status(of: server.id).isRunning)

        model.setTool("read_note", isOffered: false, for: server.id)
        await model.saveTask?.value
        #expect(await stored(server.id)?.disabledTools == ["read_note", "write_note"])
        #expect(model.contextCost == "No tool is offered, so nothing is added to the prompt.")

        model.setTool("write_note", isOffered: true, for: server.id)
        model.setTool("read_note", isOffered: true, for: server.id)
        await model.saveTask?.value
        #expect(await stored(server.id)?.disabledTools.isEmpty == true)
        #expect(model.contextCost == "About \(all) tokens in every prompt (approximate)")
    }

    @Test("A server with no tools says so; the cost is written with the locale's digits grouped")
    func noToolsAndCostWording() async {
        let server = await harness.addServer("Empty", script: ScriptedServer(tools: []))
        model.select(server.id)
        await test(server.id, until: .running)
        #expect(row(server.id)?.statusText == "Running · 0 tools")
        #expect(model.toolRows?.isEmpty == true)
        #expect(model.toolsMessage == "The server offers no tools.")
        #expect(model.contextCost == MCPSettingsViewModel.noCostMessage)

        #expect(
            MCPSettingsViewModel.contextCost(tokens: 1240, locale: Self.locale)
                == "About 1,240 tokens in every prompt (approximate)"
        )
        #expect(
            MCPSettingsViewModel.contextCost(tokens: 1240, locale: Locale(identifier: "de_DE"))
                == "About 1.240 tokens in every prompt (approximate)"
        )
    }

    @Test("A tool's permission is saved, shown, and revoked; entries the server no longer lists can be revoked too")
    func permissions() async throws {
        let server = await harness.addServer("Notes", script: Self.twoTools)
        let other = await harness.addServer("Other")
        func tool(_ name: String, of id: UUID = server.id) -> MCPToolDescriptor.ID {
            MCPToolDescriptor.ID(serverID: id, name: name)
        }
        // Saved earlier: a tool the server still has, one it no longer has, and another server's.
        await harness.serverStore.setPermissionMode(.alwaysAllow, forTool: tool("write_note"))
        await harness.serverStore.setPermissionMode(.alwaysAllow, forTool: tool("old_tool"))
        await harness.serverStore.setPermissionMode(.alwaysAllow, forTool: tool("echo", of: other.id))
        await harness.servers.reloadPermissions()

        #expect(model.unlistedAlwaysAllowed.isEmpty, "Nothing is selected")
        model.select(server.id)
        // Before the server has run its list is not known, so every saved entry is shown.
        #expect(model.unlistedAlwaysAllowed == [tool("old_tool"), tool("write_note")])
        #expect(model.unlistedHeading == "Tools set to always allow")

        await test(server.id, until: .running)
        #expect(model.toolRows?.map(\.permission) == [.ask, .alwaysAllow])
        #expect(model.unlistedAlwaysAllowed == [tool("old_tool")])
        #expect(model.unlistedHeading == "Set to always allow, no longer offered by the server")

        model.setPermission(.alwaysAllow, for: tool("read_note"))
        await model.saveTask?.value
        #expect(await harness.serverStore.permissionMode(forTool: tool("read_note")) == .alwaysAllow)
        #expect(model.toolRows?.map(\.permission) == [.alwaysAllow, .alwaysAllow])

        model.setPermission(.ask, for: tool("write_note"))
        model.setPermission(.ask, for: tool("old_tool"))
        await model.saveTask?.value
        #expect(await harness.serverStore.toolsWithAlwaysAllow() == [tool("read_note"), tool("echo", of: other.id)])
        #expect(model.toolRows?.map(\.permission) == [.alwaysAllow, .ask])
        #expect(model.unlistedAlwaysAllowed.isEmpty)
        #expect(model.errorMessage == nil)
    }

    // MARK: Removing

    @Test("Removing waits for confirmation, and takes the tools' permissions with the server")
    func remove() async throws {
        let server = await harness.addServer("Notes", script: Self.twoTools)
        let other = await harness.addServer("Other")
        let allowed = MCPToolDescriptor.ID(serverID: server.id, name: "write_note")
        let kept = MCPToolDescriptor.ID(serverID: other.id, name: "echo")
        await harness.serverStore.setPermissionMode(.alwaysAllow, forTool: allowed)
        await harness.serverStore.setPermissionMode(.alwaysAllow, forTool: kept)
        model.select(server.id)
        await test(server.id, until: .running)

        model.confirmRemoval()
        #expect(model.saveTask == nil, "Nothing is removed without being asked for")

        #expect(!model.isConfirmingRemoval)
        model.requestRemoval(of: server.id)
        #expect(model.pendingRemoval == server)
        #expect(model.isConfirmingRemoval)
        #expect(model.removalTitle == "Remove \"Notes\"?")
        model.cancelRemoval()
        #expect(model.pendingRemoval == nil)
        #expect(model.removalTitle == "Remove \"\"?")

        // Dismissing the dialog cancels too; presenting it is only done by asking.
        model.requestRemoval(of: server.id)
        model.isConfirmingRemoval = true
        #expect(model.pendingRemoval == server)
        model.isConfirmingRemoval = false
        #expect(model.pendingRemoval == nil)
        model.confirmRemoval()
        model.requestRemoval(of: UUID())
        #expect(model.pendingRemoval == nil)
        #expect(model.saveTask == nil)
        #expect(await harness.serverStore.servers().count == 2)

        model.requestRemoval(of: server.id)
        model.confirmRemoval()
        #expect(model.pendingRemoval == nil)
        await model.saveTask?.value

        #expect(await harness.serverStore.servers() == [other])
        #expect(await harness.serverStore.toolsWithAlwaysAllow() == [kept])
        #expect(harness.servers.alwaysAllowed == [kept])
        #expect(await manager.configurations == [other])
        #expect(harness.launcher.transport(for: server.command)?.closeCount == 1, "Its process was stopped")
        #expect(model.rows.map(\.id) == [other.id])
        #expect(model.selection == nil)
        #expect(model.selectedServer == nil)
        #expect(model.toolRows == nil)
        #expect(model.statisticsText == nil)
        #expect(model.errorMessage == nil)
    }

    // MARK: Statistics

    @Test("The calls made to the selected server since launch are read when it is selected, and on request")
    func statistics() async throws {
        let script = ScriptedServer(
            tools: [ScriptedServer.tool("echo"), ScriptedServer.tool("fail")],
            replies: ["fail": .text("It did not work.", isError: true)]
        )
        let server = await harness.addServer("Notes", script: script)

        model.refreshStatistics()
        #expect(model.statisticsTask == nil, "Nothing is selected")
        #expect(model.statisticsText == nil)

        model.select(server.id)
        #expect(model.statisticsText == nil, "Not read yet")
        await model.statisticsTask?.value
        #expect(model.statisticsText == "No calls since the app was launched.")

        // A chat calls the server's tools. Settings itself never does.
        _ = try await manager.callTool(serverID: server.id, name: "echo", arguments: [:])
        #expect(model.statisticsText == MCPSettingsViewModel.noCallsMessage, "Read when asked, not followed")
        model.refreshStatistics()
        await model.statisticsTask?.value
        let one = try #require(model.statisticsText)
        #expect(one.hasPrefix("1 call since the app was launched, none failed. Median duration "))
        #expect(one.hasSuffix(" ms.") || one.hasSuffix(" s."))

        _ = try await manager.callTool(serverID: server.id, name: "fail", arguments: [:])
        // Test and Restart read them again as well.
        await test(server.id, until: .running)
        #expect(
            model.statisticsText?.hasPrefix("2 calls since the app was launched, 1 failed. Median duration ") == true
        )
    }

    @Test("How statistics and durations are written")
    func statisticsWording() {
        typealias Statistics = MCPServerManager.CallStatistics
        func text(_ statistics: Statistics) -> String {
            MCPSettingsViewModel.statisticsText(statistics, locale: Self.locale)
        }
        #expect(text(Statistics()) == "No calls since the app was launched.")
        #expect(
            text(Statistics(callCount: 1, failureCount: 0, medianDuration: .milliseconds(340)))
                == "1 call since the app was launched, none failed. Median duration 340 ms."
        )
        #expect(
            text(Statistics(callCount: 12, failureCount: 2, medianDuration: .milliseconds(1234)))
                == "12 calls since the app was launched, 2 failed. Median duration 1.2 s."
        )
        #expect(
            text(Statistics(callCount: 1234, failureCount: 1100, medianDuration: nil))
                == "1,234 calls since the app was launched, 1,100 failed."
        )

        func duration(_ duration: Duration) -> String {
            MCPSettingsViewModel.durationText(duration, locale: Self.locale)
        }
        #expect(duration(.zero) == "0 ms")
        #expect(duration(.microseconds(400)) == "0 ms")
        #expect(duration(.milliseconds(1)) == "1 ms")
        #expect(duration(.milliseconds(340)) == "340 ms")
        #expect(duration(.microseconds(999_400)) == "999 ms")
        #expect(duration(.microseconds(999_600)) == "1.0 s")
        #expect(duration(.seconds(1)) == "1.0 s")
        #expect(duration(.milliseconds(1240)) == "1.2 s")
        #expect(duration(.seconds(75.3)) == "75.3 s")
        #expect(MCPSettingsViewModel.durationText(.milliseconds(1240), locale: Locale(identifier: "de_DE")) == "1,2 s")
    }

    // MARK: Failures of the store

    /// A model over a store that can be made to fail, with its own directory and manager.
    private func makeFlaky() async -> (model: MCPSettingsViewModel, store: FlakyServerStore, servers: ServerDirectory) {
        let store = FlakyServerStore()
        let servers = ServerDirectory(store: store, permissions: store, manager: .scripted(harness.launcher))
        var environment = harness.environment
        environment.servers = servers
        await servers.loaded()
        return (MCPSettingsViewModel(environment: environment, locale: Self.locale), store, servers)
    }

    @Test("When the store fails, a change says so in the app's words and changes nothing else")
    func storeFailures() async throws {
        let (model, store, servers) = await makeFlaky()
        let server = MCPServerConfiguration(name: "Notes", command: "notes")
        try await store.inner.saveServer(server)
        await servers.reload()
        model.select(server.id)

        // Adding: the sheet stays open with what was typed, and says why.
        store.fail("save")
        model.beginAdding()
        model.draft.name = "Files"
        model.draft.command = "npx -y server"
        model.saveDraft()
        await model.saveTask?.value
        #expect(model.errorMessage == MCPSettingsViewModel.saveFailure)
        #expect(model.editorMessage == "The server could not be saved.")
        #expect(model.errorMessage?.contains(FakeFailure.secret) == false)
        #expect(model.isEditorPresented)
        #expect(model.draft.command == "npx -y server")
        #expect(model.selection == server.id)
        #expect(model.selectedSplitNote == nil)
        #expect(await store.inner.servers() == [server])
        model.cancelEditing()

        // Switching off, and a tool's switch.
        model.setEnabled(false, for: server.id)
        model.setTool("echo", isOffered: false, for: server.id)
        await model.saveTask?.value
        #expect(model.errorMessage == MCPSettingsViewModel.saveFailure)
        #expect(model.rows.map(\.isEnabled) == [true])
        #expect(await store.inner.servers() == [server])

        // Importing: no report, and the text stays to be tried again.
        model.beginImport()
        #expect(model.errorMessage == nil, "Opening a sheet clears the last failure")
        model.importText = #"{"files": {"command": "npx"}}"#
        model.runImport()
        await model.saveTask?.value
        #expect(model.errorMessage == "The servers could not be saved.")
        #expect(model.importReport == nil)
        #expect(!model.isImporting)
        #expect(model.importText == #"{"files": {"command": "npx"}}"#)
        #expect(model.selection == server.id)

        // Removing.
        store.fail("remove")
        model.requestRemoval(of: server.id)
        model.confirmRemoval()
        await model.saveTask?.value
        #expect(model.errorMessage == "The server could not be removed.")
        #expect(model.rows.map(\.id) == [server.id])
        #expect(model.selection == server.id)

        // A tool's permission.
        store.fail("permission")
        let tool = MCPToolDescriptor.ID(serverID: server.id, name: "echo")
        model.setPermission(.alwaysAllow, for: tool)
        await model.saveTask?.value
        #expect(model.errorMessage == "The tool's permission could not be saved.")
        #expect(servers.alwaysAllowed.isEmpty)
        for message in [
            MCPSettingsViewModel.saveFailure, MCPSettingsViewModel.importFailure, MCPSettingsViewModel.removeFailure,
            MCPSettingsViewModel.permissionFailure,
        ] {
            #expect(!message.contains(FakeFailure.secret))
        }

        // The next change that works clears the message.
        store.fail()
        model.setPermission(.alwaysAllow, for: tool)
        await model.saveTask?.value
        #expect(model.errorMessage == nil)
        #expect(servers.alwaysAllowed == [tool])
        store.fail("save")
        model.setEnabled(false, for: server.id)
        await model.saveTask?.value
        #expect(model.errorMessage == MCPSettingsViewModel.saveFailure)
        store.fail()
        model.setEnabled(false, for: server.id)
        await model.saveTask?.value
        #expect(model.errorMessage == nil)
        #expect(model.rows.map(\.isEnabled) == [false])
    }

    @Test("Servers that cannot be read are reported as that, not as none")
    func loadFailure() async {
        let store = FailingServerStore()
        let servers = ServerDirectory(store: store, permissions: store, manager: .scripted(harness.launcher))
        var environment = harness.environment
        environment.servers = servers
        let model = MCPSettingsViewModel(environment: environment)
        #expect(model.emptyMessage == nil, "Nothing is said before the first read")
        await servers.loaded()
        #expect(model.fileProblem == "Line 3, column 7: A comma was expected here.")
        #expect(model.rows.isEmpty)
    }

    // MARK: Wording

    @Test("What Settings says where servers are added, and where a variable is entered")
    func wording() {
        let explanation = MCPSettingsViewModel.explanation
        #expect(
            explanation
                == "A server is a program on this Mac that LocalAgent starts. What that program does, including "
                + "using the network, is up to the program. The built-in MCP client uses local processes only."
        )
        #expect(MCPSettingsViewModel.secretsNote.contains("stored unencrypted in the file mcp.json"))
        #expect(MCPSettingsViewModel.removalMessage.contains("permissions"))
        #expect(MCPSettingsViewModel.commandNote.contains("split into the program and its arguments"))
        #expect(MCPSettingsViewModel.argumentsNote.contains("It may contain spaces."))
        #expect(MCPSettingsViewModel.toolsNote.contains("never offered"))
        #expect(MCPSettingsViewModel.importNote.contains("local programs"))
        // The examples are themselves what they are examples of.
        #expect(ServerImport.parse(MCPSettingsViewModel.importExample).entries.map(\.name) == ["files"])
        var draft = ServerDraft()
        draft.name = "Example"
        draft.command = MCPSettingsViewModel.commandExample
        #expect((try? draft.resolved())?.arguments == ["-y", "@example/server", "/path"])

        typealias State = ServerMark.State
        let symbols = [State.unchecked, .starting, .running, .failed, .off].map(\.symbolName)
        #expect(Set(symbols).count == 5)
    }

    // MARK: The Settings window

    @Test("A chat's request shows the MCP Servers tab and its server once, not again when Settings is reopened")
    func settingsRequest() async {
        let first = await harness.addServer("Notes")
        let second = await harness.addServer("Other")
        let settings = harness.session.makeSettings()
        #expect(
            SettingsTab.allCases == [.general, .models, .agent, .servers, .skills, .privacy]
        )
        #expect(settings.selectedTab == .general)

        // Nothing has been asked for.
        settings.handle(settingsRequest: settings.settingsRequest)
        #expect(settings.selectedTab == .general)
        #expect(settings.servers.selection == nil)

        harness.servers.requestSettings(for: second.id)
        #expect(settings.settingsRequest.count == 1)
        settings.handle(settingsRequest: settings.settingsRequest)
        #expect(settings.selectedTab == .servers)
        #expect(settings.servers.selection == second.id)

        // The same request does nothing more: not in this window, and not in a window
        // opened later, whose view model is new.
        settings.selectedTab = .models
        settings.servers.select(first.id)
        settings.handle(settingsRequest: settings.settingsRequest)
        #expect(settings.selectedTab == .models)
        #expect(settings.servers.selection == first.id)
        let reopened = harness.session.makeSettings()
        reopened.handle(settingsRequest: reopened.settingsRequest)
        #expect(reopened.selectedTab == .general)
        #expect(reopened.servers.selection == nil)

        // A request that names no server shows the tab and leaves the selection.
        harness.servers.requestSettings()
        settings.handle(settingsRequest: settings.settingsRequest)
        #expect(settings.selectedTab == .servers)
        #expect(settings.servers.selection == first.id)

        // Another app's servers are another matter.
        let elsewhere = Harness()
        elsewhere.servers.requestSettings()
        let other = elsewhere.session.makeSettings()
        other.handle(settingsRequest: other.settingsRequest)
        #expect(other.selectedTab == .servers)
    }

    @Test("Every tab has its own title and symbol; MCP Servers comes after Agent, and Skills after that")
    func tabs() {
        #expect(
            SettingsTab.allCases.map(\.title)
                == ["General", "Models", "Agent", "MCP Servers", "Skills", "Privacy"]
        )
        #expect(SettingsTab.servers.systemImage == "puzzlepiece.extension")
        #expect(SettingsTab.skills.systemImage == "book.closed")
        #expect(Set(SettingsTab.allCases.map(\.systemImage)).count == SettingsTab.allCases.count)
        #expect(SettingsTab.allCases.map(\.id) == SettingsTab.allCases.map(\.rawValue))
    }

    @Test("\"Delete everything\" has the manager stop and forget the servers, and says that they go")
    func deleteEverything() async throws {
        let explanation = PrivacyAction.deleteEverything.explanation
        #expect(explanation.contains("the MCP servers with their tools' permissions"))
        #expect(explanation.contains("always allow"))

        // The eraser removes the servers, as the real one does. The directory is not
        // following the store here, so only Settings can have made it read them again.
        var environment = harness.environment
        environment.eraser = ServerEraser(store: harness.serverStore)
        let session = AppSession(environment: environment, pasteboard: harness.pasteboard)
        let server = MCPServerConfiguration(name: "Notes", command: "notes")
        try await harness.serverStore.saveServer(server)
        await harness.servers.reload()
        let tool = MCPToolDescriptor.ID(serverID: server.id, name: "echo")
        await harness.serverStore.setPermissionMode(.alwaysAllow, forTool: tool)
        await harness.servers.reloadPermissions()
        #expect(await manager.start(server.id).isRunning)
        #expect(harness.servers.alwaysAllowed == [tool])

        let settings = session.makeSettings()
        await settings.load()
        settings.servers.select(server.id)
        #expect(settings.servers.selectedServer == server)

        // Deleting something else leaves the servers as they are.
        settings.request(.deleteAllAnalytics)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        #expect(harness.servers.servers == [server])
        #expect(await manager.status(of: server.id).isRunning)

        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        #expect(settings.statusMessage == PrivacyAction.deleteEverything.doneMessage)
        #expect(harness.servers.servers.isEmpty)
        #expect(harness.servers.alwaysAllowed.isEmpty)
        #expect(await manager.configurations.isEmpty)
        #expect(await manager.status(of: server.id) == .stopped)
        #expect(harness.launcher.transport(for: server.command)?.closeCount == 1)
        #expect(settings.servers.rows.isEmpty)
        #expect(settings.servers.selectedServer == nil)
    }
}
