import AgentTools
import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Testing

@testable import AppUI

/// The line above the composer for a server that is running and still could not give the
/// turn its tools: its list was asked for again and the server did not answer, or answered
/// with an error. The turn goes ahead without the server, and the chat must say so, as it
/// does for a server that could not start (docs/spec/mcp.md, "A turn").
@MainActor
@Suite("A running server that does not give its tools", .hangBackstop)
struct ChatServerProblemTests {
    static let listChanged: JSONValue = ["jsonrpc": "2.0", "method": "notifications/tools/list_changed"]
    static let noAnswer = "The server did not answer within the time limit."

    let clock = ManualClock()
    let engine: ScriptedEngine
    let harness: Harness
    /// The chat rechecks the folder at send time, so keep its owner for the whole test.
    let folder: WorkFolder

    init() throws {
        folder = try WorkFolder()
        engine = ScriptedEngine(responses: (1...6).map { .reply("Reply \($0).") })
        harness = Harness(models: [.tools], engine: engine, serverClock: MCPClock(clock))
    }

    /// A chat with tools in a folder, with the Notes server switched on.
    private func makeChat() async -> (chat: ChatViewModel, notes: MCPServerConfiguration) {
        let notes = await harness.addServer("Notes", script: ScriptedServer(tools: ServerChat.notesTools))
        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)
        chat.setWorkingFolder(folder.url)
        await chat.saveTask?.value
        return (chat, notes)
    }

    private func run(_ chat: ChatViewModel, _ text: String) async {
        chat.send(text)
        await chat.generationTask?.value
    }

    /// The tools the model was offered in the last turn.
    private func offered() async -> [String] {
        await engine.requests.last?.tools.map(\.name) ?? []
    }

    /// The running server says its tool list changed and from then on answers nothing.
    /// Returns once the manager has heard of the change, so the next turn asks for the list.
    private func makeTheListFail(of notes: MCPServerConfiguration) async throws -> ScriptedTransport {
        let transport = try #require(harness.launcher.transport(for: "notes"))
        let asked = transport.sent("tools/list").count
        transport.updateScript { $0.isSilent = true }
        transport.receive(Self.listChanged)
        // Until the manager has heard, asking for the tools returns the list it has. Once
        // it has, asking reaches the server, which does not answer.
        let manager = harness.servers.manager
        let finished = EventLog()
        var probes = 0
        await eventually("the manager heard that the list changed") {
            if transport.sent("tools/list").count == asked {
                probes += 1
                Task {
                    _ = await manager.tools(of: [notes.id])
                    finished.add("probe")
                }
            }
            return transport.sent("tools/list").count > asked
        }
        await eventually("the probes ran into the time limit") {
            clock.advance(by: .seconds(31))
            return finished.all.count == probes
        }
        return transport
    }

    /// Lets the turn in progress run into the time limit for the server's list, and end.
    private func letTheListTimeOut(_ chat: ChatViewModel) async {
        await eventually("the turn ran into the time limit and went ahead") {
            clock.advance(by: .seconds(31))
            return chat.phase == .idle
        }
    }

    @Test("A running server whose list fails is named above the composer, and the turn goes ahead without it")
    func listingFailsWhileRunning() async throws {
        let (chat, notes) = await makeChat()
        await run(chat, "Hi")
        #expect(await offered() == ToolKind.allCases.map(\.rawValue) + ["Notes__search", "Notes__add"])
        await eventually("the server is seen running") { harness.servers.status(of: notes.id).isRunning }
        #expect(chat.serverProblems.isEmpty)

        let transport = try await makeTheListFail(of: notes)
        chat.send("Again")
        await letTheListTimeOut(chat)
        await chat.generationTask?.value

        // The turn went ahead with the tools there are.
        #expect(chat.messages.last?.content == "Reply 2.")
        #expect(await offered() == ToolKind.allCases.map(\.rawValue))
        // The server is running all the same: it did not fail to start, and it did not die.
        #expect(harness.servers.status(of: notes.id).isRunning)
        #expect(await harness.servers.manager.status(of: notes.id).isRunning)
        // And the chat says that it could not be used, why, and where to look.
        #expect(
            chat.serverProblems == [
                ServerProblem(serverID: notes.id, serverName: "Notes", reason: Self.noAnswer, isRunning: true)
            ]
        )
        chat.showServerSettings(for: try #require(chat.serverProblems.first).serverID)
        #expect(harness.servers.settingsRequest.serverID == notes.id)

        // It stays while nothing has changed: the server was running before, too.
        for _ in 0..<50 { await Task.yield() }
        #expect(chat.serverProblems.map(\.reason) == [Self.noAnswer])

        // The next turn asks again. The server answers now, and the line is gone.
        transport.updateScript { $0.isSilent = false }
        await run(chat, "Once more")
        #expect(await offered() == ToolKind.allCases.map(\.rawValue) + ["Notes__search", "Notes__add"])
        #expect(chat.serverProblems.isEmpty)
    }

    @Test("The line for a list that failed goes when the server is switched off in the chat, or removed")
    func theLineFollowsTheChatsServers() async throws {
        let (chat, notes) = await makeChat()
        await run(chat, "Hi")
        await eventually("the server is seen running") { harness.servers.status(of: notes.id).isRunning }
        _ = try await makeTheListFail(of: notes)
        chat.send("Again")
        await letTheListTimeOut(chat)
        await chat.generationTask?.value
        #expect(chat.serverProblems.map(\.serverName) == ["Notes"])

        // A turn that is stopped before it begins asks the server nothing, so what the
        // last turn found still stands.
        chat.send("Never mind")
        chat.stop()
        await chat.generationTask?.value
        #expect(await engine.requests.count == 2)
        #expect(chat.serverProblems.map(\.serverName) == ["Notes"])

        // Switched off in the chat, it is no longer a server the chat wants tools from.
        chat.setServer(notes.id, isOn: false)
        #expect(chat.serverProblems.isEmpty)
        chat.setServer(notes.id, isOn: true)
        #expect(chat.serverProblems.map(\.serverName) == ["Notes"])

        // A server that then fails outright is shown with that reason.
        try #require(harness.launcher.transport(for: "notes")).end()
        await eventually("the server's end reached the directory") {
            chat.serverProblems.map(\.reason) == ["The server's process ended unexpectedly."]
        }
    }

    @Test("A server that could not start and is then started is no longer named")
    func aServerThatIsPutRight() async throws {
        harness.launcher.setFailure(.launchFailed(reason: "No such file or directory"), for: "notes")
        let (chat, notes) = await makeChat()
        await run(chat, "Hi")
        await eventually("the failure reached the directory") {
            if case .failed = harness.servers.status(of: notes.id) { return true }
            return false
        }
        #expect(chat.serverProblems.map(\.serverName) == ["Notes"])

        // Started from Settings, it is seen running: what the last turn found is over.
        harness.launcher.setFailure(nil, for: "notes")
        harness.servers.recheck(notes.id)
        await eventually("the server is seen running") { harness.servers.status(of: notes.id).isRunning }
        #expect(chat.tools.serverProblems.map(\.serverName) == ["Notes"], "The last turn did find it wanting")
        #expect(chat.serverProblems.isEmpty)
    }
}
