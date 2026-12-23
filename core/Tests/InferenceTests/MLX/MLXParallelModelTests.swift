import AppCore
import Foundation
import Testing

@testable import Inference

/// Responses running at once on real weights, through `InferenceService` and `MLXEngine`.
///
/// Off by default, as the other model tests: `LOCALAGENT_MODEL_TESTS=1` (`make test-model`).
/// `LOCALAGENT_TEST_MODEL` names the chat model; `LOCALAGENT_TEST_SECOND_MODEL` names a
/// second one, for two models at once. Each test is skipped when its models are not in the
/// Hugging Face cache.
///
/// The service and engine are their own: the other model tests share one service, which
/// answers one response at a time.
@Suite(.enabled(if: ModelTests.isEnabled), .serialized)
struct MLXParallelModelTests {
    static let secondModel = ProcessInfo.processInfo.environment["LOCALAGENT_TEST_SECOND_MODEL"].flatMap {
        ModelTests.descriptor(of: $0)
    }

    static let prompts = [
        "Write a story of about two hundred words about a lighthouse keeper who finds a message in a bottle.",
        "Explain in about two hundred words how a refrigerator moves heat from inside to outside.",
        "List fifteen fruits, one per line, each with one interesting fact.",
    ]

    /// What one response said, and when it ran.
    struct Reply {
        var text: String
        var metrics: GenerationMetrics?
        var wasQueued: Bool
        var started: ContinuousClock.Instant
        var ended: ContinuousClock.Instant
    }

    static func ask(
        _ service: InferenceService,
        _ prompt: String,
        model: ModelDescriptor
    ) async -> Reply {
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: prompt)],
            settings: GenerationSettings(temperature: 0, maxTokens: 160, seed: 1)
        )
        let clock = ContinuousClock()
        var reply = Reply(text: "", metrics: nil, wasQueued: false, started: clock.now, ended: clock.now)
        for await event in service.generate(request, using: model) {
            switch event {
            case .queued: reply.wasQueued = true
            case .started: reply.started = clock.now
            case .thinking(let text), .text(let text): reply.text += text
            case .finished(let metrics): reply.metrics = metrics
            case .failed(let error, _): Issue.record("the response failed: \(error)")
            default: break
            }
        }
        reply.ended = clock.now
        return reply
    }

    static func together(
        _ service: InferenceService,
        _ asks: [(prompt: String, model: ModelDescriptor)]
    ) async -> [Reply] {
        await withTaskGroup(of: (Int, Reply).self) { group in
            for (index, ask) in asks.enumerated() {
                group.addTask { (index, await Self.ask(service, ask.prompt, model: ask.model)) }
            }
            var replies: [(Int, Reply)] = []
            for await reply in group { replies.append(reply) }
            return replies.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    static func speed(_ replies: [Reply]) -> String {
        replies.map { reply in
            guard let speed = reply.metrics?.generationTPS else { return "?" }
            return String(format: "%.1f", speed)
        }.joined(separator: ", ")
    }

    /// Each response ran while every other was running.
    static func overlapped(_ replies: [Reply]) -> Bool {
        let latestStart = replies.map(\.started).max()
        let earliestEnd = replies.map(\.ended).min()
        guard let latestStart, let earliestEnd else { return false }
        return latestStart < earliestEnd
    }

    @Test(.enabled(if: ModelTests.chatModel != nil))
    func threeConversationsAtOnceSayWhatEachSaysAlone() async throws {
        let model = try #require(ModelTests.chatModel)
        let service = InferenceService(engine: ModelTests.makeEngine(), responsesAtOnce: 3, idleUnloadInterval: nil)
        var alone: [Reply] = []
        for prompt in Self.prompts {
            alone.append(await Self.ask(service, prompt, model: model))
        }

        let together = await Self.together(service, Self.prompts.map { ($0, model) })

        ModelTests.note("alone: \(Self.speed(alone)) tok/s; three at once: \(Self.speed(together)) tok/s")
        // At temperature 0 a response says the same whatever runs beside it.
        #expect(together.map(\.text) == alone.map(\.text))
        #expect(together.allSatisfy { !$0.wasQueued })
        #expect(Self.overlapped(together))
        await service.unloadModel()
    }

    @Test(.enabled(if: ModelTests.chatModel != nil && secondModel != nil))
    func twoModelsAnswerAtOnceAndBothStayInMemory() async throws {
        let first = try #require(ModelTests.chatModel)
        let second = try #require(Self.secondModel)
        let service = InferenceService(engine: ModelTests.makeEngine(), responsesAtOnce: 3, idleUnloadInterval: nil)
        let alone = [
            await Self.ask(service, Self.prompts[0], model: first),
            await Self.ask(service, Self.prompts[1], model: second),
        ]
        // Both are in memory: neither has to be loaded again.
        #expect(await service.loadedModels() == [first.ref, second.ref])

        let together = await Self.together(service, [(Self.prompts[0], first), (Self.prompts[1], second)])

        ModelTests.note("alone: \(Self.speed(alone)) tok/s; both at once: \(Self.speed(together)) tok/s")
        #expect(together.map(\.text) == alone.map(\.text))
        #expect(together.allSatisfy { $0.metrics?.loadMs == nil && !$0.wasQueued })
        #expect(Self.overlapped(together))
        await service.unloadModel()
    }
}
