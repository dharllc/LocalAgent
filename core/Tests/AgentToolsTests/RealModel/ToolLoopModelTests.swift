import AppCore
import Foundation
import Inference
import MLX
import Testing

@testable import AgentTools
@testable import ModelCatalog

/// The M3 "done when" in miniature, with nothing faked: a real model from the Hugging Face
/// cache, the MLX engine, the inference service, the tool loop and a tool session working
/// on real files in a temporary folder.
///
/// Off by default. Run with `LOCALAGENT_MODEL_TESTS=1` (`make test-model`). Each test is
/// skipped if its model is not on disk. `LOCALAGENT_TEST_TOOL_MODEL` names a different
/// tool-capable model to use. Every response has a token limit.
///
/// The models are taken from the real catalog, so these tests also show that the catalog
/// tells a model that can use tools from one that cannot.
enum LoopModelTests {
    static let isEnabled = ProcessInfo.processInfo.environment["LOCALAGENT_MODEL_TESTS"] == "1"

    static let catalog: [ModelDescriptor] = isEnabled ? ModelScanner().scan(folders: ModelFolders.defaults()) : []

    static func model(_ repoID: String) -> ModelDescriptor? {
        catalog.first { $0.ref.repoID == repoID && $0.availability.isAvailable }
    }

    static let toolModel = model(
        ProcessInfo.processInfo.environment["LOCALAGENT_TEST_TOOL_MODEL"] ?? "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    )
    static let modelWithoutTools = model("mlx-community/DeepSeek-Prover-V2-7B-8bit")
    /// The image model `generate_image` uses, when one is in the cache.
    static let imageModel = catalog.first(where: \.isImageModel)
    /// An image model that can change a picture (FLUX.2 klein), when one is in the cache.
    static let editingImageModel = catalog.first(where: \.editsImages)
    /// The video model `generate_video` uses, with its text encoder, when both are in the cache.
    static let videoModel = catalog.first(where: \.isVideoModel)

    /// One engine and service for these tests, so the model is loaded once.
    static let service: InferenceService = {
        locateMetalLibrary()
        return InferenceService(
            engine: MLXEngine(),
            imageEngine: MLXImageEngine(),
            videoEngine: MLXVideoEngine(),
            idleUnloadInterval: nil
        )
    }()

    /// Points MLX at its compiled Metal shaders, which `swift test` puts inside the test
    /// bundle where MLX does not look. In the app they are in the main bundle.
    static func locateMetalLibrary() {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return }
        let metallib = URL(fileURLWithPath: String(cString: name))
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib")
        if FileManager.default.fileExists(atPath: metallib.path) { MLX.GPU.metallib = metallib }
    }

    static func note(_ message: String) {
        print("[model-test] \(message)")
    }
}

@Suite(.enabled(if: LoopModelTests.isEnabled), .serialized)
struct ToolLoopModelTests {
    static let fileText = "Hello from LocalAgent."
    static let task =
        "Create a file named hello.txt containing exactly this text: \(fileText)\n"
        + "Then read the file back and tell me what it says."

    func request(_ text: String, seed: UInt64 = 1, temperature: Double = 0) -> GenerationRequest {
        GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: text)],
            settings: GenerationSettings(temperature: temperature, maxTokens: 400, seed: seed)
        )
    }

    func loop(
        in sandbox: Sandbox,
        inference: any InferenceServing = LoopModelTests.service,
        store: InMemoryPermissionStore = InMemoryPermissionStore()
    ) throws -> ToolLoop {
        try ToolLoop(
            inference: inference,
            workingFolder: sandbox.work,
            sessionType: .agent,
            privacyMode: .persisted,
            permissionStore: store
        )
    }

    func describe(_ label: String, _ turn: TurnRecord) {
        let calls = turn.replies.flatMap(\.toolCalls).map(\.name).joined(separator: ", ")
        LoopModelTests.note("\(label): ended \(String(describing: turn.ending)); calls: \(calls)")
        for (step, metrics) in turn.metrics.enumerated() {
            let processed = metrics.promptTokens - metrics.promptTokensCached
            LoopModelTests.note(
                "\(label) step \(step + 1): prompt \(metrics.promptTokens) tokens, "
                    + "\(metrics.promptTokensCached) from cache, \(processed) processed "
                    + "in \(Int(metrics.promptMs ?? 0)) ms; \(metrics.outputTokens) output tokens "
                    + "at \(Int(metrics.generationTPS ?? 0)) tok/s"
            )
        }
    }

    @Test(.enabled(if: LoopModelTests.toolModel != nil))
    func theCatalogKnowsWhichModelsCanUseTools() throws {
        #expect(try #require(LoopModelTests.toolModel).supportsTools)
        if let prover = LoopModelTests.modelWithoutTools {
            #expect(prover.hasChatTemplate)
            #expect(!prover.supportsTools)
        }
        for model in LoopModelTests.catalog {
            LoopModelTests.note("catalog: \(model.displayName) supportsTools=\(model.supportsTools)")
        }
    }

    @Test(.enabled(if: LoopModelTests.toolModel != nil))
    func underAlwaysAllowTheModelWritesAFileAndReadsItBack() async throws {
        let model = try #require(LoopModelTests.toolModel)
        let sandbox = try Sandbox()
        let store = InMemoryPermissionStore()
        await store.setPermissionMode(.alwaysAllow, forWorkingFolder: sandbox.work)
        let inference = RecordingInference(LoopModelTests.service)
        let loop = try loop(in: sandbox, inference: inference, store: store)

        let turn = await record(loop.run(request(Self.task), using: model))
        describe("always allow", turn)

        // The file is there, with the content asked for, and nobody was asked.
        #expect(sandbox.read("hello.txt")?.trimmingCharacters(in: .whitespacesAndNewlines) == Self.fileText)
        #expect(turn.permissionRequests.isEmpty)
        #expect(turn.ending == .answered)
        // It wrote, then read, then answered from what it read.
        let calls = turn.replies.flatMap(\.toolCalls).map(\.name)
        #expect(calls.contains("write_file"))
        #expect(calls.contains("read_file") || calls.contains("run_command"))
        #expect(turn.results.allSatisfy { !$0.isError })
        #expect(turn.replies.last?.toolCalls.isEmpty == true)
        #expect(turn.replies.last?.content.contains(Self.fileText) == true)
        expectCallsAndResultsPaired(turn.messages)
        #expect(await loop.session.changedFiles == [ChangedFile(path: "hello.txt", change: .created)])
        // One metrics row per model response, and every step after the first continued the
        // conversation's prompt cache instead of processing it again.
        #expect(turn.metrics.count == turn.replies.count)
        for (earlier, later) in zip(turn.metrics, turn.metrics.dropFirst()) {
            #expect(later.promptTokensCached >= earlier.promptTokens)
        }
        // Every request carried the tools and the session's system prompt.
        #expect(inference.requests.count == turn.replies.count)
        #expect(inference.requests.allSatisfy { $0.tools == loop.session.toolSpecs })
        #expect(inference.requests.allSatisfy { $0.messages.first?.content == loop.session.systemPrompt })
    }

    @Test(.enabled(if: LoopModelTests.toolModel != nil))
    func underAskADeniedWriteChangesNothingAndTheModelIsTold() async throws {
        let model = try #require(LoopModelTests.toolModel)
        let sandbox = try Sandbox()
        let before = try sandbox.snapshot()
        let inference = RecordingInference(LoopModelTests.service)
        let loop = try loop(in: sandbox, inference: inference)

        let turn = await record(loop.run(request(Self.task), using: model)) { event in
            if case .permissionRequested(let request) = event { loop.answer(.deny, to: request) }
        }
        describe("ask, denied", turn)

        // The user was shown the write, with its diff, and said no.
        let asked = try #require(turn.permissionRequests.first)
        #expect(asked.toolName == "write_file")
        guard case .changeFile(let preview) = asked.action else {
            Issue.record("expected a file change, got \(asked.action)")
            return
        }
        #expect(preview.path == "hello.txt")
        #expect(preview.diff.contains("+" + Self.fileText))
        // Nothing was written, anywhere.
        #expect(try sandbox.snapshot() == before)
        #expect(await loop.session.changedFiles.isEmpty)
        // The denial went back to the model as the call's result, and the model answered.
        let denied = try #require(turn.results.first { $0.wasDenied })
        #expect(denied.isError)
        let next = try #require(
            inference.requests.first { request in
                request.messages.contains { $0.toolResult?.callID == denied.callID }
            }
        )
        #expect(next.messages.contains { $0.role == .tool && $0.toolResult == denied })
        #expect(next.messages.last?.role == .tool)
        expectCallsAndResultsPaired(turn.messages)
        #expect(turn.ending == .answered)
        LoopModelTests.note("after the denial the model said: \(turn.replies.last?.content.prefix(200) ?? "")")
    }

    @Test(.enabled(if: LoopModelTests.modelWithoutTools != nil))
    func aModelWithoutToolSupportFailsTheTurnWithAClearError() async throws {
        let model = try #require(LoopModelTests.modelWithoutTools)
        let sandbox = try Sandbox()
        let loop = try loop(in: sandbox)

        let turn = await record(loop.run(request(Self.task), using: model))

        // Refused before the model is loaded. (The turn may first have waited its turn
        // behind another test using the same service.)
        #expect(turn.events.filter { $0 != .queued } == [.ended(.failed(.toolsNotSupported))])
        #expect(turn.messages.isEmpty)
    }

}
