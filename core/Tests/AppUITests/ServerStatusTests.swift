import AppCore
import AppKit
import Foundation
import MCPClient
import MCPTestSupport
import Persistence
import Testing

@testable import AppUI

/// The mark beside a server: what it says for every state, and why a server does not work.
@Suite("Server marks", .hangBackstop)
struct ServerMarkTests {
    static let notes = MCPServerConfiguration(name: "Notes", command: "npx", arguments: ["-y", "notes server"])

    static func mark(_ status: MCPServerStatus, output: String = "", server: MCPServerConfiguration = notes)
        -> ServerMark
    {
        ServerMark(MCPServerEntry(server), status: status, errorOutput: output)
    }

    @Test("Every state has its own word and its own symbol, so colour is never the only sign")
    func states() {
        let running = Self.mark(.running(toolCount: 12, era: .modern, protocolVersion: "2026-07-28"))
        #expect(running.state == .running)
        #expect(running.word == "Running · 12 tools")
        #expect(running.reason == nil)
        #expect(Self.mark(.running(toolCount: 1, era: .legacy, protocolVersion: "x")).word == "Running · 1 tool")

        let starting = Self.mark(.starting)
        #expect(starting.state == .starting)
        #expect(starting.word == "Starting…")

        let unchecked = Self.mark(.stopped)
        #expect(unchecked.state == .unchecked)
        #expect(unchecked.word == "Not started")

        var off = Self.notes
        off.isEnabled = false
        // A server that is switched off is grey whatever its process last did.
        let switchedOff = Self.mark(.failed(reason: "x"), server: off)
        #expect(switchedOff.state == .off)
        #expect(switchedOff.word == "Switched off")
        #expect(switchedOff.reason == nil)

        let failed = Self.mark(.failed(reason: "The server refused the connection: no key"))
        #expect(failed.state == .failed)
        #expect(failed.word == "Failed")
        #expect(failed.reason == "The server refused the connection: no key")
        #expect(failed.errorOutput == nil)
        #expect(failed.commandLine == "npx -y 'notes server'")
        #expect(failed.id == Self.notes.id)

        // An entry that is not a server the app can start is red too, with its reason.
        let remote = ServerMark(MCPServerEntry(name: "Remote"), status: .stopped, errorOutput: "")
        #expect(remote.state == .failed)
        #expect(remote.word == "Not supported")
        #expect(remote.reason == MCPServerEntry.notSupportedReason)
        #expect(remote.commandLine == nil)
        let broken = ServerMark(
            MCPServerEntry(name: "Broken", invalid: "The entry has no \"command\"."),
            status: .stopped,
            errorOutput: ""
        )
        #expect(broken.state == .failed)
        #expect(broken.word == "Not valid")
        #expect(broken.reason == "The entry has no \"command\".")

        let states: [ServerMark.State] = [.running, .failed, .starting, .off, .unchecked]
        #expect(Set(states.map(\.symbolName)).count == states.count)
        #expect(Set([running, starting, unchecked, switchedOff, failed].map(\.word)).count == 5)
    }

    @Test("A failure is said in words a person can act on")
    func reasons() {
        let exited = MCPError.serverExited.message
        // The program is not on the login shell's PATH.
        // The texts are the launch shell's own, as the transport's tests find them.
        var mark = Self.mark(.failed(reason: exited), output: "profile noise\nzsh:3: command not found: npx\n")
        #expect(
            mark.reason
                == "The program \"npx\" was not found. LocalAgent looks where your login shell does (the PATH set in "
                + "~/.zprofile). npx comes with Node.js: install it, then try again."
        )
        #expect(mark.errorOutput == "profile noise\nzsh:3: command not found: npx")
        // A program nobody is known to provide gets no such hint.
        #expect(
            ServerMark.explanation(
                of: exited,
                command: "my-server",
                errorOutput: "zsh:3: command not found: my-server\n"
            )
                == "The program \"my-server\" was not found. LocalAgent looks where your login shell does (the PATH "
                + "set in ~/.zprofile)."
        )
        // A path that leads nowhere.
        #expect(
            ServerMark.explanation(
                of: exited,
                command: "/opt/x/uvx",
                errorOutput: "zsh:3: no such file or directory: /opt/x/uvx\n"
            )
                == "There is no program at /opt/x/uvx. Check the path. uvx comes with uv: install it, then try again."
        )
        #expect(
            ServerMark.explanation(
                of: exited,
                command: "/opt/server",
                errorOutput: "zsh:3: permission denied: /opt/server\n"
            )
                == "/opt/server may not be run: permission denied. Make it executable (chmod +x), or check the path."
        )
        // It started and went away, with or without a word.
        #expect(
            ServerMark.explanation(of: exited, command: "npx", errorOutput: "Error: no vault\n")
                == "The server's program exited by itself. What it wrote last is below."
        )
        #expect(
            ServerMark.explanation(of: exited, command: "npx", errorOutput: " \n")
                == "The server's program exited by itself, without saying why."
        )
        // The same words from the server's own program, about a file of its own, or from
        // the shell about something a profile ran, do not say the server's program is missing.
        for output in [
            "Error: ENOENT: no such file or directory, stat '/Users/me/Vault'\n",
            "server.py: Permission denied: /var/db/notes\npermission denied: npx\n",
            "/Users/me/.zprofile:4: command not found: brew\n",
            "zsh:3: command not found: npx-wrapper\n",
        ] {
            #expect(
                ServerMark.explanation(of: exited, command: "npx", errorOutput: output)
                    == "The server's program exited by itself. What it wrote last is below."
            )
        }
        // It never answered.
        #expect(
            ServerMark.explanation(of: MCPError.startupTimedOut.message, command: "sleep", errorOutput: "")
                .hasPrefix("The program started but did not answer as an MCP server in time.")
        )
        // Anything else is said as the client said it.
        #expect(ServerMark.explanation(of: "Something else.", command: "x", errorOutput: "") == "Something else.")

        // Only the last lines of what a server wrote are shown.
        let long = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n\n"
        mark = Self.mark(.failed(reason: exited), output: long)
        #expect(mark.errorOutput?.components(separatedBy: "\n").count == ServerMark.errorOutputLineCount)
        #expect(mark.errorOutput?.hasSuffix("line 20") == true)
        #expect(ServerMark.lastLines(of: "", count: 3) == "")
    }

    @Test("Copy Details gives the reason, the command and what the server wrote")
    func details() {
        let mark = Self.mark(.failed(reason: MCPError.serverExited.message), output: "Error: no vault\n")
        #expect(
            mark.details == """
                MCP server "Notes": Failed.
                The server's program exited by itself. What it wrote last is below.
                Command: npx -y 'notes server'
                Error output:
                Error: no vault
                """
        )
        let remote = ServerMark(MCPServerEntry(name: "Remote"), status: .stopped, errorOutput: "")
        #expect(remote.details == "MCP server \"Remote\": Not supported.\n" + MCPServerEntry.notSupportedReason)
        #expect(Self.mark(.starting).details == "MCP server \"Notes\": Starting….\nCommand: npx -y 'notes server'")
    }

    @Test("The badge counts the servers that do not work, and only those")
    func failedCount() {
        let running = Self.mark(.running(toolCount: 2, era: .legacy, protocolVersion: "x"))
        let failed = Self.mark(.failed(reason: "x"))
        var off = Self.notes
        off.isEnabled = false
        #expect(ServerMark.failedCount(of: []) == 0)
        #expect(ServerMark.failedCount(of: [running, failed, failed]) == 2)
        let others = [Self.mark(.starting), Self.mark(.stopped, server: off), Self.mark(.stopped)]
        #expect(ServerMark.failedCount(of: others) == 0)
        #expect(ServerMark.failedCount(of: [running]) == 0)
    }
}

/// Checking servers without being asked, so that the mark is true: at launch, when a server
/// is added or changed, and when Settings > MCP Servers is opened.
@MainActor
@Suite("Automatic server checks", .hangBackstop)
struct ServerCheckTests {
    let launcher = ScriptedLauncher()
    let store = InMemoryMCPServerStore()
    let directory: ServerDirectory

    init() {
        directory = ServerDirectory(
            store: store,
            permissions: store,
            manager: .scripted(launcher),
            checksAutomatically: true
        )
    }

    func launches(_ command: String) -> Int {
        launcher.launches.filter { $0.configuration.command == command }.count
    }

    @Test("At launch every server that is switched on is started, and one that is off is not")
    func launch() async throws {
        let notes = MCPServerConfiguration(name: "Notes", command: "notes")
        let broken = MCPServerConfiguration(name: "Broken", command: "broken")
        let off = MCPServerConfiguration(name: "Off", command: "off", isEnabled: false)
        for server in [notes, broken, off] { try await store.saveServer(server) }
        launcher.setFailure(.launchFailed(reason: "No such file or directory"), for: "broken")

        await directory.loaded()
        // Reading the servers starts nothing by itself: the launch asks for the checks.
        #expect(launcher.launches.isEmpty)
        #expect(directory.marks.map(\.state) == [.unchecked, .unchecked, .off])
        directory.checkAtLaunch()
        await eventually { directory.marks.map(\.state) == [.running, .failed, .off] }
        #expect(directory.mark(of: notes.id)?.word == "Running · 1 tool")
        #expect(directory.mark(of: broken.id)?.reason == "The server could not be started: No such file or directory.")
        #expect(directory.mark(of: UUID()) == nil)
        await eventually { directory.tools[notes.id]?.map(\.name) == ["echo"] }
        #expect(launches("off") == 0)
        await eventually { directory.checks.isEmpty }

        // Asked again (Settings is opened), a running server is left alone and the failed
        // one is tried again.
        launcher.setFailure(nil, for: "broken")
        directory.checkAll()
        // The status stream can report running before the retry clears the previous error.
        await directory.checks[broken.id]?.value
        #expect(directory.status(of: broken.id).isRunning)
        #expect(launches("notes") == 1)
        #expect(launches("broken") == 1)
        #expect(directory.errorOutputs[broken.id] == nil)

        // A directory that does not check automatically starts nothing at launch.
        let quiet = ServerDirectory(store: store, permissions: store, manager: .scripted(ScriptedLauncher()))
        await quiet.loaded()
        quiet.checkAtLaunch()
        #expect(quiet.checks.isEmpty)
        await directory.manager.stopAll()
    }

    @Test("A server that is added, changed or switched on is checked at once; other changes start nothing")
    func changes() async throws {
        await directory.loaded()
        var notes = MCPServerConfiguration(name: "Notes", command: "notes")
        try await store.saveServer(notes)
        await eventually { directory.status(of: notes.id).isRunning }
        #expect(launches("notes") == 1)

        // A tool switched off: the same process, nothing restarted.
        notes.disabledTools = ["echo"]
        try await store.saveServer(notes)
        await eventually { directory.server(notes.id)?.disabledTools == ["echo"] }
        #expect(launches("notes") == 1)

        // Another command: the manager stops the old process and the new one is checked.
        notes.command = "notes-two"
        try await store.saveServer(notes)
        await eventually { launches("notes-two") == 1 }
        await eventually { directory.status(of: notes.id).isRunning }
        #expect(launcher.transport(for: "notes")?.closeCount == 1)

        // Switched off it is stopped; switched on again it is checked again.
        notes.isEnabled = false
        try await store.saveServer(notes)
        await eventually { directory.mark(of: notes.id)?.state == .off }
        #expect(await directory.manager.status(of: notes.id) == .stopped)
        directory.check(notes.id)
        #expect(directory.checks.isEmpty, "a server that is switched off is never started")
        notes.isEnabled = true
        try await store.saveServer(notes)
        await eventually { launches("notes-two") == 2 }
        await eventually { directory.status(of: notes.id).isRunning }
        await directory.manager.stopAll()
    }

    @Test("Try Again stops a server and starts it again; what a failed server wrote is kept for its row")
    func tryAgain() async throws {
        launcher.setScript(ScriptedServer(startError: "no key"), for: "notes")
        let notes = MCPServerConfiguration(name: "Notes", command: "notes")
        try await store.saveServer(notes)
        await directory.loaded()
        directory.check(notes.id)
        directory.check(notes.id)
        #expect(directory.checks.count == 1, "one check at a time")
        await eventually { directory.mark(of: notes.id)?.state == .failed }
        #expect(directory.mark(of: notes.id)?.reason == "The server refused the connection: no key")
        await eventually { directory.checks.isEmpty }

        launcher.setScript(ScriptedServer(), for: "notes")
        directory.recheck(notes.id)
        await eventually { directory.mark(of: notes.id)?.state == .running }
        #expect(launches("notes") == 2)
        await eventually { directory.checks.isEmpty }
        // It dies by itself: its last words are fetched for the row.
        let transport = try #require(launcher.transport(for: "notes"))
        transport.errorOutput = "Error: lost the vault\n"
        transport.end()
        await eventually { directory.mark(of: notes.id)?.errorOutput == "Error: lost the vault" }
        #expect(
            directory.mark(of: notes.id)?.reason
                == "The server's program exited by itself. What it wrote last is below."
        )

        // Nothing to try again on a server that is not there.
        directory.recheck(UUID())
        #expect(directory.checks.isEmpty)
        // A server removed while its check runs takes no status from it.
        directory.recheck(notes.id)
        await store.removeServer(notes.id)
        await eventually { directory.checks.isEmpty && directory.entries.isEmpty }
        #expect(directory.errorOutputs.isEmpty)
        await directory.manager.stopAll()
    }
}

/// Settings > MCP Servers: the ways in, the file, and what a row offers when it is red.
@MainActor
@Suite("MCP Servers setup", .hangBackstop)
struct ServerSetupTests {
    let harness = Harness()
    let model: MCPSettingsViewModel

    init() {
        model = MCPSettingsViewModel(environment: harness.environment, pasteboard: harness.pasteboard)
    }

    @Test("With no servers the section is the setup; opening it checks the servers there are")
    func emptyAndOpened() async throws {
        #expect(!model.isEmpty, "nothing is said before the first read")
        await model.run()
        #expect(model.isEmpty)
        #expect(model.emptyMessage == "No servers yet.")
        #expect(model.failedCount == 0)
        #expect(model.fileProblem == nil)
        #expect(model.rows.isEmpty)

        let notes = await harness.addServer("Notes")
        await harness.addServer("Broken", script: ScriptedServer(startError: "no key"))
        await harness.addServer("Off", isEnabled: false)
        try await harness.serverStore.saveServer(MCPServerConfiguration(name: "x", command: "y"))
        await harness.servers.reload()
        #expect(model.rows.map(\.statusText).prefix(3) == ["Not started", "Not started", "Switched off"])
        #expect(harness.launcher.launches.isEmpty)

        // The section is opened: every server that is switched on is checked.
        await model.run()
        await eventually { model.rows.prefix(3).map(\.state) == [.running, .failed, .off] }
        #expect(!model.isEmpty)
        #expect(model.emptyMessage == nil)
        #expect(model.rows[0].isUsable && model.rows[0].isEnabled)
        #expect(model.rows[0].statusText == "Running · 1 tool")
        #expect(model.rows[1].failureReason == "The server refused the connection: no key")
        #expect(model.rows[1].errorOutput == nil)
        #expect(!model.rows[2].isEnabled)
        await eventually { model.rows.map(\.state) == [.running, .failed, .off, .running] }
        #expect(model.failedCount == 1)
        #expect(model.rows[0].id == notes.id)
        await harness.environment.stopServers()
    }

    @Test("Paste reads the clipboard, shows what was understood, and adds it when saved")
    func paste() async throws {
        await harness.servers.loaded()
        // Nothing on the clipboard: said, and nothing opens.
        harness.pasteboard.clearContents()
        model.paste()
        #expect(model.notice == MCPSettingsViewModel.nothingToPaste)
        #expect(!model.isImportPresented)

        harness.pasteboard.setString("env NOTES_KEY=abc npx -y @example/server-notes \"/My Notes\"", forType: .string)
        model.paste()
        #expect(model.isImportPresented)
        let preview = model.pastePreview
        #expect(preview.problem == nil)
        #expect(preview.summary == "1 server understood")
        let understood = try #require(preview.servers.first)
        #expect(understood.name == "notes")
        #expect(understood.isNameDerived)
        #expect(understood.command == "npx")
        #expect(understood.arguments == ["-y", "@example/server-notes", "/My Notes"])
        #expect(understood.environment == ["NOTES_KEY": "abc"])
        #expect(await harness.serverStore.servers().isEmpty, "nothing is saved until the user says so")

        model.runImport()
        await model.saveTask?.value
        let saved = try #require(await harness.serverStore.servers().first)
        #expect(
            saved
                == MCPServerConfiguration(
                    name: "notes",
                    command: "npx",
                    arguments: ["-y", "@example/server-notes", "/My Notes"],
                    environment: ["NOTES_KEY": "abc"]
                )
        )
        #expect(model.importReport?.summary == "Added 1 server: notes.")
        #expect(model.importReport?.notes == [])
        #expect(model.selection == saved.id)

        // Rubbish is said to be rubbish, and adds nothing.
        harness.pasteboard.clearContents()
        harness.pasteboard.setString("What a lovely day it is today, don't you think?", forType: .string)
        model.paste()
        #expect(model.pastePreview.servers.isEmpty)
        #expect(model.pastePreview.problem != nil)
        model.runImport()
        #expect(model.importReport?.summary == model.pastePreview.problem?.message)
        #expect(await harness.serverStore.servers().count == 1)
        let two = ServerPaste.parse(#"{"a": {"command": "x"}, "b": {"command": "y"}}"#)
        #expect(
            MCPSettingsViewModel.report(of: two, plan: two.plan(over: []), outcomes: [.added, .added]).summary
                == "Added 2 servers: a, b."
        )
    }

    @Test("A quote that is not closed is said to be that, unless the text reads as a sentence")
    func unterminatedQuotes() {
        #expect(ServerPaste.parse("npx -y 'unclosed /path").problem == .unterminatedQuote)
        #expect(ServerPaste.parse("I don't know what to paste here, sorry.").problem == .notUnderstood)
    }

    @Test("The file can be revealed and its path copied; the prompt for a coding agent names it")
    func fileAndPrompt() async throws {
        // Servers held in memory have no file: the buttons do nothing.
        #expect(model.filePath == nil)
        model.revealFile()
        model.copyPath()
        model.copyAgentPrompt()
        #expect(harness.revealed.all.isEmpty)
        #expect(model.notice == nil)

        let folder = FileManager.default.temporaryDirectory
            .appending(path: "ServerSetupTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "mcp.json")
        let store = ServerFileStore(fileURL: file)
        var environment = harness.environment
        environment.servers = ServerDirectory(
            store: store,
            permissions: harness.serverStore,
            manager: .scripted(harness.launcher)
        )
        let model = MCPSettingsViewModel(environment: environment, pasteboard: harness.pasteboard)
        await model.run()
        #expect(model.filePath?.hasSuffix("/mcp.json") == true)

        // No file yet: its folder is shown instead.
        model.revealFile()
        #expect(harness.revealed.all.map(\.path) == [folder.path])
        model.copyPath()
        #expect(harness.pasteboard.string(forType: .string) == file.path(percentEncoded: false))
        #expect(model.notice == MCPSettingsViewModel.pathCopied)

        model.copyAgentPrompt()
        let prompt = try #require(harness.pasteboard.string(forType: .string))
        #expect(prompt == AgentSetupPrompt.text(filePath: file.path(percentEncoded: false)))
        #expect(prompt.contains(file.path(percentEncoded: false)))
        #expect(model.notice == MCPSettingsViewModel.agentPromptCopied)

        try await store.saveServer(MCPServerConfiguration(name: "Notes", command: "notes"))
        model.revealFile()
        #expect(harness.revealed.all.last == file)

        // A file that cannot be read: the banner's text, with the place.
        try Data("{\"mcpServers\": {\n  \"Notes\": {\"command\": }\n}}".utf8).write(to: file)
        await store.reload()
        await environment.servers.reload()
        #expect(model.fileProblem?.hasPrefix("Line 2, column 24: ") == true)
        #expect(model.rows.map(\.name) == ["Notes"], "the last good read stays")
        // The app does not write a file it cannot read, and says why.
        model.setEnabled(false, for: MCPServerIdentity.id(forName: "Notes"))
        await model.saveTask?.value
        #expect(
            model.errorMessage?.hasPrefix("mcp.json cannot be read, so it was not changed. Line 2, column 24") == true
        )
    }

    @Test("A red row offers Try Again and Copy Details; a name can belong to one server only")
    func redRows() async throws {
        let broken = await harness.addServer("Broken", script: ScriptedServer(startError: "no key"))
        await model.run()
        await eventually { model.rows.first?.state == .failed }

        model.copyDetails(of: broken.id)
        #expect(
            harness.pasteboard.string(forType: .string)
                == "MCP server \"Broken\": Failed.\nThe server refused the connection: no key\nCommand: broken"
        )
        #expect(model.notice == MCPSettingsViewModel.detailsCopied)
        model.copyDetails(of: UUID())

        harness.launcher.setScript(ScriptedServer(), for: "broken")
        model.tryAgain(broken.id)
        await eventually { model.rows.first?.state == .running }

        // Adding a server under a name that is taken is refused in the sheet.
        model.beginAdding()
        model.draft.name = "Broken"
        model.draft.command = "other"
        model.saveDraft()
        #expect(model.draftProblem == "There is already a server named \"Broken\".")
        #expect(model.isEditorPresented)
        #expect(await harness.serverStore.servers().map(\.command) == ["broken"])
        model.draft.name = "Other"
        model.saveDraft()
        await model.saveTask?.value
        #expect(await harness.serverStore.servers().map(\.name) == ["Broken", "Other"])
        #expect(model.selection == MCPServerIdentity.id(forName: "Other"))
        // So is renaming one to another's name.
        model.beginEditing(broken.id)
        model.draft.name = "Other"
        model.saveDraft()
        #expect(model.draftProblem == "There is already a server named \"Other\".")
        await harness.environment.stopServers()
    }

    @Test("A chat's Tools menu carries the same marks, and its button says when a server has failed")
    func chatMarks() async throws {
        let notes = await harness.addServer("Notes")
        let broken = await harness.addServer("Broken", script: ScriptedServer(startError: "no key"))
        let (chat, _) = await harness.makeChat(selecting: nil)
        chat.setSessionType(.agent)
        #expect(chat.serverChoices.map(\.state) == [.unchecked, .unchecked])
        #expect(!chat.hasFailedServer)

        harness.servers.checkAll()
        await eventually { chat.serverChoices.map(\.state) == [.running, .failed] }
        #expect(chat.serverChoices[1].detail == "Failed")
        await eventually { chat.serverChoices[0].detail?.hasPrefix("1 tool, about ") == true }
        #expect(chat.hasFailedServer)
        // Switched off in this chat, the failed server is not this chat's concern.
        chat.setServer(broken.id, isOn: false)
        #expect(!chat.hasFailedServer)
        #expect(chat.serverChoices.first?.id == notes.id)
        await harness.environment.stopServers()
    }
}
