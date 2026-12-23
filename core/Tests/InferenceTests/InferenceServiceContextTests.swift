import AppCore
import Foundation
import Testing

@testable import Inference

/// Context overflow as `InferenceService` handles it, with the scripted engine counting
/// one token per word. See docs/spec/inference.md, "Context overflow".
@Suite struct InferenceServiceContextTests {
    /// A window of 400 tokens: 100 kept for the response, 300 for the prompt, 150 after a trim.
    let model = Fixture.model(contextLength: 400)

    func makeService(_ engine: ScriptedEngine) -> InferenceService {
        InferenceService(engine: engine, idleUnloadInterval: nil, clock: TestClock())
    }

    func request(
        _ messages: [ChatMessage],
        conversation: UUID = UUID(),
        settings: GenerationSettings = GenerationSettings()
    ) -> GenerationRequest {
        GenerationRequest(conversationID: conversation, messages: messages, settings: settings)
    }

    /// A system prompt of 10 tokens, `count` exchanges of 40 tokens, and a question of 20.
    func conversation(exchanges count: Int, last: Int = 20) -> [ChatMessage] {
        var messages = [message(.system, words: 10)]
        for _ in 0..<count {
            messages.append(message(.user, words: 20))
            messages.append(message(.assistant, words: 20))
        }
        messages.append(message(.user, words: last))
        return messages
    }

    /// A reply of `words` words in one chunk, with no summary from the engine, so the
    /// service has no record of the context and counts every turn.
    func uncountedReply(words: Int) -> ScriptedEngine.Response {
        ScriptedEngine.Response(
            chunks: [ScriptedEngine.Chunk(Array(repeating: "r", count: words).joined(separator: " "), tokens: words)]
        )
    }

    // MARK: - A conversation that fits

    @Test func aRequestThatFitsIsSentWholeWithItsResponseBoundedByTheWindow() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok")])
        let service = makeService(engine)
        let request = request(conversation(exchanges: 6))

        let events = await allEvents(service.generate(request, using: model))

        #expect(!events.contains { if case .contextTrimmed = $0 { true } else { false } })
        #expect(events.last?.metrics?.contextWindow == 400)
        let sent = try #require(await engine.requests.first)
        #expect(sent.messages == request.messages)
        // 270 tokens of prompt leave 130 of the window. With no limit in the settings, that
        // is as far as a response can run.
        #expect(sent.settings.maxTokens == 130)
        #expect(await engine.tokenCountRequests == [request])
    }

    @Test func aResponseLimitInTheSettingsIsKeptWhileThereIsRoomForIt() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok"), .reply("ok")])
        let service = makeService(engine)
        let settings = GenerationSettings(maxTokens: 60)

        _ = await allEvents(service.generate(request(conversation(exchanges: 6), settings: settings), using: model))
        // 60 tokens are reserved, so 340 is the room: 310 tokens fit too, with 90 left.
        _ = await allEvents(service.generate(request(conversation(exchanges: 7), settings: settings), using: model))

        #expect(await engine.requests.map(\.settings.maxTokens) == [60, 60])
        #expect(await engine.requests.map(\.messages.count) == [14, 16])
    }

    @Test func theWindowIsTheLowerOfTheSettingAndTheModels() async {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let question = [message(.user, words: 10)]

        let lowered = await allEvents(
            service.generate(request(question, settings: GenerationSettings(contextWindow: 200)), using: model)
        )
        let raised = await allEvents(
            service.generate(request(question, settings: GenerationSettings(contextWindow: 9000)), using: model)
        )

        #expect(lowered.last?.metrics?.contextWindow == 200)
        #expect(raised.last?.metrics?.contextWindow == 400)
        #expect(await engine.requests.map(\.settings.maxTokens) == [190, 390])
    }

    @Test func withNoStatedWindowNothingIsCountedOrBounded() async {
        let engine = ScriptedEngine(responses: [.reply("ok")])
        let service = makeService(engine)
        let request = request(conversation(exchanges: 200))

        let events = await allEvents(service.generate(request, using: Fixture.model(contextLength: nil)))

        #expect(events.last?.metrics?.contextWindow == nil)
        #expect(await engine.requests == [request])
        #expect(await engine.tokenCountRequests.isEmpty)
    }

    // MARK: - Overflow

    @Test func anOverflowingConversationIsTrimmedAndTheCallerIsToldWhere() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok", promptTokens: 150)])
        let service = makeService(engine)
        // 350 tokens. The system prompt, the last three exchanges and the question are 150.
        let messages = conversation(exchanges: 8)
        let request = request(messages)

        let events = await allEvents(service.generate(request, using: model))

        // The marker comes after loading and right before the response starts.
        #expect(
            events.prefix(6) == [
                .loading(0), .loading(0.5), .loading(1),
                .contextTrimmed(firstIncludedMessageID: messages[11].id),
                .started, .text("ok"),
            ]
        )
        #expect(events.last?.metrics?.stopReason == .end)
        let sent = try #require(await engine.requests.first)
        #expect(sent.conversationID == request.conversationID)
        #expect(sent.messages == [messages[0]] + messages[11...])
        #expect(sent.settings.maxTokens == 250)
        // The whole conversation, the least that could be sent, then the search.
        let counted = await engine.tokenCountRequests
        #expect(counted.first?.messages == messages)
        #expect(counted.allSatisfy { $0.conversationID == request.conversationID })
        #expect(counted.count <= 5)
    }

    @Test func aQueuedRequestIsTrimmedWhenItsTurnComes() async {
        let engine = ScriptedEngine(responses: [.reply("one"), .reply("two")])
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0 { await gate.wait() }
        }
        let service = makeService(engine)
        let messages = conversation(exchanges: 8)

        var first = service.generate(request([message(.user, words: 5)]), using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .started })
        var second = service.generate(request(messages), using: model).makeAsyncIterator()
        let told = await second.next()
        gate.open()
        _ = await remainingEvents(from: &first)
        let rest = await remainingEvents(from: &second)

        #expect(told == .queued)
        #expect(rest.prefix(3) == [.contextTrimmed(firstIncludedMessageID: messages[11].id), .started, .text("two")])
    }

    @Test func aMessageTooLongOnItsOwnFailsAndNothingIsSent() async {
        let engine = ScriptedEngine(responses: [.reply("never")])
        let service = makeService(engine)

        let events = await allEvents(service.generate(request(conversation(exchanges: 8, last: 400)), using: model))

        #expect(
            events == [
                .loading(0), .loading(0.5), .loading(1),
                .failed(.promptTooLong(promptTokens: 410, limit: 300), nil),
            ]
        )
        #expect(await engine.requests.isEmpty)
        // The model was loaded to count the tokens, and stays loaded.
        #expect(await service.loadedModels().last == model.ref)
    }

    /// A counting failure could quote the conversation, so only its type is passed on.
    @Test func aCountingFailureIsReportedByItsType() async {
        let engine = ScriptedEngine(responses: [.reply("never")])
        await engine.setPromptTokenCounter { _ in throw Boom() }
        let service = makeService(engine)

        let events = await allEvents(service.generate(request([message(.user, words: 5)]), using: model))

        #expect(events.last == .failed(.generationFailed(detail: "InferenceTests.Boom"), nil))
        #expect(await engine.requests.isEmpty)
    }

    // MARK: - Not trimming on every turn

    /// One trim makes room for several turns. The caller's part is to leave out what was
    /// trimmed from then on, as the chat view model does.
    @Test func afterATrimSeveralTurnsPassBeforeTheNext() async throws {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let conversation = UUID()
        var history: [ChatMessage] = []
        var trimmedOnTurns: [Int] = []

        for turn in 0..<30 {
            await engine.enqueue(uncountedReply(words: 20))
            history.append(message(.user, words: 20))
            let events = await allEvents(service.generate(request(history, conversation: conversation), using: model))
            for case .contextTrimmed(let first) in events {
                trimmedOnTurns.append(turn)
                history = Array(history.drop { $0.id != first })
            }
            let sent = try #require(await engine.requests.last)
            #expect(sent.messages == history)
            #expect(wordCount(sent.messages) <= 300)
            history.append(message(.assistant, words: 20, "r"))
        }

        // Each turn adds 40 tokens. The ninth prompt is the first over 300 and is cut to
        // 140; from there it takes five turns to overflow again, not one.
        #expect(trimmedOnTurns == [8, 13, 18, 23, 28])
    }

    /// The other half of that contract: a caller that keeps sending what was trimmed gets
    /// it trimmed again, every turn.
    @Test func aCallerThatResendsWhatWasTrimmedIsTrimmedAgain() async {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let conversation = UUID()
        var history: [ChatMessage] = []
        var trimmedOnTurns: [Int] = []

        for turn in 0..<12 {
            await engine.enqueue(uncountedReply(words: 20))
            history.append(message(.user, words: 20))
            let events = await allEvents(service.generate(request(history, conversation: conversation), using: model))
            if events.contains(where: { if case .contextTrimmed = $0 { true } else { false } }) {
                trimmedOnTurns.append(turn)
            }
            history.append(message(.assistant, words: 20, "r"))
        }

        #expect(trimmedOnTurns == [8, 9, 10, 11])
    }

    // MARK: - Not counting on every turn

    /// The engine reported 50 prompt tokens and 2 of output for the first turn.
    func firstTurn(
        _ service: InferenceService,
        _ engine: ScriptedEngine,
        conversation: UUID,
        reply: ScriptedEngine.Response? = nil
    ) async -> [ChatMessage] {
        let question = message(.user, words: 50)
        await engine.enqueue(reply ?? .reply("a", "b", promptTokens: 50))
        _ = await allEvents(service.generate(request([question], conversation: conversation), using: model))
        return [question, ChatMessage(role: .assistant, content: "ab")]
    }

    @Test func aFollowUpThatClearlyFitsIsNotCountedAgain() async throws {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let conversation = UUID()
        let history = await firstTurn(service, engine, conversation: conversation)
        #expect(await engine.tokenCountRequests.count == 1)

        await engine.enqueue(.reply("ok"))
        let followUp = history + [ChatMessage(role: .user, content: "x y z")]
        _ = await allEvents(service.generate(request(followUp, conversation: conversation), using: model))

        // 52 tokens were in the context, and the new message has 5 bytes. Even with the
        // allowances for the chat template that is nowhere near 300.
        #expect(await engine.tokenCountRequests.count == 1)
        let sent = try #require(await engine.requests.last)
        #expect(sent.messages == followUp)
        // The response is bounded by the upper bound, which errs on the side of room.
        let bound = 52 + 5 + 2 * ContextFootprint.templateAllowance
        #expect(sent.settings.maxTokens == 400 - bound)
    }

    @Test func aFollowUpThatMightNotFitIsCounted() async throws {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let conversation = UUID()
        let history = await firstTurn(service, engine, conversation: conversation)

        await engine.enqueue(.reply("ok"))
        // 150 words are 299 bytes: by bytes alone this could overflow, by count it does not.
        let followUp = history + [message(.user, words: 150)]
        let events = await allEvents(service.generate(request(followUp, conversation: conversation), using: model))

        #expect(await engine.tokenCountRequests.count == 2)
        #expect(!events.contains { if case .contextTrimmed = $0 { true } else { false } })
        #expect(await engine.requests.last?.settings.maxTokens == 400 - 201)
    }

    @Test func whatIsRememberedIsOnlyUsedForTheSameConversationAndModel() async {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let conversation = UUID()
        let history = await firstTurn(service, engine, conversation: conversation)
        let followUp = history + [ChatMessage(role: .user, content: "x y z")]

        // Another conversation with the same messages.
        _ = await allEvents(service.generate(request(followUp), using: model))
        #expect(await engine.tokenCountRequests.count == 2)

        // The same conversation with another model, whose tokens are not the same tokens.
        let other = Fixture.model("org/other", contextLength: 400)
        _ = await allEvents(service.generate(request(followUp, conversation: conversation), using: other))
        #expect(await engine.tokenCountRequests.count == 3)
    }

    @Test func aDiscardedConversationIsCountedAfresh() async {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let conversation = UUID()
        let history = await firstTurn(service, engine, conversation: conversation)

        await service.discardConversation(conversation)
        let followUp = history + [ChatMessage(role: .user, content: "x y z")]
        _ = await allEvents(service.generate(request(followUp, conversation: conversation), using: model))

        #expect(await engine.tokenCountRequests.count == 2)
    }

    @Test(arguments: [0, 1])
    func aResponseThatDidNotEndNormallyLeavesNothingToGoOn(scenario: Int) async {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let conversation = UUID()
        // A good first turn leaves a record. The second turn fails, or ends with no summary.
        let history = await firstTurn(service, engine, conversation: conversation)
        let second = history + [ChatMessage(role: .user, content: "x y z")]
        await engine.enqueue(scenario == 0 ? .failing(after: "c", with: Boom()) : uncountedReply(words: 1))
        _ = await allEvents(service.generate(request(second, conversation: conversation), using: model))
        #expect(await engine.tokenCountRequests.count == 1)

        // The record is gone, so the third turn is counted even though it is tiny.
        let third = second + [ChatMessage(role: .user, content: "again")]
        _ = await allEvents(service.generate(request(third, conversation: conversation), using: model))
        #expect(await engine.tokenCountRequests.count == 2)
    }

    @Test func aCancelledResponseLeavesNothingToGoOn() async {
        let engine = ScriptedEngine()
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 1, step.chunk == 1 { await gate.wait() }
        }
        let service = makeService(engine)
        let conversation = UUID()
        let history = await firstTurn(service, engine, conversation: conversation)

        await engine.enqueue(.reply("c", "d", promptTokens: 60))
        let second = history + [ChatMessage(role: .user, content: "x y z")]
        var iterator = service.generate(request(second, conversation: conversation), using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .text("c") })
        await service.cancelGeneration(conversationID: conversation)
        _ = await remainingEvents(from: &iterator)
        gate.open()
        #expect(await engine.tokenCountRequests.count == 1)

        let third = second + [ChatMessage(role: .user, content: "again")]
        _ = await allEvents(service.generate(request(third, conversation: conversation), using: model))
        #expect(await engine.tokenCountRequests.count == 2)
    }

    /// Cancelling while the model loads ends the request before its prompt is counted.
    @Test func aRequestCancelledWhileLoadingIsNotCounted() async {
        let engine = ScriptedEngine(responses: [.reply("never")])
        let gate = ScriptedEngine.Gate()
        await engine.setLoadHook { await gate.wait() }
        let service = makeService(engine)
        let request = request(conversation(exchanges: 8))

        var iterator = service.generate(request, using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .loading(1) })
        await service.cancelGeneration(conversationID: request.conversationID)
        gate.open()
        let rest = await remainingEvents(from: &iterator)

        #expect(rest.count == 1)
        #expect(rest.last?.metrics?.stopReason == .cancelled)
        #expect(rest.last?.metrics?.contextWindow == 400)
        #expect(await engine.tokenCountRequests.isEmpty)
    }
}

@Suite struct ScriptedEngineTokenCountTests {
    @Test func aPromptIsOneTokenPerWordUnlessATestSaysOtherwise() async throws {
        let engine = ScriptedEngine()
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [
                ChatMessage(role: .system, content: "Be brief."),
                ChatMessage(role: .user, content: "  What is\nMLX?  "),
                ChatMessage(role: .assistant, content: ""),
            ],
            settings: GenerationSettings()
        )

        #expect(try await engine.promptTokenCount(for: request, using: Fixture.model().ref) == 5)
        #expect(ScriptedEngine.wordCount(request) == 5)

        await engine.setPromptTokenCounter { $0.messages.count * 100 }
        #expect(try await engine.promptTokenCount(for: request, using: Fixture.model().ref) == 300)

        await engine.setPromptTokenCounter { _ in throw Boom() }
        await #expect(throws: Boom.self) {
            _ = try await engine.promptTokenCount(for: request, using: Fixture.model().ref)
        }

        // Every call is recorded, including the one that failed.
        #expect(await engine.tokenCountRequests == [request, request, request])
    }
}
