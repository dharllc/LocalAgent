import AppCore
import Foundation
import Synchronization
import Testing

@testable import Inference

/// Images through the inference service: docs/spec/image-generation.md, "The service" and
/// "Memory". The image engine is the scripted one, which has no weights.
@Suite struct ImageGenerationServiceTests {
    static let gibibyte: Int64 = 1 << 30

    let clock = TestClock()
    let images = ScriptedImageEngine()
    let request = ImageGenerationRequest(prompt: "a red kite over a beach", shape: .landscape, seed: 7)

    /// A whole image model of `gibibytes` on disk.
    static func imageModel(_ repo: String = "black-forest-labs/FLUX.2-klein-4B", gibibytes: Int64 = 16)
        -> ModelDescriptor
    {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: repo, revision: "abc"),
            directory: URL(fileURLWithPath: "/models/\(repo)"),
            format: .imageGeneration,
            availability: .unavailable(reason: "An image model."),
            sizeOnDisk: gibibytes * gibibyte
        )
    }

    /// A chat model of `gibibytes` on disk.
    static func chatModel(gibibytes: Int64) -> ModelDescriptor {
        var model = Fixture.model()
        model.sizeOnDisk = gibibytes * gibibyte
        return model
    }

    func makeService(
        _ engine: ScriptedEngine = ScriptedEngine(),
        memoryGibibytes: Int64 = 128,
        idle: Duration? = nil
    ) -> InferenceService {
        InferenceService(
            engine: engine,
            imageEngine: images,
            idleUnloadInterval: idle,
            clock: clock,
            physicalMemory: { memoryGibibytes * Self.gibibyte }
        )
    }

    /// Collects what an image reports as it is made.
    final class ProgressLog: Sendable {
        private let seen = Mutex<[ImageGenerationProgress]>([])
        var all: [ImageGenerationProgress] { seen.withLock { $0 } }
        func add(_ progress: ImageGenerationProgress) { seen.withLock { $0.append(progress) } }
    }

    // MARK: - An image, start to finish

    @Test func makesAnImageLoadingTheImageModelFirst() async throws {
        let service = makeService()
        let model = Self.imageModel()
        let log = ProgressLog()

        let pixels = try await service.generateImage(request, using: model, progress: log.add)
        #expect(pixels.width == 1344)
        #expect(pixels.height == 768)
        #expect(pixels.rgb.count == 1344 * 768 * 3)
        #expect(Array(pixels.rgb.prefix(3)) == [200, 80, 40])
        #expect(
            log.all == [
                .loading(0), .loading(0.5), .loading(1), .encodingPrompt,
                .denoising(step: 1, of: 4), .denoising(step: 2, of: 4), .denoising(step: 3, of: 4),
                .denoising(step: 4, of: 4), .decoding,
            ]
        )
        #expect(await images.loads == [URL(fileURLWithPath: "/models/black-forest-labs/FLUX.2-klein-4B")])
        #expect(await images.requests == [request])
        #expect(await service.loadedImageModel() == model.ref)
        // The image model is not the chat model.
        #expect(await service.loadedModels().isEmpty)

        // A second image finds the model in memory.
        let again = ProgressLog()
        _ = try await service.generateImage(request, using: model, progress: again.add)
        #expect(again.all.first == .encodingPrompt)
        #expect(await images.loads.count == 1)
    }

    @Test func anotherImageModelReplacesTheOneInMemory() async throws {
        let service = makeService()
        _ = try await service.generateImage(request, using: Self.imageModel()) { _ in }
        let other = Self.imageModel("org/other-image-model")
        _ = try await service.generateImage(request, using: other) { _ in }
        #expect(await images.unloadCount == 1)
        #expect(await images.loads.count == 2)
        #expect(await service.loadedImageModel() == other.ref)
    }

    // MARK: - Refusals

    @Test func aServiceWithoutAnImageEngineMakesNoImage() async {
        let service = InferenceService(engine: ScriptedEngine())
        await #expect(throws: InferenceError.modelUnavailable(reason: "This copy of the app cannot make images.")) {
            try await service.generateImage(request, using: Self.imageModel()) { _ in }
        }
    }

    /// A service that does not say how it makes images makes none.
    @Test func theDefaultIsToMakeNoImage() async {
        let service = NoImages()
        await #expect(throws: InferenceError.modelUnavailable(reason: NoImages.noImageEngineReason)) {
            try await service.generateImage(request, using: Self.imageModel()) { _ in }
        }
    }

    @Test func aModelThatIsNotAWholeImageModelIsRefused() async {
        let service = makeService()
        var withoutFiles = Self.imageModel()
        withoutFiles.directory = nil
        for model in [Fixture.model(), withoutFiles] {
            await #expect(throws: InferenceError.modelUnavailable(reason: InferenceService.notAnImageModelReason)) {
                try await service.generateImage(request, using: model) { _ in }
            }
        }
        #expect(await images.loads.isEmpty)
    }

    @Test func anImageModelTooLargeForThisMacIsRefused() async {
        let service = makeService(memoryGibibytes: 16)
        await #expect(
            throws: InferenceError.insufficientMemory(
                requiredBytes: 16 * Self.gibibyte,
                availableBytes: 16 * Self.gibibyte
            )
        ) {
            try await service.generateImage(request, using: Self.imageModel()) { _ in }
        }
        #expect(await images.loads.isEmpty)
    }

    // MARK: - Failures

    @Test func aLoadFailureIsReportedAndTheNextImageLoadsAgain() async throws {
        let service = makeService()
        let model = Self.imageModel()
        await images.setLoadFailure(InferenceError.modelFilesMissing(detail: "vae/config.json"))
        await #expect(throws: InferenceError.modelFilesMissing(detail: "vae/config.json")) {
            try await service.generateImage(request, using: model) { _ in }
        }
        #expect(await service.loadedImageModel() == nil)

        // An error of another kind is reported as a failed load.
        await images.setLoadFailure(Boom())
        do {
            _ = try await service.generateImage(request, using: model) { _ in }
            Issue.record("the load should have failed")
        } catch {
            guard case .loadFailed = error as? InferenceError else {
                Issue.record("unexpected error \(error)")
                return
            }
        }

        await images.setLoadFailure(nil)
        _ = try await service.generateImage(request, using: model) { _ in }
        #expect(await images.loads.count == 3)
    }

    @Test func aFailureWhileMakingTheImageIsReportedWithoutWhatTheErrorSaid() async throws {
        let service = makeService()
        let model = Self.imageModel()
        await images.setGenerateFailure(Boom())
        await #expect(throws: InferenceError.generationFailed(detail: "InferenceTests.Boom")) {
            try await service.generateImage(request, using: model) { _ in }
        }
        // The engine's own explanation is kept.
        await images.setGenerateFailure(InferenceError.generationFailed(detail: "the size is not a multiple of 16"))
        await #expect(throws: InferenceError.generationFailed(detail: "the size is not a multiple of 16")) {
            try await service.generateImage(request, using: model) { _ in }
        }
        // The model stays loaded, and the next image is made.
        await images.setGenerateFailure(nil)
        _ = try await service.generateImage(request, using: model) { _ in }
        #expect(await images.loads.count == 1)
    }

    // MARK: - One thing at a time

    @Test func anImageWaitsBehindAResponseAndAResponseBehindAnImage() async throws {
        let engine = ScriptedEngine(responses: [.reply("one"), .reply("two")])
        let responseGate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0, step.chunk == 0 { await responseGate.wait() }
        }
        let imageGate = ScriptedEngine.Gate()
        await images.setStepHook { step in
            if step == 2 { await imageGate.wait() }
        }
        let service = makeService(engine)
        let chat = Self.chatModel(gibibytes: 4)
        let model = Self.imageModel()

        var first = service.generate(Fixture.request(), using: chat).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .started })
        let image = Task { try await service.generateImage(request, using: model) { _ in } }
        await settle()
        #expect(await images.requests.isEmpty, "the image waits for the response to end")
        responseGate.open()
        _ = await remainingEvents(from: &first)

        // The image is being made now; a response asked for meanwhile waits behind it.
        await eventually { await images.requests.count == 1 }
        var second = service.generate(Fixture.request(), using: chat).makeAsyncIterator()
        let told = await second.next()
        #expect(told == .queued)
        imageGate.open()
        let pixels = try await image.value
        #expect(pixels.width == 1344)
        let rest = await remainingEvents(from: &second)
        #expect(rest.contains(.text("two")))
        // The two fit together, so neither was freed for the other.
        #expect(await engine.unloadCount == 0)
        #expect(await images.unloadCount == 0)
    }

    @Test func cancellingAWaitingImageEndsItWithoutStartingIt() async {
        let engine = ScriptedEngine(responses: [.reply("one")])
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { _ in await gate.wait() }
        let service = makeService(engine)

        var response = service.generate(Fixture.request(), using: Fixture.model()).makeAsyncIterator()
        _ = await events(from: &response, through: { $0 == .started })
        let image = Task { try await service.generateImage(request, using: Self.imageModel()) { _ in } }
        await settle()
        image.cancel()
        await #expect(throws: CancellationError.self) { try await image.value }
        gate.open()
        _ = await remainingEvents(from: &response)
        #expect(await images.requests.isEmpty)
        #expect(await images.loads.isEmpty)
    }

    @Test func cancellingAnImageBeingMadeStopsItAtItsNextStep() async {
        let gate = ScriptedEngine.Gate()
        await images.setStepHook { step in
            if step == 2 { await gate.wait() }
        }
        let service = makeService()
        let log = ProgressLog()
        let image = Task { try await service.generateImage(request, using: Self.imageModel(), progress: log.add) }
        await eventually { log.all.contains(.denoising(step: 1, of: 4)) }
        image.cancel()
        await settle()
        gate.open()
        await #expect(throws: CancellationError.self) { try await image.value }
        #expect(!log.all.contains(.denoising(step: 2, of: 4)))
        // The model stays in memory for the next image.
        #expect(await service.loadedImageModel() != nil)
    }

    @Test func anImageAskedForByACancelledTaskIsNotMade() async {
        let service = makeService()
        let image = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.generateImage(request, using: Self.imageModel()) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await image.value }
        #expect(await images.requests.isEmpty)
    }

    // MARK: - Memory

    @Test func theChatModelStaysInMemoryBesideTheImageModelWhenBothFit() async throws {
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b")])
        let service = makeService(engine, memoryGibibytes: 128)
        let chat = Self.chatModel(gibibytes: 88)

        _ = await allEvents(service.generate(Fixture.request(), using: chat))
        _ = try await service.generateImage(request, using: Self.imageModel()) { _ in }
        let after = await allEvents(service.generate(Fixture.request(), using: chat))
        #expect(after.first == .started)
        #expect(await engine.unloadCount == 0)
        #expect(await engine.loadRequests.count == 1)
        #expect(await images.unloadCount == 0)
    }

    @Test func eachModelGivesWayToTheOtherWhenTheTwoDoNotFit() async throws {
        let engine = ScriptedEngine(responses: [.reply("a"), .reply("b")])
        // 20 and 16 GB each fit a Mac with 32, and together they do not.
        let service = makeService(engine, memoryGibibytes: 32)
        let chat = Self.chatModel(gibibytes: 20)
        let model = Self.imageModel()

        _ = await allEvents(service.generate(Fixture.request(), using: chat))
        _ = try await service.generateImage(request, using: model) { _ in }
        #expect(await engine.unloadCount == 1, "the chat model was freed for the image model")
        #expect(await service.loadedModels().isEmpty)
        #expect(await service.loadedImageModel() == model.ref)

        let after = await allEvents(service.generate(Fixture.request(), using: chat))
        #expect(after.first == .loading(0))
        #expect(await images.unloadCount == 1, "the image model was freed for the chat model")
        #expect(await service.loadedImageModel() == nil)
        #expect(await service.loadedModels().last == chat.ref)
    }

    @Test func theImageModelIsUnloadedAfterTheIdleIntervalAndByUnload() async throws {
        let service = makeService(idle: .seconds(900))
        let model = Self.imageModel()
        _ = try await service.generateImage(request, using: model) { _ in }
        await clock.waitForSleeper()
        clock.advance(by: .seconds(900))
        await eventually { await images.unloadCount == 1 }
        #expect(await service.loadedImageModel() == nil)

        _ = try await service.generateImage(request, using: model) { _ in }
        await service.unloadModel()
        #expect(await images.unloadCount == 2)
        #expect(await images.isLoaded == false)
    }

    // MARK: - The scripted engine

    @Test func theScriptedEngineMakesNothingBeforeItIsLoaded() async {
        await #expect(throws: InferenceError.generationFailed(detail: "no image model is loaded")) {
            try await images.generate(request) { _ in }
        }
        #expect(await images.peakMemoryBytes() == nil)
        await images.setPeakMemory(12)
        #expect(await images.peakMemoryBytes() == 12)
        await images.resetPeakMemory()
        #expect(await images.peakMemoryBytes() == nil)
    }

    @Test func theScriptedEngineMakesItsColourAtTheSizeAskedFor() async throws {
        let blue = ScriptedImageEngine(colour: (0, 0, 255))
        try await blue.load(URL(fileURLWithPath: "/models/x")) { _ in }
        let tiny = ImageGenerationRequest(prompt: "p", width: 2, height: 1, steps: 0, seed: 1)
        let pixels = try await blue.generate(tiny) { _ in }
        #expect(Array(pixels.rgb) == [0, 0, 255, 0, 0, 255])
        await blue.unload()
        #expect(await blue.unloadCount == 1)
    }
}

/// An `InferenceServing` that says nothing of images.
private struct NoImages: InferenceServing {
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
