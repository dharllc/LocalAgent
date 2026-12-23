@testable import AgentTools
import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Persistence
import Synchronization
import Testing

@testable import AppUI

/// "Always allow" for a server's tool stays with the program it was given to, can be taken
/// back from the chat, and is described by the prompt as what it is in that kind of chat.
@MainActor
@Suite("Server tool grants", .hangBackstop)
struct ServerGrantTests {
    static func tool(_ server: MCPServerConfiguration, _ name: String = "echo") -> MCPToolDescriptor.ID {
        MCPToolDescriptor.ID(serverID: server.id, name: name)
    }

    /// Fingerprints kept as the app keeps them, in a place the test can look into.
    final class Records: Sendable {
        let stored = Mutex<[String: String]>([:])
        var records: ServerDirectory.LaunchRecords {
            ServerDirectory.LaunchRecords(
                load: { self.stored.withLock { $0 } },
                save: { new in self.stored.withLock { $0 = new } }
            )
        }
    }

    @Test("A grant does not pass to another program: when an entry's command changes, its tools ask again")
    func commandChanged() async throws {
        let store = InMemoryMCPServerStore()
        let records = Records()
        func directory() -> ServerDirectory {
            ServerDirectory(
                store: store,
                permissions: store,
                manager: .scripted(ScriptedLauncher()),
                launchRecords: records.records
            )
        }
        var notes = MCPServerConfiguration(
            name: "Notes",
            command: "notes",
            arguments: ["--vault", "a"],
            environment: ["KEY": "1"]
        )
        let other = MCPServerConfiguration(name: "Other", command: "other")
        try await store.saveServer(notes)
        try await store.saveServer(other)
        // None of the directories here follows the store: each reads when the test says.
        // One that followed would also read on every change made below, at a moment of its
        // own, and take back a grant that the test means another to take back.
        let first = directory()
        await first.reload()
        #expect(
            records.stored.withLock { $0 } == [
                notes.id.uuidString: notes.launchFingerprint, other.id.uuidString: other.launchFingerprint,
            ]
        )
        await store.setPermissionMode(.alwaysAllow, forTool: Self.tool(notes))
        await store.setPermissionMode(.alwaysAllow, forTool: Self.tool(other))

        // The name and the switches are not what is started: the grants stay.
        notes.isEnabled = false
        notes.disabledTools = ["x"]
        try await store.saveServer(notes)
        await first.reload()
        #expect(await store.toolsWithAlwaysAllow().count == 2)
        #expect(first.grantsRevoked.isEmpty)

        // Another argument is another program, as far as the app can tell.
        notes.arguments = ["--vault", "b"]
        try await store.saveServer(notes)
        await first.reload()
        #expect(await store.toolsWithAlwaysAllow() == [Self.tool(other)])
        #expect(first.grantsRevoked == [notes.id])
        #expect(first.alwaysAllowed == [Self.tool(other)])

        // Changed while the app was not running: noticed at the next launch, from what
        // was kept.
        await store.setPermissionMode(.alwaysAllow, forTool: Self.tool(notes))
        notes.command = "something-else"
        try await store.saveServer(notes)
        var changedEnvironment = other
        changedEnvironment.environment = ["TOKEN": "new"]
        try await store.saveServer(changedEnvironment)
        let relaunched = directory()
        await relaunched.reload()
        #expect(await store.toolsWithAlwaysAllow().isEmpty)
        #expect(relaunched.grantsRevoked == [notes.id, other.id])
        // The same again changes nothing more, and a grant given now stays.
        await store.setPermissionMode(.alwaysAllow, forTool: Self.tool(notes))
        await relaunched.reload()
        #expect(await store.toolsWithAlwaysAllow() == [Self.tool(notes)])

        // An entry that is gone takes its grants with it, however it went, so that a later
        // server of the same name starts from asking. Its fingerprint is forgotten too.
        await store.removeAll()
        await relaunched.reload()
        #expect(await store.toolsWithAlwaysAllow().isEmpty)
        #expect(relaunched.grantsRevoked.isEmpty)
        #expect(records.stored.withLock { $0 }.isEmpty)

        // So does a grant found for a server that is not in the file at all: its entry
        // was taken out by hand, and the saved permissions were not.
        let gone = MCPServerConfiguration(name: "Gone", command: "gone")
        await store.setPermissionMode(.alwaysAllow, forTool: Self.tool(gone))
        await relaunched.reload()
        #expect(await store.toolsWithAlwaysAllow().isEmpty)

        // An earlier version could leave the row and discard just the fingerprint
        // when an entry was invalid. A usable entry under that name cannot inherit it.
        try await store.saveServer(gone)
        await store.setPermissionMode(.alwaysAllow, forTool: Self.tool(gone))
        await relaunched.reload()
        #expect(await store.toolsWithAlwaysAllow().isEmpty)
        #expect(relaunched.grantsRevoked.contains(gone.id))

        // Without anywhere to keep them, the fingerprints are kept for the run.
        let unkept = ServerDirectory(store: store, permissions: store, manager: .scripted(ScriptedLauncher()))
        try await store.saveServer(notes)
        await unkept.reload()
        await store.setPermissionMode(.alwaysAllow, forTool: Self.tool(notes))
        notes.command = "third"
        try await store.saveServer(notes)
        await unkept.reload()
        #expect(await store.toolsWithAlwaysAllow().isEmpty)
    }

    @Test("A failed revocation never grants the replacement, also after an invalid entry and a relaunch")
    func failedRevocation() async throws {
        let sandbox = try LiveSandbox()
        let rows = FlakyServerStore()
        let file = ServerFileStore(fileURL: sandbox.serverFile, permissions: rows)
        let records = Records()
        let launcher = ScriptedLauncher()
        func directory() -> ServerDirectory {
            ServerDirectory(
                store: file,
                permissions: file,
                manager: .scripted(launcher),
                launchRecords: records.records
            )
        }
        let notes = MCPServerConfiguration(name: "Notes", command: "original")
        try await file.saveServer(notes)
        let first = directory()
        await first.reload()
        try await file.setPermissionMode(.alwaysAllow, forTool: Self.tool(notes))

        // While the entry is invalid the server is gone, but its old permission row
        // cannot be removed. The next launch must retry before anyone can use that row.
        rows.fail("revoke")
        try Data(#"{"mcpServers":{"Notes":{"command":7}}}"#.utf8).write(to: sandbox.serverFile)
        await file.reload()
        await first.reload()
        #expect(first.entries.first?.isUsable == false)
        #expect(first.alwaysAllowed.isEmpty)
        #expect(try await rows.toolsWithAlwaysAllow() == [Self.tool(notes)])

        try Data(#"{"mcpServers":{"Notes":{"command":"replacement"}}}"#.utf8).write(to: sandbox.serverFile)
        await file.reload()
        let next = directory()
        await next.reload()
        #expect(next.alwaysAllowed.isEmpty)
        let session = try ToolSession(
            workingFolder: nil,
            sessionType: .agent,
            privacyMode: .persisted,
            permissionStore: InMemoryPermissionStore(),
            servers: next.access,
            serverIDs: [notes.id],
            askPermission: { _ in .deny }
        )
        #expect(await session.prepareTools().unavailable.isEmpty)
        #expect(await session.execute(ToolCall(name: "Notes__echo")).wasDenied)
        #expect(launcher.calls.isEmpty)

        let harness = Harness()
        var environment = harness.environment
        environment.servers = next
        let settings = MCPSettingsViewModel(environment: environment, pasteboard: harness.pasteboard)
        let otherTool = Self.tool(notes, "search")
        settings.setPermission(.alwaysAllow, for: otherTool)
        await settings.saveTask?.value
        #expect(settings.errorMessage == MCPSettingsViewModel.permissionFailure)
        #expect(try await rows.toolsWithAlwaysAllow() == [Self.tool(notes)])

        // The next Settings grant clears the obsolete row first and keeps the new grant.
        rows.fail()
        settings.setPermission(.alwaysAllow, for: otherTool)
        await settings.saveTask?.value
        #expect(settings.errorMessage == nil)
        #expect(try await rows.toolsWithAlwaysAllow() == [otherTool])
        #expect(next.alwaysAllowed == [otherTool])
        #expect(await session.execute(ToolCall(name: "Notes__echo")).wasDenied)
        settings.setPermission(.alwaysAllow, for: Self.tool(notes))
        await settings.saveTask?.value
        #expect(await session.execute(ToolCall(name: "Notes__echo")).isError == false)
        #expect(launcher.calls.count == 1)
    }

    @Test("When the saved permissions cannot be read, the servers still are, and no tool counts as allowed")
    func permissionsUnreadable() async throws {
        let store = InMemoryMCPServerStore()
        var notes = MCPServerConfiguration(name: "Notes", command: "notes")
        try await store.saveServer(notes)
        let directory = ServerDirectory(
            store: store,
            permissions: FailingServerStore(),
            manager: .scripted(ScriptedLauncher())
        )
        await directory.reload()
        #expect(directory.servers == [notes])
        #expect(directory.alwaysAllowed.isEmpty)

        // A changed command is still noticed, and the row still says its tools ask again.
        notes.command = "other-notes"
        try await store.saveServer(notes)
        await directory.reload()
        #expect(directory.servers == [notes])
        #expect(directory.grantsRevoked == [notes.id])
        #expect(directory.alwaysAllowed.isEmpty)
    }

    @Test("A first read with only a cached server list keeps the server available and asks until its file is readable")
    func firstReadHasCachedServers() async throws {
        let sandbox = try LiveSandbox()
        let file = ServerFileStore(fileURL: sandbox.serverFile)
        let server = MCPServerConfiguration(name: "Notes", command: "notes")
        let records = Records()
        try await file.saveServer(server)
        records.records.save([server.id.uuidString: server.launchFingerprint])
        try await file.setPermissionMode(.alwaysAllow, forTool: Self.tool(server))
        let contents = try Data(contentsOf: sandbox.serverFile)
        try Data("{".utf8).write(to: sandbox.serverFile)
        await file.reload()
        let directory = ServerDirectory(
            store: file,
            permissions: file,
            manager: .scripted(ScriptedLauncher()),
            launchRecords: records.records
        )
        await directory.reload()
        #expect(directory.fileProblem != nil)
        #expect(await directory.manager.configurations == [server])
        #expect(directory.alwaysAllowed.isEmpty)

        try contents.write(to: sandbox.serverFile)
        await file.reload()
        await directory.reload()
        #expect(directory.alwaysAllowed == [Self.tool(server)])
    }

    @Test("The fingerprints are kept in preferences as hashes, and Settings says when grants were taken back")
    func keptInPreferences() async throws {
        let harness = Harness()
        let records = ServerDirectory.LaunchRecords.defaults(harness.defaults)
        #expect(records.load().isEmpty)
        let secret = MCPServerConfiguration(
            name: "Notes",
            command: "notes",
            environment: ["API_KEY": "SECRET-VALUE-K3J8"]
        )
        records.save([secret.id.uuidString: secret.launchFingerprint])
        #expect(records.load() == [secret.id.uuidString: secret.launchFingerprint])
        #expect(!harness.defaultsDump.contains("SECRET-VALUE-K3J8"))
        #expect(!harness.defaultsDump.contains("notes"))
        records.save([:])
        #expect(records.load().isEmpty)

        // The row of a server whose command was changed says its tools ask again.
        var notes = await harness.addServer("Notes")
        let model = MCPSettingsViewModel(environment: harness.environment, pasteboard: harness.pasteboard)
        #expect(model.rows.first?.changeNotice == nil)
        notes.command = "other-notes"
        try await harness.serverStore.saveServer(notes)
        await harness.servers.reload()
        #expect(model.rows.first?.changeNotice == MCPSettingsViewModel.grantsRevokedNotice)
    }

    @Test("The prompt says what Always Allow This Tool means in this kind of chat")
    func promptWording() {
        let server = ToolCallServer(serverID: UUID(), serverName: "Notes", toolName: "add")
        let request = PermissionRequest(
            callID: "c1",
            toolName: "Notes__add",
            scope: .serverTool(MCPToolDescriptor.ID(serverID: server.serverID, name: "add")),
            action: .callServerTool(ServerToolCallPreview(server: server, arguments: [:], timeLimitSeconds: 120))
        )
        let persisted = PermissionPromptContent(request, privacyMode: .persisted)
        #expect(
            persisted.alwaysAllowExplanation.hasPrefix(
                "The model will call add of Notes without asking, in every saved chat."
            )
        )
        #expect(persisted.alwaysAllowExplanation.contains("Settings > MCP Servers"))
        #expect(PermissionPromptContent(request).alwaysAllowExplanation == persisted.alwaysAllowExplanation)

        let anonymous = PermissionPromptContent(request, privacyMode: .anonymous)
        #expect(
            anonymous.alwaysAllowExplanation
                == "The model will call add of Notes without asking, for the rest of this zero retention chat only. It is not "
                + "saved and is not listed in Settings. Ask Again for Every Tool in the Tools menu takes it back."
        )
        #expect(!anonymous.alwaysAllowExplanation.contains("every saved chat"))
    }

    @Test("Ask Again for Every Tool takes back an anonymous chat's own grants, and a persisted chat's saved ones")
    func askAgain() async throws {
        // An anonymous chat: allowed for the chat, taken back from the chat's menu.
        var session = try await ServerChat(
            [
                .calling(ServerChat.add("one")), .calling(ServerChat.add("two", id: "add-2")), .reply("Done."),
                .calling(ServerChat.add("three", id: "add-3")), .reply("Asked again."),
            ],
            mode: .anonymous
        )
        await session.runUntilAsked()
        #expect(session.tools.pendingPrompt?.alwaysAllowExplanation.contains("this zero retention chat only") == true)
        session.chat.answerPermission(.alwaysAllow)
        await session.chat.generationTask?.value
        #expect(session.launcher.calls.count == 2, "the second call ran on the chat's own grant")

        session.chat.askAgainForServerTools()
        await session.chat.grantTask?.value
        await session.runUntilAsked("Once more")
        #expect(session.tools.pendingRequest?.callID == "add-3")
        session.chat.answerPermission(.deny)
        await session.chat.generationTask?.value
        #expect(await session.harness.serverStore.toolsWithAlwaysAllow().isEmpty)

        // A persisted chat: the saved grants of its servers' tools are revoked, for every chat.
        session = try await ServerChat([.calling(ServerChat.add("x")), .reply("Denied.")])
        let unrelated = MCPToolDescriptor.ID(serverID: UUID(), name: "elsewhere")
        await session.harness.serverStore.setPermissionMode(.alwaysAllow, forTool: session.tool("add"))
        await session.harness.serverStore.setPermissionMode(.alwaysAllow, forTool: unrelated)
        session.chat.askAgainForServerTools()
        await session.chat.grantTask?.value
        #expect(await session.harness.serverStore.toolsWithAlwaysAllow() == [unrelated])
        #expect(session.harness.servers.alwaysAllowed == [unrelated])
        await session.runUntilAsked()
        #expect(session.tools.pendingPrompt?.alwaysAllowExplanation.contains("every saved chat") == true)
        session.chat.answerPermission(.deny)
        await session.chat.generationTask?.value

        // A plain chat has no tools to ask about.
        let (plain, _) = await session.harness.makeChat()
        plain.setSessionType(.chat)
        plain.askAgainForServerTools()
        #expect(plain.grantTask == nil)
    }

    @Test("One check for every way into the file: the form, a paste, and the store itself")
    func oneValidation() async throws {
        let harness = Harness()
        await harness.servers.loaded()
        let model = MCPSettingsViewModel(environment: harness.environment, pasteboard: harness.pasteboard)

        // The form.
        model.beginAdding()
        model.draft.name = "Notes"
        model.draft.command = "notes"
        model.draft.addVariable()
        model.draft.variables[0].name = "A=B"
        model.draft.variables[0].value = "1"
        model.saveDraft()
        await model.saveTask?.value
        #expect(model.editorMessage != nil)
        #expect(model.isEditorPresented)
        #expect(await harness.serverStore.servers().isEmpty)
        model.cancelEditing()

        // A paste: the entry that fails is left out and named; the other is added.
        model.beginImport()
        model.importText = #"{"mcpServers": {"bad": {"command": "x", "env": {"A=B": "1"}}, "good": {"command": "y"}}}"#
        model.runImport()
        await model.saveTask?.value
        #expect(await harness.serverStore.servers().map(\.name) == ["good"])
        #expect(model.importReport?.notes.contains { $0.hasPrefix("bad: ") && $0.contains("\"=\"") } == true)
        model.importText = #"{"mcpServers": {"bad": {"command": "x", "env": {"": "1"}}}}"#
        model.runImport()
        #expect(model.importReport?.summary == "No server was added.")
        #expect(model.importReport?.notes == ["bad: An environment variable has no name."])

        // The store refuses what would not start as written, whoever asks.
        let nul = MCPServerConfiguration(name: "Nul", command: "x", arguments: ["a\0b"])
        await #expect(
            throws: MCPServerStoreError.invalid("A value has a null character in it, which a command cannot be given.")
        ) {
            try await harness.serverStore.saveServer(nul)
        }
        await #expect(throws: MCPServerStoreError.self) {
            try await harness.serverStore.replaceServer(named: "good", with: nul)
        }
        #expect(MCPServerStoreError.invalid("Reason.").message == "Reason.")
    }
}
