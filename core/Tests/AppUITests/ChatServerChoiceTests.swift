import AgentTools
import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Persistence
import Testing

@testable import AppUI

/// Which MCP servers a chat that is already under way uses, when it has no saved choice of
/// its own: none. Only a chat that has not sent its first message takes every enabled
/// server (docs/spec/mcp.md, "The chat's servers").
///
/// A chat can be under way with no choice saved: it was saved before servers existed, or
/// its first message was saved and the app quit before the choice was.
@MainActor
@Suite("A chat's servers when no choice was saved", .hangBackstop)
struct ChatServerChoiceTests {
    /// A conversation as a chat saved before MCP servers existed has it.
    private static let earlier = [
        ChatMessage(role: .user, content: "List the files"),
        ChatMessage(role: .assistant, content: "There are none."),
    ]

    /// A saved coding-agent chat with messages, a folder, and no saved server choice.
    private func savedChat(
        in harness: Harness,
        folder: WorkFolder?,
        type: SessionType = .agent,
        mode: PrivacyMode = .persisted
    ) async -> (chat: ChatViewModel, store: FakeChatStore) {
        let store = FakeChatStore(
            mode: mode,
            chat: Chat(sessionType: type, modelRef: ModelDescriptor.tools.ref, workingDirectory: folder?.path),
            messages: Self.earlier
        )
        return await harness.makeChat(store: store, selecting: .tools)
    }

    @Test("A chat with messages and no saved choice opens with no server on, and offers none to the model")
    func existingChatHasNoServers() async throws {
        let engine = ScriptedEngine(responses: [.reply("None."), .reply("Still none."), .reply("With Notes.")])
        let harness = Harness(models: [.tools], engine: engine)
        let notes = await harness.addServer("Notes")
        let folder = try WorkFolder()
        let (chat, store) = await savedChat(in: harness, folder: folder)

        // Nothing is on, and the menu says so: the server is listed, switched off. The
        // chat's choice is "none", which is not the same as no choice.
        #expect(chat.chat.servers == [])
        #expect(chat.activeServers.isEmpty)
        #expect(chat.usableServerIDs.isEmpty)
        #expect(chat.serversLabel == "No Servers")
        #expect(chat.serverChoices.map(\.name) == ["Notes"])
        #expect(chat.serverChoices.map(\.isOn) == [false])
        #expect(chat.serverChoices.map(\.isAvailable) == [true])
        #expect(!chat.hasFailedServer)
        #expect(chat.serverProblems.isEmpty)
        #expect(chat.sessionNotice == nil, "It has its folder, so it can run")

        // Sending its first message again, edited, leaves it so: for a moment the chat has
        // no messages, and it is still not a chat that has not started.
        chat.editAndResend("List the files again")
        #expect(chat.activeServers.isEmpty)
        await chat.generationTask?.value
        #expect(chat.messages.map(\.content) == ["List the files again", "None."])
        #expect(chat.activeServers.isEmpty)
        #expect(store.storedChat.servers ?? [] == [])

        // A turn offers the built-in tools and nothing of the server, and starts nothing.
        chat.send("Again")
        await chat.generationTask?.value
        let requests = await engine.requests
        #expect(
            requests.map { $0.tools.map(\.name) } == [
                ToolKind.allCases.map(\.rawValue), ToolKind.allCases.map(\.rawValue),
            ]
        )
        #expect(harness.launcher.launches.isEmpty)
        #expect(chat.messages.last?.content == "Still none.")
        // Sending did not switch anything on either.
        #expect(chat.activeServers.isEmpty)
        #expect(store.storedChat.servers ?? [] == [])

        // A server added afterwards does not join the chat by itself.
        let later = await harness.addServer("Later")
        #expect(chat.activeServers.isEmpty)
        #expect(chat.serverChoices.map(\.isOn) == [false, false])
        #expect(chat.serversLabel == "No Servers")

        // Switched on in the chat's menu, a server is on, and only that one.
        chat.setServer(notes.id, isOn: true)
        await chat.saveTask?.value
        #expect(chat.chat.servers == [ChatServer(id: notes.id, name: "Notes")])
        #expect(store.storedChat.servers == [ChatServer(id: notes.id, name: "Notes")])
        #expect(chat.serverChoices.map(\.isOn) == [true, false])
        #expect(chat.serversLabel == "1 Server")
        chat.send("Now with the server")
        await chat.generationTask?.value
        let offered = try #require(await engine.requests.last?.tools.map(\.name))
        #expect(offered == ToolKind.allCases.map(\.rawValue) + ["Notes__echo"])
        #expect(!offered.contains { $0.hasPrefix("Later__") })
        #expect(harness.launcher.launches.map(\.configuration.id) == [notes.id])
        #expect(!harness.launcher.launches.contains { $0.configuration.id == later.id })
    }

    @Test("A chat that has not sent its first message takes every enabled server, saved or not")
    func chatThatHasNotStartedTakesTheDefaults() async throws {
        let harness = Harness(models: [.tools])
        let notes = await harness.addServer("Notes")
        // A saved tool chat with no messages: its type was chosen and nothing was sent.
        let store = FakeChatStore(mode: .persisted, chat: Chat(sessionType: .agent))
        let (chat, _) = await harness.makeChat(store: store, selecting: .tools)

        #expect(chat.activeServers == [ChatServer(id: notes.id, name: "Notes")])
        #expect(chat.serverChoices.map(\.isOn) == [true])
        // Until the choice is made it follows Settings.
        let later = await harness.addServer("Later")
        #expect(chat.activeServers.map(\.id) == [notes.id, later.id])
        #expect(chat.serversLabel == "2 Servers")
    }

    @Test("A chat with tools, no folder and no saved choice cannot run until a server is switched on in it")
    func withoutAFolderItNeedsAServerSwitchedOn() async throws {
        let engine = ScriptedEngine(responses: [.reply("Hello.")])
        let harness = Harness(models: [.tools], engine: engine)
        let notes = await harness.addServer("Notes")
        let (chat, _) = await savedChat(in: harness, folder: nil, type: .agent)

        #expect(chat.activeServers.isEmpty)
        #expect(chat.sessionNotice == ChatViewModel.noFolderOrServerNotice)
        #expect(!chat.send("Hi"))
        #expect(await engine.requests.isEmpty)
        #expect(harness.launcher.launches.isEmpty)

        chat.setServer(notes.id, isOn: true)
        #expect(chat.sessionNotice == nil)
        #expect(chat.send("Hi"))
        await chat.generationTask?.value
        #expect(await engine.requests.last?.tools.map(\.name) == ["Notes__echo"])
    }

    @Test("An anonymous chat that is under way keeps the servers it started with")
    func anonymousChatUnderWay() async throws {
        let session = try await ServerChat([.reply("Hello."), .reply("Again.")], mode: .anonymous)
        await session.run("Hi")
        #expect(session.chat.chat.servers == [ChatServer(id: session.notes.id, name: "Notes")])

        // A server added while the chat is under way is off in it.
        let later = await session.harness.addServer("Later")
        #expect(session.chat.activeServers.map(\.id) == [session.notes.id])
        #expect(session.chat.serverChoices.map(\.name) == ["Notes", "Later"])
        #expect(session.chat.serverChoices.map(\.isOn) == [true, false])
        await session.run("More")
        let requests = await session.engine.requests
        #expect(requests.last?.tools.map(\.name) == ["Notes__search", "Notes__add"])
        #expect(!session.launcher.launches.contains { $0.configuration.id == later.id })

        // And one whose conversation is there with no choice held (its store has the
        // messages and nothing about servers) has none on.
        let harness = Harness(models: [.tools])
        await harness.addServer("Notes")
        let folder = try WorkFolder()
        let (chat, _) = await savedChat(in: harness, folder: folder, mode: .anonymous)
        #expect(chat.isAnonymous)
        #expect(chat.activeServers.isEmpty)
        #expect(chat.serverChoices.map(\.isOn) == [false])
        #expect(chat.serversLabel == "No Servers")
    }
}
