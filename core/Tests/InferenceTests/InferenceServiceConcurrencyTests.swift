import AppCore
import Foundation
import Testing

@testable import Inference

/// Several responses at once, and several chat models in memory. See docs/spec/inference.md,
/// "Model lifecycle".
@Suite struct InferenceServiceConcurrencyTests {
    static let gibibyte: Int64 = 1 << 30
    let clock = TestClock()
    let model = Fixture.model()

    func makeService(
        _ engine: ScriptedEngine,
        atOnce: Int,
        memoryGibibytes: Int64 = 128,
        images: ScriptedImageEngine? = nil,
        videos: ScriptedVideoEngine? = nil
    ) -> InferenceService {
        InferenceService(
            engine: engine,
            imageEngine: images,
            videoEngine: videos,
            responsesAtOnce: atOnce,
            idleUnloadInterval: nil,
            clock: clock,
            physicalMemory: { memoryGibibytes * Self.gibibyte }
        )
    }

    /// A chat model of `gibibytes` on disk.
    static func model(_ repo: String, gibibytes: Int64 = 0) -> ModelDescriptor {
        var model = Fixture.model(repo)
        model.sizeOnDisk = gibibytes * gibibyte
        return model
    }

    /// Holds each listed conversation's response after its first chunk until its gate opens.
    func hold(_ requests: [GenerationRequest], in engine: ScriptedEngine) async -> [UUID: ScriptedEngine.Gate] {
        let gates = Dictionary(uniqueKeysWithValues: requests.map { ($0.conversationID, ScriptedEngine.Gate()) })
        await engine.setChunkHook { step in
            if step.chunk == 1, let gate = gates[step.conversationID] { await gate.wait() }
        }
        return gates
    }

    // MARK: - Responses at once

    @Test func responsesRunAtOnceUpToTheLimit() async {
        let engine = ScriptedEngine(responses: Array(repeating: .reply("x", "y"), count: 3))
        let (a, b, c) = (Fixture.request(), Fixture.request(), Fixture.request())
        let gates = await hold([a, b], in: engine)
        let service = makeService(engine, atOnce: 2)

        var first = service.generate(a, using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .text("x") })
        // The second starts while the first is running, and is never told it waits.
        var second = service.generate(b, using: model).makeAsyncIterator()
        let secondStart = await events(from: &second, through: { $0 == .text("x") })
        #expect(secondStart == [.started, .text("x")])
        // A third waits for one of them to end.
        var third = service.generate(c, using: model).makeAsyncIterator()
        let told = await third.next()
        #expect(told == .queued)
        #expect(await engine.requests.count == 2)

        gates[b.conversationID]?.open()
        _ = await remainingEvents(from: &second)
        let thirdRest = await remainingEvents(from: &third)
        #expect(thirdRest.prefix(2) == [.started, .text("x")])
        #expect(thirdRest.last?.metrics?.stopReason == .end)
        gates[a.conversationID]?.open()
        let firstRest = await remainingEvents(from: &first)
        #expect(firstRest.last?.metrics?.stopReason == .end)
        #expect(await engine.requests.map(\.conversationID) == [a, b, c].map(\.conversationID))
        #expect(await engine.loadRequests.count == 1)
    }

    @Test func raisingTheLimitStartsAResponseThatWaits() async {
        let engine = ScriptedEngine(responses: [.reply("x", "y"), .reply("z")])
        let (a, b) = (Fixture.request(), Fixture.request())
        let gates = await hold([a], in: engine)
        let service = makeService(engine, atOnce: 1)

        var first = service.generate(a, using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .text("x") })
        var second = service.generate(b, using: model).makeAsyncIterator()
        let told = await second.next()
        #expect(told == .queued)

        await service.setResponsesAtOnce(2)
        let secondRest = await remainingEvents(from: &second)
        #expect(secondRest.prefix(2) == [.started, .text("z")])
        gates[a.conversationID]?.open()
        _ = await remainingEvents(from: &first)

        // Less than one is one.
        await service.setResponsesAtOnce(0)
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 2, step.chunk == 0 { await gate.wait() }
        }
        await engine.enqueue(.reply("p"))
        await engine.enqueue(.reply("q"))
        var third = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        _ = await events(from: &third, through: { $0 == .started })
        var fourth = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        let toldAgain = await fourth.next()
        #expect(toldAgain == .queued)
        gate.open()
        _ = await remainingEvents(from: &third)
        #expect(await remainingEvents(from: &fourth).contains(.text("q")))
    }

    @Test func eachOfResponsesRunningAtOnceReportsThePeakOfItsOwnTime() async throws {
        let engine = ScriptedEngine(responses: [.reply("x", "y"), .reply("z", "w")])
        let (a, b) = (Fixture.request(), Fixture.request())
        let gates = await hold([a, b], in: engine)
        let service = makeService(engine, atOnce: 2)

        var first = service.generate(a, using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .text("x") })
        // While the first runs alone, memory peaks at 50.
        await engine.setPeakMemoryBytes(50)
        var second = service.generate(b, using: model).makeAsyncIterator()
        _ = await events(from: &second, through: { $0 == .text("z") })
        // From the second's start on, it reaches 30.
        await engine.setPeakMemoryBytes(30)
        gates[b.conversationID]?.open()
        let secondRest = await remainingEvents(from: &second)
        gates[a.conversationID]?.open()
        let firstRest = await remainingEvents(from: &first)

        #expect(try #require(secondRest.last?.metrics).peakMemoryBytes == 30)
        #expect(try #require(firstRest.last?.metrics).peakMemoryBytes == 50)
        #expect(await engine.peakMemoryResets == 2)
    }

    // MARK: - Several models in memory

    @Test func switchingModelsKeepsTheOldOneWhileBothFit() async {
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b"), .reply("c")])
        let service = makeService(engine, atOnce: 1)
        let other = Fixture.model("org/other")

        _ = await allEvents(service.generate(Fixture.request(), using: model))
        let switched = await allEvents(service.generate(Fixture.request(), using: other))
        #expect(switched.first == .loading(0))
        #expect(switched.last?.metrics?.loadMs != nil)
        #expect(await engine.unloadCount == 0)
        #expect(await service.loadedModels() == [model.ref, other.ref])

        // Back to the first: it is still in memory, and is now the one used last.
        let back = await allEvents(service.generate(Fixture.request(), using: model))
        #expect(back.first == .started)
        #expect(await engine.loadRequests == [model, other])
        #expect(await service.loadedModels() == [other.ref, model.ref])
        #expect(await engine.requestModels == [model.ref, other.ref, model.ref])
        // Each model in memory can count a prompt for the context meter.
        #expect(await service.countPromptTokens(for: Fixture.request(), using: other) == 1)
    }

    @Test func aModelThatDoesNotFitBesideTheOthersReplacesTheOneUsedLongestAgo() async {
        // Two of 20 GB fit a Mac with 48, three do not.
        let (x, y) = (Self.model("org/x", gibibytes: 20), Self.model("org/y", gibibytes: 20))
        let z = Self.model("org/z", gibibytes: 20)
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b"), .reply("c"), .reply("d")])
        let service = makeService(engine, atOnce: 1, memoryGibibytes: 48)

        _ = await allEvents(service.generate(Fixture.request(), using: x))
        _ = await allEvents(service.generate(Fixture.request(), using: y))
        _ = await allEvents(service.generate(Fixture.request(), using: x))
        _ = await allEvents(service.generate(Fixture.request(), using: z))

        #expect(await engine.unloadedModels == [y.ref])
        #expect(await service.loadedModels() == [x.ref, z.ref])
    }

    @Test func modelsInUseNeverGiveWayAndAModelWithoutRoomWaitsForThem() async {
        // 20 GB each: one fits a Mac with 32, two do not.
        let (x, y) = (Self.model("org/x", gibibytes: 20), Self.model("org/y", gibibytes: 20))
        let engine = ScriptedEngine(responses: [.reply("a1", "a2"), .reply("b"), .reply("c")])
        let (a, b, c) = (Fixture.request(), Fixture.request(), Fixture.request())
        let gates = await hold([a], in: engine)
        let service = makeService(engine, atOnce: 3, memoryGibibytes: 32)

        var first = service.generate(a, using: x).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .text("a1") })
        var second = service.generate(b, using: y).makeAsyncIterator()
        let secondTold = await second.next()
        #expect(secondTold == .queued)
        // A request behind it, for the model in use, waits its turn too: the line is first
        // in, first out.
        var third = service.generate(c, using: x).makeAsyncIterator()
        let thirdTold = await third.next()
        #expect(thirdTold == .queued)
        #expect(await engine.loadRequests == [x])

        gates[a.conversationID]?.open()
        _ = await remainingEvents(from: &first)
        let secondRest = await remainingEvents(from: &second)
        #expect(secondRest.first == .loading(0))
        #expect(secondRest.contains(.text("b")))
        let thirdRest = await remainingEvents(from: &third)
        #expect(thirdRest.first == .loading(0))
        #expect(thirdRest.contains(.text("c")))
        #expect(await engine.unloadedModels == [x.ref, y.ref])
        #expect(await engine.loadRequests == [x, y, x])
    }

    @Test func cancellingTheFirstInLineLetsThoseBehindItStart() async {
        let (x, y) = (Self.model("org/x", gibibytes: 20), Self.model("org/y", gibibytes: 20))
        let engine = ScriptedEngine(responses: [.reply("a1", "a2"), .reply("c")])
        let (a, b, c) = (Fixture.request(), Fixture.request(), Fixture.request())
        let gates = await hold([a], in: engine)
        let service = makeService(engine, atOnce: 3, memoryGibibytes: 32)

        var first = service.generate(a, using: x).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .text("a1") })
        var second = service.generate(b, using: y).makeAsyncIterator()
        _ = await second.next()
        var third = service.generate(c, using: x).makeAsyncIterator()
        let told = await third.next()
        #expect(told == .queued)

        await service.cancelGeneration(conversationID: b.conversationID)
        // The third starts beside the first, which is still running.
        let thirdRest = await remainingEvents(from: &third)
        #expect(thirdRest.prefix(2) == [.started, .text("c")])
        #expect(await remainingEvents(from: &second).last?.metrics?.stopReason == .cancelled)
        gates[a.conversationID]?.open()
        _ = await remainingEvents(from: &first)
        #expect(await engine.loadRequests == [x])
    }

    @Test func aModelTooLargeToFitBesideAnyOtherWaitsUntilNothingRunsAndThenEverythingGivesWay() async {
        // The user chose Load Anyway for a model larger than the Mac allows.
        let (x, y) = (Self.model("org/x", gibibytes: 20), Self.model("org/y", gibibytes: 4))
        let huge = Self.model("org/huge", gibibytes: 40)
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b1", "b2"), .reply("c")])
        let (b, c) = (Fixture.request(), Fixture.request())
        var oversized = c
        oversized.allowsOversizedModel = true
        let gates = await hold([b], in: engine)
        let service = makeService(engine, atOnce: 3, memoryGibibytes: 32)
        _ = await allEvents(service.generate(Fixture.request(), using: x))

        var running = service.generate(b, using: y).makeAsyncIterator()
        _ = await events(from: &running, through: { $0 == .text("b1") })
        var waiting = service.generate(oversized, using: huge).makeAsyncIterator()
        let told = await waiting.next()
        #expect(told == .queued)
        #expect(await engine.unloadCount == 0)

        gates[b.conversationID]?.open()
        _ = await remainingEvents(from: &running)
        let rest = await remainingEvents(from: &waiting)
        #expect(rest.first == .loading(0))
        #expect(rest.contains(.text("c")))
        #expect(Set(await engine.unloadedModels) == [x.ref, y.ref])
        #expect(await service.loadedModels() == [huge.ref])
    }

    @Test func modelsLoadOneAtATime() async {
        let (x, y) = (Fixture.model("org/x"), Fixture.model("org/y"))
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b"), .reply("c")])
        let gate = ScriptedEngine.Gate()
        await engine.setLoadHook { await gate.wait() }
        let service = makeService(engine, atOnce: 3)

        var first = service.generate(Fixture.request(), using: x).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .loading(1) })
        // Another model waits for the load under way, and so does its own model.
        var second = service.generate(Fixture.request(), using: y).makeAsyncIterator()
        let secondTold = await second.next()
        #expect(secondTold == .queued)
        var third = service.generate(Fixture.request(), using: x).makeAsyncIterator()
        let thirdTold = await third.next()
        #expect(thirdTold == .queued)
        #expect(await engine.loadRequests == [x])

        gate.open()
        _ = await remainingEvents(from: &first)
        let secondRest = await remainingEvents(from: &second)
        #expect(secondRest.first == .loading(0))
        // The third's model was loaded by the first: it starts without loading.
        let thirdRest = await remainingEvents(from: &third)
        #expect(thirdRest.first == .started)
        #expect(await engine.loadRequests == [x, y])
    }

    @Test func unloadingFreesEveryChatModel() async {
        let (x, y) = (Fixture.model("org/x"), Fixture.model("org/y"))
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b")])
        let service = makeService(engine, atOnce: 2)
        _ = await allEvents(service.generate(Fixture.request(), using: x))
        _ = await allEvents(service.generate(Fixture.request(), using: y))

        await service.unloadModel()

        #expect(Set(await engine.unloadedModels) == [x.ref, y.ref])
        #expect(await service.loadedModels().isEmpty)
    }

    // MARK: - Images run alone

    @Test func anImageWaitsForEveryRunningResponseAndWhatComesAfterItWaitsForTheImage() async throws {
        let engine = ScriptedEngine(responses: [.reply("x", "y"), .reply("z", "w"), .reply("v")])
        let images = ScriptedImageEngine()
        let (a, b) = (Fixture.request(), Fixture.request())
        let gates = await hold([a, b], in: engine)
        let service = makeService(engine, atOnce: 3, images: images)
        var first = service.generate(a, using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .text("x") })
        var second = service.generate(b, using: model).makeAsyncIterator()
        _ = await events(from: &second, through: { $0 == .text("z") })

        let request = ImageGenerationRequest(prompt: "a red kite", width: 16, height: 16, seed: 3)
        let image = Task {
            try await service.generateImage(request, using: ImageGenerationServiceTests.imageModel()) { _ in }
        }
        await eventually { await service.isWaiting(count: 1) }
        // A response asked for after the image waits for it, though there is room for it.
        var third = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        let told = await third.next()
        #expect(told == .queued)

        gates[a.conversationID]?.open()
        _ = await remainingEvents(from: &first)
        await settle()
        #expect(await images.requests.isEmpty, "the image waits for the second response too")
        gates[b.conversationID]?.open()
        _ = await remainingEvents(from: &second)
        _ = try await image.value
        #expect(await images.requests.count == 1)
        let thirdRest = await remainingEvents(from: &third)
        #expect(thirdRest.prefix(2) == [.started, .text("v")])
    }

    @Test func cancellingAWaitingImageOrVideoLetsTheResponsesBehindItStart() async throws {
        let engine = ScriptedEngine(responses: [.reply("x", "y"), .reply("z"), .reply("w")])
        let (images, videos) = (ScriptedImageEngine(), ScriptedVideoEngine())
        let a = Fixture.request()
        let gates = await hold([a], in: engine)
        let service = makeService(engine, atOnce: 2, images: images, videos: videos)
        var first = service.generate(a, using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .text("x") })

        let imageRequest = ImageGenerationRequest(prompt: "a red kite", width: 16, height: 16, seed: 3)
        let image = Task {
            try await service.generateImage(imageRequest, using: ImageGenerationServiceTests.imageModel()) { _ in }
        }
        await eventually { await service.isWaiting(count: 1) }
        // Behind the image, a response waits, though there is room for it beside the first.
        var second = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        let secondTold = await second.next()
        #expect(secondTold == .queued)
        image.cancel()
        await #expect(throws: CancellationError.self) { try await image.value }
        let secondRest = await remainingEvents(from: &second)
        #expect(secondRest.prefix(2) == [.started, .text("z")])

        // The same with a video.
        let videoRequest = VideoGenerationRequest(prompt: "a kite", width: 64, height: 32, frameCount: 5, seed: 7)
        let video = Task {
            try await service.generateVideo(videoRequest, using: VideoGenerationServiceTests.videoModel()) { _ in }
        }
        await eventually { await service.isWaiting(count: 1) }
        var third = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        let thirdTold = await third.next()
        #expect(thirdTold == .queued)
        video.cancel()
        await #expect(throws: CancellationError.self) { try await video.value }
        let thirdRest = await remainingEvents(from: &third)
        #expect(thirdRest.prefix(2) == [.started, .text("w")])

        gates[a.conversationID]?.open()
        _ = await remainingEvents(from: &first)
        #expect(await images.requests.isEmpty)
        #expect(await videos.requests.isEmpty)
    }
}

extension InferenceService {
    /// Whether this many requests are in line, not yet started.
    func isWaiting(count: Int) -> Bool {
        waitingCount == count
    }
}
