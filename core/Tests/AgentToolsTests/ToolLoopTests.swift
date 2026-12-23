import AppCore
import Foundation
import Inference
import Synchronization
import Testing

@testable import AgentTools

/// A tool loop over the real inference service and a real tool session in a temporary
/// folder. Only the model is scripted.
struct LoopHarness {
    static let date = Date(timeIntervalSince1970: 1_000)

    let sandbox: Sandbox
    let engine: ScriptedEngine
    let service: InferenceService
    let inference: RecordingInference
    let store = InMemoryPermissionStore()
    let loop: ToolLoop
    var model = LoopHarness.model()
    let conversation = UUID()
    let question = ChatMessage(role: .user, content: "Do the thing")

    /// - Parameter allowed: Whether the working folder is set to "always allow".
    init(
        _ responses: [ScriptedEngine.Response],
        type: SessionType = .agent,
        allowed: Bool = false,
        servers: ServerToolAccess = .none(),
        serverIDs: [UUID] = [],
        skills: (@Sendable (Sandbox) -> any SkillStore)? = nil,
        withFolder: Bool = true,
        clock: any Clock<Duration> = TestClock()
    ) async throws {
        sandbox = try Sandbox()
        engine = ScriptedEngine(responses: responses)
        service = InferenceService(engine: engine, idleUnloadInterval: nil, clock: TestClock())
        inference = RecordingInference(service)
        if allowed { await store.setPermissionMode(.alwaysAllow, forWorkingFolder: sandbox.work) }
        loop = try ToolLoop(
            inference: inference,
            workingFolder: withFolder ? sandbox.work : nil,
            sessionType: type,
            privacyMode: .persisted,
            permissionStore: store,
            servers: servers,
            serverIDs: serverIDs,
            skills: skills?(sandbox),
            shell: .test,
            clock: clock,
            now: { LoopHarness.date }
        )
    }

    static func model(supportsTools: Bool = true, contextLength: Int? = 8192) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/model", revision: "abc"),
            directory: URL(fileURLWithPath: "/models/org/model"),
            format: .mlx,
            availability: .available,
            hasChatTemplate: true,
            supportsTools: supportsTools,
            contextLength: contextLength
        )
    }

    func request(_ messages: [ChatMessage]? = nil) -> GenerationRequest {
        GenerationRequest(
            conversationID: conversation,
            messages: messages ?? [question],
            settings: GenerationSettings(maxTokens: 64)
        )
    }

    /// Runs one turn to its end.
    func turn(
        _ messages: [ChatMessage]? = nil,
        react: (ToolLoopEvent) async -> Void = { _ in }
    ) async -> TurnRecord {
        await record(loop.run(request(messages), using: model), react: react)
    }
}

extension ToolLoopEvent {
    /// The event in a few words, for comparing the order of a turn's events.
    var label: String {
        switch self {
        case .startingServers(let names): "starting \(names.joined(separator: ", "))"
        case .serversUnavailable(let problems): "unavailable: \(problems.map(\.serverName).joined(separator: ", "))"
        case .queued: "queued"
        case .loading: "loading"
        case .contextTrimmed: "trimmed"
        case .responseStarted(let step, _): "response \(step)"
        case .reading(let fraction): "reading \(fraction)"
        case .thinking(let text): "thinking: \(text)"
        case .text(let text): "text: \(text)"
        case .progress: "progress"
        case .toolCallDraft(let call, let index, let isComplete):
            "\(isComplete ? "wrote" : "writing") \(index): \(call.name) \(JSONValue.object(call.arguments).jsonString())"
        case .responseFinished(let message, _): "finished: \(message?.status.rawValue ?? "nothing kept")"
        case .toolStarted(let call): "run \(call.name)"
        case .permissionRequested(let request): "ask about \(request.toolName)"
        case .toolProgress(_, let progress): "progress: \(progress)"
        case .toolVideoProgress(_, let progress): "video progress: \(progress)"
        case .toolFinished(let message, _): "result of \(message.toolResult?.toolName ?? "?")"
        case .ended(let ending): "ended: \(ending)"
        }
    }
}

extension TurnRecord {
    /// The order of events, without the loading and live speed events, and without the
    /// calls shown while a response streams, which `drafts` has.
    var story: [String] {
        events.filter { !$0.isDraft }.map(\.label).filter { $0 != "progress" && $0 != "loading" }
    }

    /// The calls shown while the responses streamed, in order.
    var drafts: [String] {
        events.filter(\.isDraft).map(\.label)
    }
}

extension ToolLoopEvent {
    var isDraft: Bool {
        if case .toolCallDraft = self { return true }
        return false
    }
}

extension ToolCall {
    static func read(_ path: String, id: String = "read-1") -> ToolCall {
        ToolCall(id: id, name: "read_file", arguments: ["path": .string(path)])
    }

    static func write(_ path: String, _ content: String, id: String = "write-1") -> ToolCall {
        ToolCall(id: id, name: "write_file", arguments: ["path": .string(path), "content": .string(content)])
    }

    static func list(id: String = "list-1") -> ToolCall {
        ToolCall(id: id, name: "list_files")
    }
}

@Suite("Tool loop")
struct ToolLoopTests {
    // MARK: A turn

    @Test("A response with no tool calls is the whole turn")
    func anAnswerEndsTheTurn() async throws {
        let harness = try await LoopHarness([.reply("<think>easy</think>", "Hello", " there")])

        let turn = await harness.turn()

        #expect(
            turn.story == [
                "response 1", "thinking: easy", "text: Hello", "text:  there", "finished: complete", "ended: answered",
            ]
        )
        // Loading and live speed are passed on from the service.
        #expect(turn.events.contains(.loading(1)))
        #expect(turn.events.contains { $0.label == "progress" })
        // The one message is the assistant's, finished, under the id announced when it began.
        let reply = try #require(turn.messages.first)
        #expect(turn.messages.count == 1)
        #expect(turn.events.contains(.responseStarted(step: 1, messageID: reply.id)))
        #expect(reply.role == .assistant)
        #expect(reply.content == "Hello there")
        #expect(reply.thinking == "easy")
        #expect(reply.status == .complete)
        #expect(reply.toolCalls.isEmpty)
        #expect(reply.createdAt == LoopHarness.date)
        #expect(reply.generationID == nil)
        // One metrics row, also on the message.
        #expect(turn.metrics.count == 1)
        #expect(reply.metrics == turn.metrics[0])
        #expect(turn.metrics[0].outputTokens == 3)
        // The model was offered the session's tools under the session's system prompt.
        let sent = try #require(harness.inference.requests.first)
        #expect(harness.inference.requests.count == 1)
        #expect(sent.tools == harness.loop.session.toolSpecs)
        #expect(sent.conversationID == harness.conversation)
        #expect(sent.settings.maxTokens == 64)
        #expect(sent.messages.map(\.role) == [.system, .user])
        #expect(sent.messages[0].content == harness.loop.session.systemPrompt)
        #expect(sent.messages[0].id == harness.conversation)
        #expect(sent.messages[1] == harness.question)
    }

    @Test("A tool call is run and its result goes back to the model, which carries on")
    func aToolCallIsRunAndAnswered() async throws {
        let call = ToolCall.read("notes.txt")
        let harness = try await LoopHarness([.calling(call, saying: "Let me look."), .reply("It says hi.")])
        try harness.sandbox.write("notes.txt", "hi\n")

        let turn = await harness.turn()

        #expect(
            turn.story == [
                "response 1", "text: Let me look.", "finished: complete",
                "run read_file", "result of read_file",
                "response 2", "text: It says hi.", "finished: complete",
                "ended: answered",
            ]
        )
        // Three messages to store, in order: the call, its result, the answer.
        #expect(turn.messages.map(\.role) == [.assistant, .tool, .assistant])
        #expect(turn.messages[0].content == "Let me look.")
        #expect(turn.messages[0].toolCalls == [call])
        #expect(
            turn.messages[1].toolResult?.untimed
                == ToolResult(callID: "read-1", toolName: "read_file", content: "1\thi")
        )
        #expect(turn.messages[1].content == "1\thi")
        #expect(turn.messages[1].createdAt == LoopHarness.date)
        #expect(turn.messages[2].content == "It says hi.")
        expectCallsAndResultsPaired(turn.messages)
        #expect(turn.started == [call])
        // Each response is one metrics row; the call's tokens are output tokens.
        #expect(turn.metrics.map(\.outputTokens) == [1 + ScriptedEngine.Response.tokensPerToolCall, 1])
        // The second request is the first, plus exactly the messages handed over since.
        let requests = harness.inference.requests
        #expect(requests.count == 2)
        #expect(requests[1].messages == requests[0].messages + turn.messages.prefix(2))
        #expect(requests[1].tools == requests[0].tools)
    }

    @Test("How much of the prompt the model has read is passed on, at every step")
    func readingIsPassedOn() async throws {
        let call = ToolCall.read("notes.txt")
        var first = ScriptedEngine.Response.calling(call)
        first.chunks.insert(.promptProgress(processed: 1, total: 4), at: 0)
        let second = ScriptedEngine.Response.complete([
            .promptProgress(processed: 3, total: 4), .promptProgress(processed: 4, total: 4),
            ScriptedEngine.Chunk("It says hi."),
        ])
        let harness = try await LoopHarness([first, second])
        try harness.sandbox.write("notes.txt", "hi\n")

        let turn = await harness.turn()

        // The second step reads the tool's result before it answers.
        #expect(
            turn.story == [
                "response 1", "reading 0.25", "finished: complete",
                "run read_file", "result of read_file",
                "response 2", "reading 0.75", "reading 1.0", "text: It says hi.", "finished: complete",
                "ended: answered",
            ]
        )
    }

    @Test("Several calls in one response run one at a time, in the order the model made them")
    func callsRunInOrder() async throws {
        let write = ToolCall.write("a.txt", "one\n")
        let read = ToolCall.read("a.txt")
        let harness = try await LoopHarness([.calling(write, read), .reply("Done.")], allowed: true)

        let turn = await harness.turn()

        #expect(
            turn.story == [
                "response 1", "finished: complete",
                "run write_file", "result of write_file", "run read_file", "result of read_file",
                "response 2", "text: Done.", "finished: complete",
                "ended: answered",
            ]
        )
        // The read saw what the write had just written.
        #expect(turn.results.map(\.content).last == "1\tone")
        #expect(turn.results.allSatisfy { !$0.isError })
        #expect(turn.permissionRequests.isEmpty)
        #expect(await harness.loop.session.changedFiles == [ChangedFile(path: "a.txt", change: .created)])
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("The user's own system prompt comes after the session's, under the same message")
    func theUsersSystemPromptIsKept() async throws {
        let harness = try await LoopHarness([.reply("Bonjour")])
        let own = ChatMessage(role: .system, content: "Answer in French.")
        let blank = ChatMessage(role: .system, content: "  ")

        _ = await harness.turn([own, blank, harness.question])

        let sent = try #require(harness.inference.requests.first)
        #expect(sent.messages.map(\.role) == [.system, .user])
        #expect(sent.messages[0].id == own.id)
        #expect(
            sent.messages[0].content
                == harness.loop.session.systemPrompt
                + "\n\nThe user's own instructions for this chat:\nAnswer in French."
        )
    }

    @Test("How the two system prompts are put together")
    func systemPromptComposition() {
        #expect(ToolLoop.systemPrompt(session: "Tools.", user: "") == "Tools.")
        #expect(ToolLoop.systemPrompt(session: "Tools.", user: " \n") == "Tools.")
        #expect(ToolLoop.systemPrompt(session: "", user: "Be brief.") == "Be brief.")
        #expect(
            ToolLoop.systemPrompt(session: "Tools.", user: "Be brief.")
                == "Tools.\n\nThe user's own instructions for this chat:\nBe brief."
        )
        #expect(ToolLoop.systemPrompt(session: "", user: "").isEmpty)
    }

    @Test("A plain chat's session has no tools and no system prompt of its own")
    func aPlainChatSession() async throws {
        let harness = try await LoopHarness([.reply("Hi"), .calling(.list())], type: .chat)

        let answered = await harness.turn()
        #expect(answered.ending == .answered)
        let sent = try #require(harness.inference.requests.first)
        #expect(sent.tools.isEmpty)
        #expect(sent.messages == [harness.question])

        // A model that writes a tool call anyway is told there are none, once.
        let called = await harness.turn()
        #expect(called.results.map(\.content) == ["There is no tool named \"list_files\". This chat has no tools."])
        #expect(called.started.isEmpty)
        #expect(called.ending == .malformedCallLimitReached(calls: 1))
    }

    // MARK: Permission

    @Test("A modifying call asks first, and runs once the user allows it")
    func aModifyingCallAsksFirst() async throws {
        let write = ToolCall.write("a.txt", "one\n")
        let harness = try await LoopHarness([.calling(write), .reply("Written.")])
        let pending = Mutex<[PermissionRequest]>([])

        let turn = await harness.turn { event in
            guard case .permissionRequested(let request) = event else { return }
            // Nothing has been written while the question is open.
            #expect(!harness.sandbox.exists("a.txt"))
            pending.withLock { $0 = harness.loop.pendingPermissionRequests }
            #expect(harness.loop.answer(.allowOnce, to: request))
        }

        #expect(
            turn.story == [
                "response 1", "finished: complete",
                "run write_file", "ask about write_file", "result of write_file",
                "response 2", "text: Written.", "finished: complete",
                "ended: answered",
            ]
        )
        let request = try #require(turn.permissionRequests.first)
        #expect(pending.withLock { $0 } == [request])
        #expect(request.callID == "write-1")
        #expect(request.workingFolder == harness.sandbox.work)
        guard case .changeFile(let preview) = request.action else {
            Issue.record("expected a file change")
            return
        }
        #expect(preview.path == "a.txt")
        #expect(preview.diff.contains("+one"))
        #expect(harness.sandbox.read("a.txt") == "one\n")
        #expect(turn.results.first?.isError == false)
        // Answered and gone: a second answer finds nothing to answer.
        #expect(harness.loop.pendingPermissionRequests.isEmpty)
        #expect(!harness.loop.answer(.deny, to: request))
        // "Allow once" is not remembered.
        #expect(await harness.loop.session.permissionMode() == .ask)
    }

    @Test("A denied call changes nothing, and the model is told it was denied")
    func aDeniedCallIsReturnedAsDenied() async throws {
        let harness = try await LoopHarness([.calling(.write("a.txt", "one\n")), .reply("Understood.")])
        let before = try harness.sandbox.snapshot()

        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.deny, to: request) }
        }

        #expect(try harness.sandbox.snapshot() == before)
        let result = try #require(turn.results.first)
        #expect(result.wasDenied)
        #expect(result.isError)
        #expect(result.content.contains("denied"))
        // The loop goes on: the denial is the result the next request ends with.
        #expect(turn.ending == .answered)
        #expect(harness.inference.requests.last?.messages.last?.toolResult == result)
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("\"Always allow\" from the prompt is saved, and the next call does not ask")
    func alwaysAllowIsRemembered() async throws {
        let harness = try await LoopHarness([
            .calling(.write("a.txt", "one\n", id: "w1"), .write("b.txt", "two\n", id: "w2")), .reply("Both written."),
        ])

        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.alwaysAllow, to: request) }
        }

        #expect(turn.permissionRequests.map(\.callID) == ["w1"])
        #expect(harness.sandbox.read("a.txt") == "one\n")
        #expect(harness.sandbox.read("b.txt") == "two\n")
        #expect(await harness.store.permissionMode(forWorkingFolder: harness.sandbox.work) == .alwaysAllow)
    }

    // MARK: Malformed calls

    @Test("A malformed call is not run; its error goes back to the model for another attempt")
    func aMalformedCallIsReturnedAsAnError() async throws {
        let bad = ToolCall(id: "bad", name: "read_file", arguments: ["file": "notes.txt"])
        let harness = try await LoopHarness([.calling(bad), .calling(.read("notes.txt")), .reply("It says hi.")])
        try harness.sandbox.write("notes.txt", "hi\n")

        let turn = await harness.turn()

        #expect(
            turn.story == [
                "response 1", "finished: complete", "result of read_file",
                "response 2", "finished: complete", "run read_file", "result of read_file",
                "response 3", "text: It says hi.", "finished: complete",
                "ended: answered",
            ]
        )
        let error = try #require(turn.results.first)
        #expect(error.isError)
        #expect(error.callID == "bad")
        #expect(error.content == harness.loop.session.validate(bad)?.content)
        #expect(error.content.contains("path"))
        #expect(turn.results.last?.content == "1\thi")
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("Three malformed calls in a row end the turn; a good call in between starts the count again")
    func malformedCallsAreCountedInARow() async throws {
        let unknown = ToolCall(id: "u", name: "open_file", arguments: ["path": "a.txt"])
        let badType = ToolCall(id: "t", name: "read_file", arguments: ["path": 7])
        let missing = ToolCall(id: "m", name: "write_file", arguments: ["path": "a.txt"])
        let harness = try await LoopHarness([
            .calling(unknown), .calling(badType), .calling(.list()),
            .calling(unknown), .calling(badType), .calling(missing),
            .reply("never asked for"),
        ])

        let turn = await harness.turn()

        // Two bad, one good, three bad: the sixth response is the last.
        #expect(turn.ending == .malformedCallLimitReached(calls: 3))
        #expect(harness.inference.requests.count == 6)
        #expect(turn.started.map(\.name) == ["list_files"])
        #expect(turn.results.map(\.isError) == [true, true, false, true, true, true])
        #expect(turn.results[0].content.hasPrefix("There is no tool named \"open_file\". The tools are: list_files"))
        #expect(turn.results.allSatisfy { !$0.wasDenied })
        // Every call was answered, the last one included, so the history can be continued.
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("Once the loop gives up, the calls left in that response are not run")
    func callsAfterTheLimitAreNotRun() async throws {
        let bad = (1...3).map { ToolCall(id: "bad\($0)", name: "nothing_\($0)") }
        let harness = try await LoopHarness(
            [.calling(bad[0], bad[1], bad[2], .write("a.txt", "one\n"))],
            allowed: true
        )

        let turn = await harness.turn()

        #expect(turn.ending == .malformedCallLimitReached(calls: 3))
        #expect(turn.started.isEmpty)
        #expect(!harness.sandbox.exists("a.txt"))
        #expect(turn.results.count == 4)
        #expect(
            turn.results.last
                == ToolResult(
                    callID: "write-1",
                    toolName: "write_file",
                    content: "Not run: too many tool calls in a row were not valid, so the turn was ended.",
                    isError: true
                )
        )
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("A call the engine refused is listed, answered with what was wrong, and counted as malformed")
    func aRefusedCallIsReturnedAsAnError() async throws {
        func refused(_ reason: RejectedToolCall.Reason, _ name: String? = nil) -> RejectedToolCall {
            RejectedToolCall(id: "refused-\(reason.rawValue)", reason: reason, toolName: name)
        }
        // Six refusals, with a good call after every second one so the loop does not give up.
        let chunks: [ScriptedEngine.Chunk] = [
            .rejectedToolCall(refused(.malformed, "write_file")),
            .rejectedToolCall(refused(.incomplete, "write_file")),
            .toolCall(.list(id: "l1")),
            .rejectedToolCall(refused(.missingName)),
            .rejectedToolCall(refused(.unknownTool, "open_file")),
            .toolCall(.list(id: "l2")),
            .rejectedToolCall(refused(.invalidArguments, "read_file")),
            .rejectedToolCall(refused(.tooLarge)),
        ]
        let harness = try await LoopHarness([.complete(chunks), .reply("Sorry.")])

        let turn = await harness.turn()

        #expect(turn.ending == .answered)
        // Each refusal stands in the message as a call with no arguments, under the tool's
        // name when the engine could read it.
        let listed = try #require(turn.replies.first?.toolCalls)
        #expect(
            listed.map(\.name) == [
                "write_file", "write_file", "list_files", ToolLoop.unreadableToolName, "open_file", "list_files",
                "read_file", ToolLoop.unreadableToolName,
            ]
        )
        #expect(listed[0] == ToolCall(id: "refused-malformed", name: "write_file"))
        #expect(turn.started.map(\.id) == ["l1", "l2"])
        // Each is answered, in place, with an error that says what to correct.
        let errors = turn.results.filter(\.isError).map(\.content)
        #expect(turn.results.map(\.isError) == [true, true, false, true, true, false, true, true])
        #expect(errors.count == 6)
        #expect(errors[0].contains("it could not be read"))
        #expect(errors[0].contains("is written \\n and a quotation mark \\\"."))
        #expect(errors[1].contains("the response ended before the call was complete"))
        #expect(errors[2].contains("it did not say which tool to call"))
        #expect(errors[3].hasPrefix("There is no tool named \"open_file\". The tools are: list_files"))
        #expect(errors[4].contains("its arguments were not a JSON object"))
        #expect(errors[5].contains("it was too large"))
        for error in [errors[0], errors[1], errors[2], errors[4], errors[5]] {
            #expect(error.hasPrefix("Nothing was done, because the tool call was not valid: "))
            #expect(error.hasSuffix(" Write the call again in the format you were given."))
        }
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("A refused call for a tool the session does have gets the general explanation")
    func aRefusedCallForAKnownToolNamedUnknown() async throws {
        // The engine says "unknown tool" about a name the session knows: its own check
        // finds nothing wrong with the name, so the engine's reason is what is reported.
        let refusal = RejectedToolCall(id: "r", reason: .unknownTool, toolName: "list_files")
        let harness = try await LoopHarness([.rejecting(refusal, saying: "Listing."), .reply("Sorry.")])

        let turn = await harness.turn()

        #expect(turn.results.first?.content.contains("it named a tool that does not exist") == true)
        #expect(turn.results.first?.isError == true)
        #expect(turn.started.isEmpty)
    }

    // MARK: The step limit

    @Test("At the step limit the turn ends, and running again with the history continues it")
    func theStepLimitEndsTheTurnAndItCanBeContinued() async throws {
        let limit = 3
        let calls = (1...limit).map { ToolCall.list(id: "list-\($0)") }
        let harness = try await LoopHarness(
            calls.map { .calling($0) } + [.reply("All listed.")],
            type: .agent
        )

        let turn = await record(harness.loop.run(harness.request(), using: harness.model, stepLimit: limit))

        #expect(turn.ending == .stepLimitReached(steps: limit))
        #expect(harness.inference.requests.count == limit)
        #expect(turn.started == calls)
        #expect(turn.messages.count == 2 * limit)
        #expect(turn.messages.last?.role == .tool)
        expectCallsAndResultsPaired(turn.messages)

        // Continue: the same conversation, as it now is, and no new user message.
        let continued = await harness.turn([harness.question] + turn.messages)

        #expect(continued.story == ["response 1", "text: All listed.", "finished: complete", "ended: answered"])
        let request = try #require(harness.inference.requests.last)
        #expect(Array(request.messages.dropFirst()) == [harness.question] + turn.messages)
        #expect(request.messages.first?.role == .system)
    }

    // MARK: Stop

    @Test("Stop during a response keeps what the model had produced")
    func stopDuringAResponse() async throws {
        let call = ToolCall.write("a.txt", "one\n")
        let chunks: [ScriptedEngine.Chunk] = [.init("Working"), .toolCall(call), .init(" on it"), .init(" still")]
        let harness = try await LoopHarness([.complete(chunks), .reply("never asked for")], allowed: true)
        let gate = ScriptedEngine.Gate()
        await harness.engine.setChunkHook { step in
            guard step.chunk == 2 else { return }
            harness.loop.stop()
            // Held here until the service has heard the cancellation.
            await gate.wait()
        }

        let turn = await harness.turn()

        #expect(
            turn.story == [
                "response 1", "text: Working", "finished: cancelled", "result of write_file", "ended: stopped",
            ]
        )
        let reply = try #require(turn.replies.first)
        #expect(reply.content == "Working")
        #expect(reply.status == .cancelled)
        #expect(reply.toolCalls == [call])
        #expect(reply.metrics?.stopReason == .cancelled)
        // The call it had made was not run, and says so.
        #expect(turn.started.isEmpty)
        #expect(!harness.sandbox.exists("a.txt"))
        #expect(
            turn.results == [
                ToolResult(
                    callID: "write-1",
                    toolName: "write_file",
                    content: "Not run: the user stopped the turn first.",
                    isError: true
                )
            ]
        )
        expectCallsAndResultsPaired(turn.messages)
        #expect(harness.inference.requests.count == 1)
        #expect(await harness.engine.cancelledCalls == [0])
    }

    @Test("Stop before the model produced anything leaves no message, only the metrics")
    func stopBeforeAnyOutput() async throws {
        let harness = try await LoopHarness([.reply("never", " seen")])
        let gate = ScriptedEngine.Gate()
        await harness.engine.setChunkHook { _ in
            harness.loop.stop()
            await gate.wait()
        }

        let turn = await harness.turn()

        #expect(turn.story == ["response 1", "finished: nothing kept", "ended: stopped"])
        #expect(turn.messages.isEmpty)
        #expect(turn.metrics.map(\.stopReason) == [.cancelled])
    }

    @Test("Stop while waiting for the model ends the turn without a response")
    func stopWhileQueued() async throws {
        let harness = try await LoopHarness([.reply("busy"), .reply("never asked for")])
        let gate = ScriptedEngine.Gate()
        await harness.engine.setChunkHook { _ in await gate.wait() }
        // Another chat's response has the model.
        let other = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "Hi")],
            settings: GenerationSettings()
        )
        let busy = Task { for await _ in harness.service.generate(other, using: harness.model) {} }
        try await waitUntil { await harness.engine.requests.count == 1 }

        let turn = await harness.turn { event in
            if event == .queued { harness.loop.stop() }
        }

        // Never started: no message, and no metrics row.
        #expect(turn.events == [.queued, .ended(.stopped)])
        gate.open()
        _ = await busy.value
        #expect(await harness.engine.requests.count == 1)
    }

    @Test("Stop while the user is being asked: the call is not carried out, and the rest are not run")
    func stopWhileAskingPermission() async throws {
        let harness = try await LoopHarness([
            .calling(.write("a.txt", "one\n", id: "w1"), .write("b.txt", "two\n", id: "w2"), .list()),
            .reply("never asked for"),
        ])
        let asked = Mutex<PermissionRequest?>(nil)

        let turn = await harness.turn { event in
            guard case .permissionRequested(let request) = event else { return }
            asked.withLock { $0 = request }
            harness.loop.stop()
        }

        #expect(
            turn.story == [
                "response 1", "finished: complete",
                "run write_file", "ask about write_file", "result of write_file",
                "result of write_file", "result of list_files",
                "ended: stopped",
            ]
        )
        #expect(try harness.sandbox.snapshot() == ["outside", "work"])
        // The call that was waiting was stopped, which is not a denial; the others never began.
        #expect(
            turn.results.map(\.content) == [
                "Stopped by the user before it finished.",
                "Not run: the user stopped the turn first.",
                "Not run: the user stopped the turn first.",
            ]
        )
        #expect(turn.results.allSatisfy { $0.isError && !$0.wasDenied })
        #expect(turn.started.map(\.id) == ["w1"])
        expectCallsAndResultsPaired(turn.messages)
        // The question was withdrawn: there is nothing left to answer.
        #expect(harness.loop.pendingPermissionRequests.isEmpty)
        #expect(!harness.loop.answer(.allowOnce, to: try #require(asked.withLock { $0 })))
        #expect(harness.inference.requests.count == 1)
    }

    @Test("A turn started while another is running waits for it, and Stop ends both")
    func aSecondTurnWaitsAndStopEndsBoth() async throws {
        let harness = try await LoopHarness([.calling(.write("a.txt", "one\n")), .reply("never asked for")])
        let waiting = Mutex<Task<TurnRecord, Never>?>(nil)

        let first = await harness.turn { event in
            guard case .permissionRequested = event else { return }
            // A second turn, while the first is waiting for the user.
            let next = harness.loop.run(harness.request(), using: harness.model)
            waiting.withLock { $0 = Task { await record(next) } }
            harness.loop.stop()
        }
        let second = try #require(waiting.withLock { $0 })

        #expect(first.ending == .stopped)
        // The second never asked the model for anything.
        #expect(await second.value.events == [.ended(.stopped)])
        #expect(harness.inference.requests.count == 1)

        // A stop is over once it has ended the turns it found: the next turn runs.
        let third = await harness.turn()
        #expect(third.story == ["response 1", "text: never asked for", "finished: complete", "ended: answered"])
    }

    @Test("A turn that follows another runs after it")
    func turnsRunOneAfterAnother() async throws {
        let harness = try await LoopHarness([.calling(.write("a.txt", "one\n")), .reply("First."), .reply("Second.")])
        let waiting = Mutex<Task<TurnRecord, Never>?>(nil)

        let first = await harness.turn { event in
            guard case .permissionRequested(let request) = event else { return }
            let next = harness.loop.run(harness.request(), using: harness.model)
            waiting.withLock { $0 = Task { await record(next) } }
            harness.loop.answer(.allowOnce, to: request)
        }
        let second = await (try #require(waiting.withLock { $0 })).value

        #expect(first.replies.last?.content == "First.")
        #expect(second.replies.last?.content == "Second.")
        #expect(harness.inference.requests.count == 3)
    }

    @Test("Dropping the event stream stops the turn")
    func droppingTheStreamStops() async throws {
        let harness = try await LoopHarness([.calling(.write("a.txt", "one\n")), .reply("never asked for")])

        // The window reads the turn as far as the permission request, and is then closed.
        let reading = Task { await harness.turn() }
        try await waitUntil { harness.loop.pendingPermissionRequests.count == 1 }
        reading.cancel()

        try await waitUntil { harness.loop.pendingPermissionRequests.isEmpty }
        try await waitUntil { harness.loop.session.callsInFlight == 0 }
        #expect(!harness.sandbox.exists("a.txt"))
        #expect(harness.inference.requests.count == 1)
    }

    @Test("Dropping the event stream while the model is responding cancels the response")
    func droppingTheStreamCancelsTheResponse() async throws {
        let harness = try await LoopHarness([.reply("One", " two", " three"), .reply("the next turn")])
        let gate = ScriptedEngine.Gate()
        await harness.engine.setChunkHook { step in
            if step.call == 0, step.chunk == 1 { await gate.wait() }
        }

        // The window is closed while the response is streaming.
        let reading = Task { await harness.turn() }
        try await waitUntil { await harness.engine.requests.count == 1 }
        reading.cancel()

        try await waitUntil { await harness.engine.cancelledCalls == [0] }
        // Only that turn was stopped: the next one runs.
        let next = await harness.turn()
        #expect(next.replies.last?.content == "the next turn")
        #expect(next.ending == .answered)
    }

    @Test("Dropping the stream of a turn that is waiting its turn stops that turn and not the one running")
    func droppingAWaitingTurnLeavesTheRunningOneAlone() async throws {
        let harness = try await LoopHarness([.calling(.write("a.txt", "one\n")), .reply("Written."), .reply("unused")])
        let waiting = Mutex<Task<TurnRecord, Never>?>(nil)

        let first = await harness.turn { event in
            guard case .permissionRequested(let request) = event else { return }
            // A second turn is started and its reader goes away, while the first is still
            // waiting for the user.
            let next = harness.loop.run(harness.request(), using: harness.model)
            let reader = Task { await record(next) }
            waiting.withLock { $0 = reader }
            reader.cancel()
            _ = await reader.value
            harness.loop.answer(.allowOnce, to: request)
        }

        // The first turn was not disturbed.
        #expect(first.ending == .answered)
        #expect(first.replies.last?.content == "Written.")
        #expect(harness.sandbox.read("a.txt") == "one\n")
        // The second never asked the model for anything.
        try await waitUntil { harness.inference.requests.count == 2 }
        let third = await harness.turn()
        #expect(third.replies.last?.content == "unused")
        #expect(harness.inference.requests.count == 3)
    }

    @Test("A reader that lets go of a finished turn's stream late stops nothing")
    func lettingGoOfAFinishedTurnStopsNothing() async throws {
        let harness = try await LoopHarness([.reply("First."), .reply("Second.")])

        let first = await harness.turn()
        #expect(first.ending == .answered)
        // What the stream's end would report if its reader went away just as the turn ended.
        harness.loop.abandon(1)

        let second = await harness.turn()
        #expect(second.ending == .answered)
        #expect(second.replies.last?.content == "Second.")
    }

    // MARK: Failure

    @Test("A response that fails part way is kept as interrupted, and its calls are answered as not run")
    func aFailedResponseKeepsWhatItHad() async throws {
        let call = ToolCall.list()
        let failing = ScriptedEngine.Response(chunks: [.init("Half an"), .toolCall(call)], failure: Failure())
        let harness = try await LoopHarness([failing, .reply("never asked for")])

        let turn = await harness.turn()

        let error = InferenceError.generationFailed(detail: "AgentToolsTests.ToolLoopTests.Failure")
        #expect(turn.ending == .failed(error))
        #expect(
            turn.story.dropLast() == ["response 1", "text: Half an", "finished: interrupted", "result of list_files"]
        )
        let reply = try #require(turn.replies.first)
        #expect(reply.status == .interrupted)
        #expect(reply.errorDescription == error.userMessage)
        #expect(reply.content == "Half an")
        #expect(reply.toolCalls == [call])
        #expect(turn.metrics.map(\.stopReason) == [.error])
        #expect(turn.started.isEmpty)
        #expect(
            turn.results.map(\.content) == ["Not run: the response was interrupted before it was complete."]
        )
        expectCallsAndResultsPaired(turn.messages)
        #expect(harness.inference.requests.count == 1)
    }

    @Test("A response that fails before producing anything leaves no message")
    func aResponseThatFailsAtOnce() async throws {
        let harness = try await LoopHarness([ScriptedEngine.Response(failure: Failure())])

        let turn = await harness.turn()

        #expect(turn.story.prefix(2) == ["response 1", "finished: nothing kept"])
        #expect(turn.messages.isEmpty)
        #expect(turn.metrics.count == 1)
        guard case .failed = turn.ending else {
            Issue.record("expected a failure, got \(String(describing: turn.ending))")
            return
        }
    }

    @Test("A model without tool support fails the turn before anything is loaded")
    func aModelWithoutToolSupport() async throws {
        var harness = try await LoopHarness([.reply("never asked for")])
        harness.model = LoopHarness.model(supportsTools: false)

        let turn = await harness.turn()

        #expect(turn.events == [.ended(.failed(.toolsNotSupported))])
        #expect(await harness.engine.loadRequests.isEmpty)
    }

    @Test("A response stream that just stops is a failure, not a hang")
    func aStreamThatEndsEarly() async throws {
        let sandbox = try Sandbox()
        let loop = try ToolLoop(
            inference: SilentInference(),
            workingFolder: sandbox.work,
            sessionType: .agent,
            privacyMode: .anonymous,
            permissionStore: InMemoryPermissionStore()
        )
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "Hi")],
            settings: GenerationSettings()
        )

        let turn = await record(loop.run(request, using: LoopHarness.model()))

        #expect(turn.events == [.ended(.failed(.generationFailed(detail: "the response ended early")))])
        // Made with the defaults for limits, shell and clock, as the app makes it.
        #expect(loop.session.privacyMode == .anonymous)
        #expect(loop.session.profile == ToolSessionProfile(.agent))
    }

    @Test("A loop cannot be made for a folder that does not exist")
    func needsAWorkingFolder() throws {
        let sandbox = try Sandbox()
        #expect(throws: ToolSessionError.workingFolderNotFound(sandbox.root + "/gone")) {
            try ToolLoop(
                inference: SilentInference(),
                workingFolder: sandbox.root + "/gone",
                sessionType: .agent,
                privacyMode: .persisted,
                permissionStore: InMemoryPermissionStore()
            )
        }
    }

    // MARK: Context

    @Test("When the service trims the conversation, the loop leaves the same turns out from then on")
    func theLoopFollowsATrim() async throws {
        var harness = try await LoopHarness([
            .calling(.list(id: "l1"), promptTokens: 900), .calling(.list(id: "l2"), promptTokens: 900), .reply("Done."),
        ])
        // A window of 1,000 tokens leaves 936 for the prompt, once 64 are kept for the
        // response. Every message counts as 120, so seven fit and eight do not.
        harness.model = LoopHarness.model(contextLength: 1_000)
        await harness.engine.setPromptTokenCounter { $0.messages.count * 120 }
        let earlier = [
            ChatMessage(role: .user, content: "First question"),
            ChatMessage(role: .assistant, content: "First answer"),
            ChatMessage(role: .user, content: "Second question"),
            ChatMessage(role: .assistant, content: "Second answer"),
        ]

        let turn = await harness.turn(earlier + [harness.question])

        // Step 1 fits: system prompt and five messages. Step 2 adds a call and its result,
        // which is too much, so the service drops the first exchange; step 3 the second.
        #expect(
            turn.events.filter { $0.label == "trimmed" } == [
                .contextTrimmed(firstIncludedMessageID: earlier[2].id),
                .contextTrimmed(firstIncludedMessageID: harness.question.id),
            ]
        )
        #expect(turn.ending == .answered)
        // What the loop asked for at each step: after a trim, it no longer sends what the
        // service left out, so the next step continues what the prompt cache holds.
        let asked = harness.inference.requests.map { $0.messages.filter { $0.role != .system }.map(\.content) }
        #expect(asked[0].first == "First question")
        #expect(asked[1].first == "First question")
        #expect(asked[2].first == "Second question")
        #expect(asked[2].count == asked[1].count)
        #expect(harness.inference.requests.allSatisfy { $0.messages.first?.role == .system })
        // And what the model was shown.
        let shown = await harness.engine.requests.map { $0.messages.filter { $0.role != .system }.map(\.content) }
        #expect(shown[1].first == "Second question")
        #expect(shown[2].first == "Do the thing")
        expectCallsAndResultsPaired(turn.messages)
    }

    // MARK: Outside a turn

    @Test("A permission request with no turn running is still held for an answer")
    func aRequestOutsideATurn() async throws {
        let harness = try await LoopHarness([])
        let call = ToolCall.write("a.txt", "one\n")

        async let result = harness.loop.session.execute(call)
        try await waitUntil { harness.loop.pendingPermissionRequests.count == 1 }
        let request = try #require(harness.loop.pendingPermissionRequests.first)
        #expect(harness.loop.answer(.allowOnce, to: request))

        #expect(await result.isError == false)
        #expect(harness.sandbox.read("a.txt") == "one\n")
    }

    struct Failure: Error {}
}

/// An inference service whose responses end without a last event, which the real one
/// never does.
private struct SilentInference: InferenceServing {
    let engineVersion = "silent"

    func generate(_ request: GenerationRequest, using model: ModelDescriptor) -> AsyncStream<GenerationEvent> {
        AsyncStream { $0.finish() }
    }

    func memoryAssessment(for model: ModelDescriptor) -> MemoryAssessment {
        MemoryAssessment(model: model, physicalMemoryBytes: 0)
    }

    func cancelGeneration(conversationID: UUID) async {}
    func discardConversation(_ id: UUID) async {}
    func unloadModel() async {}
    func setIdleUnloadInterval(_ interval: Duration?) async {}
    func setResponsesAtOnce(_ count: Int) async {}
}

@Suite("Permission broker")
struct PermissionBrokerTests {
    static func request(_ callID: String) -> PermissionRequest {
        PermissionRequest(
            callID: callID,
            toolName: "run_command",
            workingFolder: "/work",
            action: .runCommand(command: "ls", timeLimitSeconds: 5)
        )
    }

    @Test("A question waits for its answer, and is announced once")
    func aQuestionWaitsForItsAnswer() async throws {
        let broker = PermissionBroker()
        let announced = Mutex<[PermissionRequest]>([])
        broker.onRequest { request in announced.withLock { $0.append(request) } }
        let request = Self.request("c1")

        async let decision = broker.prompt(request)
        try await waitUntil { broker.pending == [request] }

        #expect(announced.withLock { $0 } == [request])
        #expect(!broker.answer(.allowOnce, to: "another-call"))
        #expect(broker.answer(.alwaysAllow, to: "c1"))
        #expect(await decision == .alwaysAllow)
        #expect(broker.pending.isEmpty)
        #expect(!broker.answer(.deny, to: "c1"))
    }

    @Test("With nobody to announce to, a question still waits")
    func aQuestionNobodyHearsStillWaits() async throws {
        let broker = PermissionBroker()

        async let decision = broker.prompt(Self.request("c1"))
        try await waitUntil { broker.pending.count == 1 }
        broker.answer(.deny, to: "c1")

        #expect(await decision == .deny)
    }

    @Test("Stopping the call withdraws its question")
    func stoppingWithdrawsTheQuestion() async throws {
        let broker = PermissionBroker()
        let asking = Task { await broker.prompt(Self.request("c1")) }
        try await waitUntil { broker.pending.count == 1 }

        asking.cancel()

        #expect(await asking.value == .deny)
        #expect(broker.pending.isEmpty)
    }

    @Test("A call stopped before it could ask is not asked about")
    func aStoppedCallDoesNotAsk() async {
        let broker = PermissionBroker()
        let announced = Mutex(0)
        broker.onRequest { _ in announced.withLock { $0 += 1 } }

        let asking = Task {
            // Wait to be cancelled, then ask.
            while !Task.isCancelled { await Task.yield() }
            return await broker.prompt(Self.request("c1"))
        }
        asking.cancel()

        #expect(await asking.value == .deny)
        #expect(broker.pending.isEmpty)
        #expect(announced.withLock { $0 } == 0)
    }
}
