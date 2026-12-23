import AppCore
import Foundation
import Testing

@testable import Inference

/// The context meter's count with real weights: a prompt counted before it is sent is the
/// prompt its response is given, to the token, also when the response continues a cached
/// conversation whose earlier reply had thinking in it. docs/spec/ui.md, "Context meter".
///
/// Off by default, as every test that loads weights (`make test-model`).
@Suite(.enabled(if: ModelTests.isEnabled), .serialized)
struct MLXPromptCountModelTests {
    let settings = GenerationSettings(temperature: 0, maxTokens: 512, seed: 1)

    /// Asks `messages` and returns the answer and the response's metrics.
    private func ask(
        _ messages: [ChatMessage],
        in conversation: UUID,
        model: ModelDescriptor
    ) async throws -> (text: String, metrics: GenerationMetrics) {
        let request = GenerationRequest(conversationID: conversation, messages: messages, settings: settings)
        let events = await allEvents(ModelTests.service.generate(request, using: model))
        let text = events.reduce(into: "") { text, event in
            if case .text(let part) = event { text += part }
        }
        guard case .finished(let metrics) = try #require(events.last) else {
            Issue.record("the response did not finish: \(String(describing: events.last))")
            throw CancellationError()
        }
        return (text, metrics)
    }

    /// The service's count of `request`, once it has finished with the last response: it
    /// answers nothing while it is busy.
    private func count(_ request: GenerationRequest, model: ModelDescriptor) async throws -> (Int, Duration) {
        let clock = ContinuousClock()
        for _ in 0..<10_000 {
            let start = clock.now
            if let tokens = await ModelTests.service.countPromptTokens(for: request, using: model) {
                return (tokens, clock.now - start)
            }
            await Task.yield()
        }
        Issue.record("the service never counted")
        throw CancellationError()
    }

    @Test(.enabled(if: ModelTests.chatModel != nil))
    func theCountBeforeAMessageIsThePromptItsResponseIsGiven() async throws {
        let model = try #require(ModelTests.chatModel)
        let conversation = UUID()
        let system = ChatMessage(role: .system, content: "You are a careful assistant who answers briefly.")
        let first = ChatMessage(role: .user, content: "Name one prime number greater than 10, and say why it is prime.")

        // The first message, counted before it is sent: nothing is cached yet.
        let opening = GenerationRequest(conversationID: conversation, messages: [system, first], settings: settings)
        _ = try await ask([ChatMessage(role: .user, content: "Hello")], in: UUID(), model: model)
        let (before, _) = try await count(opening, model: model)
        let answer = try await ask([system, first], in: conversation, model: model)
        #expect(answer.metrics.promptTokens == before)

        // The next message, counted as the meter counts it after a pause: the reply comes
        // back as the text it was shown, and the engine's session holds it as written.
        let next =
            [system, first, ChatMessage(role: .assistant, content: answer.text)]
            + [ChatMessage(role: .user, content: "Name another one, and say why.")]
        let request = GenerationRequest(conversationID: conversation, messages: next, settings: settings)
        let (counted, took) = try await count(request, model: model)
        let followUp = try await ask(next, in: conversation, model: model)
        #expect(followUp.metrics.promptTokens == counted)
        #expect(followUp.metrics.promptTokensCached > 0, "The follow-up continued the cached conversation")
        ModelTests.note(
            "context meter: the first prompt counted \(before) and was \(answer.metrics.promptTokens); "
                + "the follow-up counted \(counted) in \(took) and was \(followUp.metrics.promptTokens), "
                + "\(followUp.metrics.promptTokensCached) of them from the cache; the context after the first "
                + "response was \(answer.metrics.promptTokens + answer.metrics.outputTokens)"
        )

        // How long a count of a long conversation takes, for the record (a debug build).
        var long = [system]
        for index in 0..<40 {
            long.append(
                ChatMessage(role: .user, content: "Question \(index): " + String(repeating: "lorem ipsum ", count: 120))
            )
            long.append(
                ChatMessage(
                    role: .assistant,
                    content: "Answer \(index): " + String(repeating: "dolor sit ", count: 120)
                )
            )
        }
        long.append(ChatMessage(role: .user, content: "And finally?"))
        let longRequest = GenerationRequest(conversationID: UUID(), messages: long, settings: settings)
        let (longTokens, longTook) = try await count(longRequest, model: model)
        ModelTests.note("context meter: a conversation of \(longTokens) tokens counted in \(longTook)")
    }
}
