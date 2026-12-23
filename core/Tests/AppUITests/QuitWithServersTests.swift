import AppCore
import AppKit
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Testing

@testable import AppUI

/// Whether the quit that was asked for has been let go ahead.
@MainActor
private final class QuitAnswer {
    var isGiven = false
}

/// Quitting with MCP servers running: the chats are shut down first, then the servers, in
/// one deferred quit under one time limit (docs/spec/mcp.md, "In the window").
@MainActor
@Suite("Quitting with MCP servers", .hangBackstop)
struct QuitWithServersTests {
    @Test("With a server running and nothing else, the quit waits for the servers to stop, and that is final")
    func serversAreStopped() async throws {
        let harness = Harness()
        let notes = await harness.addServer("Notes")
        #expect(!harness.servers.hasLiveServer)
        #expect(await harness.servers.manager.start(notes.id).isRunning)
        await eventually { harness.servers.hasLiveServer }
        let (chat, _) = await harness.makeChat()
        let answer = QuitAnswer()

        #expect(!harness.quit { answer.isGiven = true }, "there is a server to stop")
        await eventually { answer.isGiven }

        // No chat was closed for it: none was doing anything.
        #expect(chat.closeTask == nil)
        #expect(await harness.servers.manager.status(of: notes.id) == .stopped)
        // And nothing starts a server again.
        let again = await harness.servers.manager.start(notes.id)
        #expect(!again.isRunning)
        #expect(harness.launcher.launches.count == 1)
    }

    @Test("With a tool turn waiting on a server's tool, the chats are shut down before the servers are stopped")
    func chatsFirstThenServers() async throws {
        let engine = ScriptedEngine(responses: [.calling(ServerChat.search("milk")), .reply("Done.")])
        let harness = Harness(models: [.tools, .primary], engine: engine)
        let notes = await harness.addServer("Notes", script: ScriptedServer(tools: ServerChat.notesTools))
        // The session's own chat, in a window: an agent chat with the server and no folder.
        let window = harness.session.makeWindow(chatID: UUID())
        window.chat.start()
        await window.chat.loadTask?.value
        window.picker.refresh()
        await window.picker.refreshTask?.value
        let chat = window.chat
        chat.selectModel(.tools)
        chat.setSessionType(.agent)
        await chat.saveTask?.value
        #expect(chat.sessionNotice == nil, "a server is enough")
        chat.send("Find the milk")
        await eventually("the turn asked for permission") { chat.tools.pendingRequest != nil }
        // The sidebar says what the chat is waiting for, as for a file change or a command.
        #expect(harness.session.activity.mark(for: chat.chat.id) == .needsPermission)
        #expect(harness.servers.hasLiveServer)
        let answer = QuitAnswer()

        #expect(!harness.quit { answer.isGiven = true })
        // The chat is told to stop at once; the servers are not touched until it has closed.
        #expect(chat.closeTask != nil)
        #expect(await harness.servers.manager.status(of: notes.id).isRunning)
        await eventually { answer.isGiven }

        // The prompt was withdrawn and the call never reached the server, which is stopped.
        #expect(chat.isClosed)
        #expect(chat.tools.pendingRequest == nil)
        #expect(harness.launcher.calls.isEmpty)
        #expect(await harness.servers.manager.status(of: notes.id) == .stopped)
        #expect(harness.session.activity.mark(for: chat.chat.id) == nil)
    }

    @Test("With no server up and no turn running the app still quits at once")
    func nothingToWaitFor() async {
        let harness = Harness()
        _ = await harness.addServer("Notes")
        let answer = QuitAnswer()
        #expect(harness.quit { answer.isGiven = true })
    }
}
