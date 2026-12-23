import AppCore
import Foundation
import Testing

@testable import Inference

/// A released Inkling 2 Mini through the app's engine: the models `Inkling2Model` was
/// written for.
///
/// Off by default and separate from `make test-model`, because loading one reads 17 GB
/// into memory. Run it with
/// `LOCALAGENT_INKLING2_TESTS=1 swift test -c release -Xswiftc -enable-testing --filter Inkling2ModelTests`.
/// It is skipped when the model is not in the Hugging Face cache.
/// `LOCALAGENT_INKLING2_MODEL` selects another local Inkling 2 repository.
enum Inkling2ModelFixture {
    static let isEnabled = ProcessInfo.processInfo.environment["LOCALAGENT_INKLING2_TESTS"] == "1"

    static let model: ModelDescriptor? = {
        let repository =
            ProcessInfo.processInfo.environment["LOCALAGENT_INKLING2_MODEL"]
            ?? "mlx-community/Inkling-2-Mini-oQ4e-mtp"
        var model = ModelTests.descriptor(of: repository, supportsTools: true)
        // The config states the longest input for the language model, under `text_config`.
        model?.contextLength = 1_048_576
        return model
    }()

    static let engine = ModelTests.makeEngine()
    static let service = InferenceService(engine: engine, idleUnloadInterval: nil)
}

@Suite(.enabled(if: Inkling2ModelFixture.isEnabled && Inkling2ModelFixture.model != nil), .serialized)
struct Inkling2ModelTests {
    struct Reply {
        var text: String
        var thinking: String
        var toolCalls: [ToolCall]
        var metrics: GenerationMetrics
    }

    static let weatherTool = ToolSpec(
        name: "get_weather",
        description: "Get the current weather for a city.",
        parameters: [
            "type": "object",
            "properties": ["city": ["type": "string", "description": "The city's name."]],
            "required": ["city"],
        ]
    )

    func ask(
        _ messages: [ChatMessage],
        conversation: UUID = UUID(),
        tools: [ToolSpec] = [],
        maxTokens: Int = 1500
    ) async throws -> Reply {
        let model = try #require(Inkling2ModelFixture.model)
        let request = GenerationRequest(
            conversationID: conversation,
            messages: messages,
            settings: GenerationSettings(temperature: 0, maxTokens: maxTokens, seed: 1),
            tools: tools
        )
        var reply = Reply(text: "", thinking: "", toolCalls: [], metrics: GenerationMetrics())
        var finished = false
        for await event in Inkling2ModelFixture.service.generate(request, using: model) {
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
        // None of the model's own markup reaches the app.
        #expect(!reply.text.contains("<|") && !reply.thinking.contains("<|"))
        ModelTests.note(
            "\(reply.metrics.promptTokens) prompt tokens (\(reply.metrics.promptTokensCached) cached) at "
                + "\(Int(reply.metrics.promptTPS ?? 0)) tok/s, ttft \(Int(reply.metrics.ttftMs ?? 0)) ms, "
                + "\(reply.metrics.outputTokens) output tokens at "
                + String(format: "%.1f", reply.metrics.generationTPS ?? 0) + " tok/s, "
                + "load \(Int(reply.metrics.loadMs ?? 0)) ms, "
                + "MLX peak \((reply.metrics.peakMemoryBytes ?? 0) >> 20) MiB, "
                + "footprint \(ModelTests.physicalFootprint >> 20) MiB"
        )
        ModelTests.note("thinking: \(reply.thinking.prefix(300).debugDescription)")
        ModelTests.note("answer: \(reply.text.prefix(600).debugDescription)")
        return reply
    }

    @Test func answersAQuestion() async throws {
        let reply = try await ask(
            [ChatMessage(role: .user, content: "What is the capital of France? Answer with the city's name only.")]
        )
        #expect(reply.text.contains("Paris"))
        #expect(reply.metrics.stopReason == .end)
    }

    /// A follow-up turn takes the earlier one from the prompt cache: the reply the model
    /// wrote, shown to it again through its chat template, is the same tokens.
    @Test func continuesAConversationFromItsCache() async throws {
        let conversation = UUID()
        let question = ChatMessage(
            role: .user,
            content: "Name one prime number between 20 and 30. Reply with the number only."
        )
        let first = try await ask([question], conversation: conversation)
        #expect(first.text.contains("23") || first.text.contains("29"))

        let second = try await ask(
            [
                question,
                ChatMessage(role: .assistant, content: first.text),
                ChatMessage(role: .user, content: "Now the other one. Reply with the number only."),
            ],
            conversation: conversation
        )
        #expect(second.text.contains("23") || second.text.contains("29"))
        #expect(second.text != first.text)
        // Everything before the new question: the first prompt and the whole first reply.
        #expect(second.metrics.promptTokensCached >= first.metrics.promptTokens + first.metrics.outputTokens - 2)
    }

    /// A prompt ten times longer than the 1,024 tokens most layers attend to, and longer
    /// than the 8,192 after which the others scale their queries, with one fact to find in
    /// the middle of it.
    ///
    /// The prompt says outright that the log states the code. Asked only "what is the
    /// code?", these models suspect a puzzle in the log's regular entries and, decoding
    /// greedily as here, deliberate for thousands of tokens: the reference took 1,861 with
    /// the oQ8 model, and this port had not finished after 6,000.
    @Test func findsAFactInALongPrompt() async throws {
        var lines = (0..<560).map { "Entry \($0): the reading at station \($0 * 7 % 311) was \($0 * 13 % 97) units." }
        lines.insert("Entry X: the access code for the archive room is 7391-MAGNOLIA.", at: 250)
        let prompt =
            "Here is a log. One of its entries states the access code for the archive room.\n\n"
            + lines.joined(separator: "\n")
            + "\n\nWhat access code does the log state? Reply with the code only."
        let reply = try await ask([ChatMessage(role: .user, content: prompt)], maxTokens: 3000)
        #expect(reply.metrics.promptTokens > 8192)
        #expect(reply.text.contains("7391-MAGNOLIA"))
    }

    /// How much of a long prompt has been read is reported as the model reads it, chunk by
    /// chunk, before anything else of the response, and ends at the whole prompt.
    @Test func reportsHowMuchOfALongPromptIsRead() async throws {
        let model = try #require(Inkling2ModelFixture.model)
        let lines = (0..<200).map { "Entry \($0): the reading at station \($0 * 7 % 311) was \($0 * 13 % 97) units." }
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [
                ChatMessage(
                    role: .user,
                    content: lines.joined(separator: "\n")
                        + "\n\nHow many entries are there? Reply with the number only."
                )
            ],
            settings: GenerationSettings(temperature: 0, maxTokens: 16, seed: 1)
        )
        let clock = ContinuousClock()
        var events: [(event: GenerationEvent, at: ContinuousClock.Instant)] = []
        for await event in Inkling2ModelFixture.service.generate(request, using: model) {
            events.append((event, clock.now))
        }

        let start = try #require(events.firstIndex { $0.event == .started })
        let output = try #require(
            events.firstIndex {
                switch $0.event {
                case .text, .thinking, .progress: true
                default: false
                }
            }
        )
        let readings = events[start..<output].compactMap { item -> (Double, Duration)? in
            guard case .reading(let fraction) = item.event else { return nil }
            return (fraction, item.at - events[start].at)
        }
        func seconds(_ duration: Duration) -> String {
            String(
                format: "%.2f s",
                Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            )
        }
        let reported = readings.map { String(format: "%.2f", $0.0) + " at " + seconds($0.1) }
        ModelTests.note(
            "read \(reported.joined(separator: ", ")); first token at \(seconds(events[output].at - events[start].at))"
        )
        #expect(readings.count >= 3, "A prompt of several chunks is reported chunk by chunk")
        #expect(readings.map(\.0) == readings.map(\.0).sorted())
        #expect(readings.last?.0 == 1)
        #expect(!events[output...].contains { if case .reading = $0.event { true } else { false } })
    }

    /// The model calls a tool in its own syntax, is shown the result, and answers from it.
    @Test func callsAToolAndUsesItsResult() async throws {
        let conversation = UUID()
        let question = ChatMessage(role: .user, content: "What is the weather in Lisbon right now? Use the tool.")
        let first = try await ask([question], conversation: conversation, tools: [Self.weatherTool])
        let call = try #require(first.toolCalls.first)
        #expect(call.name == "get_weather")
        #expect(call.arguments["city"] == .string("Lisbon"))
        ModelTests.note("tool call: \(call)")
        // The session's tools reach the template round the library's reading of the reply
        // (`Inkling2ToolRoute`); a count of the prompt hands them over directly. The prompt
        // the session processed is the one counted.
        let counted = try await Inkling2ModelFixture.engine.promptTokenCount(
            for: GenerationRequest(
                conversationID: UUID(),
                messages: [question],
                settings: GenerationSettings(),
                tools: [Self.weatherTool]
            ),
            using: try #require(Inkling2ModelFixture.model).ref
        )
        #expect(first.metrics.promptTokens == counted)
        #expect(first.metrics.promptTokensCached == 0)

        let weather = "Fog, 14 degrees Celsius, wind 31 km/h."
        let second = try await ask(
            [
                question,
                ChatMessage(role: .assistant, content: first.text, toolCalls: [call]),
                ChatMessage(
                    role: .tool,
                    content: weather,
                    toolResult: ToolResult(callID: call.id, toolName: call.name, content: weather)
                ),
            ],
            conversation: conversation,
            tools: [Self.weatherTool]
        )
        #expect(second.toolCalls.isEmpty)
        #expect(second.text.contains("14"))
        #expect(second.text.localizedCaseInsensitiveContains("fog"))
        #expect(second.metrics.promptTokensCached >= first.metrics.promptTokens + first.metrics.outputTokens - 2)
    }
}
