import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Testing

@testable import AgentTools

/// Turns in which the model calls the tools of MCP servers: the real loop, the real
/// inference service and the real server manager. Only the model and the servers are scripted.
@Suite("Server tools in a turn")
struct ServerToolLoopTests {
    static func search(_ query: String, id: String = "search-1") -> ToolCall {
        ToolCall(id: id, name: "Notes__search", arguments: ["query": .string(query)])
    }

    static func add(_ text: String, id: String = "add-1") -> ToolCall {
        ToolCall(id: id, name: "Notes__add", arguments: ["text": .string(text)])
    }

    /// A loop with both of the fixture's servers switched on.
    static func harness(
        _ responses: [ScriptedEngine.Response],
        fixture: ServerFixture,
        type: SessionType = .agent,
        withFolder: Bool = true
    ) async throws -> LoopHarness {
        try await LoopHarness(
            responses,
            type: type,
            servers: fixture.access,
            serverIDs: fixture.serverIDs,
            withFolder: withFolder
        )
    }

    @Test("A turn mixes built-in tools and server tools; each server call asks first")
    func mixedTurn() async throws {
        let fixture = await ServerFixture(notes: ["search": .text("milk\neggs")])
        let harness = try await Self.harness(
            [
                .calling(.read("list.txt"), Self.search("shopping"), saying: "Looking."),
                .calling(Self.add("bread")),
                .reply("Done."),
            ],
            fixture: fixture
        )
        try harness.sandbox.write("list.txt", "bread\n")

        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event {
                // The server has not been called while the question is open.
                #expect(fixture.launcher.calls.count == (request.toolName == "Notes__search" ? 0 : 1))
                harness.loop.answer(.allowOnce, to: request)
            }
        }

        #expect(
            turn.story == [
                "starting Notes, Files",
                "response 1", "text: Looking.", "finished: complete",
                "run read_file", "result of read_file",
                "run Notes__search", "ask about Notes__search", "result of Notes__search",
                "response 2", "finished: complete",
                "run Notes__add", "ask about Notes__add", "result of Notes__add",
                "response 3", "text: Done.", "finished: complete",
                "ended: answered",
            ]
        )
        #expect(turn.results.map(\.content) == ["1\tbread", "milk\neggs", #"{"text":"bread"}"#])
        #expect(turn.results.allSatisfy { !$0.isError })
        expectCallsAndResultsPaired(turn.messages)
        #expect(
            try fixture.notesTransport.calls == [
                ScriptedTransport.Call(name: "search", arguments: ["query": "shopping"]),
                ScriptedTransport.Call(name: "add", arguments: ["text": "bread"]),
            ]
        )

        // The model was offered every tool, built-in first, and told about the servers'.
        let first = try #require(harness.inference.requests.first)
        #expect(
            first.tools.map(\.name)
                == ToolKind.allCases.map(\.rawValue) + ["Notes__search", "Notes__add", "Notes__peek", "Files__echo"]
        )
        #expect(first.messages.first?.content.contains("- Notes__search: Search the notes") == true)
        #expect(harness.inference.requests.allSatisfy { $0.tools == first.tools })

        // The calls the chat keeps say which server and tool they were for; a built-in call does not.
        let calls = turn.replies.flatMap(\.toolCalls)
        #expect(calls.map(\.name) == ["read_file", "Notes__search", "Notes__add"])
        #expect(calls[0].server == nil)
        #expect(
            calls[1].server == ToolCallServer(serverID: fixture.notes.id, serverName: "Notes", toolName: "search")
        )
        #expect(calls[2].server?.toolTitle == "Add a Note")
        #expect(turn.started == calls)
        // What goes back to the model is under the name it used.
        #expect(turn.results.map(\.toolName) == ["read_file", "Notes__search", "Notes__add"])
    }

    @Test("A user message's attachment goes to the model unchanged in a turn that calls a server's tool")
    func attachmentsPassThrough() async throws {
        let fixture = await ServerFixture()
        let harness = try await Self.harness([.calling(Self.add("x")), .reply("Added.")], fixture: fixture)
        let attached = AppCore.Attachment(kind: .text, fileName: "list.txt", text: "bread\nmilk", byteCount: 10)
        let question = ChatMessage(role: .user, content: "Add what is in the file", attachments: [attached])

        let turn = await harness.turn([question]) { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }

        #expect(turn.ending == .answered)
        #expect(harness.inference.requests.count == 2)
        // Both steps were given the message with its attachment, as the chat holds it.
        for request in harness.inference.requests {
            #expect(request.messages.first { $0.role == .user } == question)
        }
        #expect(turn.results.map(\.isError) == [false])
    }

    @Test("A chat with no folder runs a turn on its servers' tools alone")
    func noFolder() async throws {
        let fixture = await ServerFixture()
        let harness = try await Self.harness(
            [.calling(Self.add("x")), .calling(.read("a.txt")), .reply("Added.")],
            fixture: fixture,
            withFolder: false
        )
        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }

        #expect(turn.ending == .answered)
        let first = try #require(harness.inference.requests.first)
        #expect(first.tools.map(\.name) == ["Notes__search", "Notes__add", "Notes__peek", "Files__echo"])
        let prompt = try #require(first.messages.first)
        #expect(prompt.role == .system)
        #expect(
            prompt.content.hasPrefix(
                "You are a helpful assistant running on the user's Mac. In this chat you can use tools that"
            )
        )
        #expect(!prompt.content.contains("working folder"))
        #expect(turn.results.map(\.isError) == [false, true])
        // The built-in tool it tried does not exist here, which is a malformed call.
        #expect(turn.results[1].content.hasPrefix("There is no tool named \"read_file\". The tools are: Notes__search"))
        #expect(turn.started.map(\.name) == ["Notes__add"])
        #expect(harness.loop.session.workingFolder == nil)
    }

    @Test("Missing required arguments count as malformed; what a server refuses does not")
    func malformedAndRefused() async throws {
        let fixture = await ServerFixture(notes: [
            "search": .error(code: -32602, message: "query must be longer"),
            "add": .text("Too long.", isError: true),
        ])
        let missing = ToolCall(id: "m", name: "Notes__search", arguments: ["limit": 2])
        let harness = try await Self.harness(
            [
                // Two malformed, then a call the server refuses: well formed, so the count starts again.
                .calling(missing), .calling(missing), .calling(Self.search("a", id: "s1")),
                // Two malformed, then a call the tool itself fails: the same.
                .calling(missing), .calling(missing), .calling(Self.add("x", id: "a1")),
                // Three malformed in a row end the turn.
                .calling(missing), .calling(missing), .calling(missing),
                .reply("never asked for"),
            ],
            fixture: fixture
        )
        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }

        #expect(turn.ending == .malformedCallLimitReached(calls: 3))
        #expect(harness.inference.requests.count == 9)
        #expect(turn.results.count == 9)
        #expect(turn.results.allSatisfy { $0.isError })
        #expect(turn.started.map(\.id) == ["s1", "a1"])
        #expect(turn.permissionRequests.map(\.callID) == ["s1", "a1"])
        #expect(turn.results[0].content.contains("Missing required argument \"query\""))
        #expect(turn.results[2].content == "The server reported an error (-32602): query must be longer")
        #expect(turn.results[5].content == "Too long.")
        #expect(try fixture.notesTransport.calls.map(\.name) == ["search", "add"])
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("A denied server call is answered as denied, and the turn goes on")
    func denied() async throws {
        let fixture = await ServerFixture()
        let harness = try await Self.harness([.calling(Self.add("x")), .reply("I did not add it.")], fixture: fixture)
        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.deny, to: request) }
        }
        #expect(turn.ending == .answered)
        #expect(turn.results.map(\.wasDenied) == [true])
        #expect(fixture.launcher.calls.isEmpty)
    }

    @Test("With the question unanswered nothing is sent; Stop withdraws it and the call is never sent")
    func stopWhileAsked() async throws {
        let fixture = await ServerFixture()
        let harness = try await Self.harness(
            [.calling(Self.add("x"), Self.search("y")), .reply("no")],
            fixture: fixture
        )
        let turn = await harness.turn { event in
            if case .permissionRequested = event {
                #expect(fixture.launcher.calls.isEmpty)
                #expect(harness.loop.pendingPermissionRequests.map(\.toolName) == ["Notes__add"])
                harness.loop.stop()
            }
        }
        #expect(turn.ending == .stopped)
        #expect(turn.results.map(\.content) == ["Stopped by the user before it finished.", ToolLoop.stoppedResult])
        #expect(turn.results.map(\.outcome) == [.stopped, .stopped])
        #expect(fixture.launcher.calls.isEmpty)
        #expect(harness.loop.pendingPermissionRequests.isEmpty)
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("Stop ends a server call that is running; the server is told and the turn ends stopped")
    func stopWhileCalling() async throws {
        let fixture = await ServerFixture(notes: ["search": .silence])
        let harness = try await Self.harness([.calling(Self.search("x")), .reply("no")], fixture: fixture)
        let stopping = Task {
            try await waitUntil { (try? fixture.notesTransport.calls.count) == 1 }
            harness.loop.stop()
        }
        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }
        try await stopping.value

        #expect(turn.ending == .stopped)
        #expect(turn.results.map(\.content) == [ToolFailure.stoppedAfterSending.message])
        #expect(turn.results.map(\.outcome) == [.stopped])
        #expect(try fixture.notesTransport.sent("notifications/cancelled").count == 1)
        #expect(harness.inference.requests.count == 1)
    }

    @Test("A call that runs out of time is an error the model sees, and the turn goes on")
    func timeLimit() async throws {
        let fixture = await ServerFixture(notes: ["search": .silence])
        let harness = try await Self.harness([.calling(Self.search("x")), .reply("It timed out.")], fixture: fixture)
        let timing = Task {
            // The call's time limit is running: only then does moving the clock reach it.
            try await waitUntil { fixture.clock.remaining == [.seconds(120)] }
            fixture.clock.advance(by: .seconds(120))
        }
        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }
        try await timing.value

        #expect(turn.ending == .answered)
        #expect(turn.results.map(\.content) == ["The server did not answer within the time limit."])
        #expect(turn.results.map(\.outcome) == [.failed])
        #expect(harness.inference.requests.count == 2)
    }

    @Test("A server that cannot start is reported, and the turn goes ahead with the other tools")
    func serverThatCannotStart() async throws {
        let fixture = await ServerFixture()
        fixture.launcher.setFailure(.launchFailed(reason: "No such file or directory"), for: "notes")
        let harness = try await Self.harness(
            [.calling(ToolCall(id: "e", name: "Files__echo", arguments: ["a": 1])), .reply("Echoed.")],
            fixture: fixture
        )
        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }

        #expect(turn.ending == .answered)
        #expect(Array(turn.story.prefix(2)) == ["starting Notes, Files", "unavailable: Notes"])
        #expect(
            turn.events.contains(
                .serversUnavailable([
                    ServerProblem(
                        serverID: fixture.notes.id,
                        serverName: "Notes",
                        reason: "The server could not be started: No such file or directory."
                    )
                ])
            )
        )
        let request = try #require(harness.inference.requests.first)
        #expect(request.tools.map(\.name) == ToolKind.allCases.map(\.rawValue) + ["Files__echo"])
        #expect(request.messages.first?.content.contains("Notes__") == false)
        #expect(turn.results.map(\.content) == [#"{"a":1}"#])

        // Put right, the next turn has its tools, and says nothing of starting Files again.
        fixture.launcher.setFailure(nil, for: "notes")
        await harness.engine.enqueue(.reply("Fine."))
        let next = await harness.turn()
        #expect(Array(next.story.prefix(1)) == ["starting Notes"])
        #expect(!next.story.contains("unavailable: Notes"))
        #expect(harness.inference.requests.last?.tools.count == ToolKind.allCases.count + 4)
    }

    @Test("A server that dies in the middle of a turn fails that call; its next call starts it again")
    func serverThatDiesMidTurn() async throws {
        let fixture = await ServerFixture(notes: ["search": .silence])
        let harness = try await Self.harness(
            [.calling(Self.search("x")), .calling(Self.add("after")), .reply("Recovered.")],
            fixture: fixture
        )
        let dying = Task {
            try await waitUntil { (try? fixture.notesTransport.calls.count) == 1 }
            try fixture.notesTransport.end()
        }
        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }
        try await dying.value

        #expect(turn.ending == .answered)
        #expect(turn.results.map(\.content) == ["The server's process ended unexpectedly.", #"{"text":"after"}"#])
        #expect(turn.results.map(\.isError) == [true, false])
        // A failed call is not a malformed one.
        #expect(turn.started.count == 2)
        #expect(fixture.launcher.launches.filter { $0.configuration.command == "notes" }.count == 2)
    }

    @Test("A turn waiting for its servers to start says so, and Stop ends the wait")
    func stopWhileServersStart() async throws {
        let fixture = await ServerFixture()
        fixture.launcher.setScript(ScriptedServer(isSilent: true), for: "notes")
        let harness = try await Self.harness([.reply("never asked for")], fixture: fixture)

        let turn = await harness.turn { event in
            if case .startingServers(let names) = event {
                #expect(names == ["Notes", "Files"])
                harness.loop.stop()
            }
        }
        #expect(turn.story == ["starting Notes, Files", "ended: stopped"])
        #expect(harness.inference.requests.isEmpty)
        #expect(turn.messages.isEmpty)

        // Stopped before it began, the next turn does not wait either.
        harness.loop.stop()
        await fixture.manager.stopAll()
    }

    @Test("The chat's servers can change between turns: the next turn offers the new set")
    func serversChangeBetweenTurns() async throws {
        let fixture = await ServerFixture()
        let harness = try await Self.harness([.reply("One."), .reply("Two."), .reply("Three.")], fixture: fixture)

        _ = await harness.turn()
        #expect(harness.inference.requests.last?.tools.count == ToolKind.allCases.count + 4)

        await harness.loop.session.setServers([fixture.files.id])
        _ = await harness.turn()
        let second = try #require(harness.inference.requests.last)
        #expect(second.tools.map(\.name) == ToolKind.allCases.map(\.rawValue) + ["Files__echo"])
        // The prompt changed with the tools, so the model is given the conversation afresh.
        #expect(second.messages.first?.content != harness.inference.requests.first?.messages.first?.content)

        await harness.loop.session.setServers([])
        _ = await harness.turn()
        #expect(harness.inference.requests.last?.tools.map(\.name) == ToolKind.allCases.map(\.rawValue))
    }
}
