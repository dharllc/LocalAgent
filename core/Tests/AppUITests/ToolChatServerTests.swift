import AgentTools
import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Persistence
import Testing

@testable import AppUI

/// A tool chat that uses an MCP server: the real tool loop, tool session and server
/// manager under the chat's view model. The model and the server are scripted; the chat's
/// store is the harness's fake, so a test can see what was saved.
@MainActor
struct ServerChat {
    static let notesTools: [JSONValue] = [
        ScriptedServer.tool("search", description: "Search the notes.", required: ["query"]),
        ScriptedServer.tool("add", title: "Add a Note", description: "Add a note.", required: ["text"]),
    ]

    let harness: Harness
    let engine: ScriptedEngine
    let notes: MCPServerConfiguration
    let chat: ChatViewModel
    let store: FakeChatStore
    let folder: WorkFolder?

    /// - Parameters:
    ///   - responses: What the model answers, one entry per step.
    ///   - withFolder: Whether the chat also has a working folder. Without one, a chat with
    ///     tools offers only the server's tools.
    init(
        _ responses: [ScriptedEngine.Response] = [],
        type: SessionType = .agent,
        mode: PrivacyMode = .persisted,
        withFolder: Bool = false,
        script: ScriptedServer = ScriptedServer(tools: ServerChat.notesTools)
    ) async throws {
        engine = ScriptedEngine(responses: responses)
        harness = Harness(models: [.tools, .primary], engine: engine)
        notes = await harness.addServer("Notes", script: script)
        (chat, store) = await harness.makeChat(mode: mode, selecting: .tools)
        chat.setSessionType(type)
        folder = withFolder ? try WorkFolder() : nil
        if let folder { chat.setWorkingFolder(folder.url) }
        await chat.saveTask?.value
    }

    var tools: ToolSessionViewModel { chat.tools }
    var launcher: ScriptedLauncher { harness.launcher }

    static func search(_ query: String, id: String = "search-1") -> ToolCall {
        ToolCall(id: id, name: "Notes__search", arguments: ["query": .string(query)])
    }

    static func add(_ text: String, id: String = "add-1") -> ToolCall {
        ToolCall(id: id, name: "Notes__add", arguments: ["text": .string(text)])
    }

    /// Sends a message and waits for the turn to end.
    func run(_ text: String = "Do the thing") async {
        chat.send(text)
        await chat.generationTask?.value
    }

    /// Sends a message and waits until the turn asks for permission.
    func runUntilAsked(_ text: String = "Do the thing") async {
        chat.send(text)
        await eventually("the turn asked for permission") { tools.pendingRequest != nil }
    }

    var rows: [ToolCallViewModel] { chat.messages.flatMap(\.toolCalls) }

    /// The tool that "always allow" is saved under.
    func tool(_ name: String) -> MCPToolDescriptor.ID {
        MCPToolDescriptor.ID(serverID: notes.id, name: name)
    }
}

@MainActor
@Suite("Tool chats with MCP servers", .hangBackstop)
struct ToolChatServerTests {
    // MARK: Which servers a chat uses

    @Test("A new tool chat has every enabled server on; a plain chat has none")
    func newChatStartsWithEveryEnabledServer() async throws {
        let harness = Harness(models: [.tools])
        let notes = await harness.addServer("Notes")
        let files = await harness.addServer("Files")
        let off = await harness.addServer("Switched Off", isEnabled: false)
        let (chat, store) = await harness.makeChat(selecting: .tools)

        // A plain chat never has tools, so it has no servers either.
        #expect(chat.activeServers.isEmpty)
        #expect(chat.serverChoices.isEmpty)
        #expect(chat.usableServerIDs.isEmpty)

        chat.setSessionType(.agent)
        #expect(
            chat.activeServers == [ChatServer(id: notes.id, name: "Notes"), ChatServer(id: files.id, name: "Files")]
        )
        #expect(chat.usableServerIDs == [notes.id, files.id])
        #expect(chat.serversLabel == "2 Servers")
        #expect(
            chat.serverChoices == [
                ChatViewModel.ServerChoice(
                    id: notes.id,
                    name: "Notes",
                    isOn: true,
                    isAvailable: true,
                    detail: "Not started",
                    state: .unchecked
                ),
                ChatViewModel.ServerChoice(
                    id: files.id,
                    name: "Files",
                    isOn: true,
                    isAvailable: true,
                    detail: "Not started",
                    state: .unchecked
                ),
            ]
        )
        #expect(!chat.serverChoices.contains { $0.id == off.id })
        // The choice has not been made, so nothing about servers is in the chat yet, and
        // nothing was started.
        #expect(chat.chat.servers == nil)
        #expect(harness.launcher.launches.isEmpty)

        // Switching one off is the chat's own choice, kept with the chat.
        chat.setServer(files.id, isOn: false)
        await chat.saveTask?.value
        #expect(chat.chat.servers == [ChatServer(id: notes.id, name: "Notes")])
        #expect(store.storedChat.servers == [ChatServer(id: notes.id, name: "Notes")])
        #expect(chat.serversLabel == "1 Server")
        #expect(chat.serverChoices.map(\.isOn) == [true, false])

        chat.setServer(notes.id, isOn: false)
        #expect(chat.chat.servers == [])
        #expect(chat.serversLabel == "No Servers")
        // On again, and one that is not configured cannot be switched on.
        chat.setServer(files.id, isOn: true)
        chat.setServer(UUID(), isOn: true)
        #expect(chat.chat.servers == [ChatServer(id: files.id, name: "Files")])

        // Going back to a plain chat drops them.
        chat.setSessionType(.chat)
        #expect(chat.chat.servers == nil)
        #expect(chat.activeServers.isEmpty)
        chat.setServer(notes.id, isOn: true)
        #expect(chat.chat.servers == nil)
    }

    @Test("The first message fixes the chat's servers; one added later is off until it is switched on")
    func firstMessageFixesTheServers() async throws {
        let session = try await ServerChat([.reply("Hello."), .reply("Again.")])
        #expect(session.chat.chat.servers == nil)
        await session.run("Hi")
        #expect(session.chat.chat.servers == [ChatServer(id: session.notes.id, name: "Notes")])
        #expect(session.store.storedChat.servers == [ChatServer(id: session.notes.id, name: "Notes")])
        #expect(session.store.storedChat.workingDirectory == nil)
        #expect(session.store.storedChat.sessionType == .agent)

        let later = await session.harness.addServer("Later")
        #expect(session.chat.usableServerIDs == [session.notes.id])
        #expect(session.chat.serverChoices.map(\.isOn) == [true, false])
        // Unlike the type and the folder, the servers can be changed after the first message.
        #expect(!session.chat.canConfigureSession)
        session.chat.setServer(later.id, isOn: true)
        await session.chat.saveTask?.value
        #expect(session.chat.usableServerIDs == [session.notes.id, later.id])
        #expect(session.store.storedChat.servers?.map(\.name) == ["Notes", "Later"])

        // The next turn offers the new set.
        await session.run("More")
        let requests = await session.engine.requests
        #expect(requests.first?.tools.map(\.name) == ["Notes__search", "Notes__add"])
        #expect(requests.last?.tools.map(\.name) == ["Notes__search", "Notes__add", "Later__echo"])
    }

    @Test("A server that was removed or switched off since is skipped, and shown as unavailable")
    func unavailableServers() async throws {
        let session = try await ServerChat([.reply("Hello.")])
        let gone = await session.harness.addServer("Gone")
        var paused = await session.harness.addServer("Paused")
        await session.run("Hi")
        #expect(session.chat.chat.servers?.count == 3)

        await session.harness.serverStore.removeServer(gone.id)
        paused.isEnabled = false
        try await session.harness.serverStore.saveServer(paused)
        await session.harness.servers.reload()

        #expect(session.chat.usableServerIDs == [session.notes.id])
        #expect(
            session.chat.serverChoices.map { "\($0.name): \($0.isOn) \($0.isAvailable)" } == [
                "Notes: true true", "Gone: true false", "Paused: true false",
            ]
        )
        #expect(
            session.chat.serverChoices.dropFirst().map(\.detail) == ["Removed in Settings", "Switched off in Settings"]
        )
        // An unavailable one can only be taken off the chat.
        session.chat.setServer(gone.id, isOn: false)
        #expect(session.chat.serverChoices.map(\.name) == ["Notes", "Paused"])
        session.chat.setServer(paused.id, isOn: false)
        #expect(session.chat.chat.servers == [ChatServer(id: session.notes.id, name: "Notes")])
    }

    // MARK: A chat with no working folder

    @Test("An agent chat needs a working folder or a server that is switched on")
    func whatAToolChatNeeds() async throws {
        let harness = Harness(models: [.tools])
        let (chat, _) = await harness.makeChat(selecting: .tools)

        // No folder and no server: it cannot send, and says what is missing. With no
        // server set up there is none to switch on, so the line asks for a folder only.
        chat.setSessionType(.agent)
        chat.draft = "Hi"
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)
        #expect(chat.composerNotice == "Choose a working folder before sending.")
        #expect(chat.offersFolderChoice)
        #expect(!chat.canSend)
        #expect(!chat.send("Hi"))
        #expect(chat.tools.loop != nil)
        #expect(chat.tools.workingFolder == nil)

        // A server makes it ready, with no folder at all.
        let notes = await harness.addServer("Notes")
        #expect(chat.sessionNotice == nil)
        #expect(!chat.offersFolderChoice)
        #expect(chat.canSend)
        #expect(chat.canChooseFolder, "the folder can still be chosen before the first message")

        // Switched off in the chat, it is back to needing something, and now there is a
        // server to name as the other way on.
        chat.setServer(notes.id, isOn: false)
        #expect(chat.sessionNotice == ChatViewModel.noFolderOrServerNotice)
        #expect(chat.composerNotice == "Choose a working folder, or switch on an MCP server, before sending.")
        #expect(chat.offersFolderChoice)
        #expect(!chat.canSend)
        #expect(!chat.send("Hi"))
        chat.setServer(notes.id, isOn: true)
        #expect(chat.sessionNotice == nil)

        // The permission item is about a folder: with none it has nothing to switch.
        chat.tools.choosePermissionMode(.alwaysAllow)
        #expect(!chat.tools.isConfirmingAlwaysAllow)
        #expect(chat.tools.permissionHelp == ToolSessionViewModel.noFolderHelp)
        #expect(chat.sessionHelp == "Agent")

        // With a folder it needs no server.
        let folder = try WorkFolder()
        chat.setWorkingFolder(folder.url)
        chat.setServer(notes.id, isOn: false)
        #expect(chat.sessionNotice == nil)
        #expect(chat.canSend)
        #expect(chat.sessionHelp == "Agent in \(folder.path)")
    }

    @Test("A chat that started without a folder keeps none, unless it is left with no server either")
    func folderAfterTheFirstMessage() async throws {
        let session = try await ServerChat([.reply("Hello.")])
        await session.run("Hi")
        #expect(session.chat.messages.count == 2)
        #expect(!session.chat.canChooseFolder)
        #expect(!session.chat.offersFolderChoice)

        // Its only server is removed: now it cannot run, and a folder may be chosen.
        await session.harness.serverStore.removeServer(session.notes.id)
        await session.harness.servers.reload()
        #expect(session.chat.sessionNotice == ChatViewModel.noFolderNotice)
        #expect(session.chat.canChooseFolder)
        #expect(session.chat.offersFolderChoice)
        let folder = try WorkFolder()
        session.chat.setWorkingFolder(folder.url)
        #expect(session.chat.tools.workingFolder == folder.path)
        #expect(session.chat.sessionNotice == nil)
    }

    @Test("An anonymous tool chat says that what goes to a server's tools goes to that program")
    func anonymousExplanation() async throws {
        let session = try await ServerChat(mode: .anonymous)
        #expect(session.chat.startExplanation.hasSuffix(" " + ChatViewModel.anonymousServerNote))
        #expect(session.chat.startExplanation.contains(ChatViewModel.anonymousToolNote))
        session.chat.setServer(session.notes.id, isOn: false)
        #expect(!session.chat.startExplanation.contains(ChatViewModel.anonymousServerNote))
        // A persisted chat's explanation is the session type's own.
        let persisted = try await ServerChat()
        #expect(persisted.chat.startExplanation == SessionType.agent.explanation)
    }

    // MARK: A turn

    @Test("A server call waits for the user; allowed, it runs and its row names the server and the tool")
    func allowedCall() async throws {
        let session = try await ServerChat(
            [.calling(ServerChat.add("buy milk"), saying: "Adding."), .reply("Added.")],
            script: ScriptedServer(tools: ServerChat.notesTools, replies: ["add": .text("Saved as note 7.")])
        )
        await session.runUntilAsked("Add a note")

        // Asked, and nothing has been sent.
        #expect(session.launcher.calls.isEmpty)
        let row = try #require(session.rows.first)
        #expect(row.state == .awaitingPermission)
        #expect(session.chat.composerNotice == ChatViewModel.permissionNotice)
        let prompt = try #require(session.chat.permissionPrompt(for: row))
        #expect(prompt.title == "Call this tool?")
        #expect(prompt.serverName == "Notes")
        #expect(prompt.subject == "add (Add a Note)")
        #expect(prompt.summary == "Time limit: 120 seconds")
        #expect(prompt.detail == .serverCall(argumentsJSON: "{\n  \"text\" : \"buy milk\"\n}"))
        #expect(prompt.caution == PermissionPromptContent.serverToolCaution)
        #expect(prompt.alwaysAllowLabel == "Always Allow This Tool")
        #expect(
            prompt.alwaysAllowExplanation.hasPrefix(
                "The model will call add of Notes without asking, in every saved chat."
            )
        )
        #expect(prompt.workingFolder == nil)

        session.chat.answerPermission(.allowOnce)
        await session.chat.generationTask?.value

        #expect(session.launcher.calls == [ScriptedTransport.Call(name: "add", arguments: ["text": "buy milk"])])
        #expect(row.state == .finished(.succeeded))
        // The row shows the tool's own name and whose it is, not the name the model used.
        #expect(row.name == "add")
        #expect(row.serverName == "Notes")
        #expect(row.target == #"{"text":"buy milk"}"#)
        #expect(row.symbolName == "puzzlepiece.extension")
        #expect(row.arguments == [ToolCallViewModel.Argument(name: "text", value: "buy milk")])
        #expect(row.output == "Saved as note 7.")
        #expect(session.chat.messages.last?.content == "Added.")
        #expect(session.chat.footer == .none)
        // Allow once saves nothing.
        #expect(await session.harness.serverStore.toolsWithAlwaysAllow().isEmpty)

        // What was saved: the call with its server, and the result under the model's name.
        let saved = session.store.storedMessages
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(saved[1].toolCalls.first?.name == "Notes__add")
        #expect(saved[1].toolCalls.first?.server?.toolName == "add")
        #expect(saved[2].toolResult?.toolName == "Notes__add")
        #expect(saved[2].toolResult?.content == "Saved as note 7.")
    }

    @Test("Nothing reaches a server without an answer: unanswered, denied, stopped, or with the window closed")
    func nothingIsSentWithoutAnAllow() async throws {
        // Unanswered, then denied.
        var session = try await ServerChat([.calling(ServerChat.add("x")), .reply("I did not.")])
        await session.runUntilAsked()
        for _ in 0..<50 { await Task.yield() }
        #expect(session.launcher.calls.isEmpty)
        #expect(session.chat.isBusy)
        session.chat.answerPermission(.deny)
        await session.chat.generationTask?.value
        #expect(session.rows.map(\.state) == [.finished(.denied)])
        #expect(session.launcher.calls.isEmpty)

        // Stopped while the prompt waits.
        session = try await ServerChat([.calling(ServerChat.add("x")), .reply("never")])
        await session.runUntilAsked()
        session.chat.stop()
        await session.chat.generationTask?.value
        #expect(session.rows.map(\.state) == [.finished(.stopped)])
        #expect(session.tools.pendingRequest == nil)
        #expect(session.chat.footer == .turn(.stopped))
        #expect(session.launcher.calls.isEmpty)

        // The window closes while the prompt waits.
        session = try await ServerChat([.calling(ServerChat.add("x")), .reply("never")])
        await session.runUntilAsked()
        session.chat.close()
        await session.chat.closeTask?.value
        #expect(session.launcher.calls.isEmpty)
        #expect(await session.harness.serverStore.toolsWithAlwaysAllow().isEmpty)
    }

    @Test("Always Allow This Tool is saved for that tool only, and Settings can revoke it in an open chat")
    func alwaysAllowThisTool() async throws {
        let session = try await ServerChat(
            [
                .calling(ServerChat.add("one")), .calling(ServerChat.add("two", id: "add-2")),
                .calling(ServerChat.search("q")), .reply("Done."),
                .calling(ServerChat.add("three", id: "add-3")), .reply("Asked again."),
            ],
            withFolder: true
        )
        await session.runUntilAsked()
        session.chat.answerPermission(.alwaysAllow)

        // The second call to the same tool does not ask. The other tool of the server does.
        await eventually("the other tool asked") { session.tools.pendingRequest?.callID == "search-1" }
        #expect(session.launcher.calls.map(\.arguments) == [["text": "one"], ["text": "two"]])
        #expect(await session.harness.serverStore.toolsWithAlwaysAllow() == [session.tool("add")])
        // The working folder was granted nothing by it.
        #expect(session.harness.permissions.writes.isEmpty)
        #expect(session.tools.permissionMode == .ask)
        session.chat.answerPermission(.allowOnce)
        await session.chat.generationTask?.value
        #expect(session.rows.map(\.state) == Array(repeating: .finished(.succeeded), count: 3))

        // Revoked in Settings, the open chat asks at its next call.
        await session.harness.serverStore.setPermissionMode(.ask, forTool: session.tool("add"))
        await session.runUntilAsked("Once more")
        #expect(session.tools.pendingRequest?.callID == "add-3")
        session.chat.answerPermission(.deny)
        await session.chat.generationTask?.value
    }

    @Test("In an anonymous chat, always allow lasts for the chat, is not saved, and a saved one is not used")
    func anonymousPermissions() async throws {
        let session = try await ServerChat(
            [
                .calling(ServerChat.search("q")),
                .calling(ServerChat.add("one")), .calling(ServerChat.add("two", id: "add-2")), .reply("Done."),
            ],
            mode: .anonymous
        )
        // `search` is saved as always-allow by a persisted chat. The anonymous chat asks anyway.
        await session.harness.serverStore.setPermissionMode(.alwaysAllow, forTool: session.tool("search"))
        await session.runUntilAsked()
        #expect(session.tools.pendingRequest?.callID == "search-1")
        session.chat.answerPermission(.allowOnce)

        await eventually("the next tool asked") { session.tools.pendingRequest?.callID == "add-1" }
        session.chat.answerPermission(.alwaysAllow)
        await session.chat.generationTask?.value
        // Asked once for `add`; its second call ran on the chat's own grant.
        #expect(session.rows.map(\.state) == Array(repeating: .finished(.succeeded), count: 3))
        #expect(session.launcher.calls.map(\.name) == ["search", "add", "add"])
        // Nothing was saved: the stored settings are what they were.
        #expect(await session.harness.serverStore.toolsWithAlwaysAllow() == [session.tool("search")])
        // And the conversation went only to the anonymous store, which is memory.
        #expect(session.store.privacyMode == .anonymous)
    }

    @Test("A turn that has to start its servers says it is waiting for them, and Stop ends the wait")
    func waitingForServers() async throws {
        let session = try await ServerChat(
            [.reply("never asked for")],
            script: ScriptedServer(tools: ServerChat.notesTools, isSilent: true)
        )
        session.chat.send("Hi")
        await eventually("the turn waits for the server") { session.chat.phase == .startingServers(["Notes"]) }
        #expect(session.chat.footer == .startingServers(["Notes"]))
        #expect(session.chat.isBusy)

        session.chat.stop()
        await session.chat.generationTask?.value
        #expect(session.chat.phase == .idle)
        #expect(await session.engine.requests.isEmpty)
        #expect(session.chat.messages.map(\.role) == [.user])
        #expect(session.chat.footer == .unanswered)
        await session.harness.servers.manager.stopAll()
    }

    @Test("A server that cannot start is named above the composer, and the turn goes ahead without it")
    func serverThatCannotStart() async throws {
        let session = try await ServerChat(
            [.reply("Answered without it."), .reply("With it.")],
            withFolder: true,
            script: ScriptedServer(startError: "the key is missing")
        )
        #expect(session.chat.serverProblems.isEmpty)
        await session.run("Hi")

        #expect(session.chat.messages.last?.content == "Answered without it.")
        let requests = await session.engine.requests
        #expect(requests.first?.tools.map(\.name) == ToolKind.allCases.map(\.rawValue))
        let reason = "The server refused the connection: the key is missing"
        #expect(
            session.tools.serverProblems == [
                ServerProblem(serverID: session.notes.id, serverName: "Notes", reason: reason)
            ]
        )
        await eventually("the failure reached the directory") {
            session.harness.servers.status(of: session.notes.id) == .failed(reason: reason)
        }
        #expect(session.chat.serverProblems.map(\.reason) == [reason])

        // The line leads to the server's entry in Settings.
        session.chat.showServerSettings(for: session.notes.id)
        #expect(
            session.harness.servers.settingsRequest
                == ServerDirectory.SettingsRequest(count: 1, serverID: session.notes.id)
        )
        session.chat.showServerSettings()
        #expect(session.harness.servers.settingsRequest == ServerDirectory.SettingsRequest(count: 2, serverID: nil))

        // Put right in Settings, the next turn has its tools and the line is gone.
        session.launcher.setScript(ScriptedServer(tools: ServerChat.notesTools), for: "notes")
        await session.run("Again")
        #expect(await session.engine.requests.last?.tools.count == ToolKind.allCases.count + 2)
        #expect(session.tools.serverProblems.isEmpty)
        await eventually("the server is seen running") {
            session.harness.servers.status(of: session.notes.id).isRunning
        }
        #expect(session.chat.serverProblems.isEmpty)
        // Now that it has run, the menu says what it offers and about what that costs.
        await eventually("its tools are known") { session.chat.serverChoices.first?.detail != nil }
        let detail = try #require(session.chat.serverChoices.first?.detail)
        #expect(detail.hasPrefix("2 tools, about "))
        #expect(detail.hasSuffix(" tokens"))
    }

    @Test("A server that dies during a call fails the call and is named above the composer")
    func serverThatDies() async throws {
        let session = try await ServerChat(
            [.calling(ServerChat.search("q")), .reply("It failed.")],
            script: ScriptedServer(tools: ServerChat.notesTools, replies: ["search": .silence])
        )
        await session.runUntilAsked()
        session.chat.answerPermission(.allowOnce)
        await eventually("the call reached the server") { session.launcher.calls.count == 1 }
        session.launcher.transport(for: "notes")?.end()
        await session.chat.generationTask?.value

        #expect(session.rows.map(\.state) == [.finished(.failed)])
        #expect(session.rows.first?.output == "The server's process ended unexpectedly.")
        await eventually("the death reached the directory") {
            session.chat.serverProblems.map(\.reason) == ["The server's process ended unexpectedly."]
        }
        #expect(session.chat.serverProblems.first?.serverName == "Notes")
    }

    // MARK: A saved chat

    @Test("A saved chat's server rows come back with the server and the tool, without starting anything")
    func savedRows() async throws {
        let harness = Harness(models: [.tools])
        let notes = await harness.addServer("Notes")
        let server = ToolCallServer(
            serverID: notes.id,
            serverName: "Old Name",
            toolName: "add",
            toolTitle: "Add a Note"
        )
        let call = ToolCall(id: "c1", name: "Old_Name__add", arguments: ["text": "x", "pinned": true], server: server)
        let result = ToolResult(callID: "c1", toolName: "Old_Name__add", content: "Saved.")
        let store = FakeChatStore(
            mode: .persisted,
            chat: Chat(sessionType: .agent, servers: [ChatServer(id: notes.id, name: "Old Name")]),
            messages: [
                ChatMessage(role: .user, content: "Add it"),
                ChatMessage(role: .assistant, content: "", toolCalls: [call]),
                ChatMessage(role: .tool, content: "", toolResult: result),
                ChatMessage(role: .assistant, content: "Added."),
            ]
        )
        let (chat, _) = await harness.makeChat(store: store, selecting: .tools)

        let row = try #require(chat.messages[1].toolCalls.first)
        #expect(row.name == "add")
        // The name the server had when the call was made.
        #expect(row.serverName == "Old Name")
        #expect(row.state == .finished(.succeeded))
        #expect(row.target == #"{"pinned":true,"text":"x"}"#)
        // The chat's menu uses the name the server has now.
        #expect(chat.serverChoices.map(\.name) == ["Notes"])
        #expect(chat.tools.loop != nil)
        #expect(chat.sessionNotice == nil)
        #expect(harness.launcher.launches.isEmpty)

        // A call with no arguments has nothing to show as its target.
        let bare = ToolCallViewModel(ToolCall(name: "S__t", server: server), isLive: false)
        #expect(bare.target == "")
        #expect(
            PermissionPromptContent.toolLabel(ToolCallServer(serverID: notes.id, serverName: "S", toolName: "t")) == "t"
        )
        #expect(
            PermissionPromptContent.toolLabel(
                ToolCallServer(serverID: notes.id, serverName: "S", toolName: "t", toolTitle: "t")
            ) == "t"
        )
        #expect(PermissionPromptContent.timeLimit(1) == "Time limit: 1 second")
    }
}
