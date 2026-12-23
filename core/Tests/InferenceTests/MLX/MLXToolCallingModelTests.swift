import AppCore
import Foundation
import Testing

@testable import Inference

/// Tool calling with real weights, through `InferenceService` and `MLXEngine`.
///
/// Off by default. Run with `LOCALAGENT_MODEL_TESTS=1` (`make test-model`). Each test is
/// skipped if its model is not in the Hugging Face cache. `LOCALAGENT_TEST_TOOL_MODEL` names
/// a different tool-capable model to use.
///
/// These tests have an engine of their own. The other model tests share one, with another
/// model in it, and a conversation's prompt cache does not survive the model being swapped
/// out between two of its steps.
enum ToolModelTests {
    static let toolModel = ModelTests.descriptor(
        of: ProcessInfo.processInfo.environment["LOCALAGENT_TEST_TOOL_MODEL"]
            ?? "mlx-community/Qwen3-4B-Instruct-2507-4bit",
        supportsTools: true
    )
    /// A small model that thinks before it answers.
    static let thinkingModel = ModelTests.descriptor(of: "mlx-community/Qwen3-0.6B-4bit", supportsTools: true)
    /// The first test model. Its template renders tool calls but never reads the tools.
    static let modelWithoutTools = ModelTests.descriptor(of: "mlx-community/DeepSeek-Prover-V2-7B-8bit")

    static let engine = SummaryRecordingEngine(ModelTests.makeEngine())
    static let service = InferenceService(engine: engine, idleUnloadInterval: nil)

    static let weather = ToolSpec(
        name: "get_weather",
        description: "Get the current weather in a city.",
        parameters: [
            "type": "object",
            "properties": ["city": ["type": "string", "description": "The city's name."]],
            "required": ["city"],
        ]
    )
}

@Suite(.enabled(if: ModelTests.isEnabled), .serialized)
struct MLXToolCallingModelTests {
    struct Reply {
        var events: [GenerationEvent]
        var text = ""
        var thinking = ""
        var toolCalls: [ToolCall] = []
        var rejected: [RejectedToolCall] = []
        var metrics: GenerationMetrics

        var message: ChatMessage {
            ChatMessage(role: .assistant, content: text, thinking: thinking, toolCalls: toolCalls)
        }
    }

    func ask(
        _ messages: [ChatMessage],
        conversation: UUID,
        tools: [ToolSpec],
        maxTokens: Int = 256,
        model: ModelDescriptor
    ) async throws -> Reply {
        let request = GenerationRequest(
            conversationID: conversation,
            messages: messages,
            settings: GenerationSettings(temperature: 0, maxTokens: maxTokens, seed: 1),
            tools: tools
        )
        let events = await allEvents(ToolModelTests.service.generate(request, using: model))
        guard case .finished(let metrics) = events.last else {
            Issue.record("the response did not finish: \(String(describing: events.last))")
            throw CancellationError()
        }
        var reply = Reply(events: events, metrics: metrics)
        for event in events {
            switch event {
            case .text(let part): reply.text += part
            case .thinking(let part): reply.thinking += part
            case .toolCall(let call): reply.toolCalls.append(call)
            case .rejectedToolCall(let rejection): reply.rejected.append(rejection)
            default: break
            }
        }
        return reply
    }

    func result(of call: ToolCall, _ content: String) -> ChatMessage {
        ChatMessage(
            role: .tool,
            content: content,
            toolResult: ToolResult(callID: call.id, toolName: call.name, content: content)
        )
    }

    func note(_ label: String, _ metrics: GenerationMetrics) {
        let processed = metrics.promptTokens - metrics.promptTokensCached
        ModelTests.note(
            "\(label): prompt \(metrics.promptTokens) tokens, \(metrics.promptTokensCached) from cache, "
                + "\(processed) processed in \(Int(metrics.promptMs ?? 0)) ms; "
                + "\(metrics.outputTokens) output tokens at \(Int(metrics.generationTPS ?? 0)) tok/s, "
                + "first token after \(Int(metrics.ttftMs ?? 0)) ms"
        )
    }

    @Test(.enabled(if: ToolModelTests.toolModel != nil))
    func theModelCallsAToolAndCarriesOnFromItsResult() async throws {
        let model = try #require(ToolModelTests.toolModel)
        let conversation = UUID()
        let tools = [ToolModelTests.weather]
        let system = ChatMessage(role: .system, content: "You are a helpful assistant. Use a tool when you need one.")
        let question = ChatMessage(role: .user, content: "What is the weather in Paris right now?")

        // Step 1: the model answers with a call, parsed by the library.
        let first = try await ask([system, question], conversation: conversation, tools: tools, model: model)
        note("tool step 1", first.metrics)
        #expect(first.rejected.isEmpty)
        let call = try #require(first.toolCalls.first)
        #expect(first.toolCalls.count == 1)
        #expect(call.name == "get_weather")
        #expect(call.arguments["city"]?.stringValue?.contains("Paris") == true)
        #expect(!call.id.isEmpty)
        // The call's text is not shown as the answer, and its tokens are counted and timed.
        #expect(!first.text.contains("tool_call"))
        #expect(first.metrics.stopReason == .end)
        let summary = try #require(ToolModelTests.engine.summary(of: conversation))
        #expect(first.metrics.outputTokens == summary.outputTokens)
        #expect(first.metrics.outputTokens >= 8)
        #expect(first.metrics.generationTPS != nil)
        // The tools are part of the prompt.
        let plain = try await ToolModelTests.engine.promptTokenCount(
            for: GenerationRequest(conversationID: UUID(), messages: [system, question], settings: .appDefaults),
            using: model.ref
        )
        #expect(first.metrics.promptTokens > plain + 40)
        ModelTests.note("tools in the prompt: \(first.metrics.promptTokens) tokens with one tool, \(plain) without")

        // Step 2: the result goes back, and the model answers from it. Only the new part of
        // the prompt is processed: the conversation's cache is kept across the round trip.
        let answered = [system, question, first.message, result(of: call, "21 degrees Celsius and sunny.")]
        let second = try await ask(answered, conversation: conversation, tools: tools, model: model)
        note("tool step 2", second.metrics)
        #expect(second.toolCalls.isEmpty)
        #expect(second.text.contains("21"))
        #expect(second.metrics.promptTokens > first.metrics.promptTokens)
        #expect(second.metrics.promptTokensCached >= first.metrics.promptTokens)
        let processed = second.metrics.promptTokens - second.metrics.promptTokensCached
        #expect(processed < first.metrics.promptTokens / 2)
        // What the service counted beforehand, if it had to, is what the session processed.
        for count in ToolModelTests.engine.counts(of: conversation) where count.messages == answered.count {
            #expect(count.tokens == second.metrics.promptTokens)
        }

        // Step 3: an ordinary follow-up turn still continues the same cache.
        let followUp = ChatMessage(role: .user, content: "And in Rome?")
        let third = try await ask(
            answered + [second.message, followUp],
            conversation: conversation,
            tools: tools,
            model: model
        )
        note("tool step 3", third.metrics)
        #expect(third.metrics.promptTokensCached >= second.metrics.promptTokens)
        #expect(third.toolCalls.first?.name == "get_weather")
        #expect(third.toolCalls.first?.arguments["city"]?.stringValue?.contains("Rome") == true)
    }

    /// A history with a tool round trip in it, sent to a session that has never seen it
    /// (the app was relaunched, or the chat regenerated), is rendered by the template too.
    @Test(.enabled(if: ToolModelTests.toolModel != nil))
    func aStoredToolRoundTripIsRenderedForAFreshConversation() async throws {
        let model = try #require(ToolModelTests.toolModel)
        let call = ToolCall(id: "call_1", name: "get_weather", arguments: ["city": "Oslo"])
        let history = [
            ChatMessage(role: .user, content: "What is the weather in Oslo?"),
            ChatMessage(role: .assistant, content: "", toolCalls: [call]),
            result(of: call, "Minus 3 degrees Celsius, snowing."),
        ]

        let reply = try await ask(history, conversation: UUID(), tools: [ToolModelTests.weather], model: model)
        note("stored round trip", reply.metrics)
        #expect(reply.metrics.promptTokensCached == 0)
        #expect(reply.toolCalls.isEmpty)
        #expect(reply.text.contains("3"))
    }

    @Test(.enabled(if: ToolModelTests.thinkingModel != nil))
    func aThinkingModelThinksCallsAToolAndCarriesOn() async throws {
        let model = try #require(ToolModelTests.thinkingModel)
        let conversation = UUID()
        let tools = [ToolModelTests.weather]
        let question = ChatMessage(role: .user, content: "What is the weather in Paris right now?")

        let first = try await ask([question], conversation: conversation, tools: tools, maxTokens: 512, model: model)
        note("thinking model step 1", first.metrics)
        ModelTests.note(
            "thinking model: \(first.thinking.count) characters of thinking, \(first.toolCalls.count) tool calls, "
                + "\(first.rejected.count) rejected, \(first.text.count) characters of text"
        )
        #expect(!first.thinking.isEmpty)
        let call = try #require(first.toolCalls.first)
        #expect(call.name == "get_weather")

        let answered = [question, first.message, result(of: call, "21 degrees Celsius and sunny.")]
        let second = try await ask(answered, conversation: conversation, tools: tools, maxTokens: 512, model: model)
        note("thinking model step 2", second.metrics)
        #expect(second.metrics.promptTokensCached > 0)
        #expect(second.text.contains("21"))
    }

    @Test(.enabled(if: ToolModelTests.modelWithoutTools != nil))
    func aModelWithoutToolSupportRefusesARequestWithTools() async throws {
        let model = try #require(ToolModelTests.modelWithoutTools)
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "What is the weather in Paris?")],
            settings: GenerationSettings(maxTokens: 32),
            tools: [ToolModelTests.weather]
        )

        let events = await allEvents(ToolModelTests.service.generate(request, using: model))

        // Refused before anything is loaded, with an explanation, not answered without tools.
        #expect(events == [.failed(.toolsNotSupported, nil)])
        #expect(InferenceError.toolsNotSupported.userMessage.contains("cannot use tools"))
    }
}
