import AgentTools
import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Persistence
import Testing

@testable import AppUI

/// Tool chats that use an MCP server, through the whole app: the real windows' view
/// models, tool loop, tool session, server manager and client, the real inference service
/// and the real database. The engine is scripted where the app has MLX, and the server is
/// scripted where the app starts a child process.
///
/// These check what sits between the layers: what such a chat leaves in the database and
/// how it comes back after a relaunch, and that an anonymous one leaves nothing (AGENTS.md,
/// hard rules 3 to 5; docs/spec/mcp.md, "Privacy").
@MainActor
@Suite("Server tool chat, end to end", .hangBackstop)
struct ServerChatEndToEndTests {
    static let tools: [JSONValue] = [
        ScriptedServer.tool("add", title: "Add a Note", description: "Add a note.", required: ["text"]),
        ScriptedServer.tool("search", description: "Search the notes.", required: ["query"]),
    ]

    static func add(_ text: String, id: String = "add-1") -> ToolCall {
        ToolCall(id: id, name: "Notes__add", arguments: ["text": .string(text)])
    }

    /// A launch: the wiring over what the sandbox holds, with the Notes server scripted.
    private func launch(_ sandbox: LiveSandbox, replies: [String: ScriptedReply]) async throws -> LiveHarness {
        let harness = try await LiveHarness(sandbox: sandbox)
        harness.launcher.setScript(ScriptedServer(tools: Self.tools, replies: replies), for: "notes-server")
        await harness.environment.applyPreferences()
        return harness
    }

    // MARK: A persisted chat, and a relaunch

    static let argument = "Q4M8-NOTE-TEXT buy milk"
    static let output = "Q4M8-SERVER-RESULT saved as note 7"

    @Test(
        "A persisted chat calls a server's tool after approval, and comes back after a relaunch with its rows and its servers"
    )
    func persistedChatSurvivesARelaunch() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addToolModel()
        let chatID = UUID()
        let server = MCPServerConfiguration(
            name: "Notes",
            command: "notes-server",
            arguments: ["--vault", "Q4M8 ARGUMENT"],
            environment: ["NOTES_KEY": "Q4M8-SECRET-VALUE"]
        )

        // First launch: the server is added, and a chat with tools and no folder uses it.
        do {
            let harness = try await launch(sandbox, replies: ["add": .text(Self.output)])
            try await harness.environment.servers.add(server)
            await harness.environment.servers.reload()
            let window = await harness.openWindow(chatID: chatID)
            let chat = window.chat
            try await harness.selectChatModel(in: chat, LiveSandbox.toolModel)
            chat.setSessionType(.agent)
            await chat.saveTask?.value
            #expect(chat.sessionNotice == nil)
            #expect(chat.serverChoices.map(\.name) == ["Notes"])
            #expect(chat.usableServerIDs == chat.serverChoices.map(\.id))
            // Choosing saves nothing. The server was started once, when it was added, to
            // see whether it works; nothing has been asked of its tools.
            #expect(try sandbox.count("chats") == 0)
            await eventually { harness.launcher.launches.count == 1 }
            await eventually { chat.serverChoices.first?.state == .running }
            #expect(harness.launcher.calls.isEmpty)

            await harness.engine.enqueue(.calling(Self.add(Self.argument), saying: "Adding it."))
            await harness.engine.enqueue(.reply("Added."))
            chat.draft = "Add a note"
            chat.send()

            // Ask: the call waits, and nothing has reached the server.
            await eventually { chat.tools.pendingRequest?.callID == "add-1" }
            #expect(harness.launcher.calls.isEmpty)
            #expect(try sandbox.count("mcp_tool_permissions") == 0)
            #expect(try sandbox.rows("SELECT role FROM messages ORDER BY seq") == [["user"], ["assistant"]])
            chat.answerPermission(.alwaysAllow)
            await chat.generationTask?.value

            #expect(chat.storageError == nil)
            #expect(
                harness.launcher.calls == [
                    ScriptedTransport.Call(name: "add", arguments: ["text": .string(Self.argument)])
                ]
            )
            // The server was started as it is configured.
            #expect(harness.launcher.launches.map(\.configuration) == [server])
            #expect(chat.messages.flatMap(\.toolCalls).map(\.state) == [.finished(.succeeded)])
            #expect(chat.messages.last?.content == "Added.")
            window.close()
            await chat.closeTask?.value
            await harness.environment.stopServers()
            await harness.endWindowTasks()
        }

        // What is on disk.
        #expect(
            try sandbox.rows("SELECT session_type, working_dir IS NULL FROM chats") == [["agent", "1"]]
        )
        let savedServers = try #require(try sandbox.rows("SELECT mcp_servers_json FROM chats").first?.first ?? nil)
        #expect(savedServers.contains(server.id.uuidString))
        #expect(savedServers.contains("Notes"))
        // The server is in the servers file beside the database, and nowhere in the database.
        let file = try String(contentsOf: sandbox.serverFile, encoding: .utf8)
        #expect(file.contains("\"Notes\": {\n      \"command\": \"notes-server\""))
        #expect(try sandbox.filesContaining("Q4M8-SECRET-VALUE") == ["Database/mcp.json"])
        #expect(
            try sandbox.rows("SELECT hex(server_id), tool_name, mode FROM mcp_tool_permissions")
                == [[server.id.databaseHex, "add", "always_allow"]]
        )
        #expect(
            try sandbox.rows(
                "SELECT role, tool_calls_json IS NOT NULL, tool_result_json IS NOT NULL FROM messages ORDER BY seq"
            )
                == [["user", "0", "0"], ["assistant", "1", "0"], ["tool", "0", "1"], ["assistant", "0", "0"]]
        )
        // No permission row and no server row refers to the chat.
        #expect(try sandbox.filesContaining(Self.argument) == ["Database/localagent.sqlite"])
        #expect(try sandbox.count("generations") == 2)
        // The call was timed: how long the server took is saved with the call's result,
        // and the call has a row of its own that says a server's tool ran, and not which.
        #expect(
            try sandbox.rows(
                "SELECT tool_result_json LIKE '%\"duration_ms\":%' FROM messages WHERE role = 'tool'"
            ) == [["1"]]
        )
        #expect(
            try sandbox.rows("SELECT kind, outcome, anonymous, duration_ms IS NOT NULL FROM tool_runs")
                == [["mcp", "done", "0", "1"]]
        )
        #expect(try sandbox.toolRunProblems() == [])

        // Relaunch: the chat comes back with its rows and its servers, and starts nothing.
        do {
            let harness = try await launch(sandbox, replies: ["add": .text("second result")])
            let window = await harness.openWindow(chatID: chatID)
            let chat = window.chat
            #expect(chat.chat.sessionType == .agent)
            #expect(chat.chat.workingDirectory == nil)
            #expect(chat.chat.servers == [ChatServer(id: server.id, name: "Notes")])
            #expect(chat.usableServerIDs == [server.id])
            #expect(chat.serverChoices.map(\.name) == ["Notes"])
            #expect(chat.sessionNotice == nil)
            #expect(chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant])
            let row = try #require(chat.messages.flatMap(\.toolCalls).first)
            #expect(row.name == "add")
            #expect(row.serverName == "Notes")
            #expect(row.state == .finished(.succeeded))
            #expect(row.output == Self.output)
            #expect(row.arguments == [ToolCallViewModel.Argument(name: "text", value: Self.argument)])
            // At launch the server was checked, once, and no tool was called.
            await eventually { harness.launcher.launches.count == 1 }
            #expect(harness.launcher.calls.isEmpty)
            // Its row says how long it took, as it did before the relaunch, and the turn
            // has its summary line, worked out from what was saved.
            #expect(row.durationText() != nil)
            let answer = try #require(chat.messages.last)
            let summary = try #require(chat.turnSummary(for: answer))
            #expect(summary.hasPrefix("2 steps · 1 tool call · "))
            #expect(summary.hasSuffix(" in tools"))

            // The next turn starts the server and, the tool being saved as always-allow,
            // calls it without asking.
            try await harness.selectChatModel(in: chat, LiveSandbox.toolModel)
            await harness.engine.enqueue(.calling(Self.add("again", id: "add-2")))
            await harness.engine.enqueue(.reply("Added again."))
            chat.send("And another")
            await chat.generationTask?.value
            #expect(chat.tools.pendingRequest == nil)
            #expect(harness.launcher.calls.map(\.arguments) == [["text": "again"]])
            #expect(chat.messages.last?.content == "Added again.")
            // The model was shown the earlier call and its result, under the name it used.
            let request = try #require(await harness.engine.requests.first)
            #expect(request.tools.map(\.name) == ["Notes__add", "Notes__search"])
            #expect(request.messages.contains { $0.toolCalls.first?.name == "Notes__add" })
            #expect(request.messages.contains { $0.toolResult?.content == Self.output })

            // "Delete everything" removes the servers and their permissions with the rest,
            // stops the processes, and leaves nothing of them in any file.
            #expect(try !sandbox.filesContaining("Q4M8-SECRET-VALUE").isEmpty)
            #expect(try !sandbox.filesContaining("Q4M8 ARGUMENT").isEmpty)
            let settings = harness.session.makeSettings()
            await settings.load()
            settings.request(.deleteEverything)
            settings.confirmPendingAction()
            await settings.deleteTask?.value
            await eventually { harness.environment.servers.servers.isEmpty }
            #expect(!FileManager.default.fileExists(atPath: sandbox.serverFile.path(percentEncoded: false)))
            #expect(try sandbox.count("mcp_tool_permissions") == 0)
            // The tool calls' rows are analytics, and go with them.
            #expect(try sandbox.count("tool_runs") == 0)
            #expect(try sandbox.count("generations") == 0)
            for text in ["Q4M8-SECRET-VALUE", "NOTES_KEY", "Q4M8 ARGUMENT", "notes-server", Self.argument, Self.output]
            {
                #expect(try sandbox.filesContaining(text).isEmpty, "\(text)")
            }
            await eventually { harness.launcher.transport(for: "notes-server")?.closeCount == 1 }
            #expect(await harness.environment.servers.manager.configurations.isEmpty)
            window.close()
            await window.chat.closeTask?.value
            await harness.endWindowTasks()
        }
    }

    // MARK: An anonymous chat

    static let secretArgument = "Z9P3-ANON-ARGUMENT where the keys are"
    static let secretResult = "Z9P3-ANON-RESULT under the mat"
    static let secretQuestion = "Z9P3-ANON-QUESTION look it up"

    @Test("An anonymous chat that calls a server's tools writes nothing about it, and asks whatever is saved")
    func anonymousChatLeavesNothing() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addToolModel()
        let harness = try await launch(
            sandbox,
            replies: ["search": .text(Self.secretResult), "add": .text(Self.secretResult + " too")]
        )
        let server = MCPServerConfiguration(name: "Notes", command: "notes-server")
        try await harness.environment.servers.add(server)
        await harness.environment.servers.reload()
        let searchID = MCPToolDescriptor.ID(serverID: server.id, name: "search")
        // A persisted chat once set `search` to always allow.
        try await harness.environment.servers.permissions.setPermissionMode(.alwaysAllow, forTool: searchID)

        // The control: a persisted chat's text is found by the same search that must not
        // find the anonymous chat's.
        let persisted = await harness.openWindow()
        try await harness.selectChatModel(in: persisted.chat)
        await harness.exchange(in: persisted.chat, "Z9P3-PERSISTED-QUESTION", reply: .reply("Saved."))
        #expect(try sandbox.filesContaining("Z9P3-PERSISTED-QUESTION") == ["Database/localagent.sqlite"])
        let chatsBefore = try sandbox.count("chats")
        let messagesBefore = try sandbox.count("messages")
        let permissionsBefore = try sandbox.rows("SELECT hex(server_id), tool_name, mode FROM mcp_tool_permissions")
        #expect(permissionsBefore.count == 1)
        let generationsBefore = try sandbox.count("generations")

        let window = await harness.openAnonymousWindow()
        let chat = window.chat
        try await harness.selectChatModel(in: chat, LiveSandbox.toolModel)
        chat.setSessionType(.agent)
        #expect(chat.startExplanation.contains(ChatViewModel.anonymousServerNote))

        let search = ToolCall(id: "search-1", name: "Notes__search", arguments: ["query": .string(Self.secretArgument)])
        await harness.engine.enqueue(.calling(search))
        await harness.engine.enqueue(
            .calling(Self.add(Self.secretArgument), Self.add(Self.secretArgument, id: "add-2"))
        )
        await harness.engine.enqueue(.reply("Z9P3-ANON-ANSWER it is under the mat"))
        chat.send(Self.secretQuestion)

        // Saved as always-allow or not, the anonymous chat asks.
        await eventually { chat.tools.pendingRequest?.callID == "search-1" }
        #expect(harness.launcher.calls.isEmpty)
        chat.answerPermission(.allowOnce)
        // Its own "always allow" holds for this chat: the second `add` does not ask.
        await eventually { chat.tools.pendingRequest?.callID == "add-1" }
        chat.answerPermission(.alwaysAllow)
        await chat.generationTask?.value
        #expect(chat.messages.flatMap(\.toolCalls).map(\.state) == Array(repeating: .finished(.succeeded), count: 3))
        #expect(harness.launcher.calls.map(\.name) == ["search", "add", "add"])
        #expect(chat.messages.flatMap(\.toolCalls).first?.output == Self.secretResult)

        // Nothing about it is on disk: no rows, no saved permission, and none of what was
        // sent or returned in any file of the database's directory or in preferences.
        #expect(try sandbox.count("chats") == chatsBefore)
        #expect(try sandbox.count("messages") == messagesBefore)
        #expect(
            try sandbox.rows("SELECT hex(server_id), tool_name, mode FROM mcp_tool_permissions") == permissionsBefore
        )
        #expect(try sandbox.count("generations") == generationsBefore + 3, "one content-free row per response")
        // And one per tool call: that a server's tool ran, how it ended and how long it
        // took. Not which server and not which tool.
        #expect(
            try sandbox.rows(
                "SELECT kind, outcome, anonymous, duration_ms IS NOT NULL, app_version FROM tool_runs "
                    + "ORDER BY created_at, id"
            ) == Array(repeating: ["mcp", "done", "1", "1", LiveHarness.appVersion], count: 3)
        )
        #expect(try sandbox.toolRunProblems() == [])
        #expect(try sandbox.metricsProblems() == [])
        // The names the tools were offered and called under, and the title the server
        // gives one, are in no file. (The server's own name and the tool the persisted
        // chat allowed are in the tables the user's settings are kept in, and only there.)
        for name in ["Notes__search", "Notes__add", "Add a Note"] {
            #expect(try sandbox.filesContaining(name).isEmpty, "\(name) is in a file")
            #expect(try !sandbox.preferencesDump().contains(name), "\(name) is in preferences")
        }
        #expect(
            try sandbox.rows(
                "SELECT COUNT(*) FROM tool_runs WHERE kind LIKE '%Notes%' OR kind LIKE '%search%' "
                    + "OR kind LIKE '%add%' OR app_version LIKE '%Notes%'"
            ) == [["0"]]
        )
        let preferences = try sandbox.preferencesDump()
        for text in [Self.secretArgument, Self.secretResult, Self.secretQuestion, "Z9P3-ANON"] {
            #expect(try sandbox.filesContaining(text).isEmpty, "\(text) is in a file")
            #expect(!preferences.contains(text), "\(text) is in preferences")
        }
        #expect(try sandbox.filesContaining(chat.chat.id.uuidString).isEmpty)
        #expect(try sandbox.filesContaining(anyOf: [chat.chat.id.bytes]).isEmpty)

        // Closing discards it; the saved setting is as it was.
        window.close()
        await chat.closeTask?.value
        #expect(
            try await harness.environment.servers.permissions.toolsWithAlwaysAllow() == [searchID]
        )
        persisted.close()
        await persisted.chat.closeTask?.value
        await harness.environment.stopServers()
        await harness.endWindowTasks()
    }

    // MARK: The servers file, edited from outside

    @Test(
        "A server written into mcp.json while the app runs appears, is checked, and is offered in a tool chat; a broken edit loses nothing"
    )
    func fileEditedOutsideTheApp() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addToolModel()
        let harness = try await launch(sandbox, replies: [:])
        let directory = harness.environment.servers
        #expect(directory.entries.isEmpty)
        let window = await harness.openWindow()
        let chat = window.chat
        try await harness.selectChatModel(in: chat, LiveSandbox.toolModel)
        chat.setSessionType(.agent)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)

        // A coding agent, or the user in an editor, writes the file. The app is told its
        // folder changed, reads it, and checks the server without being asked.
        let good = """
            {"mcpServers": {
              "Notes": {"command": "notes-server", "args": ["--vault", "/tmp/vault"]},
              "Remote": {"url": "example.invalid/mcp"},
              "Missing": {"command": "no-such-program"}
            }}
            """
        harness.launcher.setFailure(.launchFailed(reason: "No such file or directory"), for: "no-such-program")
        try Data(good.utf8).write(to: sandbox.serverFile)
        harness.fileWatcher.fire()
        let notesID = MCPServerIdentity.id(forName: "Notes")
        await eventually { directory.marks.map(\.state) == [.running, .failed, .failed] }
        #expect(directory.marks.map(\.word) == ["Running · 2 tools", "Not supported", "Failed"])
        #expect(directory.marks[1].reason == MCPServerEntry.notSupportedReason)
        #expect(
            harness.launcher.launches.map(\.configuration.name) == ["Notes"],
            "the entry with a web address is never started"
        )
        // The chat has it at once, with its mark, and is ready to send.
        #expect(chat.serverChoices.map(\.name) == ["Notes", "Missing"])
        #expect(chat.serverChoices.first?.state == .running)
        #expect(chat.hasFailedServer)
        #expect(chat.sessionNotice == nil)
        await harness.engine.enqueue(.calling(Self.add("from the file")))
        await harness.engine.enqueue(.reply("Added."))
        chat.send("Add a note")
        await eventually { chat.tools.pendingRequest?.callID == "add-1" }
        chat.answerPermission(.allowOnce)
        await chat.generationTask?.value
        #expect(harness.launcher.calls.map(\.name) == ["add"])
        #expect(await harness.engine.requests.first?.tools.map(\.name) == ["Notes__add", "Notes__search"])

        // A broken edit: the servers known stay, the running one keeps running, and the
        // problem is reported with its place. The file is left exactly as it is.
        let broken = "{\"mcpServers\": {\n  \"Notes\": {\"command\": \"notes-server\",}\n}}"
        try Data(broken.utf8).write(to: sandbox.serverFile)
        harness.fileWatcher.fire()
        await eventually { directory.fileProblem != nil }
        #expect(directory.fileProblem?.line == 2)
        #expect(directory.entries.map(\.name) == ["Notes", "Remote", "Missing"])
        #expect(directory.status(of: notesID).isRunning)
        #expect(harness.launcher.transport(for: "notes-server")?.closeCount == 0)
        let settings = harness.session.makeSettings()
        settings.servers.setEnabled(false, for: notesID)
        await settings.servers.saveTask?.value
        #expect(settings.servers.errorMessage?.hasPrefix("mcp.json cannot be read, so it was not changed.") == true)
        #expect(try String(contentsOf: sandbox.serverFile, encoding: .utf8) == broken)

        // Fixed, with the server's arguments changed: the problem goes, the old process is
        // stopped, and the server is checked again as now configured.
        try Data(good.replacingOccurrences(of: "/tmp/vault", with: "/tmp/other").utf8).write(to: sandbox.serverFile)
        harness.fileWatcher.fire()
        await eventually { directory.fileProblem == nil }
        await eventually { harness.launcher.launches.filter { $0.configuration.name == "Notes" }.count == 2 }
        await eventually { directory.status(of: notesID).isRunning }
        #expect(harness.launcher.launches.last?.configuration.arguments == ["--vault", "/tmp/other"])

        // Removed from the file, the server is stopped and gone from the chat's menu.
        try Data("{\"mcpServers\": {}}".utf8).write(to: sandbox.serverFile)
        harness.fileWatcher.fire()
        await eventually { directory.entries.isEmpty }
        await eventually { harness.launcher.launches.last?.transport.closeCount == 1 }
        #expect(chat.usableServerIDs.isEmpty)
        window.close()
        await chat.closeTask?.value
        await harness.endWindowTasks()
    }

    // MARK: A grant belongs to a server that is defined, and to one program

    /// The servers file as someone other than the app writes it, and the app being told.
    private func writeFile(_ text: String, _ harness: LiveHarness) throws {
        try Data(text.utf8).write(to: harness.sandbox.serverFile)
        harness.fileWatcher.fire()
    }

    /// A launched app with a tool chat open, the Notes server running, and a call to its
    /// `add` tool waiting for the user's answer.
    private func askedAboutAdd(_ sandbox: LiveSandbox) async throws -> (LiveHarness, ChatViewModel) {
        try sandbox.addToolModel()
        let harness = try await launch(sandbox, replies: [:])
        harness.launcher.setScript(ScriptedServer(tools: Self.tools), for: "other-notes-server")
        try writeFile(#"{"mcpServers": {"Notes": {"command": "notes-server"}}}"#, harness)
        let directory = harness.environment.servers
        await eventually("the server runs") { directory.marks.map(\.state) == [.running] }
        let chat = await harness.openWindow().chat
        try await harness.selectChatModel(in: chat, LiveSandbox.toolModel)
        chat.setSessionType(.agent)
        await chat.saveTask?.value
        await harness.engine.enqueue(.calling(Self.add("first")))
        await harness.engine.enqueue(.reply("Done."))
        chat.send("Add a note")
        await eventually("the call asks") { chat.tools.pendingRequest?.callID == "add-1" }
        #expect(try sandbox.count("mcp_tool_permissions") == 0)
        return (harness, chat)
    }

    /// Sends another message and waits for its call to `add` to ask.
    private func askAgain(_ harness: LiveHarness, _ chat: ChatViewModel) async {
        await harness.engine.enqueue(.calling(Self.add("second", id: "add-2")))
        await harness.engine.enqueue(.reply("Done again."))
        chat.send("Add another")
        await eventually("the next call asks, and does not run on a grant") {
            chat.tools.pendingRequest?.callID == "add-2"
        }
    }

    @Test(
        "Always Allow answered after the server was taken out of the file saves nothing; a later server of that name asks"
    )
    func grantAfterTheServerWasRemovedOutside() async throws {
        let sandbox = try LiveSandbox()
        let (harness, chat) = try await askedAboutAdd(sandbox)
        let directory = harness.environment.servers

        // While the prompt is open, someone takes the entry out of the file. The app has
        // not even been told yet: the file is what counts.
        try Data(#"{"mcpServers": {}}"#.utf8).write(to: sandbox.serverFile)
        chat.answerPermission(.alwaysAllow)
        await chat.generationTask?.value
        #expect(try sandbox.count("mcp_tool_permissions") == 0)
        harness.fileWatcher.fire()
        await eventually("the server is gone") { directory.entries.isEmpty }
        #expect(try sandbox.count("mcp_tool_permissions") == 0)

        // A server is given the same name later, and so the same identifier. It is
        // another program, and nothing was left for it to inherit: its tool asks.
        try writeFile(#"{"mcpServers": {"Notes": {"command": "other-notes-server"}}}"#, harness)
        await eventually("the new server runs") { directory.marks.map(\.state) == [.running] }
        #expect(directory.alwaysAllowed.isEmpty)
        let sent = harness.launcher.calls.count
        await askAgain(harness, chat)
        #expect(harness.launcher.calls.count == sent)
        chat.answerPermission(.deny)
        await chat.generationTask?.value
        #expect(harness.launcher.transport(for: "other-notes-server")?.calls.isEmpty == true)
        await harness.environment.stopServers()
        await harness.endWindowTasks()
    }

    @Test("Always Allow answered after the server was removed in Settings saves nothing")
    func grantAfterTheServerWasRemovedInSettings() async throws {
        let sandbox = try LiveSandbox()
        let (harness, chat) = try await askedAboutAdd(sandbox)
        let notesID = MCPServerIdentity.id(forName: "Notes")

        let settings = harness.session.makeSettings().servers
        settings.requestRemoval(of: notesID)
        settings.confirmRemoval()
        await settings.saveTask?.value
        #expect(harness.environment.servers.entries.isEmpty)

        chat.answerPermission(.alwaysAllow)
        await chat.generationTask?.value
        #expect(try sandbox.count("mcp_tool_permissions") == 0)
        // The call the user allowed had no server left to go to, and says so.
        #expect(harness.launcher.calls.isEmpty)
        #expect(chat.messages.flatMap(\.toolCalls).map(\.output) == ["This server is not configured."])

        // Setting a tool to always allow from a Settings window that still shows the
        // server is refused the same way, in the store's words.
        settings.setPermission(.alwaysAllow, for: MCPToolDescriptor.ID(serverID: notesID, name: "search"))
        await settings.saveTask?.value
        #expect(settings.errorMessage == MCPServerStoreError.grantRefused.message)
        #expect(try sandbox.count("mcp_tool_permissions") == 0)
        await harness.environment.stopServers()
        await harness.endWindowTasks()
    }

    @Test(
        "Always Allow answered after the entry was given another program saves nothing, and the call is not sent to that program"
    )
    func grantAfterTheProgramChanged() async throws {
        let sandbox = try LiveSandbox()
        let (harness, chat) = try await askedAboutAdd(sandbox)
        let directory = harness.environment.servers
        let notesID = MCPServerIdentity.id(forName: "Notes")

        // While the prompt is open, the entry is given another command. The app notices,
        // stops the old program and checks the new one.
        try writeFile(#"{"mcpServers": {"Notes": {"command": "other-notes-server"}}}"#, harness)
        await eventually("the new program runs") {
            directory.server(notesID)?.command == "other-notes-server" && directory.status(of: notesID).isRunning
        }
        let other = try #require(harness.launcher.transport(for: "other-notes-server"))

        // The answer was to a question about the first program.
        chat.answerPermission(.alwaysAllow)
        await chat.generationTask?.value
        // It is not a grant to the second,
        #expect(try sandbox.count("mcp_tool_permissions") == 0)
        #expect(directory.alwaysAllowed.isEmpty)
        // and the call it allowed is not sent there either.
        #expect(harness.launcher.calls.isEmpty)
        #expect(
            chat.messages.flatMap(\.toolCalls).map(\.output)
                == ["The server was set up differently after this call was made, so the call was not sent."]
        )

        // The next turn takes its tools from the program that is there now, and asks.
        await askAgain(harness, chat)
        chat.answerPermission(.alwaysAllow)
        await chat.generationTask?.value
        #expect(other.calls.map(\.name) == ["add"])
        // Asked about this program and answered while it is this program: saved.
        #expect(
            try sandbox.rows("SELECT hex(server_id), tool_name FROM mcp_tool_permissions") == [
                [notesID.databaseHex, "add"]
            ]
        )
        await harness.environment.stopServers()
        await harness.endWindowTasks()
    }

    @Test("The live wiring gives every chat the one server manager, over the database's servers")
    func liveWiring() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        let directory = harness.environment.servers
        // The file's store is also the store of the tools' permissions, over the
        // database's rows: nothing else is handed the rows (`ServerFileStore`).
        #expect(directory.permissions is ServerFileStore)
        #expect(directory.fileURL == sandbox.serverFile)
        #expect(directory.checksAutomatically)
        await harness.environment.applyPreferences()
        #expect(directory.hasLoaded)
        #expect(directory.servers.isEmpty)

        // A server saved to the database reaches the manager without being started.
        let server = MCPServerConfiguration(name: "Notes", command: "notes-server")
        try await directory.add(server)
        await eventually { directory.servers == [server] }
        #expect(await directory.manager.configurations == [server])
        // Added, it is checked without being asked.
        await eventually { directory.status(of: server.id).isRunning }
        #expect(harness.launcher.launches.count == 1)
        #expect(FileManager.default.fileExists(atPath: sandbox.serverFile.path(percentEncoded: false)))

        // Left to itself, the wiring starts real processes; making it starts none.
        let real = AppEnvironment.live(
            database: try AppDatabase.inMemory(),
            engine: ScriptedEngine(),
            isArchitectureSupported: { _ in true },
            modelFolders: [sandbox.modelFolder],
            defaults: harness.defaults,
            appVersion: "1",
            serverFile: sandbox.root.appending(path: "Elsewhere/mcp.json")
        )
        #expect(await real.servers.manager.statuses.isEmpty)
    }
}
