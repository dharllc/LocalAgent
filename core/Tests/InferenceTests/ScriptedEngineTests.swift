import AppCore
import Foundation
import Synchronization
import Testing

@testable import Inference

@Suite struct ScriptedEngineTests {
    func collect(_ stream: AsyncThrowingStream<EngineEvent, Error>) async throws -> [EngineEvent] {
        var events: [EngineEvent] = []
        for try await event in stream { events.append(event) }
        return events
    }

    @Test func playsBackTheScriptInOrderAndRecordsRequests() async throws {
        let engine = ScriptedEngine(engineVersion: "fake 1", responses: [.reply("a", "b", promptTokens: 3)])
        await engine.enqueue(ScriptedEngine.Response(chunks: [ScriptedEngine.Chunk("long", tokens: 4)]))
        let first = Fixture.request()
        let second = Fixture.request()

        let firstEvents = try await collect(engine.generate(first, using: Fixture.model().ref))
        let secondEvents = try await collect(engine.generate(second, using: Fixture.model().ref))
        let thirdEvents = try await collect(engine.generate(first, using: Fixture.model().ref))

        let summary = EngineSummary(
            promptTokens: 3,
            promptTokensCached: 0,
            outputTokens: 2,
            promptSeconds: 0,
            generationSeconds: 0,
            stopReason: .end
        )
        #expect(firstEvents == [.chunk(text: "a", tokens: 1), .chunk(text: "b", tokens: 1), .completed(summary)])
        // No summary was scripted, so none is sent.
        #expect(secondEvents == [.chunk(text: "long", tokens: 4)])
        // The script has run out: an empty response.
        #expect(thirdEvents == [])
        #expect(await engine.requests == [first, second, first])
        #expect(await engine.cancelledCalls.isEmpty)
        #expect(engine.engineVersion == "fake 1")
    }

    @Test func reportsHowFarThePromptHasBeenReadAsScripted() async throws {
        let engine = ScriptedEngine(responses: [
            .complete([.promptProgress(processed: 256, total: 1_024), ScriptedEngine.Chunk("a")])
        ])

        let events = try await collect(engine.generate(Fixture.request(), using: Fixture.model().ref))

        // A report is no output: the summary counts the one token of text.
        let summary = EngineSummary(
            promptTokens: 0,
            promptTokensCached: 0,
            outputTokens: 1,
            promptSeconds: 0,
            generationSeconds: 0,
            stopReason: .end
        )
        #expect(
            events == [
                .promptProgress(processed: 256, total: 1_024), .chunk(text: "a", tokens: 1), .completed(summary),
            ]
        )
    }

    @Test func failsAfterTheScriptedChunks() async {
        let engine = ScriptedEngine(responses: [.failing(after: "a", with: Boom())])
        var events: [EngineEvent] = []

        await #expect(throws: Boom.self) {
            for try await event in engine.generate(Fixture.request(), using: Fixture.model().ref) {
                events.append(event)
            }
        }
        #expect(events == [.chunk(text: "a", tokens: 1)])
    }

    @Test func theChunkHookRunsBeforeEveryChunkAndBeforeTheEnd() async throws {
        let engine = ScriptedEngine(responses: [.reply("a", "b")])
        let steps = Mutex<[ScriptedEngine.Step]>([])
        await engine.setChunkHook { step in steps.withLock { $0.append(step) } }
        let request = Fixture.request()

        _ = try await collect(engine.generate(request, using: Fixture.model().ref))

        let id = request.conversationID
        #expect(
            steps.withLock { $0 } == [
                ScriptedEngine.Step(call: 0, chunk: 0, conversationID: id),
                ScriptedEngine.Step(call: 0, chunk: 1, conversationID: id),
                ScriptedEngine.Step(call: 0, chunk: 2, conversationID: id),
            ]
        )

        // Without a hook the response plays straight through.
        await engine.setChunkHook(nil)
        #expect(try await collect(engine.generate(request, using: Fixture.model().ref)) == [])
    }

    @Test func aGateHoldsAResponseUntilItIsOpened() async throws {
        let engine = ScriptedEngine(responses: [.reply("a", "b")])
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.chunk == 1 { await gate.wait() }
        }

        var iterator = engine.generate(Fixture.request(), using: Fixture.model().ref).makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first == .chunk(text: "a", tokens: 1))
        gate.open()
        let second = try await iterator.next()
        #expect(second == .chunk(text: "b", tokens: 1))
    }

    @Test func stopsWhenItsConsumerIsCancelled() async {
        let engine = ScriptedEngine(responses: [.reply("a", "b", "c")])
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.chunk == 1 { await gate.wait() }
        }
        let stream = engine.generate(Fixture.request(), using: Fixture.model().ref)

        let consumer = Task {
            var count = 0
            for try await _ in stream { count += 1 }
            return count
        }
        await eventually { await engine.requests.count == 1 }
        consumer.cancel()

        // Cancelling the consumer releases the response held at the gate, which then stops.
        await eventually { await engine.cancelledCalls == [0] }
        let delivered = try? await consumer.value
        #expect((delivered ?? 0) <= 1)
    }

    @Test func recordsLoadsUnloadsAndDiscards() async throws {
        let engine = ScriptedEngine(loadProgress: [0.25, 1], peakMemoryBytes: 10)
        let model = Fixture.model()
        let progress = Mutex<[Double]>([])
        let hookRan = Mutex(false)
        await engine.setLoadHook { hookRan.withLock { $0 = true } }

        try await engine.load(model) { fraction in progress.withLock { $0.append(fraction) } }
        #expect(progress.withLock { $0 } == [0.25, 1])
        #expect(hookRan.withLock { $0 })
        #expect(await engine.currentModel == model)

        await engine.setLoadFailure(Boom())
        await #expect(throws: Boom.self) { try await engine.load(model) { _ in } }
        #expect(await engine.currentModel == nil)
        #expect(await engine.loadRequests == [model, model])

        await engine.setLoadFailure(nil)
        await engine.setLoadHook(nil)
        try await engine.load(model) { _ in }
        await engine.unload(model.ref)
        #expect(await engine.currentModel == nil)
        #expect(await engine.unloadCount == 1)

        // It holds several models at once, and frees each on its own.
        let other = Fixture.model("org/other")
        try await engine.load(model) { _ in }
        try await engine.load(other) { _ in }
        #expect(await engine.loadedModels == [model, other])
        await engine.unload(model.ref)
        #expect(await engine.loadedModels == [other])
        #expect(await engine.currentModel == other)
        #expect(await engine.unloadedModels == [model.ref, model.ref])
        _ = try await collect(engine.generate(Fixture.request(), using: other.ref))
        #expect(await engine.requestModels == [other.ref])

        let id = UUID()
        await engine.discardConversation(id)
        #expect(await engine.discardedConversations == [id])

        #expect(await engine.peakMemoryBytes() == 10)
        await engine.setPeakMemoryBytes(nil)
        #expect(await engine.peakMemoryBytes() == nil)
        await engine.resetPeakMemory()
        #expect(await engine.peakMemoryResets == 1)
    }
}
