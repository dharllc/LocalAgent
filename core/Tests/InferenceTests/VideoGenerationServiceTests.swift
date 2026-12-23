import AppCore
import Foundation
import Synchronization
import Testing

@testable import Inference

/// Videos through the inference service: docs/spec/video-generation.md, "The service" and
/// "Memory". The video engine is the scripted one, which has no weights.
@Suite struct VideoGenerationServiceTests {
    static let gibibyte: Int64 = 1 << 30

    let clock = TestClock()
    let images = ScriptedImageEngine()
    let videos = ScriptedVideoEngine()
    /// A small video, so that the tests about the line and memory make little of it.
    let request = VideoGenerationRequest(
        prompt: "a red kite over a beach",
        width: 64,
        height: 32,
        frameCount: 5,
        seed: 7
    )
    let imageRequest = ImageGenerationRequest(prompt: "a red kite", width: 16, height: 16, seed: 3)

    static let encoder = URL(fileURLWithPath: "/models/mlx-community/gemma-3-12b-it-4bit")

    /// A whole video model of `gibibytes` in memory, with its text encoder.
    static func videoModel(
        _ repo: String = "Example/LTX-2.3-FP8",
        gibibytes: Int64 = 20,
        encoder: URL? = Self.encoder
    ) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: repo, revision: "abc"),
            directory: URL(fileURLWithPath: "/models/\(repo)"),
            format: .videoGeneration,
            availability: .unavailable(reason: "A video model."),
            sizeOnDisk: gibibytes * gibibyte,
            modelType: "LTX-2.3",
            videoEncoders: encoder.map {
                [.init(ref: ModelRef(sourceFolder: "/models", repoID: "gemma", revision: ""), directory: $0)]
            } ?? []
        )
    }

    /// A whole image model of `gibibytes` on disk.
    static func imageModel(gibibytes: Int64 = 16) -> ModelDescriptor {
        ImageGenerationServiceTests.imageModel(gibibytes: gibibytes)
    }

    /// A chat model of `gibibytes` on disk.
    static func chatModel(gibibytes: Int64) -> ModelDescriptor {
        ImageGenerationServiceTests.chatModel(gibibytes: gibibytes)
    }

    func makeService(
        _ engine: ScriptedEngine = ScriptedEngine(),
        memoryGibibytes: Int64 = 128,
        idle: Duration? = nil
    ) -> InferenceService {
        InferenceService(
            engine: engine,
            imageEngine: images,
            videoEngine: videos,
            idleUnloadInterval: idle,
            clock: clock,
            physicalMemory: { memoryGibibytes * Self.gibibyte }
        )
    }

    /// Collects what a video reports as it is made.
    final class ProgressLog: Sendable {
        private let seen = Mutex<[VideoGenerationProgress]>([])
        var all: [VideoGenerationProgress] { seen.withLock { $0 } }
        func add(_ progress: VideoGenerationProgress) { seen.withLock { $0.append(progress) } }
    }

    // MARK: - A video, start to finish

    @Test func makesAVideoLoadingTheVideoModelAndItsDecoderFirst() async throws {
        let service = makeService()
        let model = Self.videoModel()
        let log = ProgressLog()
        let oneSecond = VideoGenerationRequest(
            prompt: "a red kite over a beach",
            shape: .landscape,
            seconds: 1,
            seed: 7
        )

        let video = try await service.generateVideo(oneSecond, using: model, progress: log.add)
        #expect(video.width == 896)
        #expect(video.height == 512)
        #expect(video.frameCount == 25)
        #expect(video.framesPerSecond == 24)
        let bytes: Int = 896 * 512 * 3 * 25
        #expect(video.rgb.count == bytes)
        let first: [UInt8] = [40, 120, 200, 40, 120, 200]
        let last: [UInt8] = [40, 120, 200]
        #expect([UInt8](video.rgb.prefix(6)) == first)
        #expect([UInt8](video.rgb.suffix(3)) == last)
        // Its sound is as long as its frames play: 48 kHz stereo.
        #expect(video.sound?.sampleRate == 48_000)
        #expect(video.sound?.channels == 2)
        #expect(video.sound?.frameCount == 50_000)
        let steps = (1...12).map { VideoGenerationProgress.denoising(step: $0, of: 12) }
        #expect(log.all == [.loading(0), .loading(0.5), .loading(1), .encodingPrompt] + steps + [.decoding])
        #expect(
            await videos.loads == [
                .init(
                    directory: URL(fileURLWithPath: "/models/Example/LTX-2.3-FP8"),
                    textEncoder: Self.encoder
                )
            ]
        )
        #expect(await videos.requests == [oneSecond])
        #expect(await service.loadedVideoModel() == model.ref)
        // The video model is neither the chat model nor the image model.
        #expect(await service.loadedModels().isEmpty)
        #expect(await service.loadedImageModel() == nil)

        // A second video finds the model in memory.
        let again = ProgressLog()
        _ = try await service.generateVideo(request, using: model, progress: again.add)
        #expect(again.all.first == .encodingPrompt)
        #expect(await videos.loads.count == 1)
    }

    @Test func changingOnlyTheEncoderReloadsTheVideoModel() async throws {
        let service = makeService()
        let other = URL(fileURLWithPath: "/models/second-encoder")
        _ = try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        _ = try await service.generateVideo(request, using: Self.videoModel(encoder: other)) { _ in }
        #expect(await videos.unloadCount == 1)
        #expect(await videos.loads.map(\.textEncoder) == [Self.encoder, other])
    }

    @Test func anotherVideoModelReplacesTheOneInMemory() async throws {
        let service = makeService()
        _ = try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        let other = Self.videoModel("org/other-video-model")
        _ = try await service.generateVideo(request, using: other) { _ in }
        #expect(await videos.unloadCount == 1)
        #expect(await videos.loads.count == 2)
        #expect(await service.loadedVideoModel() == other.ref)
    }

    // MARK: - Refusals

    @Test func aServiceWithoutAVideoEngineMakesNoVideo() async {
        let service = InferenceService(engine: ScriptedEngine(), imageEngine: images)
        await #expect(throws: InferenceError.modelUnavailable(reason: "This copy of the app cannot make videos.")) {
            try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        }
    }

    /// A service that does not say how it makes videos makes none.
    @Test func theDefaultIsToMakeNoVideo() async {
        let service = NoVideos()
        await #expect(throws: InferenceError.modelUnavailable(reason: NoVideos.noVideoEngineReason)) {
            try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        }
    }

    @Test func aModelThatIsNotAWholeVideoModelIsRefused() async {
        let service = makeService()
        var withoutFiles = Self.videoModel()
        withoutFiles.directory = nil
        // Without its text encoder a video model is not one the tool can use.
        let withoutEncoder = Self.videoModel(encoder: nil)
        for model in [Fixture.model(), Self.imageModel(), withoutFiles, withoutEncoder] {
            await #expect(throws: InferenceError.modelUnavailable(reason: InferenceService.notAVideoModelReason)) {
                try await service.generateVideo(request, using: model) { _ in }
            }
        }
        #expect(await videos.loads.isEmpty)
        #expect(InferenceService.notAVideoModelReason == "The video model's files are missing or incomplete.")
    }

    @Test func aVideoModelTooLargeForThisMacIsRefusedBeforeAnythingIsFreed() async throws {
        let engine = ScriptedEngine(responses: [.reply("a")])
        let service = makeService(engine, memoryGibibytes: 16)
        let chat = Self.chatModel(gibibytes: 4)
        _ = await allEvents(service.generate(Fixture.request(), using: chat))

        await #expect(
            throws: InferenceError.insufficientMemory(
                requiredBytes: 20 * Self.gibibyte,
                availableBytes: 16 * Self.gibibyte
            )
        ) {
            try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        }
        #expect(await videos.loads.isEmpty)
        // The chat model was not freed for a video that could never be made.
        #expect(await engine.unloadCount == 0)
        #expect(await service.loadedModels().last == chat.ref)
    }

    /// The memory check uses the figure the catalog gave the model, its weights and its text
    /// encoder's, and not its size on disk, which counts parts the app does not read.
    @Test func theMemoryCheckUsesTheModelsOwnFigure() async throws {
        var model = Self.videoModel(gibibytes: 30)
        model.memoryBytes = 12 * Self.gibibyte
        let service = makeService(memoryGibibytes: 16)
        _ = try await service.generateVideo(request, using: model) { _ in }
        #expect(await service.loadedVideoModel() == model.ref)
    }

    // MARK: - Failures

    @Test func aLoadFailureIsReportedAndTheNextVideoLoadsAgain() async throws {
        let service = makeService()
        let model = Self.videoModel()
        await videos.setLoadFailure(
            InferenceError.modelFilesMissing(
                detail: "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
            )
        )
        await #expect(
            throws: InferenceError.modelFilesMissing(
                detail: "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
            )
        ) {
            try await service.generateVideo(request, using: model) { _ in }
        }
        #expect(await service.loadedVideoModel() == nil)

        // An error of another kind is reported as a failed load.
        await videos.setLoadFailure(Boom())
        do {
            _ = try await service.generateVideo(request, using: model) { _ in }
            Issue.record("the load should have failed")
        } catch {
            guard case .loadFailed = error as? InferenceError else {
                Issue.record("unexpected error \(error)")
                return
            }
        }

        await videos.setLoadFailure(nil)
        _ = try await service.generateVideo(request, using: model) { _ in }
        #expect(await videos.loads.count == 3)
    }

    @Test func aFailureWhileMakingTheVideoIsReportedWithoutWhatTheErrorSaid() async throws {
        let service = makeService()
        let model = Self.videoModel()
        await videos.setGenerateFailure(Boom())
        await #expect(throws: InferenceError.generationFailed(detail: "InferenceTests.Boom")) {
            try await service.generateVideo(request, using: model) { _ in }
        }
        // The engine's own explanation is kept.
        await videos.setGenerateFailure(InferenceError.generationFailed(detail: "the size is not a multiple of 32"))
        await #expect(throws: InferenceError.generationFailed(detail: "the size is not a multiple of 32")) {
            try await service.generateVideo(request, using: model) { _ in }
        }
        // The model stays loaded, and the next video is made.
        await videos.setGenerateFailure(nil)
        _ = try await service.generateVideo(request, using: model) { _ in }
        #expect(await videos.loads.count == 1)
    }

    // MARK: - One thing at a time

    @Test func aVideoWaitsBehindAResponseAndAResponseBehindAVideo() async throws {
        let engine = ScriptedEngine(responses: [.reply("one"), .reply("two")])
        let responseGate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0, step.chunk == 0 { await responseGate.wait() }
        }
        let videoGate = ScriptedEngine.Gate()
        await videos.setStepHook { step in
            if step == 2 { await videoGate.wait() }
        }
        let service = makeService(engine)
        let chat = Self.chatModel(gibibytes: 4)

        var first = service.generate(Fixture.request(), using: chat).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .started })
        let video = Task { try await service.generateVideo(request, using: Self.videoModel()) { _ in } }
        await settle()
        #expect(await videos.requests.isEmpty, "the video waits for the response to end")
        responseGate.open()
        _ = await remainingEvents(from: &first)

        // The video is being made now; a response asked for meanwhile waits behind it.
        await eventually { await videos.requests.count == 1 }
        var second = service.generate(Fixture.request(), using: chat).makeAsyncIterator()
        let told = await second.next()
        #expect(told == .queued)
        videoGate.open()
        let made = try await video.value
        #expect(made.width == 64)
        let rest = await remainingEvents(from: &second)
        #expect(rest.contains(.text("two")))
        // The two fit together, so neither was freed for the other.
        #expect(await engine.unloadCount == 0)
        #expect(await videos.unloadCount == 0)
    }

    @Test func aVideoWaitsBehindAnImageAndAnImageBehindAVideo() async throws {
        let imageGate = ScriptedEngine.Gate()
        await images.setStepHook { step in
            if step == 1 { await imageGate.wait() }
        }
        let service = makeService()
        let image = Task { try await service.generateImage(imageRequest, using: Self.imageModel()) { _ in } }
        await eventually { await images.requests.count == 1 }
        let video = Task { try await service.generateVideo(request, using: Self.videoModel()) { _ in } }
        await settle()
        #expect(await videos.loads.isEmpty, "the video waits for the image to be made")
        imageGate.open()
        _ = try await image.value
        _ = try await video.value
        #expect(await videos.requests.count == 1)

        // And an image asked for while a video is being made waits for it.
        let videoGate = ScriptedEngine.Gate()
        await videos.setStepHook { step in
            if step == 1 { await videoGate.wait() }
        }
        let second = Task { try await service.generateVideo(request, using: Self.videoModel()) { _ in } }
        await eventually { await videos.requests.count == 2 }
        let after = Task { try await service.generateImage(imageRequest, using: Self.imageModel()) { _ in } }
        await settle()
        #expect(await images.requests.count == 1, "the image waits for the video to be made")
        videoGate.open()
        _ = try await second.value
        _ = try await after.value
        #expect(await images.requests.count == 2)
    }

    @Test func cancellingAWaitingVideoEndsItWithoutStartingIt() async {
        let engine = ScriptedEngine(responses: [.reply("one")])
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { _ in await gate.wait() }
        let service = makeService(engine)

        var response = service.generate(Fixture.request(), using: Fixture.model()).makeAsyncIterator()
        _ = await events(from: &response, through: { $0 == .started })
        let video = Task { try await service.generateVideo(request, using: Self.videoModel()) { _ in } }
        await settle()
        video.cancel()
        await #expect(throws: CancellationError.self) { try await video.value }
        gate.open()
        _ = await remainingEvents(from: &response)
        #expect(await videos.requests.isEmpty)
        #expect(await videos.loads.isEmpty)
    }

    @Test func cancellingAVideoBeingMadeStopsItAtItsNextStep() async {
        let gate = ScriptedEngine.Gate()
        await videos.setStepHook { step in
            if step == 2 { await gate.wait() }
        }
        let service = makeService()
        let log = ProgressLog()
        let video = Task { try await service.generateVideo(request, using: Self.videoModel(), progress: log.add) }
        await eventually { log.all.contains(.denoising(step: 1, of: 12)) }
        video.cancel()
        await settle()
        gate.open()
        await #expect(throws: CancellationError.self) { try await video.value }
        #expect(!log.all.contains(.denoising(step: 2, of: 12)))
        // The model stays in memory for the next video.
        #expect(await service.loadedVideoModel() != nil)
    }

    @Test func aVideoAskedForByACancelledTaskIsNotMade() async {
        let service = makeService()
        let video = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await video.value }
        #expect(await videos.requests.isEmpty)
    }

    // MARK: - Memory

    @Test func allThreeModelsStayInMemoryWhenTheyFit() async throws {
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b")])
        // 60, 16 and 20 GB together fit a Mac with 128.
        let service = makeService(engine, memoryGibibytes: 128)
        let chat = Self.chatModel(gibibytes: 60)

        _ = await allEvents(service.generate(Fixture.request(), using: chat))
        _ = try await service.generateImage(imageRequest, using: Self.imageModel()) { _ in }
        _ = try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        let after = await allEvents(service.generate(Fixture.request(), using: chat))
        #expect(after.first == .started)
        #expect(await engine.unloadCount == 0)
        #expect(await images.unloadCount == 0)
        #expect(await videos.unloadCount == 0)
        #expect(await service.loadedModels().last == chat.ref)
        #expect(await service.loadedImageModel() != nil)
        #expect(await service.loadedVideoModel() != nil)
    }

    /// Loading the video model: the image model gives way first, and the chat model only
    /// when that is not enough.
    @Test func theImageModelGivesWayToAVideoModelBeforeTheChatModelDoes() async throws {
        // 30 + 16 + 20 GB do not fit a Mac with 64 (57.6 GB of it may be weights); 30 + 20 do.
        let engine = ScriptedEngine(responses: [.reply("a")])
        let service = makeService(engine, memoryGibibytes: 64)
        let chat = Self.chatModel(gibibytes: 30)
        _ = await allEvents(service.generate(Fixture.request(), using: chat))
        _ = try await service.generateImage(imageRequest, using: Self.imageModel()) { _ in }

        _ = try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        #expect(await images.unloadCount == 1, "the image model was freed for the video model")
        #expect(await engine.unloadCount == 0, "and that was enough: the chat model stays")
        #expect(await service.loadedImageModel() == nil)
        #expect(await service.loadedModels().last == chat.ref)
        #expect(await service.loadedVideoModel() != nil)
    }

    @Test func theChatModelGivesWayToAVideoModelWhenFreeingTheImageModelIsNotEnough() async throws {
        // 40 + 20 GB do not fit a Mac with 64 either.
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b")])
        let service = makeService(engine, memoryGibibytes: 64)
        let chat = Self.chatModel(gibibytes: 40)
        _ = await allEvents(service.generate(Fixture.request(), using: chat))
        _ = try await service.generateImage(imageRequest, using: Self.imageModel()) { _ in }

        _ = try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        #expect(await images.unloadCount == 1)
        #expect(await engine.unloadCount == 1)
        #expect(await service.loadedModels().isEmpty)
        #expect(await service.loadedImageModel() == nil)
        #expect(await service.loadedVideoModel() != nil)

        // The next response loads the chat model again, and the video model gives way to it.
        let after = await allEvents(service.generate(Fixture.request(), using: chat))
        #expect(after.first == .loading(0))
        #expect(await videos.unloadCount == 1)
        #expect(await service.loadedVideoModel() == nil)
    }

    /// Loading an image model: the video model gives way first, then the chat model.
    @Test func theVideoModelGivesWayToAnImageModelBeforeTheChatModelDoes() async throws {
        let engine = ScriptedEngine(responses: [.reply("a")])
        let service = makeService(engine, memoryGibibytes: 64)
        let chat = Self.chatModel(gibibytes: 30)
        _ = await allEvents(service.generate(Fixture.request(), using: chat))
        _ = try await service.generateVideo(request, using: Self.videoModel()) { _ in }

        _ = try await service.generateImage(imageRequest, using: Self.imageModel()) { _ in }
        #expect(await videos.unloadCount == 1, "the video model was freed for the image model")
        #expect(await engine.unloadCount == 0, "and that was enough: the chat model stays")
        #expect(await service.loadedModels().last == chat.ref)
        #expect(await service.loadedImageModel() != nil)
    }

    /// Loading another chat model: the video model gives way first, then the image model,
    /// then the chat models in memory, the one used longest ago first.
    @Test func theMediaModelsGiveWayToAChatModelTheVideoModelFirst() async throws {
        // A Mac with 64 GB keeps 57.6 GB of weights: a chat model of 20, the image model's
        // 16 and the video model's 20 fit together.
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b"), .reply("c"), .reply("d")])
        let service = makeService(engine, memoryGibibytes: 64)
        let first = Self.chatModel(gibibytes: 20)
        _ = await allEvents(service.generate(Fixture.request(), using: first))
        _ = try await service.generateImage(imageRequest, using: Self.imageModel()) { _ in }
        _ = try await service.generateVideo(request, using: Self.videoModel()) { _ in }
        #expect(await engine.unloadCount == 0)

        // 5 more needs the video model's room.
        var small = Self.chatModel(gibibytes: 5)
        small.ref.repoID = "org/small"
        _ = await allEvents(service.generate(Fixture.request(), using: small))
        #expect(await videos.unloadCount == 1)
        #expect(await images.unloadCount == 0)
        #expect(await service.loadedImageModel() != nil)

        // 20 more needs the image model's too. The chat models stay.
        var second = Self.chatModel(gibibytes: 20)
        second.ref.repoID = "org/second"
        _ = await allEvents(service.generate(Fixture.request(), using: second))
        #expect(await images.unloadCount == 1)
        #expect(await service.loadedImageModel() == nil)
        #expect(await engine.unloadCount == 0)
        #expect(await service.loadedModels() == [first.ref, small.ref, second.ref])

        // 30 more needs a chat model's room: the first, which was used longest ago.
        var third = Self.chatModel(gibibytes: 30)
        third.ref.repoID = "org/third"
        _ = await allEvents(service.generate(Fixture.request(), using: third))
        #expect(await engine.unloadedModels == [first.ref])
        #expect(await service.loadedModels() == [small.ref, second.ref, third.ref])
    }

    @Test func theVideoModelIsUnloadedAfterTheIdleIntervalAndByUnload() async throws {
        let service = makeService(idle: .seconds(900))
        let model = Self.videoModel()
        _ = try await service.generateVideo(request, using: model) { _ in }
        await clock.waitForSleeper()
        clock.advance(by: .seconds(900))
        await eventually { await videos.unloadCount == 1 }
        #expect(await service.loadedVideoModel() == nil)

        _ = try await service.generateVideo(request, using: model) { _ in }
        await service.unloadModel()
        #expect(await videos.unloadCount == 2)
        #expect(await videos.isLoaded == false)
    }

    // MARK: - The scripted engine

    @Test func theScriptedEngineMakesNothingBeforeItIsLoaded() async {
        await #expect(throws: InferenceError.generationFailed(detail: "no video model is loaded")) {
            try await videos.generate(request) { _ in }
        }
        #expect(await videos.peakMemoryBytes() == nil)
        await videos.setPeakMemory(12)
        #expect(await videos.peakMemoryBytes() == 12)
        await videos.resetPeakMemory()
        #expect(await videos.peakMemoryBytes() == nil)
    }

    @Test func theScriptedEngineMakesItsColourAtTheSizeAndLengthAskedFor() async throws {
        let blue = ScriptedVideoEngine(colour: (0, 0, 255))
        try await blue.load(URL(fileURLWithPath: "/models/x"), textEncoder: Self.encoder) { _ in }
        let tiny = VideoGenerationRequest(prompt: "p", width: 2, height: 1, frameCount: 3, steps: 0, seed: 1)
        let video = try await blue.generate(tiny) { _ in }
        let six: [[UInt8]] = Array(repeating: [0, 0, 255], count: 6)
        #expect([UInt8](video.rgb) == six.flatMap { $0 })
        #expect(video.frameCount == 3)
        #expect(ScriptedVideoEngine.filled([1, 2, 3], pixels: 0).isEmpty)
        let five: [[UInt8]] = Array(repeating: [1, 2, 3], count: 5)
        #expect([UInt8](ScriptedVideoEngine.filled([1, 2, 3], pixels: 5)) == five.flatMap { $0 })
        await blue.unload()
        #expect(await blue.unloadCount == 1)
    }
}

/// An `InferenceServing` that says nothing of videos.
private struct NoVideos: InferenceServing {
    let engineVersion = "none"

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
