import AppCore
import Foundation
import Testing

@testable import Inference

@Suite struct InferenceServiceTests {
    let clock = TestClock()
    let model = Fixture.model()

    func makeService(_ engine: ScriptedEngine, idle: Duration? = nil) -> InferenceService {
        InferenceService(engine: engine, idleUnloadInterval: idle, clock: clock)
    }

    /// An engine whose every chunk, and the end of every response, takes 100 ms.
    func steppingEngine(_ responses: [ScriptedEngine.Response]) async -> ScriptedEngine {
        let engine = ScriptedEngine(responses: responses)
        await engine.setChunkHook { [clock] _ in clock.advance(by: .milliseconds(100)) }
        return engine
    }

    /// An engine that holds `call` just before `chunk` until the returned gate is opened.
    func gatedEngine(
        _ responses: [ScriptedEngine.Response],
        call: Int = 0,
        chunk: Int = 0
    ) async -> (ScriptedEngine, ScriptedEngine.Gate) {
        let engine = ScriptedEngine(responses: responses)
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == call, step.chunk == chunk { await gate.wait() }
        }
        return (engine, gate)
    }

    // MARK: - A response, start to finish

    @Test func streamsAReplyAndMeasuresIt() async throws {
        let engine = await steppingEngine([
            .reply("Hel", "lo", promptTokens: 10, promptTokensCached: 4, promptSeconds: 0.5)
        ])
        await engine.setPeakMemoryBytes(1_234)
        await engine.setLoadHook { [clock] in clock.advance(by: .seconds(2)) }
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        #expect(
            events.dropLast() == [
                .loading(0), .loading(0.5), .loading(1), .started,
                .text("Hel"), .progress(GenerationProgress(outputTokens: 1, tokensPerSecond: nil)),
                .text("lo"),
            ]
        )
        let metrics = try #require(events.last?.metrics)
        #expect(events.last == .finished(metrics))
        #expect(metrics.promptTokens == 10)
        #expect(metrics.promptTokensCached == 4)
        #expect(metrics.outputTokens == 2)
        #expect(isClose(metrics.loadMs, 2_000))
        #expect(isClose(metrics.ttftMs, 100))
        #expect(isClose(metrics.promptMs, 500))
        #expect(isClose(metrics.generationMs, 100))
        #expect(isClose(metrics.promptTPS, 12))
        #expect(isClose(metrics.generationTPS, 20))
        #expect(metrics.peakMemoryBytes == 1_234)
        #expect(metrics.stopReason == .end)
        #expect(metrics.contextWindow == 4096)

        #expect(await engine.peakMemoryResets == 1)
        #expect(await engine.loadRequests == [model])
        #expect(await service.loadedModels().last == model.ref)
        #expect(service.engineVersion == "scripted-engine")
    }

    @Test func progressIsThrottledToAFewTimesASecond() async {
        let engine = await steppingEngine([.reply("a", "b", "c", "d", "e", "f")])
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        // Chunks arrive at 100, 200, ... 600 ms. Progress is due on the first, then 250 ms later.
        let progress = events.compactMap { event -> GenerationProgress? in
            if case .progress(let value) = event { return value }
            return nil
        }
        #expect(progress.map(\.outputTokens) == [1, 4])
        #expect(progress.first?.tokensPerSecond == nil)
        #expect(isClose(progress.last?.tokensPerSecond, 4 / 0.3))
    }

    // MARK: - Reading the prompt

    @Test func howMuchOfThePromptIsReadComesBetweenStartedAndTheFirstToken() async throws {
        let engine = ScriptedEngine(responses: [
            .complete([
                .promptProgress(processed: 512, total: 2_048),
                .promptProgress(processed: 2_048, total: 2_048),
                ScriptedEngine.Chunk("Hi"),
            ])
        ])
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        #expect(
            events.dropLast() == [
                .loading(0), .loading(0.5), .loading(1), .started, .reading(0.25), .reading(1),
                .text("Hi"), .progress(GenerationProgress(outputTokens: 1, tokensPerSecond: nil)),
            ]
        )
        // Reading the prompt is not output.
        #expect(events.last?.metrics?.outputTokens == 1)
    }

    @Test func aReportThatSaysNothingOrComesAfterTheFirstTokenIsNotPassedOn() async {
        let engine = ScriptedEngine(responses: [
            .complete([
                .promptProgress(processed: 0, total: 0),
                .promptProgress(processed: 3_000, total: 2_048),
                ScriptedEngine.Chunk("Hi"),
                .promptProgress(processed: 10, total: 20),
            ])
        ])
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        #expect(readings(in: events) == [1])
    }

    @Test func aToolCallEndsTheReadingToo() async {
        let call = ToolCall(id: "call-1", name: "list_files")
        let refused = RejectedToolCall(id: "call-2", reason: .malformed, toolName: "read_file")
        let engine = ScriptedEngine(responses: [
            .complete([.toolCall(call), .promptProgress(processed: 1, total: 2)]),
            .complete([.rejectedToolCall(refused), .promptProgress(processed: 1, total: 2)]),
        ])
        let service = makeService(engine)

        for _ in 0..<2 {
            let events = await allEvents(service.generate(Fixture.request(), using: model))
            #expect(readings(in: events).isEmpty)
        }
    }

    @Test func howMuchIsReadIsAFractionOfThePrompt() {
        #expect(InferenceService.readFraction(processed: 1, total: 4) == 0.25)
        #expect(InferenceService.readFraction(processed: 9, total: 4) == 1)
        #expect(InferenceService.readFraction(processed: -2, total: 4) == 0)
        #expect(InferenceService.readFraction(processed: 0, total: 0) == nil)
    }

    func readings(in events: [GenerationEvent]) -> [Double] {
        events.compactMap { event in
            if case .reading(let fraction) = event { return fraction }
            return nil
        }
    }

    @Test func anEmptyResponseWithNoSummaryStillFinishes() async throws {
        let engine = ScriptedEngine()
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        let metrics = try #require(events.last?.metrics)
        #expect(events.suffix(2) == [.started, .finished(metrics)])
        #expect(metrics.outputTokens == 0)
        #expect(metrics.ttftMs == nil)
        #expect(metrics.promptMs == nil)
        #expect(metrics.generationMs == 0)
        #expect(metrics.generationTPS == nil)
        #expect(metrics.promptTPS == nil)
        #expect(metrics.stopReason == .end)
    }

    @Test func theStopReasonComesFromTheEngineSummary() async {
        let engine = ScriptedEngine(responses: [.reply("a", stopReason: .maxTokens)])
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        #expect(events.last?.metrics?.stopReason == .maxTokens)
    }

    @Test func theContextWindowSettingWinsOverTheModels() async {
        let engine = ScriptedEngine()
        let service = makeService(engine)
        let request = Fixture.request(settings: GenerationSettings(contextWindow: 1024))

        let events = await allEvents(service.generate(request, using: model))

        #expect(events.last?.metrics?.contextWindow == 1024)
    }

    // MARK: - Thinking

    @Test func thinkingIsSplitFromTheAnswerAndCountedAsOutput() async {
        let engine = ScriptedEngine(responses: [.reply("<thi", "nk>\nplan", "\n</think>\n\nAns", "wer")])
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        let content = events.filter { event in
            switch event {
            case .thinking, .text: true
            default: false
            }
        }
        #expect(content == [.thinking("plan"), .text("Ans"), .text("wer")])
        #expect(events.last?.metrics?.outputTokens == 4)
    }

    @Test func cancellingMidThoughtKeepsWhatWasThought() async throws {
        let (engine, gate) = await gatedEngine([.reply("<think>", "half a thought </thi", "nk>")], chunk: 2)
        let service = makeService(engine)
        let request = Fixture.request()

        var iterator = service.generate(request, using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .thinking("half a thought") })
        await service.cancelGeneration(conversationID: request.conversationID)
        let rest = await remainingEvents(from: &iterator)
        gate.open()

        // The held-back start of a closing tag is flushed as the thinking it turned out to be.
        let metrics = try #require(rest.last?.metrics)
        #expect(rest == [.thinking(" </thi"), .finished(metrics)])
        #expect(metrics.stopReason == .cancelled)
        #expect(metrics.outputTokens == 2)
        #expect(metrics.promptTokens == 0)
        #expect(metrics.promptMs == nil)
        await eventually { await engine.cancelledCalls == [0] }
    }

    // MARK: - Queueing

    @Test func requestsRunOneAtATimeInTheOrderTheyWereMade() async {
        let (engine, gate) = await gatedEngine([.reply("one"), .reply("two"), .reply("three")])
        let service = makeService(engine)
        let requests = [Fixture.request(), Fixture.request(), Fixture.request()]

        var first = service.generate(requests[0], using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .started })
        var second = service.generate(requests[1], using: model).makeAsyncIterator()
        var third = service.generate(requests[2], using: model).makeAsyncIterator()
        let secondFirst = await second.next()
        let thirdFirst = await third.next()
        #expect(secondFirst == .queued)
        #expect(thirdFirst == .queued)
        gate.open()

        let firstRest = await remainingEvents(from: &first)
        let secondRest = await remainingEvents(from: &second)
        let thirdRest = await remainingEvents(from: &third)
        #expect(firstRest.contains(.text("one")))
        // A waiting request is told once, is never loaded for again, and then runs normally.
        #expect(secondRest.prefix(2) == [.started, .text("two")])
        #expect(thirdRest.prefix(2) == [.started, .text("three")])
        #expect(secondRest.last?.isTerminal == true)
        // (The engine's copy of a request differs in one way: its response limit is bounded
        // by the context window. `InferenceServiceContextTests` covers that.)
        #expect(await engine.requests.map(\.conversationID) == requests.map(\.conversationID))
        #expect(await engine.requests.map(\.messages) == requests.map(\.messages))
        #expect(await engine.loadRequests.count == 1)
    }

    @Test func aRequestMadeWhileNothingIsRunningIsNotQueued() async {
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b")])
        let service = makeService(engine)

        _ = await allEvents(service.generate(Fixture.request(), using: model))
        let events = await allEvents(service.generate(Fixture.request(), using: model))

        // Same model, nothing ahead of it: no loading, no waiting.
        #expect(events.first == .started)
        #expect(events.last?.metrics?.loadMs == nil)
    }

    /// A caller that asks again the moment its response ends, as the tool loop does at every
    /// step, can reach the service before its queue has moved on from that response. It was
    /// then told it was waiting behind a response that had already ended.
    @Test func aRequestMadeTheMomentTheLastOneEndedIsNeverToldItIsQueued() async {
        let rounds = 400
        let engine = ScriptedEngine(responses: Array(repeating: .reply("a"), count: rounds))
        let service = makeService(engine)

        var queued = 0
        for _ in 0..<rounds {
            let events = await allEvents(service.generate(Fixture.request(), using: model))
            if events.contains(.queued) { queued += 1 }
        }

        #expect(queued == 0)
        #expect(await engine.requests.count == rounds)
    }

    @Test func whileTheServiceIsBusyWithNothingRunningOnlyRequestsBehindTheFirstAreQueued() async {
        let engine = HeldUnloadEngine(ScriptedEngine(responses: [.reply("a"), .reply("b"), .reply("c")]))
        let service = InferenceService(engine: engine, idleUnloadInterval: nil, clock: clock)
        _ = await allEvents(service.generate(Fixture.request(), using: model))

        // The service is in the middle of unloading: busy, with no response running.
        let unloading = Task { await service.unloadModel() }
        await engine.unloadBegan.wait()
        var next = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        var behind = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        let told = await behind.next()
        engine.unloadMayEnd.open()
        await unloading.value

        // The first in line waits for the model, not behind another response.
        let nextEvents = await remainingEvents(from: &next)
        #expect(nextEvents.prefix(1) == [.loading(0)])
        #expect(nextEvents.contains(.text("b")))
        #expect(!nextEvents.contains(.queued))
        #expect(told == .queued)
        let behindEvents = await remainingEvents(from: &behind)
        #expect(behindEvents.prefix(2) == [.started, .text("c")])
    }

    @Test func cancellingAQueuedRequestEndsItWithoutStartingIt() async {
        let (engine, gate) = await gatedEngine([.reply("one"), .reply("never")])
        let service = makeService(engine)
        let running = Fixture.request()
        let waiting = Fixture.request()

        var first = service.generate(running, using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .started })
        let queued = service.generate(waiting, using: model)
        var second = queued.makeAsyncIterator()
        let told = await second.next()
        #expect(told == .queued)
        await service.cancelGeneration(conversationID: waiting.conversationID)
        let ended = await remainingEvents(from: &second)
        #expect(ended == [.finished(GenerationMetrics(stopReason: .cancelled))])

        gate.open()
        _ = await remainingEvents(from: &first)
        #expect(await engine.requests.map(\.conversationID) == [running.conversationID])
    }

    // MARK: - Cancelling

    @Test func cancellingARunningResponseReportsWhatWasProduced() async throws {
        let (engine, gate) = await gatedEngine([.reply("par", "tial", " rest")], chunk: 2)
        await engine.setPeakMemoryBytes(99)
        let service = makeService(engine)
        let request = Fixture.request()

        var iterator = service.generate(request, using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .text("tial") })
        await service.cancelGeneration(conversationID: request.conversationID)
        let rest = await remainingEvents(from: &iterator)
        gate.open()

        let metrics = try #require(rest.last?.metrics)
        #expect(rest == [.finished(metrics)])
        #expect(metrics.stopReason == .cancelled)
        #expect(metrics.outputTokens == 2)
        #expect(metrics.peakMemoryBytes == 99)
        // The model stays loaded after a cancel.
        #expect(await service.loadedModels().last == model.ref)
    }

    @Test func droppingTheStreamCancelsTheGeneration() async {
        let (engine, gate) = await gatedEngine([.reply("a", "b")], chunk: 1)
        let service = makeService(engine)
        let stream = service.generate(Fixture.request(), using: model)

        // The consumer goes away mid-response, without waiting for the terminal event.
        let consumer = Task { for await _ in stream {} }
        await eventually { await engine.requests.count == 1 }
        consumer.cancel()
        await consumer.value

        await eventually { await engine.cancelledCalls == [0] }
        gate.open()
    }

    @Test func cancellingDuringLoadingEndsWithoutStarting() async throws {
        let engine = ScriptedEngine(responses: [.reply("never")])
        let gate = ScriptedEngine.Gate()
        await engine.setLoadHook { [clock] in
            await gate.wait()
            clock.advance(by: .seconds(3))
        }
        let service = makeService(engine)
        let request = Fixture.request()

        var iterator = service.generate(request, using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .loading(1) })
        await service.cancelGeneration(conversationID: request.conversationID)
        gate.open()
        let rest = await remainingEvents(from: &iterator)

        let metrics = try #require(rest.last?.metrics)
        #expect(rest == [.finished(metrics)])
        #expect(metrics.stopReason == .cancelled)
        #expect(isClose(metrics.loadMs, 3_000))
        #expect(metrics.contextWindow == 4096)
        #expect(await engine.requests.isEmpty)
        #expect(await service.loadedModels().last == model.ref)
    }

    @Test func discardingAConversationCancelsItAndDropsItsPromptCache() async {
        let (engine, gate) = await gatedEngine([.reply("a", "b")], chunk: 1)
        let service = makeService(engine)
        let request = Fixture.request()

        var iterator = service.generate(request, using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .text("a") })
        await service.discardConversation(request.conversationID)
        let rest = await remainingEvents(from: &iterator)
        gate.open()

        #expect(rest.last?.metrics?.stopReason == .cancelled)
        #expect(await engine.discardedConversations == [request.conversationID])

        // With nothing running there is nothing to cancel, only a cache to drop.
        let other = UUID()
        await service.discardConversation(other)
        #expect(await engine.discardedConversations == [request.conversationID, other])
    }

    // MARK: - Failures

    @Test(arguments: [
        (Fixture.model(availability: .unavailable(reason: "GGUF")), InferenceError.modelUnavailable(reason: "GGUF")),
        (Fixture.model(hasDirectory: false), InferenceError.modelFilesMissing(detail: "no snapshot folder")),
        (Fixture.model(hasChatTemplate: false), InferenceError.noChatTemplate),
    ])
    func anUnusableModelFailsBeforeAnythingIsLoaded(model: ModelDescriptor, error: InferenceError) async {
        let engine = ScriptedEngine()
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        #expect(events == [.failed(error, nil)])
        #expect(await engine.loadRequests.isEmpty)
    }

    @Test func aLoadFailureIsReportedAndTheNextRequestLoadsAgain() async {
        let engine = ScriptedEngine(responses: [.reply("ok")])
        let service = makeService(engine)
        let tooBig = InferenceError.insufficientMemory(requiredBytes: 2, availableBytes: 1)

        await engine.setLoadFailure(tooBig)
        let first = await allEvents(service.generate(Fixture.request(), using: model))
        #expect(first == [.loading(0), .loading(0.5), .loading(1), .failed(tooBig, nil)])
        #expect(await service.loadedModels().isEmpty)

        // An error that is not already an InferenceError is wrapped.
        await engine.setLoadFailure(Boom())
        let second = await allEvents(service.generate(Fixture.request(), using: model))
        #expect(second.last == .failed(.loadFailed(detail: Boom().localizedDescription), nil))

        await engine.setLoadFailure(nil)
        let third = await allEvents(service.generate(Fixture.request(), using: model))
        #expect(third.contains(.text("ok")))
        #expect(await engine.loadRequests.count == 3)
    }

    @Test func aMidStreamFailureKeepsTheTextAndReportsMetrics() async throws {
        let engine = await steppingEngine([
            .failing(after: "par", "tial", with: Boom()),
            .failing(after: "x", with: InferenceError.generationFailed(detail: "out of memory")),
        ])
        let service = makeService(engine)

        let events = await allEvents(service.generate(Fixture.request(), using: model))

        let metrics = try #require(events.last?.metrics)
        #expect(events.contains(.text("par")))
        #expect(events.contains(.text("tial")))
        // Only the error's type is reported: its message could quote the conversation.
        #expect(events.last == .failed(.generationFailed(detail: "InferenceTests.Boom"), metrics))
        #expect(metrics.stopReason == .error)
        #expect(metrics.outputTokens == 2)
        #expect(isClose(metrics.generationTPS, 20))

        // An error the engine already made safe is passed through as it is.
        let second = await allEvents(service.generate(Fixture.request(), using: model))
        let secondMetrics = try #require(second.last?.metrics)
        #expect(second.last == .failed(.generationFailed(detail: "out of memory"), secondMetrics))
    }

    // MARK: - Loading and unloading

    @Test func switchingToAModelThatDoesNotFitBesideTheOldOneUnloadsTheOldOneFirst() async {
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b"), .reply("c")])
        // 20 GB each: one fits a Mac with 32, two do not.
        let service = InferenceService(
            engine: engine,
            idleUnloadInterval: nil,
            clock: clock,
            physicalMemory: { 32 << 30 }
        )
        var first = model
        first.sizeOnDisk = 20 << 30
        var other = Fixture.model("org/other")
        other.sizeOnDisk = 20 << 30

        _ = await allEvents(service.generate(Fixture.request(), using: first))
        #expect(await engine.unloadCount == 0)

        let switched = await allEvents(service.generate(Fixture.request(), using: other))
        #expect(switched.first == .loading(0))
        #expect(switched.last?.metrics?.loadMs != nil)
        #expect(await engine.unloadedModels == [first.ref])
        #expect(await engine.loadRequests == [first, other])
        #expect(await service.loadedModels().last == other.ref)

        let again = await allEvents(service.generate(Fixture.request(), using: other))
        #expect(again.first == .started)
        #expect(await engine.loadRequests.count == 2)
    }

    @Test func unloadingFreesTheModelAndTheNextRequestReloads() async {
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b")])
        let service = makeService(engine)

        // Nothing loaded yet: nothing to do.
        await service.unloadModel()
        #expect(await engine.unloadCount == 0)

        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await service.unloadModel()
        #expect(await engine.unloadCount == 1)
        #expect(await service.loadedModels().isEmpty)

        let events = await allEvents(service.generate(Fixture.request(), using: model))
        #expect(events.contains(.loading(1)))
        #expect(await engine.loadRequests.count == 2)
    }

    @Test func unloadingDuringAGenerationWaitsForItToEnd() async {
        let (engine, gate) = await gatedEngine([.reply("a", "b"), .reply("c")], chunk: 1)
        let service = makeService(engine)

        var first = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .text("a") })
        var second = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        let told = await second.next()
        #expect(told == .queued)
        let unloading = Task { await service.unloadModel() }
        await eventually { await service.isUnloadPending }
        #expect(await engine.unloadCount == 0)
        gate.open()

        // The running response is not cut short; the queued one loads the model again.
        let firstRest = await remainingEvents(from: &first)
        #expect(firstRest.contains(.text("b")))
        #expect(firstRest.last?.metrics?.stopReason == .end)
        let secondRest = await remainingEvents(from: &second)
        #expect(secondRest.first == .loading(0))
        #expect(secondRest.contains(.text("c")))
        await unloading.value
        #expect(await engine.unloadCount == 1)
        #expect(await engine.loadRequests.count == 2)
    }

    // MARK: - Idle unload

    @Test func theModelIsUnloadedAfterTheIdleInterval() async {
        let engine = ScriptedEngine()
        let service = makeService(engine, idle: .seconds(900))

        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await clock.waitForSleeper()
        clock.advance(by: .seconds(899))
        await settle()
        #expect(await engine.unloadCount == 0)

        clock.advance(by: .seconds(1))
        await eventually { await engine.unloadCount == 1 }
        #expect(await service.loadedModels().isEmpty)
    }

    @Test func theIdleTimerRestartsAfterEachResponse() async {
        let engine = ScriptedEngine()
        let service = makeService(engine, idle: .seconds(900))

        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await clock.waitForSleeper()
        clock.advance(by: .seconds(600))
        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await clock.waitForSleeper()

        // 1200 s after the first response, but only 600 s after the second.
        clock.advance(by: .seconds(600))
        await settle()
        #expect(await engine.unloadCount == 0)

        clock.advance(by: .seconds(300))
        await eventually { await engine.unloadCount == 1 }
    }

    @Test func theModelIsNeverUnloadedMidGeneration() async {
        let (engine, gate) = await gatedEngine([.reply("a"), .reply("b", "c")], call: 1, chunk: 1)
        let service = makeService(engine, idle: .seconds(900))

        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await clock.waitForSleeper()
        var iterator = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .text("b") })

        clock.advance(by: .seconds(5_000))
        await settle()
        #expect(await engine.unloadCount == 0)

        gate.open()
        let rest = await remainingEvents(from: &iterator)
        #expect(rest.contains(.text("c")))
        #expect(await engine.unloadCount == 0)
    }

    @Test func theIdleIntervalCanBeChangedOrTurnedOff() async {
        let (engine, gate) = await gatedEngine([.reply("a"), .reply("b")], call: 1)
        let service = makeService(engine, idle: .seconds(900))

        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await clock.waitForSleeper()
        await service.setIdleUnloadInterval(nil)
        clock.advance(by: .seconds(100_000))
        await settle()
        #expect(await engine.unloadCount == 0)

        // Changed while a response is running: it takes effect when the response ends.
        var iterator = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .started })
        await service.setIdleUnloadInterval(.seconds(5))
        gate.open()
        _ = await remainingEvents(from: &iterator)
        await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        await eventually { await engine.unloadCount == 1 }

        // Changed while idle: the timer restarts with the new interval.
        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await clock.waitForSleeper()
        await service.setIdleUnloadInterval(.seconds(1))
        await clock.waitForSleeper()
        clock.advance(by: .seconds(1))
        await eventually { await engine.unloadCount == 2 }
    }
}

/// A scripted engine whose `unload` waits until the test lets it end, so a test can hold
/// the service at the one point where it is busy with no response running.
private struct HeldUnloadEngine: Engine {
    let engine: ScriptedEngine
    let unloadBegan = ScriptedEngine.Gate()
    let unloadMayEnd = ScriptedEngine.Gate()

    init(_ engine: ScriptedEngine) {
        self.engine = engine
    }

    var engineVersion: String { engine.engineVersion }

    func load(_ model: ModelDescriptor, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await engine.load(model, progress: progress)
    }

    func unload(_ model: ModelRef) async {
        unloadBegan.open()
        await unloadMayEnd.wait()
        await engine.unload(model)
    }

    func generate(_ request: GenerationRequest, using model: ModelRef) -> AsyncThrowingStream<EngineEvent, Error> {
        engine.generate(request, using: model)
    }

    func promptTokenCount(for request: GenerationRequest, using model: ModelRef) async throws -> Int {
        try await engine.promptTokenCount(for: request, using: model)
    }

    func discardConversation(_ id: UUID) async {
        await engine.discardConversation(id)
    }

    func peakMemoryBytes() async -> Int64? {
        await engine.peakMemoryBytes()
    }

    func resetPeakMemory() async {
        await engine.resetPeakMemory()
    }
}
