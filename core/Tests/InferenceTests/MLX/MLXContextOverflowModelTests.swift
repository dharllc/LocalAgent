import AppCore
import Foundation
import Testing

@testable import Inference

/// Context overflow against real weights: a conversation that outgrows a deliberately
/// small context window. Part of the same serialized, opt-in suite as the other model
/// tests (`LOCALAGENT_MODEL_TESTS=1`), so the model is loaded once.
extension MLXEngineModelTests {
    /// What one turn of the conversation did.
    struct Turn {
        var promptTokens: Int
        var promptTokensCached: Int
        var outputTokens: Int
        var promptMs: Double
        var wasTrimmed: Bool
    }

    @Test(.enabled(if: hasChatModel))
    func aConversationThatOutgrowsASmallWindowIsTrimmedAndCarriesOn() async throws {
        let model = try #require(ModelTests.chatModel)
        // The response cap matters: this model does not always emit its end token.
        var settings = settings(maxTokens: 40)
        settings.contextWindow = 768
        let budget = try #require(ContextBudget(settings: settings, modelContextLength: model.contextLength))
        #expect(budget.window == 768)
        #expect(budget.promptLimit == 728)
        // The test asks the engine for token counts itself, which needs the model in
        // memory. Whichever model test runs first is the one that loads it.
        _ = try await ask(
            [ChatMessage(role: .user, content: "Hi")],
            settings: self.settings(maxTokens: 1),
            model: model
        )

        let conversation = UUID()
        let system = ChatMessage(role: .system, content: "You are a terse assistant. Answer in one short sentence.")
        let filler = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 5)
        var history: [ChatMessage] = []
        var turns: [Turn] = []

        for index in 0..<14 {
            history.append(
                ChatMessage(
                    role: .user,
                    content: "Note \(index): the code is \(1000 + index * 111). \(filler)Reply OK."
                )
            )
            let request = GenerationRequest(
                conversationID: conversation,
                messages: [system] + history,
                settings: settings
            )
            // What the engine says this prompt is, asked before the turn runs.
            let counted = try await ModelTests.engine.promptTokenCount(for: request, using: model.ref)

            let events = await allEvents(ModelTests.service.generate(request, using: model))

            let last = try #require(events.last)
            guard case .finished(let metrics) = last else {
                Issue.record("turn \(index) did not finish: \(last)")
                return
            }
            var wasTrimmed = false
            for case .contextTrimmed(let first) in events {
                wasTrimmed = true
                // Leave out what was trimmed from now on, as the chat view model does.
                let kept = history.drop { $0.id != first }
                #expect(!kept.isEmpty, "the first message still included is one of the conversation's")
                #expect(kept.first?.role == .user)
                history = Array(kept)
            }
            let text = events.reduce(into: "") { text, event in
                if case .text(let part) = event { text += part }
            }
            history.append(ChatMessage(role: .assistant, content: text))
            turns.append(
                Turn(
                    promptTokens: metrics.promptTokens,
                    promptTokensCached: metrics.promptTokensCached,
                    outputTokens: metrics.outputTokens,
                    promptMs: metrics.promptMs ?? 0,
                    wasTrimmed: wasTrimmed
                )
            )
            ModelTests.note(
                "overflow turn \(index): counted \(counted), prompt \(metrics.promptTokens) "
                    + "(\(metrics.promptTokensCached) cached, \(Int(metrics.promptMs ?? 0)) ms), "
                    + "out \(metrics.outputTokens), trimmed \(wasTrimmed)"
            )

            // Generation still succeeds, and the prompt and the response stay in the window.
            #expect(metrics.outputTokens > 0)
            #expect(metrics.contextWindow == 768)
            #expect(metrics.promptTokens <= budget.promptLimit)
            #expect(metrics.promptTokens + metrics.outputTokens <= budget.window)
            if wasTrimmed {
                // A trim brings the prompt down to half its room, and restarts the cache.
                #expect(counted > budget.promptLimit)
                #expect(metrics.promptTokens <= budget.trimTarget)
                #expect(metrics.promptTokensCached == 0)
            } else {
                // The engine's count is the prompt the library then processed, exactly.
                #expect(counted == metrics.promptTokens)
            }
            // What the engine was given is what the caller now holds.
            let sent = try #require(ModelTests.engine.requests(of: conversation).last)
            #expect(sent.messages.count == 1 + history.count - 1)
            #expect(sent.messages.first == system)
            #expect((sent.settings.maxTokens ?? .max) <= 40)
        }

        // The window was outgrown, more than once, and not on every turn: between two
        // trims the prompt cache is reused again.
        let trimmedTurns = turns.indices.filter { turns[$0].wasTrimmed }
        #expect(trimmedTurns.count >= 2)
        #expect(trimmedTurns.count <= turns.count / 2)
        #expect(zip(trimmedTurns, trimmedTurns.dropFirst()).allSatisfy { $1 - $0 >= 2 })
        for index in trimmedTurns where index + 1 < turns.count {
            #expect(turns[index + 1].promptTokensCached >= turns[index].promptTokens)
        }
        ModelTests.note("overflow: trimmed on turns \(trimmedTurns) of \(turns.count)")
        // How often the service had to count for itself; the test's own count before each
        // turn is not among these. A trim takes several counts, and in a window this small
        // the service's cheap upper bound is seldom enough to skip the count on other turns.
        let counts = ModelTests.engine.counts(of: conversation).count - turns.count
        ModelTests.note("overflow: the service counted \(counts) prompts over \(turns.count) turns")
        // The first turn has nothing to go on and is always counted; the turn after it is
        // far from the limit and is not.
        #expect(counts >= trimmedTurns.count * 2 + 1)
        #expect(counts < turns.count * 2)
    }

    @Test(.enabled(if: hasChatModel))
    func aMessageThatCannotFitTheWindowFailsWithoutBeingSent() async throws {
        let model = try #require(ModelTests.chatModel)
        var settings = settings(maxTokens: 16)
        settings.contextWindow = 64
        let conversation = UUID()
        let long = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 20)
        let request = GenerationRequest(
            conversationID: conversation,
            messages: [ChatMessage(role: .user, content: long)],
            settings: settings
        )

        let events = await allEvents(ModelTests.service.generate(request, using: model))

        guard case .failed(.promptTooLong(let promptTokens, let limit), nil) = events.last else {
            Issue.record("expected the message to be refused as too long, got \(String(describing: events.last))")
            return
        }
        #expect(limit == 48)
        #expect(promptTokens > limit)
        #expect(!events.contains(.started))
        #expect(ModelTests.engine.requests(of: conversation).isEmpty)
        ModelTests.note("too long: \(promptTokens) tokens against room for \(limit)")
    }
}
