import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// A count is exact only for the tokenizer that made it. A response's counts are those of
/// the model that answered, which is the model its turn began with, whatever is selected
/// when it ends: the meter must word another model's count as an estimate in every order
/// of "another model is selected" and "the response ends" (docs/spec/ui.md, "Context meter").
@MainActor
@Suite("Context meter: another model selected while a response is on its way", .hangBackstop)
struct ContextMeterModelSwitchTests {
    private static let locale = Locale(identifier: "en_US")
    private static let big: ModelDescriptor = {
        var model = ModelDescriptor.fixture("mlx-community/Big-30B-4bit", revision: "b1g", bits: 4)
        model.contextLength = 32_768
        return model
    }()

    let harness = Harness(models: [.primary, ContextMeterModelSwitchTests.big])

    private func label(_ chat: ChatViewModel) -> String? {
        chat.contextMeter?.label(locale: Self.locale)
    }

    private func settle(_ chat: ChatViewModel) async {
        await chat.generationTask?.value
        await chat.saveTask?.value
        await chat.settingsTask?.value
    }

    @Test("Selected while the response waits for the model: its count is the other model's, and an estimate")
    func switchedWhileQueued() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        // The response is in line behind another chat's. It has no row yet.
        await run.emit(.queued)
        #expect(chat.phase == .waitingForModel)
        #expect(chat.messages.map(\.role) == [.user])

        chat.selectModel(Self.big)
        await run.emit(.started, .text("An answer."))
        await run.end(.finished(.fixture()))
        await settle(chat)

        // The first model answered, and counted. The selected one counts differently.
        #expect(harness.inference.calls.map(\.model.ref) == [ModelDescriptor.primary.ref])
        let meter = try #require(chat.contextMeter)
        #expect(meter.counted?.tokens == 1_536)
        #expect(!meter.isCountedBySelectedModel)
        #expect(meter.isEstimate)
        #expect(label(chat) == "about 1,536 of 32,768")
        #expect(meter.notes == [ContextMeter.otherModelNote])

        // Back on the model that counted, the number is exact again.
        chat.selectModel(.primary)
        #expect(label(chat) == "1,536 of 8,192")
        #expect(chat.contextMeter?.notes == [ContextMeter.countedNote])

        // And once the other model has answered, its own count is exact.
        chat.selectModel(Self.big)
        let next = harness.inference.enqueueRun()
        chat.send("Again")
        await next.emit(.started, .text("Another."))
        await next.end(
            .finished(
                GenerationMetrics(promptTokens: 1_700, outputTokens: 100, generationMs: 100, contextWindow: 32_768)
            )
        )
        await settle(chat)
        #expect(label(chat) == "1,800 of 32,768")
        chat.selectModel(.primary)
        #expect(label(chat) == "about 1,800 of 8,192")
        await settle(chat)
    }

    @Test("Selected while the model loads, while the response streams, and after it ended: an estimate each time")
    func everyOrder() async throws {
        // While the model is loading for the response.
        var (chat, _) = await harness.makeChat()
        var run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.loading(0.5))
        chat.selectModel(Self.big)
        await run.emit(.started, .text("An answer."))
        await run.end(.finished(.fixture()))
        await settle(chat)
        #expect(label(chat) == "about 1,536 of 32,768")

        // While the response is streaming.
        (chat, _) = await harness.makeChat()
        run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .text("An"))
        chat.selectModel(Self.big)
        await run.emit(.text(" answer."))
        await run.end(.finished(.fixture()))
        await settle(chat)
        #expect(label(chat) == "about 1,536 of 32,768")

        // After it ended.
        (chat, _) = await harness.makeChat()
        run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .text("An answer."))
        await run.end(.finished(.fixture()))
        await settle(chat)
        #expect(label(chat) == "1,536 of 8,192")
        chat.selectModel(Self.big)
        #expect(label(chat) == "about 1,536 of 32,768")
        await settle(chat)
    }

    @Test("Selected and selected back before the response ends: the count is the selected model's own")
    func switchedThereAndBack() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.queued)
        chat.selectModel(Self.big)
        chat.selectModel(.primary)
        await run.emit(.started, .text("An answer."))
        await run.end(.finished(.fixture()))
        await settle(chat)
        #expect(label(chat) == "1,536 of 8,192")
        #expect(chat.contextMeter?.notes == [ContextMeter.countedNote])
    }

    @Test("A response that failed part-way after another model was selected is measured as the other model's")
    func failedPartWay() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.queued)
        chat.selectModel(Self.big)
        await run.emit(.started, .text("Half an"))
        await run.end(.failed(.generationFailed(detail: "it broke"), .fixture(stopReason: .error)))
        await settle(chat)

        let meter = try #require(chat.contextMeter)
        #expect(meter.counted != nil)
        #expect(!meter.isCountedBySelectedModel)
        #expect(label(chat) == "about 1,536 of 32,768")
    }

    @Test("In a tool turn, a response made after another model was selected is still the turn's model's")
    func laterStepsOfAToolTurn() async throws {
        let fixture = try await ToolChat(
            [
                .calling(.write("notes.txt", "hello\n"), saying: "Writing.", promptTokens: 900),
                .reply("Done.", promptTokens: 1_000),
            ],
            models: [.tools, .vision]
        )
        let chat = fixture.chat
        await fixture.runUntilAsked()
        // The first response is in the transcript. The second has not been asked for.
        chat.selectModel(.vision)
        chat.answerPermission(.allowOnce)
        await settle(chat)

        #expect(chat.messages.last?.content == "Done.")
        #expect(await fixture.engine.requests.count == 2)
        let meter = try #require(chat.contextMeter)
        #expect(meter.counted?.promptTokens == 1_000)
        #expect(!meter.isCountedBySelectedModel, "The turn's model answered both steps")
        #expect(meter.isEstimate)
        #expect(meter.notes.first == ContextMeter.otherModelNote)
        // On the model that ran the turn the count is exact.
        chat.selectModel(.tools)
        #expect(chat.contextMeter?.isCountedBySelectedModel == true)
        await settle(chat)
    }

    @Test("A response put down to its model keeps it, whatever is selected around it")
    func theBasisKeepsWhoCounted() {
        let (first, second, third) = (
            ModelDescriptor.primary.ref, ModelDescriptor.secondary.ref, ModelDescriptor.tools.ref
        )
        let (response, earlier) = (UUID(), UUID())
        var basis = ContextMeter.Basis()
        basis.responseBegan(response, by: first)
        // Selected elsewhere while the conversation holds it: the earlier, unmarked message
        // is put down to the model that was selected, the marked response stays.
        basis.modelChanged(from: second, to: third, [earlier, response])
        #expect(basis.wasCounted(response, by: first))
        #expect(!basis.wasCounted(response, by: second))
        #expect(!basis.wasCounted(response, by: third))
        #expect(basis.wasCounted(earlier, by: second))
        // A response nobody marked (a chat that was just opened) is taken as the selected model's.
        #expect(basis.wasCounted(UUID(), by: third))
    }
}
