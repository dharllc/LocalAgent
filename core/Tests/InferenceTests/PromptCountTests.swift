import AppCore
import Foundation
import Testing

@testable import Inference

/// The count the context meter asks for once typing pauses: the engine's own count of a
/// prompt, answered only when it costs no one anything. docs/spec/inference.md, "Context
/// overflow", and docs/spec/ui.md, "Context meter".
@Suite struct PromptCountTests {
    let model = Fixture.model(contextLength: 400)

    func makeService(_ engine: ScriptedEngine) -> InferenceService {
        InferenceService(engine: engine, idleUnloadInterval: nil, clock: TestClock())
    }

    func request(_ text: String, conversation: UUID = UUID(), attachments: [Attachment] = []) -> GenerationRequest {
        GenerationRequest(
            conversationID: conversation,
            messages: [
                ChatMessage(role: .system, content: "Be brief."),
                ChatMessage(role: .user, content: text, attachments: attachments),
            ],
            settings: GenerationSettings()
        )
    }

    @Test func theModelInMemoryCountsTheWholePromptWhileNothingElseUsesTheEngine() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok")])
        let service = makeService(engine)
        let question = request("What is in the composer now?")

        // Nothing is in memory: nothing is loaded to count with.
        #expect(await service.countPromptTokens(for: question, using: model) == nil)
        #expect(await engine.loadRequests.isEmpty)
        #expect(await engine.tokenCountRequests.isEmpty)

        _ = await allEvents(service.generate(Fixture.request(), using: model))
        // The stream ends a moment before the service is done with the request.
        await settle()
        let counted = await engine.tokenCountRequests.count

        // The engine's count, of the system prompt and every message: 2 + 6 words.
        #expect(await service.countPromptTokens(for: question, using: model) == 8)
        #expect(await engine.tokenCountRequests.count == counted + 1)
        #expect(await engine.tokenCountRequests.last == question)
        // Nothing is generated, and the model stays the one it was.
        #expect(await engine.requests.count == 1)
        #expect(await service.loadedModels().last == model.ref)

        // Another model is not loaded to count with.
        let other = Fixture.model("org/other", contextLength: 400)
        #expect(await service.countPromptTokens(for: question, using: other) == nil)
        #expect(await engine.loadRequests.count == 1)
        #expect(await engine.tokenCountRequests.count == counted + 1)

        // Unloaded, there is nothing to count with either.
        await service.unloadModel()
        #expect(await service.countPromptTokens(for: question, using: model) == nil)
    }

    @Test func nothingIsCountedWhileAResponseRunsOrWaits() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok"), .reply("one", "two"), .reply("ok")])
        let gate = ScriptedEngine.Gate()
        // The second response stops after its first piece until the gate opens.
        await engine.setChunkHook { step in
            if step.call == 1, step.chunk == 1 { await gate.wait() }
        }
        let service = makeService(engine)
        _ = await allEvents(service.generate(Fixture.request(), using: model))

        // A response is held part-way, and a second waits behind it.
        var running = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        _ = await events(from: &running, through: { $0 == .text("one") })
        var waiting = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        let counted = await engine.tokenCountRequests.count
        #expect(await service.countPromptTokens(for: request("Hello"), using: model) == nil)
        #expect(await engine.tokenCountRequests.count == counted)

        gate.open()
        _ = await remainingEvents(from: &running)
        _ = await remainingEvents(from: &waiting)
        await settle()
        // Idle again: counted.
        #expect(await service.countPromptTokens(for: request("Hello"), using: model) == 3)
    }

    @Test func theEngineDoesOneThingAtATimeAResponseAskedForMeanwhileStartsWhenTheCountIsDone() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok"), .reply("again")])
        let service = makeService(engine)
        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await settle()
        let counted = await engine.tokenCountRequests.count

        // A count is held part-way through.
        let gate = ScriptedEngine.Gate()
        await engine.setPromptCountHook { await gate.wait() }
        let counting = Task { await service.countPromptTokens(for: request("Hello"), using: model) }
        await eventually { await engine.tokenCountRequests.count == counted + 1 }

        // Nothing else is counted meanwhile, and a response asked for waits for it.
        #expect(await service.countPromptTokens(for: request("Hello"), using: model) == nil)
        var reply = service.generate(Fixture.request(), using: model).makeAsyncIterator()
        await settle()
        #expect(await engine.requests.count == 1)

        gate.open()
        #expect(await counting.value == 3)
        let events = await remainingEvents(from: &reply)
        #expect(events.contains(.text("again")))
        #expect(await engine.requests.count == 2)

        // An unload waits for a count too, and then frees the model.
        await settle()
        let second = ScriptedEngine.Gate()
        await engine.setPromptCountHook { await second.wait() }
        let held = Task { await service.countPromptTokens(for: request("Hello"), using: model) }
        await eventually { await engine.tokenCountRequests.count == counted + 3 }
        let unloading = Task { await service.unloadModel() }
        await settle()
        #expect(await service.loadedModels().last == model.ref)
        second.open()
        #expect(await held.value == 3)
        await unloading.value
        #expect(await service.loadedModels().isEmpty)
    }

    @Test func theRequestIsCountedAsTheModelWouldBeSentIt() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok")])
        let service = makeService(engine)
        _ = await allEvents(service.generate(Fixture.request(), using: model))
        await settle()
        let photo = Attachment(
            kind: .image,
            fileName: "photo.png",
            data: Data(count: 9),
            mediaType: "image/png",
            byteCount: 9
        )

        // A model that does not take images is not sent the ones of earlier messages, so
        // they are not counted: 2 + 3 + 2 + 2 words.
        var earlier = request("What is this?", attachments: [photo])
        earlier.messages += [
            ChatMessage(role: .assistant, content: "A cat."),
            ChatMessage(role: .user, content: "And now?"),
        ]
        #expect(await service.countPromptTokens(for: earlier, using: model) == 9)
        #expect(await engine.tokenCountRequests.last?.imageCount == 0)
        // One asked about an image it cannot be shown would be refused, and is not counted.
        let counted = await engine.tokenCountRequests.count
        #expect(
            await service.countPromptTokens(for: request("What is this?", attachments: [photo]), using: model) == nil
        )
        #expect(await engine.tokenCountRequests.count == counted)

        // A request the model would refuse is not counted: tools for a model without them.
        var withTools = request("Use a tool")
        withTools.tools = [ToolSpec(name: "read_file", description: "Reads a file.", parameters: [:])]
        #expect(await service.countPromptTokens(for: withTools, using: model) == nil)

        // A count that fails is no count.
        await engine.setPromptTokenCounter { _ in throw Boom() }
        #expect(await service.countPromptTokens(for: request("Hello"), using: model) == nil)
    }

    @Test func aServiceThatDoesNotSayHowCountsNothing() async {
        let service: any InferenceServing = Uncounting()
        #expect(await service.countPromptTokens(for: request("Hello"), using: model) == nil)
    }
}

/// An `InferenceServing` that keeps every default: it makes no images or videos and
/// counts no prompt.
private struct Uncounting: InferenceServing {
    let engineVersion = "none"

    func generate(_ request: GenerationRequest, using model: ModelDescriptor) -> AsyncStream<GenerationEvent> {
        AsyncStream { $0.finish() }
    }

    func memoryAssessment(for model: ModelDescriptor) -> MemoryAssessment {
        MemoryAssessment(model: model, physicalMemoryBytes: 1 << 40)
    }

    func cancelGeneration(conversationID: UUID) async {}
    func discardConversation(_ id: UUID) async {}
    func unloadModel() async {}
    func setIdleUnloadInterval(_ interval: Duration?) async {}
    func setResponsesAtOnce(_ count: Int) async {}
}
