import AppCore
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Synchronization
import Testing
import Tokenizers

@testable import Inference

/// Tests that load real weights through `InferenceService` and `MLXEngine`.
///
/// They are off by default. Run them with `LOCALAGENT_MODEL_TESTS=1` (`make test-model`).
/// The model is looked up in the Hugging Face cache and each test is skipped if it is not
/// there. `LOCALAGENT_TEST_MODEL` names a different chat model to use.
enum ModelTests {
    static let isEnabled = ProcessInfo.processInfo.environment["LOCALAGENT_MODEL_TESTS"] == "1"

    static let chatModel = descriptor(
        of: ProcessInfo.processInfo.environment["LOCALAGENT_TEST_MODEL"] ?? "mlx-community/DeepSeek-Prover-V2-7B-8bit"
    )
    /// Plain safetensors, never converted for MLX, and no chat template.
    static let unconvertedModel = descriptor(of: "Qwen/Qwen3-1.7B-Base", hasChatTemplate: false)

    static var hubFolder: URL {
        let environment = ProcessInfo.processInfo.environment
        if let cache = environment["HF_HUB_CACHE"] { return URL(fileURLWithPath: cache) }
        if let home = environment["HF_HOME"] { return URL(fileURLWithPath: home).appending(path: "hub") }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/huggingface/hub")
    }

    /// Describes a model in the Hugging Face cache, or nil if it is not there.
    static func descriptor(
        of repo: String,
        hasChatTemplate: Bool = true,
        supportsTools: Bool = false
    ) -> ModelDescriptor? {
        let folder = hubFolder.appending(path: "models--" + repo.replacingOccurrences(of: "/", with: "--"))
        guard let ref = try? String(contentsOf: folder.appending(path: "refs/main"), encoding: .utf8) else {
            return nil
        }
        let revision = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = folder.appending(path: "snapshots/\(revision)")
        guard let data = try? Data(contentsOf: snapshot.appending(path: "config.json")),
            let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        var model = ModelDescriptor(
            ref: ModelRef(sourceFolder: hubFolder.path, repoID: repo, revision: revision),
            directory: snapshot,
            format: .mlx,
            availability: .available,
            sizeOnDisk: sizeOnDisk(of: snapshot),
            hasChatTemplate: hasChatTemplate,
            supportsTools: supportsTools,
            contextLength: config["max_position_embeddings"] as? Int,
            modelType: config["model_type"] as? String
        )
        // As the catalog fills it in: load progress is measured against it.
        model.memoryBytes = MLXSupport.memoryBytes(of: model)
        return model
    }

    /// The bytes of the files in a snapshot folder. The cache keeps them as links to its blobs.
    static func sizeOnDisk(of snapshot: URL) -> Int64 {
        let names = (try? FileManager.default.subpathsOfDirectory(atPath: snapshot.path)) ?? []
        return names.reduce(into: 0) { total, name in
            let file = snapshot.appending(path: name).resolvingSymlinksInPath()
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    /// Points MLX at its compiled Metal shaders.
    ///
    /// `swift test` builds them into `mlx-swift_Cmlx.bundle` inside the test bundle's
    /// resources, but MLX only searches bundles that Foundation knows about, and under
    /// `swift test` the test bundle is not one of them. In the app the shaders are in the
    /// main bundle and are found without help.
    static func locateMetalLibrary() {
        _ = metalLibrarySetup
    }

    /// MLX stores the shader path in process-wide state. Its setter must run only once,
    /// even when several test suites create models concurrently.
    private static let metalLibrarySetup: Void = {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return }
        let metallib = URL(fileURLWithPath: String(cString: name))
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib")
        if FileManager.default.fileExists(atPath: metallib.path) { MLX.GPU.metallib = metallib }
    }()

    static func makeEngine() -> MLXEngine {
        locateMetalLibrary()
        return MLXEngine()
    }

    /// One engine and service for the whole run, so the model is loaded once.
    static let engine = SummaryRecordingEngine(makeEngine())
    static let service = InferenceService(engine: engine, idleUnloadInterval: nil)

    static func note(_ message: String) {
        print("[model-test] \(message)")
    }

    /// The app's own memory footprint as the system accounts for it.
    static var physicalFootprint: Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }
}

/// Passes everything through to another engine and keeps each response's summary, which
/// holds the library's own numbers, so a test can compare them with the service's. Also
/// keeps what the service asked of the engine: each request it sent to be answered, and
/// each prompt it had counted.
final class SummaryRecordingEngine: Engine {
    /// One call to `promptTokenCount(for:)`.
    struct Count: Hashable {
        var messages: Int
        var tokens: Int
    }

    private let base: any Engine
    private let summaries = Mutex<[UUID: EngineSummary]>([:])
    private let sent = Mutex<[UUID: [GenerationRequest]]>([:])
    private let counted = Mutex<[UUID: [Count]]>([:])
    private let reported = Mutex<[Double]>([])

    init(_ base: any Engine) {
        self.base = base
    }

    var engineVersion: String { base.engineVersion }

    func summary(of conversationID: UUID) -> EngineSummary? {
        summaries.withLock { $0[conversationID] }
    }

    /// The requests the engine was given to answer for a conversation, in order.
    func requests(of conversationID: UUID) -> [GenerationRequest] {
        sent.withLock { $0[conversationID] ?? [] }
    }

    /// The prompts the engine was asked to count for a conversation, in order.
    func counts(of conversationID: UUID) -> [Count] {
        counted.withLock { $0[conversationID] ?? [] }
    }

    func promptTokenCount(for request: GenerationRequest, using model: ModelRef) async throws -> Int {
        let tokens = try await base.promptTokenCount(for: request, using: model)
        counted.withLock {
            $0[request.conversationID, default: []].append(Count(messages: request.messages.count, tokens: tokens))
        }
        return tokens
    }

    /// The progress the engine reported during its most recent load, in order.
    var loadProgress: [Double] { reported.withLock { $0 } }

    func load(_ model: ModelDescriptor, progress: @escaping @Sendable (Double) -> Void) async throws {
        reported.withLock { $0 = [] }
        try await base.load(model) { fraction in
            self.reported.withLock { $0.append(fraction) }
            progress(fraction)
        }
    }

    func unload(_ model: ModelRef) async {
        await base.unload(model)
    }

    func generate(_ request: GenerationRequest, using model: ModelRef) -> AsyncThrowingStream<EngineEvent, Error> {
        sent.withLock { $0[request.conversationID, default: []].append(request) }
        let upstream = base.generate(request, using: model)
        let (stream, continuation) = AsyncThrowingStream<EngineEvent, Error>.makeStream()
        let task = Task {
            do {
                for try await event in upstream {
                    if case .completed(let summary) = event {
                        summaries.withLock { $0[request.conversationID] = summary }
                    }
                    continuation.yield(event)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    func discardConversation(_ id: UUID) async {
        await base.discardConversation(id)
    }

    func peakMemoryBytes() async -> Int64? {
        await base.peakMemoryBytes()
    }

    func resetPeakMemory() async {
        await base.resetPeakMemory()
    }
}

@Suite(.enabled(if: ModelTests.isEnabled), .serialized)
struct MLXEngineModelTests {
    static let hasChatModel = ModelTests.chatModel != nil

    struct Reply {
        var events: [GenerationEvent]
        var text: String
        var metrics: GenerationMetrics
    }

    func settings(maxTokens: Int) -> GenerationSettings {
        GenerationSettings(temperature: 0, maxTokens: maxTokens, seed: 1)
    }

    func ask(
        _ messages: [ChatMessage],
        conversation: UUID = UUID(),
        settings: GenerationSettings,
        model: ModelDescriptor
    ) async throws -> Reply {
        let request = GenerationRequest(conversationID: conversation, messages: messages, settings: settings)
        let events = await allEvents(ModelTests.service.generate(request, using: model))
        let text = events.reduce(into: "") { text, event in
            if case .text(let part) = event { text += part }
        }
        let last = try #require(events.last)
        guard case .finished(let metrics) = last else {
            Issue.record("the response did not finish: \(last)")
            throw CancellationError()
        }
        return Reply(events: events, text: text, metrics: metrics)
    }

    @Test(.enabled(if: hasChatModel))
    func loadsAModelAndStreamsAReply() async throws {
        let model = try #require(ModelTests.chatModel)
        let question = ChatMessage(role: .user, content: "What is 2 + 2? Answer in one short sentence.")

        let reply = try await ask([question], settings: settings(maxTokens: 48), model: model)

        #expect(reply.events.contains(.started))
        #expect(!reply.text.isEmpty)
        #expect(reply.metrics.outputTokens > 0)
        #expect(reply.metrics.outputTokens <= 48)
        #expect(reply.metrics.promptTokens > 0)
        #expect(reply.metrics.promptTokensCached == 0)
        #expect((reply.metrics.ttftMs ?? 0) > 0)
        #expect((reply.metrics.generationTPS ?? 0) > 0)
        #expect((reply.metrics.promptTPS ?? 0) > 0)
        #expect((reply.metrics.peakMemoryBytes ?? 0) > 0)
        #expect([.end, .maxTokens].contains(reply.metrics.stopReason))
        #expect(await ModelTests.service.loadedModels().last == model.ref)
        if reply.events.contains(.loading(1)) {
            #expect((reply.metrics.loadMs ?? 0) > 0)
            ModelTests.note("load \(Int(reply.metrics.loadMs ?? 0)) ms")
        }
        ModelTests.note(
            "reply: \(reply.metrics.outputTokens) tokens, "
                + "\(reply.metrics.generationTPS ?? 0) tok/s, ttft \(reply.metrics.ttftMs ?? 0) ms, "
                + "prompt \(reply.metrics.promptTokens) tokens at \(reply.metrics.promptTPS ?? 0) tok/s"
        )
        // Any chat model gets this right; garbage here means the weights or the position
        // encoding were not set up correctly.
        #expect(reply.text.contains("4"))
        ModelTests.note("answer: \(reply.text.debugDescription)")
        ModelTests.note(
            "memory: MLX peak \(reply.metrics.peakMemoryBytes ?? 0) bytes, "
                + "process footprint \(ModelTests.physicalFootprint) bytes"
        )
    }

    /// The library reports nothing while it loads, so the engine reads how much of the
    /// model is in memory (`LoadGauge`). This is what the loading bar shows. The readings
    /// of a real load are noted, and held to what must be true of every load.
    @Test(.enabled(if: hasChatModel))
    func loadProgressRisesThroughTheLoad() async throws {
        let model = try #require(ModelTests.chatModel)
        await ModelTests.service.unloadModel()
        let question = ChatMessage(role: .user, content: "Say hi.")

        let reply = try await ask([question], settings: settings(maxTokens: 4), model: model)

        let reported = ModelTests.engine.loadProgress
        ModelTests.note(
            "load \(Int(reply.metrics.loadMs ?? 0)) ms, \(reported.count) progress reports: "
                + reported.map { "\(Int($0 * 100))" }.joined(separator: " ")
        )
        // What holds for any model and any load, however quick. How many readings there
        // are on the way, and where they fall, depends on the model's size, on whether its
        // files are in the system's cache, and on how its weight files are split, with a
        // reading taken only every tenth of a second: a small or a warm model can load
        // between two readings. The arithmetic of a reading is `LoadGaugeTests`' to check.
        #expect(reported.last == 1)
        #expect(reported == reported.sorted(), "progress never goes back")
        #expect(Set(reported).count == reported.count, "only a step forward is reported")
        #expect(reported.dropLast().allSatisfy { $0 > 0 && $0 <= LoadGauge.ceiling })
    }

    @Test(.enabled(if: hasChatModel))
    func cancellingMidStreamStillReportsWhatWasProduced() async throws {
        let model = try #require(ModelTests.chatModel)
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "Count from 1 to 200, one number per line.")],
            settings: settings(maxTokens: 600)
        )

        var iterator = ModelTests.service.generate(request, using: model).makeAsyncIterator()
        var chunks = 0
        _ = await events(from: &iterator) { event in
            if case .text = event { chunks += 1 }
            return chunks == 12
        }
        let cancelledAt = ContinuousClock.now
        await ModelTests.service.cancelGeneration(conversationID: request.conversationID)
        let rest = await remainingEvents(from: &iterator)
        let stoppedAfter = ContinuousClock.now - cancelledAt

        let metrics = try #require(rest.last?.metrics)
        #expect(rest.last == .finished(metrics))
        #expect(metrics.stopReason == .cancelled)
        #expect(metrics.outputTokens > 0)
        #expect(metrics.outputTokens < 600)
        #expect((metrics.generationTPS ?? 0) > 0)
        ModelTests.note("cancel: stopped after \(stoppedAfter), \(metrics.outputTokens) tokens counted")

        // The conversation is still usable after a cancel.
        let followUp = try await ask(
            request.messages + [
                ChatMessage(role: .assistant, content: "1\n2\n3", status: .cancelled),
                ChatMessage(role: .user, content: "Thanks. Now just say OK."),
            ],
            conversation: request.conversationID,
            settings: settings(maxTokens: 16),
            model: model
        )
        #expect(followUp.metrics.outputTokens > 0)
    }

    @Test(.enabled(if: hasChatModel))
    func aFollowUpTurnOnlyProcessesTheNewTokens() async throws {
        let model = try #require(ModelTests.chatModel)
        let conversation = UUID()
        let system = ChatMessage(
            role: .system,
            content: String(repeating: "You are a careful assistant who answers briefly and precisely. ", count: 20)
        )
        let first = ChatMessage(role: .user, content: "Name one prime number greater than 10.")

        let opening = try await ask(
            [system, first],
            conversation: conversation,
            settings: settings(maxTokens: 32),
            model: model
        )
        #expect(opening.metrics.promptTokensCached == 0)

        // The app hands the reply back as the text it was shown.
        let history = [system, first, ChatMessage(role: .assistant, content: opening.text)]
        let second = ChatMessage(role: .user, content: "Name another one.")
        let followUp = try await ask(
            history + [second],
            conversation: conversation,
            settings: settings(maxTokens: 32),
            model: model
        )

        let processed = followUp.metrics.promptTokens - followUp.metrics.promptTokensCached
        #expect(followUp.metrics.promptTokensCached >= opening.metrics.promptTokens)
        #expect(followUp.metrics.promptTokens > opening.metrics.promptTokens)
        #expect(processed < opening.metrics.promptTokens / 2)
        ModelTests.note(
            "prompt cache: turn 1 processed \(opening.metrics.promptTokens) prompt tokens "
                + "in \(opening.metrics.promptMs ?? 0) ms; turn 2 had \(followUp.metrics.promptTokens), "
                + "\(followUp.metrics.promptTokensCached) from cache, \(processed) processed "
                + "in \(followUp.metrics.promptMs ?? 0) ms"
        )

        // Edit and resend: the history no longer extends the cache, so it is rebuilt.
        let edited = ChatMessage(role: .user, content: "Name a different one, please.")
        let rebuilt = try await ask(
            history + [edited],
            conversation: conversation,
            settings: settings(maxTokens: 32),
            model: model
        )
        #expect(rebuilt.metrics.promptTokensCached == 0)
        #expect(rebuilt.metrics.outputTokens > 0)
    }

    @Test(.enabled(if: hasChatModel))
    func measuredSpeedAgreesWithTheLibrarysOwn() async throws {
        let model = try #require(ModelTests.chatModel)
        let conversation = UUID()
        let question = ChatMessage(role: .user, content: "Explain what a prime number is, in about 150 words.")

        let reply = try await ask(
            [question],
            conversation: conversation,
            settings: settings(maxTokens: 160),
            model: model
        )

        let summary = try #require(ModelTests.engine.summary(of: conversation))
        let measured = try #require(reply.metrics.generationTPS)
        let reported = Double(summary.outputTokens) / summary.generationSeconds
        // Token counts are exact; the service's count is built from the engine's chunks.
        #expect(reply.metrics.outputTokens == summary.outputTokens)
        #expect(reply.metrics.outputTokens >= 64)
        #expect(abs(measured - reported) / reported < 0.1)
        ModelTests.note(
            "speed: measured \(measured) tok/s, library reports \(reported) tok/s over \(summary.outputTokens) tokens"
        )
    }

    @Test(.enabled(if: hasChatModel))
    func aLoweredContextWindowStillGenerates() async throws {
        let model = try #require(ModelTests.chatModel)
        var settings = settings(maxTokens: 24)
        settings.contextWindow = 512

        let reply = try await ask([ChatMessage(role: .user, content: "Say hello.")], settings: settings, model: model)

        #expect(reply.metrics.outputTokens > 0)
        #expect(reply.metrics.contextWindow == 512)
    }

    /// The app's tokenizer loader avoids the Hub client that the library's usual loader
    /// creates. It must still tokenize exactly as the library's does.
    @Test(.enabled(if: hasChatModel))
    func theLocalTokenizerMatchesTheLibrarys() async throws {
        let directory = try #require(ModelTests.chatModel?.directory)
        ModelTests.locateMetalLibrary()
        let local = try await LocalTokenizerLoader().load(from: directory)
        let reference = try await AutoTokenizer.from(modelFolder: directory)

        let samples = [
            "Hello, world!", "  leading and trailing  ", "naïve café — 你好 🏳️‍🌈", "<think>\nlet x = 1\n</think>\n\ndone",
            "theorem foo (a b : ℕ) : a + b = b + a := by\n  omega",
        ]
        for sample in samples {
            let ids = local.encode(text: sample, addSpecialTokens: true)
            #expect(ids == reference.encode(text: sample, addSpecialTokens: true))
            #expect(
                local.decode(tokenIds: ids, skipSpecialTokens: false)
                    == reference.decode(tokens: ids, skipSpecialTokens: false)
            )
        }
        let messages: [[String: any Sendable]] = [
            ["role": "system", "content": "Be brief."],
            ["role": "user", "content": "Hi"],
            ["role": "assistant", "content": "Hello."],
            ["role": "user", "content": "Bye"],
        ]
        let rendered = try local.applyChatTemplate(messages: messages, tools: nil, additionalContext: nil)
        #expect(rendered == (try reference.applyChatTemplate(messages: messages, tools: nil, additionalContext: nil)))
        #expect(!rendered.isEmpty)
    }

    /// Open question 6: what happens with plain safetensors that were never converted for
    /// MLX. This records the outcome; it asserts only that nothing crashes.
    ///
    /// The model on the development machine is a base model, so it is asked to continue a
    /// sentence rather than to chat: a sensible continuation shows the weights loaded
    /// correctly, which a chat prompt to a base model would not.
    @Test(.enabled(if: ModelTests.unconvertedModel != nil))
    func reportsWhatHappensWithAnUnconvertedModel() async throws {
        let model = try #require(ModelTests.unconvertedModel)
        let directory = try #require(model.directory)
        ModelTests.locateMetalLibrary()
        let began = ContinuousClock.now
        do {
            let container = try await LLMModelFactory.shared.loadContainer(
                from: directory,
                using: LocalTokenizerLoader()
            )
            ModelTests.note("unconverted \(model.ref.repoID): loaded in \(ContinuousClock.now - began)")
            let completion = try await container.perform { context in
                let prompt = context.tokenizer.encode(text: "The capital of France is", addSpecialTokens: true)
                let parameters = GenerateParameters(maxTokens: 12, temperature: 0)
                var text = ""
                let stream = try MLXLMCommon.generate(
                    input: LMInput(tokens: MLXArray(prompt)),
                    parameters: parameters,
                    context: context
                )
                for await item in stream {
                    text += item.chunk ?? ""
                }
                return text
            }
            ModelTests.note("unconverted \(model.ref.repoID): continues with \(completion.debugDescription)")
        } catch {
            ModelTests.note("unconverted \(model.ref.repoID): failed with \(error)")
        }
    }
}
