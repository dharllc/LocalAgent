import AppCore
import Darwin
import Foundation
import Testing
import Tokenizers

@testable import Inference

// AGENTS.md, hard rule 1, where it matters most. The dependencies that are able to use the
// network (the Hugging Face Hub clients that come with swift-transformers) sit under the
// MLX adapter, so the check that means something loads a real model with `MLXEngine` and
// generates with it. Opt-in like the rest of this suite: `make test-model`.
//
// The test is part of the serialized suite in MLXEngineModelTests.swift, so no other model
// test runs beside it.
extension MLXEngineModelTests {
    @Test(.enabled(if: hasChatModel))
    func loadingAndGeneratingOpensNoNetworkDescriptors() async throws {
        let model = try #require(ModelTests.chatModel)
        let directory = try #require(model.directory)

        // The probe works in this process: it sees a connection to a listener on this
        // machine, and sees it go.
        let untouched = NetworkProbe.snapshot()
        let listener = try LoopbackListener()
        let client = try listener.connectClient()
        #expect(
            NetworkProbe.snapshot().subtracting(untouched).contains { socket in
                socket.descriptor == client && socket.detail.hasSuffix("-> 127.0.0.1:\(listener.port)")
            }
        )
        close(client)
        listener.close()
        #expect(NetworkProbe.snapshot() == untouched)

        // Free the model first, so that loading it happens while the probe is watching.
        await ModelTests.service.unloadModel()
        let watch = NetworkWatch()
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "What is 2 + 2? Answer in one short sentence.")],
            settings: settings(maxTokens: 32)
        )
        var events: [GenerationEvent] = []
        for await event in ModelTests.service.generate(request, using: model) {
            // Every loading step and every streamed token is a look at the descriptor table.
            watch.look()
            events.append(event)
        }
        await ModelTests.service.discardConversation(request.conversationID)
        watch.look()

        #expect(events.contains(.loading(1)), "The model was loaded while the probe was watching")
        let metrics = try #require(events.last?.metrics)
        #expect(events.last == .finished(metrics))
        #expect(metrics.outputTokens > 0)
        #expect(watch.opened == [], "Loading the model or generating with it opened a network descriptor")

        // Network.framework opens its policy descriptor once per process and keeps it, so
        // if nothing had used the framework before this test, its absence now shows that no
        // request came and went between two looks either. That only holds while this test
        // runs before `theLocalTokenizerMatchesTheLibrarys`, which uses the library's
        // loader on purpose. It does today: the suite's tests are seen to run in file and
        // line order, and this file sorts first. Nothing documents that order, so if it
        // changes, fail rather than pass with less checked.
        if watch.baseline.contains(where: { $0.kind == .networkFramework }) {
            Issue.record(
                """
                Network.framework was already in use in this process when the test began, so it \
                could only watch for sockets. Run it on its own: LOCALAGENT_MODEL_TESTS=1 \
                swift test --filter loadingAndGeneratingOpensNoNetworkDescriptors
                """
            )
        }

        // The control, last because it cannot be undone: the library's own tokenizer
        // loader, which the app replaces with `LocalTokenizerLoader`, creates a Hub client,
        // and the probe sees it. Had the engine used that loader, the check above would
        // have failed.
        _ = try await AutoTokenizer.from(modelFolder: directory)
        let afterLibraryLoader = NetworkProbe.snapshot()
        #expect(
            afterLibraryLoader.contains { $0.kind == .networkFramework },
            "The library's tokenizer loader no longer shows up in the probe. Re-check LocalTokenizerLoader."
        )
        ModelTests.note(
            "network: loading and generating opened \(watch.opened) over \(events.count) looks, with "
                + "\(watch.baseline.count) network descriptors open beforehand; the library's own tokenizer "
                + "loader then opened \(NetworkProbe.opened(in: afterLibraryLoader, since: watch.baseline))"
        )
    }
}
