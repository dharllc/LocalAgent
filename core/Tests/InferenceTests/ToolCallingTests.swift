import AppCore
import Foundation
import Testing

@testable import Inference

/// Tool calling as far as it can be tested without weights: what the service does with the
/// tool calls an engine reports, what a request with tools needs of a model, and how tools
/// figure in fitting the context window. See docs/spec/inference.md, "Tool calling".
@Suite struct ToolCallingServiceTests {
    static let read = ToolSpec(
        name: "read_file",
        description: "Read a file.",
        parameters: [
            "type": "object",
            "properties": ["path": ["type": "string", "description": "File to read."]],
            "required": ["path"],
        ]
    )
    static let call = ToolCall(id: "call-1", name: "read_file", arguments: ["path": "a.txt"])

    let clock = TestClock()
    let model = Fixture.model(supportsTools: true)

    func makeService(_ engine: ScriptedEngine) -> InferenceService {
        InferenceService(engine: engine, idleUnloadInterval: nil, clock: clock)
    }

    func request(_ messages: [ChatMessage], _ conversation: UUID = UUID(), tools: [ToolSpec] = [read])
        -> GenerationRequest
    {
        GenerationRequest(
            conversationID: conversation,
            messages: messages,
            settings: GenerationSettings(),
            tools: tools
        )
    }

    func result(of call: ToolCall, _ content: String) -> ChatMessage {
        ChatMessage(
            role: .tool,
            content: content,
            toolResult: ToolResult(callID: call.id, toolName: call.name, content: content)
        )
    }

    /// The events that do not depend on timing.
    func steady(_ events: [GenerationEvent]) -> [GenerationEvent] {
        events.filter {
            switch $0 {
            case .progress, .loading: false
            default: true
            }
        }
    }

    // MARK: - Forwarding

    @Test func toolCallsAreForwardedInOrderWithTextAndThinking() async throws {
        let refused = RejectedToolCall(id: "r1", reason: .malformed, toolName: "read_file")
        let engine = ScriptedEngine(responses: [
            .complete(
                [
                    .init("<think>look</think>"), .init("Let me read it."),
                    .init("", tokens: 9), .toolCall(Self.call),
                    .init("", tokens: 7), .rejectedToolCall(refused),
                    .init(" Then."),
                ],
                promptTokens: 50
            )
        ])
        let question = ChatMessage(role: .user, content: "What is in a.txt?")

        let events = await allEvents(makeService(engine).generate(request([question]), using: model))

        let metrics = try #require(events.last?.metrics)
        #expect(
            steady(events) == [
                .started, .thinking("look"), .text("Let me read it."),
                .toolCall(Self.call), .rejectedToolCall(refused),
                .text(" Then."), .finished(metrics),
            ]
        )
        // The tokens of a tool call are output tokens like any others.
        #expect(metrics.outputTokens == 3 + 9 + 7)
        #expect(metrics.promptTokens == 50)
        #expect(metrics.stopReason == .end)
        // The engine was given the tools as they were asked for.
        #expect(await engine.requests.first?.tools == [Self.read])
    }

    /// A call the model is writing is passed on as it grows, in order with the text, and is
    /// counted only once it is complete.
    @Test func draftsOfACallArePassedOnBeforeTheCall() async throws {
        let call = ToolCall(id: "c1", name: "read_file", arguments: ["path": "a.txt"])
        let engine = ScriptedEngine(responses: [
            .drafting(call, through: [[:], ["path": "a."]], saying: "Reading.")
        ])

        let question = ChatMessage(role: .user, content: "What is in a.txt?")

        let events = await allEvents(makeService(engine).generate(request([question]), using: model))

        let metrics = try #require(events.last?.metrics)
        #expect(
            steady(events) == [
                .started, .text("Reading."),
                .toolCallDraft(ToolCallDraft(name: "read_file")),
                .toolCallDraft(ToolCallDraft(name: "read_file", arguments: ["path": "a."])),
                .toolCall(call), .finished(metrics),
            ]
        )
        #expect(metrics.toolCalls == 1)
        #expect(metrics.outputTokens == 1 + 2 + ScriptedEngine.Response.tokensPerToolCall)
    }

    @Test func aResponseThatIsOnlyAToolCallIsStillTimedFromItsFirstToken() async throws {
        let engine = ScriptedEngine(responses: [
            .complete([.init("", tokens: 1), .init("", tokens: 1), .init("", tokens: 1), .toolCall(Self.call)])
        ])
        // Every step of the response takes 100 ms.
        await engine.setChunkHook { [clock] _ in clock.advance(by: .milliseconds(100)) }

        let events = await allEvents(
            makeService(engine).generate(request([.init(role: .user, content: "Go")]), using: model)
        )

        let metrics = try #require(events.last?.metrics)
        #expect(steady(events) == [.started, .toolCall(Self.call), .finished(metrics)])
        // No text ever arrived, and the response still has a first token and a speed.
        #expect(metrics.outputTokens == 3)
        #expect(isClose(metrics.ttftMs, 100))
        #expect(isClose(metrics.generationMs, 200))
        #expect(isClose(metrics.generationTPS, 15))
        #expect(events.contains(.progress(GenerationProgress(outputTokens: 1, tokensPerSecond: nil))))
    }

    // MARK: - Model support

    @Test func aModelWithoutToolSupportRefusesARequestWithTools() async {
        let engine = ScriptedEngine(responses: [.reply("fine")])
        let service = makeService(engine)
        let plainModel = Fixture.model()
        let question = ChatMessage(role: .user, content: "Hi")

        let refused = await allEvents(service.generate(request([question]), using: plainModel))

        // Refused before anything is loaded, rather than answered without the tools.
        #expect(refused == [.failed(.toolsNotSupported, nil)])
        #expect(await engine.loadRequests.isEmpty)
        #expect(await engine.requests.isEmpty)

        // The same model answers a request with no tools as before.
        let answered = await allEvents(service.generate(request([question], tools: []), using: plainModel))
        #expect(steady(answered).prefix(2) == [.started, .text("fine")])
        #expect(await engine.requests.first?.tools.isEmpty == true)
    }

    // MARK: - Fitting the context window

    @Test func toolsAreCountedAsPartOfThePrompt() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok"), .reply("ok")])
        let service = makeService(engine)
        // "one two three" is three tokens; each tool offered is one more.
        let question = ChatMessage(role: .user, content: "one two three")

        _ = await allEvents(service.generate(request([question], tools: []), using: model))
        _ = await allEvents(service.generate(request([question], tools: [Self.read, Self.read]), using: model))

        // The response may run to the end of the window, which the tools take a part of.
        let sent = await engine.requests
        #expect(sent.map(\.settings.maxTokens) == [4096 - 3, 4096 - 5])
        #expect(await engine.tokenCountRequests.map(\.tools.count) == [0, 2])
    }

    @Test func aToolRoundTripIsFittedWithoutCountingAgain() async throws {
        let engine = ScriptedEngine(responses: [.calling(Self.call, promptTokens: 100), .reply("It says hello.")])
        let service = makeService(engine)
        let conversation = UUID()
        let question = ChatMessage(role: .user, content: "What is in a.txt?")

        let first = await allEvents(service.generate(request([question], conversation), using: model))
        #expect(steady(first).dropLast() == [.started, .toolCall(Self.call)])
        let calling = ChatMessage(role: .assistant, content: "", toolCalls: [Self.call])
        let answered = [question, calling, result(of: Self.call, "1\thello")]
        _ = await allEvents(service.generate(request(answered, conversation), using: model))

        // Only the first turn was counted. The second is known to fit: the prompt and the
        // call were 108 tokens, and the result can add no more than its seven bytes.
        #expect(await engine.tokenCountRequests.count == 1)
        let bound = 108 + 7 + 2 * ContextFootprint.templateAllowance
        #expect(await engine.requests.last?.settings.maxTokens == 4096 - bound)
        #expect(await engine.requests.last?.messages == answered)
    }

    @Test func otherToolsOrARefusedCallMeanTheNextStepIsCounted() async throws {
        let refused = RejectedToolCall(id: "r1", reason: .incomplete, toolName: "read_file")
        let engine = ScriptedEngine(responses: [
            .calling(Self.call, promptTokens: 100), .rejecting(refused, saying: "Reading"), .reply("Done."),
        ])
        let service = makeService(engine)
        let conversation = UUID()
        let question = ChatMessage(role: .user, content: "What is in a.txt?")
        let calling = ChatMessage(role: .assistant, content: "", toolCalls: [Self.call])
        let answered = [question, calling, result(of: Self.call, "1\thello")]

        _ = await allEvents(service.generate(request([question], conversation), using: model))
        // The same conversation, offered one tool more: another prompt altogether.
        let more = request(answered, conversation, tools: [Self.read, Self.read])
        _ = await allEvents(service.generate(more, using: model))
        #expect(await engine.tokenCountRequests.count == 2)

        // That response had a call the engine refused. What the app hands back for it is
        // not what the model wrote, so nothing is assumed about its size.
        let standIn = ToolCall(id: "r1", name: "read_file")
        let retried =
            answered + [
                ChatMessage(role: .assistant, content: "Reading", toolCalls: [standIn]),
                result(of: standIn, "Nothing was done."),
            ]
        var next = more
        next.messages = retried
        _ = await allEvents(service.generate(next, using: model))
        #expect(await engine.tokenCountRequests.count == 3)
        #expect(await engine.tokenCountRequests.last?.messages == retried)
    }
}

@Suite struct ScriptedToolCallTests {
    func collect(_ stream: AsyncThrowingStream<EngineEvent, Error>) async throws -> [EngineEvent] {
        var events: [EngineEvent] = []
        for try await event in stream { events.append(event) }
        return events
    }

    @Test func aScriptedResponseCanCallTools() async throws {
        let read = ToolCall(id: "c1", name: "read_file", arguments: ["path": "a.txt"])
        let list = ToolCall(id: "c2", name: "list_files")
        let engine = ScriptedEngine(responses: [
            .calling(read, list, saying: "Let", " me", promptTokens: 40, promptTokensCached: 30)
        ])

        let events = try await collect(engine.generate(Fixture.request(), using: Fixture.model().ref))

        let perCall = ScriptedEngine.Response.tokensPerToolCall
        let summary = EngineSummary(
            promptTokens: 40,
            promptTokensCached: 30,
            outputTokens: 2 + 2 * perCall,
            promptSeconds: 0,
            generationSeconds: 0,
            stopReason: .end
        )
        #expect(
            events == [
                .chunk(text: "Let", tokens: 1), .chunk(text: " me", tokens: 1),
                .chunk(text: "", tokens: perCall), .toolCall(read),
                .chunk(text: "", tokens: perCall), .toolCall(list),
                .completed(summary),
            ]
        )
    }

    @Test func aScriptedResponseCanHaveACallTheEngineRefuses() async throws {
        let refused = RejectedToolCall(id: "r1", reason: .unknownTool, toolName: "open_file")
        let engine = ScriptedEngine(responses: [.rejecting(refused, saying: "Opening")])

        let events = try await collect(engine.generate(Fixture.request(), using: Fixture.model().ref))

        #expect(
            events.dropLast() == [
                .chunk(text: "Opening", tokens: 1),
                .chunk(text: "", tokens: ScriptedEngine.Response.tokensPerToolCall),
                .rejectedToolCall(refused),
            ]
        )
    }

    @Test func aStepIsTextOrACallOrARefusalOrADraft() {
        let call = ToolCall(id: "c1", name: "list_files")
        let refused = RejectedToolCall(id: "r1", reason: .tooLarge)
        let draft = ToolCallDraft(name: "list_files", arguments: ["glob": "*.sw"])

        #expect(ScriptedEngine.Chunk("hi", tokens: 2).event == .chunk(text: "hi", tokens: 2))
        #expect(ScriptedEngine.Chunk.toolCall(call).event == .toolCall(call))
        #expect(ScriptedEngine.Chunk.toolCall(call).tokens == 0)
        #expect(ScriptedEngine.Chunk.rejectedToolCall(refused).event == .rejectedToolCall(refused))
        #expect(ScriptedEngine.Chunk.toolCallDraft(draft).event == .toolCallDraft(draft))
        #expect(ScriptedEngine.Chunk.toolCallDraft(draft).tokens == 0)
    }

    @Test func aScriptedResponseCanBeSeenWritingItsCall() async throws {
        let call = ToolCall(id: "c1", name: "generate_image", arguments: ["prompt": "A red kite"])
        let engine = ScriptedEngine(responses: [
            .drafting(call, through: [[:], ["prompt": "A red"], ["prompt": "A red kite"]], saying: "Here it is.")
        ])

        let events = try await collect(engine.generate(Fixture.request(), using: Fixture.model().ref))

        let perCall = ScriptedEngine.Response.tokensPerToolCall
        func draft(_ arguments: [String: JSONValue]) -> EngineEvent {
            .toolCallDraft(ToolCallDraft(name: "generate_image", arguments: arguments))
        }
        #expect(
            events == [
                .chunk(text: "Here it is.", tokens: 1),
                .chunk(text: "", tokens: 1), draft([:]),
                .chunk(text: "", tokens: 1), draft(["prompt": "A red"]),
                .chunk(text: "", tokens: 1), draft(["prompt": "A red kite"]),
                .chunk(text: "", tokens: perCall), .toolCall(call),
                .completed(
                    EngineSummary(
                        promptTokens: 0,
                        promptTokensCached: 0,
                        outputTokens: 1 + 3 + perCall,
                        promptSeconds: 0,
                        generationSeconds: 0,
                        stopReason: .end
                    )
                ),
            ]
        )
    }

    @Test func theDefaultPromptSizeCountsToolsAndCalls() {
        let call = ToolCall(id: "c1", name: "list_files")
        let tool = ToolSpec(name: "list_files", description: "List a folder.", parameters: [:])
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [
                ChatMessage(role: .user, content: "one two"),
                ChatMessage(role: .assistant, content: "three", toolCalls: [call, call]),
            ],
            settings: GenerationSettings(),
            tools: [tool, tool, tool]
        )

        #expect(ScriptedEngine.wordCount(request) == 3 + 2 + 3)
    }
}

@Suite struct ToolSchemaTests {
    @Test func aValueBecomesThePlainValuesATemplateWorksWith() throws {
        let value: JSONValue = ["count": 1, "flags": [true, nil, 2.5, "x"], "nested": ["key": "value"]]

        let plain = try #require(value.templateValue as? [String: any Sendable])

        // A whole number stays a number: it is not turned into a truth value.
        #expect(plain["count"] as? Int == 1)
        #expect(!(plain["count"] is Bool))
        let flags = try #require(plain["flags"] as? [any Sendable])
        #expect(flags.count == 4)
        #expect(flags[0] as? Bool == true)
        #expect(flags[1] is NSNull)
        #expect(flags[2] as? Double == 2.5)
        #expect(flags[3] as? String == "x")
        #expect((plain["nested"] as? [String: any Sendable])?["key"] as? String == "value")
    }

    @Test func aToolIsHandedOverInTheFunctionCallingForm() throws {
        let schema = ToolCallingServiceTests.read.templateSchema

        #expect(schema["type"] as? String == "function")
        let function = try #require(schema["function"] as? [String: any Sendable])
        #expect(function["name"] as? String == "read_file")
        #expect(function["description"] as? String == "Read a file.")
        let parameters = try #require(function["parameters"] as? [String: any Sendable])
        #expect(parameters["type"] as? String == "object")
        #expect((parameters["required"] as? [any Sendable])?.first as? String == "path")
        let properties = try #require(parameters["properties"] as? [String: any Sendable])
        #expect((properties["path"] as? [String: any Sendable])?["type"] as? String == "string")
        #expect(Set(schema.keys) == ["type", "function"])
    }

    /// The plain form and `ToolSpec.functionSchema` are the same JSON.
    @Test func thePlainFormIsTheFunctionSchema() throws {
        let spec = ToolCallingServiceTests.read
        let plain = try JSONSerialization.data(withJSONObject: spec.templateSchema, options: [.sortedKeys])

        #expect(JSONValue(jsonString: String(decoding: plain, as: UTF8.self)) == spec.functionSchema)
    }
}
