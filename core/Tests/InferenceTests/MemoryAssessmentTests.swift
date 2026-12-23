import AppCore
import Foundation
import Testing

@testable import Inference

/// The memory check before loading, against the Macs it has to behave well on and the
/// model sizes people actually have. See docs/spec/inference.md, "Memory check before loading".
@Suite struct MemoryAssessmentTests {
    static let gibibyte: Int64 = 1 << 30

    static func bytes(_ gibibytes: Double) -> Int64 {
        Int64(gibibytes * Double(gibibyte))
    }

    /// Sizes on disk, in GiB, of the kinds of model found in a Hugging Face cache.
    enum Size {
        /// `mlx-community/Qwen3-0.6B-4bit`, as measured on the development machine.
        static let tiny = 0.31
        /// `mlx-community/Qwen3-4B-Instruct-2507-4bit`, as measured.
        static let small4Bit = 2.1
        /// A 7B model at 4 bits.
        static let sevenB4Bit = 4.3
        /// An 8B model at 6 bits.
        static let eightB6Bit = 5.8
        /// `mlx-community/DeepSeek-Prover-V2-7B-8bit`, as measured.
        static let sevenB8Bit = 6.8
        /// A 14B model at 4 bits.
        static let fourteenB4Bit = 8.3
        /// A 20B model at 4 bits.
        static let twentyB4Bit = 12.1
        /// A 14B model at 8 bits.
        static let fourteenB8Bit = 14.6
        /// A 32B model at 4 bits.
        static let thirtyTwoB4Bit = 18.5
        /// A 70B model at 8 bits.
        static let seventyB8Bit = 75.0
        /// A 120B model at 6 bits.
        static let oneTwentyB6Bit = 100.0
        /// A 120B model at 8 bits.
        static let oneTwentyB8Bit = 120.0
    }

    @Test(arguments: [
        // An 8 GB Mac: a warning above 5.6 GB, a refusal above 6 GB.
        (8.0, Size.tiny, MemoryFit.fits),
        (8.0, Size.small4Bit, .fits),
        (8.0, Size.sevenB4Bit, .fits),
        (8.0, Size.eightB6Bit, .tight),
        (8.0, Size.sevenB8Bit, .tooLarge),
        (8.0, Size.thirtyTwoB4Bit, .tooLarge),
        // A 16 GB Mac: a warning above 11.2 GB, a refusal above 14 GB.
        (16.0, Size.sevenB8Bit, .fits),
        (16.0, Size.fourteenB4Bit, .fits),
        (16.0, Size.twentyB4Bit, .tight),
        (16.0, Size.fourteenB8Bit, .tooLarge),
        (16.0, Size.thirtyTwoB4Bit, .tooLarge),
        // A 128 GB Mac: a warning above 89.6 GB, a refusal above 115.2 GB.
        (128.0, Size.sevenB8Bit, .fits),
        (128.0, Size.thirtyTwoB4Bit, .fits),
        (128.0, Size.seventyB8Bit, .fits),
        (128.0, Size.oneTwentyB6Bit, .tight),
        (128.0, Size.oneTwentyB8Bit, .tooLarge),
    ])
    func realisticModelsOnRealMacs(memory: Double, model: Double, expected: MemoryFit) {
        let assessment = MemoryAssessment(modelBytes: Self.bytes(model), physicalMemoryBytes: Self.bytes(memory))

        #expect(assessment.fit == expected)
        #expect(assessment.modelBytes == Self.bytes(model))
        #expect(assessment.physicalMemoryBytes == Self.bytes(memory))
    }

    @Test func theWarningStartsJustAboveSeventyPercent() {
        let memory = 100 * Self.gibibyte
        #expect(MemoryAssessment(modelBytes: 70 * Self.gibibyte, physicalMemoryBytes: memory).fit == .fits)
        #expect(MemoryAssessment(modelBytes: 70 * Self.gibibyte + 1, physicalMemoryBytes: memory).fit == .tight)
    }

    /// What must stay free of weights: a tenth of memory, and never less than 2 GB.
    @Test func theRefusalLeavesAReserveForEverythingElse() {
        #expect(MemoryAssessment.reserve(ofPhysicalMemory: 8 * Self.gibibyte) == 2 * Self.gibibyte)
        #expect(MemoryAssessment.reserve(ofPhysicalMemory: 16 * Self.gibibyte) == 2 * Self.gibibyte)
        #expect(MemoryAssessment.reserve(ofPhysicalMemory: 64 * Self.gibibyte) == Self.bytes(6.4))
        #expect(MemoryAssessment.reserve(ofPhysicalMemory: 128 * Self.gibibyte) == Self.bytes(12.8))

        // Exactly at the line still loads, with a warning. One byte more is refused.
        let memory = 16 * Self.gibibyte
        #expect(MemoryAssessment(modelBytes: 14 * Self.gibibyte, physicalMemoryBytes: memory).fit == .tight)
        #expect(MemoryAssessment(modelBytes: 14 * Self.gibibyte + 1, physicalMemoryBytes: memory).fit == .tooLarge)
    }

    /// On a very small Mac the reserve leaves little, and the refusal comes before the
    /// warning would: there is no size that is merely tight.
    @Test func aFourGigabyteMacRefusesBeforeItWarns() {
        let memory = 4 * Self.gibibyte
        #expect(MemoryAssessment(modelBytes: 2 * Self.gibibyte, physicalMemoryBytes: memory).fit == .fits)
        #expect(MemoryAssessment(modelBytes: 2 * Self.gibibyte + 1, physicalMemoryBytes: memory).fit == .tooLarge)
    }

    /// A size the catalog could not measure is not held against the model.
    @Test func anUnknownSizeFits() {
        #expect(MemoryAssessment(modelBytes: 0, physicalMemoryBytes: 8 * Self.gibibyte).fit == .fits)
        #expect(MemoryAssessment(modelBytes: -1, physicalMemoryBytes: 8 * Self.gibibyte).fit == .fits)
        #expect(MemoryAssessment(modelBytes: 0, physicalMemoryBytes: 0).fit == .fits)
    }

    /// A model that keeps part of itself on disk is judged by the part that is loaded.
    @Test func aModelThatStaysPartlyOnDiskIsJudgedByWhatIsLoaded() {
        var model = Fixture.model()
        model.sizeOnDisk = 120 * Self.gibibyte
        #expect(MemoryAssessment(model: model, physicalMemoryBytes: 128 * Self.gibibyte).fit == .tooLarge)

        model.memoryBytes = 81 * Self.gibibyte
        let assessment = MemoryAssessment(model: model, physicalMemoryBytes: 128 * Self.gibibyte)
        #expect(assessment.modelBytes == 81 * Self.gibibyte)
        #expect(assessment.fit == .fits)
    }

    @Test func aModelIsJudgedByItsSizeOnDisk() {
        var model = Fixture.model()
        model.sizeOnDisk = Self.bytes(Size.sevenB8Bit)

        let assessment = MemoryAssessment(model: model, physicalMemoryBytes: 8 * Self.gibibyte)

        #expect(assessment == MemoryAssessment(modelBytes: model.sizeOnDisk, physicalMemoryBytes: 8 * Self.gibibyte))
        #expect(assessment.fit == .tooLarge)
    }

    @Test func theSystemReportsThisMacsMemory() {
        let reported = MemoryAssessment.systemPhysicalMemory()
        #expect(reported == Int64(clamping: ProcessInfo.processInfo.physicalMemory))
        #expect(reported > 0)
    }

    @Test func thereAreThreeVerdicts() {
        #expect(MemoryFit.allCases == [.fits, .tight, .tooLarge])
    }
}

/// The rule as `InferenceService` enforces it: a model that is too large is not loaded
/// unless the request says to.
@Suite struct InferenceServiceMemoryTests {
    static let gibibyte = MemoryAssessmentTests.gibibyte

    func model(_ repo: String = "org/model", gibibytes: Double) -> ModelDescriptor {
        var model = Fixture.model(repo)
        model.sizeOnDisk = MemoryAssessmentTests.bytes(gibibytes)
        return model
    }

    func makeService(_ engine: ScriptedEngine, memoryGibibytes: Int64) -> InferenceService {
        InferenceService(
            engine: engine,
            idleUnloadInterval: nil,
            clock: TestClock(),
            physicalMemory: { memoryGibibytes * Self.gibibyte }
        )
    }

    func request(allowsOversizedModel: Bool = false) -> GenerationRequest {
        var request = Fixture.request()
        request.allowsOversizedModel = allowsOversizedModel
        return request
    }

    @Test(arguments: [Int64(8), 16, 128])
    func theServiceAssessesAgainstThePhysicalMemoryItWasGiven(memory: Int64) {
        let service = makeService(ScriptedEngine(), memoryGibibytes: memory)
        let model = model(gibibytes: 6.8)

        let assessment = service.memoryAssessment(for: model)

        #expect(assessment == MemoryAssessment(model: model, physicalMemoryBytes: memory * Self.gibibyte))
        #expect(assessment.fit == (memory == 8 ? .tooLarge : .fits))
    }

    @Test func aModelThatIsTooLargeIsRefusedBeforeAnythingIsLoaded() async {
        let engine = ScriptedEngine(responses: [.reply("never")])
        let service = makeService(engine, memoryGibibytes: 8)
        let model = model(gibibytes: 6.8)

        let events = await allEvents(service.generate(request(), using: model))

        let error = InferenceError.insufficientMemory(
            requiredBytes: model.sizeOnDisk,
            availableBytes: 8 * Self.gibibyte
        )
        #expect(events == [.failed(error, nil)])
        #expect(await engine.loadRequests.isEmpty)
        #expect(await engine.requests.isEmpty)
        #expect(await service.loadedModels().isEmpty)
    }

    @Test func theRequestCanOverrideTheRefusal() async {
        let engine = ScriptedEngine(responses: [.reply("fine"), .reply("still fine")])
        let service = makeService(engine, memoryGibibytes: 8)
        let model = model(gibibytes: 6.8)

        let events = await allEvents(service.generate(request(allowsOversizedModel: true), using: model))

        #expect(events.contains(.loading(1)))
        #expect(events.contains(.text("fine")))
        #expect(await engine.loadRequests == [model])
        #expect(await service.loadedModels().last == model.ref)

        // The check is made before loading. Once the model is in memory there is nothing
        // left to refuse, so a later request does not need to repeat the override.
        let later = await allEvents(service.generate(request(), using: model))
        #expect(later.contains(.text("still fine")))
        #expect(await engine.loadRequests == [model])
    }

    /// Warning about a tight fit is the caller's job. The service loads it.
    @Test func aTightModelIsLoadedWithoutAnOverride() async {
        let engine = ScriptedEngine(responses: [.reply("ok")])
        let service = makeService(engine, memoryGibibytes: 16)
        let model = model(gibibytes: 12.1)
        #expect(service.memoryAssessment(for: model).fit == .tight)

        let events = await allEvents(service.generate(request(), using: model))

        #expect(events.contains(.text("ok")))
        #expect(await engine.loadRequests == [model])
    }

    @Test func aRefusedModelLeavesTheLoadedOneInPlace() async {
        let engine = ScriptedEngine(responses: [.reply("small"), .reply("small again")])
        let service = makeService(engine, memoryGibibytes: 16)
        let small = model("org/small", gibibytes: 4.3)
        let large = model("org/large", gibibytes: 18.5)

        _ = await allEvents(service.generate(request(), using: small))
        let refused = await allEvents(service.generate(request(), using: large))

        #expect(refused.count == 1)
        #expect(refused.first?.isTerminal == true)
        #expect(await service.loadedModels().last == small.ref)
        #expect(await engine.unloadCount == 0)
        #expect(await engine.loadRequests == [small])

        // The loaded model carries on without reloading.
        let events = await allEvents(service.generate(request(), using: small))
        #expect(events.first == .started)
    }

    /// A model that cannot be used at all says so, rather than complaining about memory.
    @Test func otherProblemsAreReportedFirst() async {
        let service = makeService(ScriptedEngine(), memoryGibibytes: 8)
        var model = Fixture.model(hasChatTemplate: false)
        model.sizeOnDisk = 64 * Self.gibibyte

        let events = await allEvents(service.generate(request(), using: model))

        #expect(events == [.failed(.noChatTemplate, nil)])
    }
}
