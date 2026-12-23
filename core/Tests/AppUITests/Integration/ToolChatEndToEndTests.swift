import AgentTools
import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// Tool chats through the whole app: the real windows' view models, the real tool loop and
/// tool session, the real inference service and the real database, with a scripted engine
/// where the app has MLX.
///
/// The view-model tests check a turn with fakes for the stores. These check what sits
/// between the layers: what a tool chat leaves in the database and how it comes back after
/// a relaunch, and that an anonymous tool chat leaves nothing (AGENTS.md, hard rules 3 to 5).
@MainActor
@Suite("Tool chat, end to end", .hangBackstop)
struct ToolChatEndToEndTests {
    /// Starts a tool chat in a window's chat: the tool model, the type, the folder.
    private func configure(
        _ chat: ChatViewModel,
        as type: SessionType,
        in folder: String,
        harness: LiveHarness
    ) async throws {
        try await harness.selectChatModel(in: chat, LiveSandbox.toolModel)
        chat.setSessionType(type)
        chat.setWorkingFolder(URL(filePath: folder))
        await chat.saveTask?.value
        await chat.tools.refresh()
    }

    // MARK: A persisted tool chat, and a relaunch

    static let fileContent = "K7D2-FILE-CONTENT first line\n"
    static let command = "printf K7D2-COMMAND-OUTPUT"

    @Test("A coding-agent turn is saved step by step, and after a relaunch its tool rows come back as they were")
    func persistedTurnSurvivesARelaunch() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addToolModel()
        let folder = try sandbox.makeWorkingFolder("K7D2-WORK")
        let chatID = UUID()
        let write = ToolCall.write("notes.txt", Self.fileContent)
        let run = ToolCall.run(Self.command)
        let denied = ToolCall.write("denied.txt", "never written\n", id: "write-denied")

        // First launch.
        let workingFolder: String
        do {
            let harness = try await LiveHarness(sandbox: sandbox)
            await harness.environment.applyPreferences()
            let window = await harness.openWindow(chatID: chatID)
            let chat = window.chat
            try await configure(chat, as: .agent, in: folder, harness: harness)
            workingFolder = try #require(chat.tools.workingFolder)
            // Choosing the type and the folder saves nothing of the chat: no row, and the
            // folder in no file of the database's directory.
            #expect(try sandbox.count("chats") == 0)
            #expect(try sandbox.filesContaining("K7D2-WORK").isEmpty)

            await harness.engine.enqueue(.calling(write, saying: "Writing the notes."))
            await harness.engine.enqueue(.calling(run, denied, saying: "Checking."))
            await harness.engine.enqueue(.reply("All done."))
            chat.draft = "Write the notes and check them"
            chat.send()

            // Ask: the write waits. The response that asked for it is already saved, so
            // quitting now would lose nothing that was produced.
            await eventually { chat.tools.pendingRequest?.callID == "write-1" }
            #expect(!FileManager.default.fileExists(atPath: folder + "/notes.txt"))
            #expect(try sandbox.rows("SELECT role FROM messages ORDER BY seq") == [["user"], ["assistant"]])
            #expect(try sandbox.count("generations") == 1)
            chat.answerPermission(.allowOnce)

            // The command asks next, and is allowed; the second write is denied.
            await eventually { chat.tools.pendingRequest?.callID == "run-1" }
            #expect(FileManager.default.contents(atPath: folder + "/notes.txt") == Data(Self.fileContent.utf8))
            chat.answerPermission(.allowOnce)
            await eventually { chat.tools.pendingRequest?.callID == "write-denied" }
            chat.answerPermission(.deny)
            await chat.generationTask?.value

            #expect(chat.storageError == nil)
            #expect(chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant, .tool, .tool, .assistant])
            #expect(
                chat.messages.flatMap(\.toolCalls).map(\.state) == [
                    .finished(.succeeded), .finished(.succeeded), .finished(.denied),
                ]
            )
            #expect(chat.tools.changedFiles == [ChangedFile(path: "notes.txt", change: .created)])
            #expect(!FileManager.default.fileExists(atPath: folder + "/denied.txt"))
            #expect(try sandbox.count("folder_permissions") == 0, "allow once saves nothing")
            window.close()
            await chat.closeTask?.value
            await harness.endWindowTasks()
        }

        // What is on disk: the chat with its type and folder, each message in order, one
        // metrics row per response, and the tool output once, in the result.
        #expect(
            try sandbox.rows("SELECT session_type, working_dir FROM chats") == [["agent", workingFolder]]
        )
        #expect(
            try sandbox.rows(
                "SELECT role, content, tool_calls_json IS NOT NULL, tool_result_json IS NOT NULL FROM messages ORDER BY seq"
            )
                == [
                    ["user", "Write the notes and check them", "0", "0"],
                    ["assistant", "Writing the notes.", "1", "0"],
                    ["tool", "", "0", "1"],
                    ["assistant", "Checking.", "1", "0"],
                    ["tool", "", "0", "1"],
                    ["tool", "", "0", "1"],
                    ["assistant", "All done.", "0", "0"],
                ]
        )
        #expect(try sandbox.count("generations") == 3)
        #expect(
            try sandbox.rows("SELECT COUNT(*) FROM messages WHERE generation_id IN (SELECT id FROM generations)")
                == [["3"]]
        )
        // Each row counts its own response: how many tools it was offered and how many
        // calls it made. The write the user denied was a call the model made and the
        // engine accepted, so it is counted; the row is about the response, not the tool.
        let offered = try #require(try sandbox.rows("SELECT DISTINCT tools_offered FROM generations").first?.first)
        #expect((offered.flatMap { Int($0) } ?? 0) > 0)
        #expect(
            try sandbox.metricsCounts() == [
                ["0", offered, "1", "0", "0", "window"],
                ["0", offered, "2", "0", "0", "window"],
                ["0", offered, "0", "0", "0", "window"],
            ]
        )
        #expect(try sandbox.metricsProblems() == [])
        #expect(try sandbox.filesContaining("K7D2-COMMAND-OUTPUT") == ["Database/localagent.sqlite"])

        // Relaunch: a new database connection, catalog, engine and preferences.
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        let window = await harness.openWindow()
        // The sidebar lists it as a coding-agent chat.
        let listed = try #require(window.sidebar.groups.flatMap(\.chats).first)
        #expect(listed.id == chatID)
        #expect(listed.sessionType == .agent)
        #expect(window.sidebar.symbolName(for: listed) == SessionType.agent.symbolName)

        window.select(chatID)
        let chat = window.chat
        await chat.loadTask?.value
        await chat.tools.refresh()
        #expect(chat.chat.sessionType == .agent)
        #expect(chat.tools.workingFolder == workingFolder)
        #expect(chat.sessionNotice == nil)
        #expect(!chat.canConfigureSession)
        #expect(chat.tools.permissionMode == .ask)
        // The rows, their targets, their outcomes and their output are as they were.
        let rows = chat.messages.flatMap(\.toolCalls)
        #expect(rows.map(\.name) == ["write_file", "run_command", "write_file"])
        #expect(rows.map(\.target) == ["notes.txt", Self.command, "denied.txt"])
        #expect(rows.map(\.state) == [.finished(.succeeded), .finished(.succeeded), .finished(.denied)])
        #expect(rows[1].output == "Exit status: 0\nK7D2-COMMAND-OUTPUT")
        #expect(rows[0].arguments.map(\.value) == ["notes.txt", Self.fileContent])
        #expect(
            chat.transcriptMessages.map(\.content) == [
                "Write the notes and check them", "Writing the notes.", "Checking.", "All done.",
            ]
        )
        #expect(chat.messages.compactMap(\.metrics).count == 3)
        #expect(chat.footer == .none)
        // The inspector's list is the session's, in memory, so it starts empty.
        #expect(chat.tools.changedFiles.isEmpty)

        // The conversation carries on, with the saved tool turn in what the model is sent.
        let edit = ToolCall.edit("notes.txt", "first", "second")
        await harness.engine.enqueue(.calling(edit))
        await harness.engine.enqueue(.reply("Edited."))
        chat.draft = "Change first to second"
        chat.send()
        await eventually { chat.tools.pendingRequest != nil }
        chat.answerPermission(.alwaysAllow)
        await chat.generationTask?.value

        #expect(
            String(decoding: try #require(FileManager.default.contents(atPath: folder + "/notes.txt")), as: UTF8.self)
                == "K7D2-FILE-CONTENT second line\n"
        )
        let request = try #require(await harness.engine.requests.first)
        #expect(request.conversationID == chatID)
        #expect(
            request.messages.filter { $0.role != .system }.map(\.role) == [
                .user, .assistant, .tool, .assistant, .tool, .tool, .assistant, .user,
            ]
        )
        #expect(
            request.messages.compactMap(\.toolResult).map(\.content).contains("Exit status: 0\nK7D2-COMMAND-OUTPUT")
        )
        // "Always allow" was saved for the folder, and the toolbar shows it.
        #expect(
            try sandbox.rows("SELECT working_dir, mode FROM folder_permissions") == [[workingFolder, "always_allow"]]
        )
        #expect(chat.tools.permissionMode == .alwaysAllow)
        #expect(chat.tools.changedFiles == [ChangedFile(path: "notes.txt", change: .modified)])
        #expect(try sandbox.count("messages") == 11)
        #expect(try sandbox.count("generations") == 5)
        await harness.endWindowTasks()
    }

    // MARK: An anonymous tool chat

    /// In every anonymous marker and nowhere else.
    static let tag = "W5X9"
    static let anonymousQuestion = "W5X9-ANON-QUESTION look at my private project"
    static let anonymousContent = "W5X9-ANON-CONTENT written by the agent\n"
    static let anonymousFile = "W5X9-ANON-FILE.txt"
    static let anonymousCommand = "printf W5X9-ANON-OUTPUT; cat W5X9-ANON-SECRET.txt"
    static let anonymousSecret = "W5X9-ANON-SECRET what the file held"
    static let anonymousAnswer = "W5X9-ANON-ANSWER the project looks fine"

    @Test("An anonymous coding-agent exchange leaves content-free metrics rows on disk and nothing else")
    func anonymousExchangeLeavesNothing() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addToolModel()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        let database = "Database/localagent.sqlite"

        // A persisted agent chat first, in the same database: the positive control. Its
        // folder, its call and its result must be found by the byte search that then must
        // not find the anonymous chat's.
        let persistedFolder = try sandbox.makeWorkingFolder("K7D2-PERSISTED-WORK")
        let persistedID = UUID()
        let persisted = await harness.openWindow(chatID: persistedID)
        try await configure(persisted.chat, as: .agent, in: persistedFolder, harness: harness)
        await harness.engine.enqueue(.calling(.write("K7D2-PERSISTED-FILE.txt", "K7D2-PERSISTED-CONTENT\n")))
        await harness.engine.enqueue(.reply("K7D2-PERSISTED-ANSWER"))
        persisted.chat.draft = "K7D2-PERSISTED-QUESTION"
        persisted.chat.send()
        await eventually { persisted.chat.tools.pendingRequest != nil }
        persisted.chat.answerPermission(.alwaysAllow)
        await persisted.chat.generationTask?.value
        for control in ["K7D2-PERSISTED-WORK", "K7D2-PERSISTED-FILE.txt", "K7D2-PERSISTED-ANSWER"] {
            #expect(try sandbox.filesContaining(control) == [database], "\(control)")
        }
        #expect(
            try sandbox.filesContaining("K7D2-PERSISTED-CONTENT")
                == [database, "K7D2-PERSISTED-WORK/K7D2-PERSISTED-FILE.txt"]
        )
        #expect(try sandbox.count("chats") == 1)
        #expect(try sandbox.count("messages") == 4)
        #expect(try sandbox.count("folder_permissions") == 1)
        #expect(try sandbox.count("generations") == 2)

        // The anonymous coding agent, in a folder of its own that holds a file to read.
        let folder = try sandbox.makeWorkingFolder("W5X9-ANON-WORK")
        try Data(Self.anonymousSecret.utf8).write(to: URL(filePath: folder + "/W5X9-ANON-SECRET.txt"))
        let window = await harness.openAnonymousWindow()
        let chat = window.chat
        let anonymousID = chat.chat.id
        try await configure(chat, as: .agent, in: folder, harness: harness)
        #expect(chat.isAnonymous)
        #expect(chat.tools.permissionMode == .ask)

        await harness.engine.enqueue(
            .calling(.write(Self.anonymousFile, Self.anonymousContent), .read("W5X9-ANON-SECRET.txt"))
        )
        await harness.engine.enqueue(.calling(.run(Self.anonymousCommand)))
        await harness.engine.enqueue(.reply(Self.anonymousAnswer))
        chat.draft = Self.anonymousQuestion
        chat.send()
        // Ask, and the answer is "always allow": it holds for this chat and is not saved.
        await eventually { chat.tools.pendingRequest != nil }
        #expect(chat.tools.pendingPrompt?.workingFolder == chat.tools.workingFolder)
        chat.answerPermission(.alwaysAllow)
        await chat.generationTask?.value

        // The exchange happened, in memory, and the tools' effects are real.
        #expect(chat.storageError == nil)
        #expect(chat.messages.map(\.role) == [.user, .assistant, .tool, .tool, .assistant, .tool, .assistant])
        let rows = chat.messages.flatMap(\.toolCalls)
        #expect(rows.map(\.state) == [.finished(.succeeded), .finished(.succeeded), .finished(.succeeded)])
        #expect(rows[1].output?.contains(Self.anonymousSecret) == true)
        #expect(rows[2].output == "Exit status: 0\nW5X9-ANON-OUTPUT" + Self.anonymousSecret)
        #expect(chat.tools.permissionMode == .alwaysAllow)
        #expect(chat.tools.changedFiles == [ChangedFile(path: Self.anonymousFile, change: .created)])
        #expect(
            FileManager.default.contents(atPath: folder + "/" + Self.anonymousFile) == Data(Self.anonymousContent.utf8)
        )
        let store = try #require(harness.anonymousStores.all.first as? InMemoryChatStore)
        #expect(await store.messages().count == 7)
        #expect(await store.chat().workingDirectory == chat.tools.workingFolder)
        #expect(await store.chat().sessionType == .agent)

        // In the database: nothing of it. No chat, no message, no permission; three
        // metrics rows flagged anonymous that no message points at.
        #expect(try sandbox.count("chats") == 1)
        #expect(try sandbox.count("messages") == 4)
        #expect(try sandbox.rows("SELECT working_dir FROM folder_permissions").count == 1)
        #expect(try sandbox.rows("SELECT COUNT(*) FROM folder_permissions WHERE working_dir LIKE '%W5X9%'") == [["0"]])
        #expect(
            try sandbox.rows("SELECT anonymous, COUNT(*) FROM generations GROUP BY anonymous ORDER BY anonymous")
                == [["0", "2"], ["1", "3"]]
        )
        #expect(
            try sandbox.rows(
                "SELECT COUNT(*) FROM generations WHERE anonymous = 1 "
                    + "AND id IN (SELECT generation_id FROM messages WHERE generation_id IS NOT NULL)"
            ) == [["0"]]
        )
        #expect(try await harness.environment.library.summaries(matching: "").map(\.id) == [persistedID])
        #expect(try await harness.environment.permissionCatalog.foldersWithAlwaysAllow().count == 1)

        // The dashboard, over the same database: its Tools section counts the calls of
        // both chats by kind, and has a second table to export. It knows nothing else.
        let dashboard = harness.session.makeDashboard()
        await dashboard.reload()
        #expect(dashboard.showsTools)
        #expect(dashboard.toolRows.map(\.kind) == [.writeFile, .readFile, .runCommand])
        #expect(dashboard.toolRows.map(\.calls) == [2, 1, 1])
        #expect(dashboard.toolRows.allSatisfy { $0.medianDurationMs != nil && $0.errors + $0.denied == 0 })
        #expect(dashboard.exportChoices == [.responses, .toolCalls])
        #expect(dashboard.tiles.map(\.label).suffix(2) == ["Tool calls", "Tool calls rejected"])
        dashboard.exportCSV(.toolCalls)
        await dashboard.exportTask?.value
        let exported = String(decoding: try #require(dashboard.exportData), as: UTF8.self)
        #expect(exported.components(separatedBy: "\r\n").count == 6, "A header, four rows, and the last line's end")
        #expect(!exported.contains("W5X9"))
        #expect(!exported.contains(chat.chat.id.uuidString))
        dashboard.exportCancelled()

        // What the anonymous rows say about the tools is how many were offered and how
        // many calls each response made: whole numbers, in rows that are the documented
        // columns' values and nothing else.
        let offered = String(await harness.engine.requests.last?.tools.count ?? 0)
        #expect(offered != "0")
        #expect(
            try sandbox.metricsCounts() == [
                ["0", offered, "1", "0", "0", "window"],
                ["0", offered, "0", "0", "0", "window"],
                ["1", offered, "2", "0", "0", "window"],
                ["1", offered, "1", "0", "0", "window"],
                ["1", offered, "0", "0", "0", "window"],
            ]
        )
        #expect(try sandbox.metricsProblems() == [])
        // Each tool call has a row of its own, in both modes: the kind of built-in tool,
        // how the call ended, and how long the tool ran. Those three, a time, the flag and
        // the app's version are the whole row.
        #expect(
            try sandbox.rows(
                "SELECT anonymous, kind, outcome, duration_ms IS NOT NULL, app_version FROM tool_runs "
                    + "ORDER BY created_at, id"
            ) == [
                ["0", "write_file", "done", "1", LiveHarness.appVersion],
                ["1", "write_file", "done", "1", LiveHarness.appVersion],
                ["1", "read_file", "done", "1", LiveHarness.appVersion],
                ["1", "run_command", "done", "1", LiveHarness.appVersion],
            ]
        )
        #expect(try sandbox.toolRunProblems() == [])
        // A built-in tool's name is one of the app's own words, and the only place the
        // two tools that only the anonymous agent called are named is that column: no
        // message holds them, and preferences do not.
        for name in ["read_file", "run_command"] {
            #expect(try sandbox.filesContaining(name) == [database], "\(name)")
            #expect(
                try sandbox.rows(
                    "SELECT COUNT(*) FROM messages WHERE tool_calls_json LIKE '%\(name)%' "
                        + "OR tool_result_json LIKE '%\(name)%' OR content LIKE '%\(name)%'"
                ) == [["0"]],
                "\(name)"
            )
            #expect(try !sandbox.preferencesDump().contains(name), "\(name)")
        }

        // In the files: the question, the answer, the tool arguments, the command, its
        // output and what was read are in no file of the database's directory. The only
        // files that hold a marker are the ones in the working folder: the one that was
        // there, and the one the agent wrote.
        for marker in [
            Self.anonymousQuestion, Self.anonymousAnswer, "W5X9-ANON-OUTPUT", "W5X9-ANON-WORK", "printf W5X9",
            "W5X9-ANON-FILE",
        ] {
            #expect(try sandbox.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(
            try sandbox.filesContaining(Self.tag)
                == ["W5X9-ANON-WORK/W5X9-ANON-FILE.txt", "W5X9-ANON-WORK/W5X9-ANON-SECRET.txt"]
        )
        let id = anonymousID
        #expect(try sandbox.filesContaining(anyOf: [id.bytes, Data(id.uuidString.utf8)]).isEmpty)
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])
        // Preferences: nothing from the anonymous conversation, its folder included. The
        // one folder there is the default working folder, which the persisted chat set and
        // the anonymous chat's own choice did not replace. Nothing else of either chat.
        let preferences = try sandbox.preferencesDump()
        #expect(!preferences.contains(Self.tag))
        #expect(preferences.contains("K7D2-PERSISTED-WORK"))
        #expect(harness.environment.preferences.defaultWorkingFolder?.hasSuffix("K7D2-PERSISTED-WORK") == true)
        for content in [
            "K7D2-PERSISTED-QUESTION", "K7D2-PERSISTED-ANSWER", "K7D2-PERSISTED-FILE", "K7D2-PERSISTED-CONTENT",
        ] {
            #expect(!preferences.contains(content), "\(content)")
        }
        // The search can find things in them: the model that was used is saved there.
        #expect(preferences.contains(LiveSandbox.toolModel))

        // Closing the window drops the conversation, the folder and the grant.
        window.close()
        await chat.closeTask?.value
        #expect(chat.messages.isEmpty)
        #expect(chat.tools.loop == nil)
        #expect(await store.messages().isEmpty)
        #expect(await store.chat().workingDirectory == nil)
        #expect(try sandbox.filesContaining(Self.tag).count == 2)
        #expect(try sandbox.count("folder_permissions") == 1)

        // A new anonymous chat in the folder the persisted chat set to "always allow"
        // does not read that setting: it asks.
        let second = await harness.openAnonymousWindow()
        try await configure(second.chat, as: .agent, in: persistedFolder, harness: harness)
        #expect(second.chat.tools.permissionMode == .ask)
        await harness.engine.enqueue(.calling(.write("W5X9-SECOND.txt", "x\n")))
        second.chat.draft = "W5X9 again"
        second.chat.send()
        await eventually { second.chat.tools.pendingRequest != nil }
        #expect(!FileManager.default.fileExists(atPath: persistedFolder + "/W5X9-SECOND.txt"))
        second.close()
        await second.chat.closeTask?.value
        #expect(!FileManager.default.fileExists(atPath: persistedFolder + "/W5X9-SECOND.txt"))
        #expect(try sandbox.count("chats") == 1)
        #expect(try sandbox.count("messages") == 4)
        await harness.endWindowTasks()
    }
}
