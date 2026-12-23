import AppCore
import Foundation
import Testing

@testable import Inference

/// Qwen3.8-Flash-Next and Qwen4-35B-A3B through the app's engine.
///
/// Off by default and separate from `make test-model`. The loaded weights alone take
/// 88 GB for Flash-Next and 30 GB for Qwen4. Run `swift test --filter Qwen4ExpModelTests`
/// with `LOCALAGENT_QWEN4_EXP_TESTS=1` for Flash-Next or `LOCALAGENT_QWEN4_MOE_TESTS=1`
/// for Qwen4. Set `LOCALAGENT_QWEN4_EXP_MODEL` to the local Flash-Next repository.
/// Missing models are skipped.
enum Qwen4ExpModelFixture {
    // The same engine checks cover Qwen4-35B-A3B. The separate switch keeps the
    // older checkpoint's reference scores and prompt fixtures tied to that model.
    static let moe = ProcessInfo.processInfo.environment["LOCALAGENT_QWEN4_MOE_TESTS"]
    static let isEnabled = (moe ?? ProcessInfo.processInfo.environment["LOCALAGENT_QWEN4_EXP_TESTS"]) == "1"

    static let model: ModelDescriptor? = {
        guard
            let repository = moe == nil
                ? ProcessInfo.processInfo.environment["LOCALAGENT_QWEN4_EXP_MODEL"]
                : "mlx-community/Qwen4-35B-A3B-oQ6e-mtp"
        else { return nil }
        var model = ModelTests.descriptor(of: repository, supportsTools: true)
        // The config states the context for the language model, under `text_config`.
        model?.contextLength = moe == nil ? 262_144 : 1_048_576
        return model
    }()

    static let engine = ModelTests.makeEngine()
    static let service = InferenceService(engine: engine, idleUnloadInterval: nil)
}

@Suite(.enabled(if: Qwen4ExpModelFixture.isEnabled && Qwen4ExpModelFixture.model != nil), .serialized)
struct Qwen4ExpModelTests {
    struct Reply {
        var text: String
        var thinking: String
        var toolCalls: [ToolCall]
        var metrics: GenerationMetrics
    }

    func ask(
        _ messages: [ChatMessage],
        conversation: UUID = UUID(),
        tools: [ToolSpec] = [],
        maxTokens: Int
    ) async throws -> Reply {
        let model = try #require(Qwen4ExpModelFixture.model)
        let request = GenerationRequest(
            conversationID: conversation,
            messages: messages,
            settings: GenerationSettings(temperature: 0, maxTokens: maxTokens, seed: 1),
            tools: tools
        )
        var reply = Reply(text: "", thinking: "", toolCalls: [], metrics: GenerationMetrics())
        var finished = false
        for await event in Qwen4ExpModelFixture.service.generate(request, using: model) {
            switch event {
            case .text(let part): reply.text += part
            case .thinking(let part): reply.thinking += part
            case .toolCall(let call): reply.toolCalls.append(call)
            case .finished(let metrics):
                reply.metrics = metrics
                finished = true
            case .failed(let error, _):
                Issue.record("the response failed: \(error)")
            default: break
            }
        }
        #expect(finished)
        ModelTests.note(
            "\(reply.metrics.promptTokens) prompt tokens (\(reply.metrics.promptTokensCached) cached) at "
                + "\(Int(reply.metrics.promptTPS ?? 0)) tok/s, ttft \(Int(reply.metrics.ttftMs ?? 0)) ms, "
                + "\(reply.metrics.outputTokens) output tokens at "
                + String(format: "%.1f", reply.metrics.generationTPS ?? 0) + " tok/s, "
                + "load \(Int(reply.metrics.loadMs ?? 0)) ms, "
                + "MLX peak \((reply.metrics.peakMemoryBytes ?? 0) >> 20) MiB, "
                + "footprint \(ModelTests.physicalFootprint >> 20) MiB"
        )
        return reply
    }

    @Test func answersAQuestion() async throws {
        let reply = try await ask(
            [ChatMessage(role: .user, content: "What is the capital of France? Answer with the city's name only.")],
            maxTokens: 400
        )
        #expect(reply.text.contains("Paris"))
        #expect(reply.metrics.stopReason == .end)
    }

    /// A follow-up turn takes the earlier one from the prompt cache.
    @Test func continuesAConversationFromItsCache() async throws {
        let conversation = UUID()
        let question = ChatMessage(
            role: .user,
            content: "Name one prime number between 20 and 30. Reply with the number only."
        )
        let first = try await ask([question], conversation: conversation, maxTokens: 400)
        #expect(first.text.contains("23") || first.text.contains("29"))

        let second = try await ask(
            [
                question,
                ChatMessage(role: .assistant, content: first.text),
                ChatMessage(role: .user, content: "Now the other one. Reply with the number only."),
            ],
            conversation: conversation,
            maxTokens: 400
        )
        #expect(second.text.contains("23") || second.text.contains("29"))
        #expect(second.text != first.text)
        #expect(second.metrics.promptTokensCached > 0)
    }

    /// A prompt several times longer than the 2,048 tokens after which the model's
    /// attention goes sparse, with one fact to find in the middle of it.
    @Test func findsAFactInALongPrompt() async throws {
        var lines = (0..<400).map { "Entry \($0): the reading at station \($0 * 7 % 311) was \($0 * 13 % 97) units." }
        lines.insert("Entry X: the access code for the archive room is 7391-MAGNOLIA.", at: 180)
        let prompt =
            "Here is a log.\n\n" + lines.joined(separator: "\n")
            + "\n\nWhat is the access code for the archive room? Reply with the code only."
        let reply = try await ask([ChatMessage(role: .user, content: prompt)], maxTokens: 600)
        #expect(reply.metrics.promptTokens > 6000)
        #expect(reply.text.contains("7391-MAGNOLIA"))
    }

    @Test func callsATool() async throws {
        let tool = ToolSpec(
            name: "get_weather",
            description: "Get the current weather for a city.",
            parameters: [
                "type": "object",
                "properties": ["city": ["type": "string", "description": "The city's name."]],
                "required": ["city"],
            ]
        )
        let conversation = UUID()
        let question = ChatMessage(role: .user, content: "What is the weather in Lisbon right now? Use the tool.")
        let reply = try await ask([question], conversation: conversation, tools: [tool], maxTokens: 600)
        let call = try #require(reply.toolCalls.first)
        #expect(call.name == "get_weather")
        #expect(call.arguments["city"] == .string("Lisbon"))

        // The tool's result goes back, and the model answers from it. Only the result is
        // new to the model: its own call comes from the prompt cache.
        let result = "Sunny, 31 degrees Celsius, wind from the north-west."
        let answer = try await ask(
            [
                question,
                ChatMessage(role: .assistant, content: reply.text, toolCalls: reply.toolCalls),
                ChatMessage(
                    role: .tool,
                    content: result,
                    toolResult: ToolResult(callID: call.id, toolName: call.name, content: result)
                ),
            ],
            conversation: conversation,
            tools: [tool],
            maxTokens: 600
        )
        #expect(answer.text.contains("31"))
        #expect(answer.metrics.promptTokensCached > 0)
    }

    /// A concurrent prompt-token count on the same model does not wait for an active MTP
    /// response to finish (decision 0017: `ModelContainer.perform` is released before
    /// prefill and generation).
    @Test func countsAPromptWhileAnMTPResponseIsRunning() async throws {
        let model = try #require(Qwen4ExpModelFixture.model)
        let first = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "Write a detailed paragraph explaining how B-trees work.")],
            settings: GenerationSettings(temperature: 0, maxTokens: 160, seed: 1)
        )
        let second = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "Count these words quickly.")],
            settings: GenerationSettings(temperature: 0, maxTokens: 16, seed: 1)
        )
        var countWaitSeconds: Double?
        var totalSeconds = 0.0
        let started = Date()
        var sawFirstText = false
        for await event in Qwen4ExpModelFixture.service.generate(first, using: model) {
            switch event {
            case .text, .thinking:
                if !sawFirstText {
                    sawFirstText = true
                    let countStart = Date()
                    let count = try await Qwen4ExpModelFixture.engine.promptTokenCount(for: second, using: model.ref)
                    countWaitSeconds = Date().timeIntervalSince(countStart)
                    #expect(count > 0)
                }
            case .finished:
                totalSeconds = Date().timeIntervalSince(started)
            case .failed(let error, _):
                Issue.record("the response failed: \(error)")
            default: break
            }
        }
        let waited = try #require(countWaitSeconds)
        ModelTests.note(
            String(format: "concurrent promptTokenCount waited %.3fs while generation ran %.3fs", waited, totalSeconds)
        )
        #expect(waited < 0.5)
    }
}
