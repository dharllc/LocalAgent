import AppCore
import AppKit
import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("ChatViewModel", .hangBackstop)
struct ChatViewModelTests {
    let harness = Harness()

    // MARK: The happy path

    @Test("A response that is still arriving can be copied")
    func copyWhileStreaming() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Write a haiku about memory.")
        await run.emit(.started, .text("Pages fill the cache"))
        harness.ticker.tick()
        let reply = try #require(chat.messages.last)
        #expect(reply.isStreaming)
        #expect(chat.canCopy(reply))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }

    @Test("A full exchange: thinking, text, live speed, metrics, persistence")
    func happyPath() async throws {
        let stored = Chat(systemPrompt: "Be brief.", settings: .init(maxTokens: 99))
        let store = FakeChatStore(mode: .persisted, chat: stored, log: harness.log)
        let model = ModelDescriptor.fixture(defaults: .init(temperature: 0.2, topK: 40))
        let (chat, _) = await harness.makeChat(store: store, selecting: nil)
        harness.catalog.setModels([model])
        chat.picker.refresh()
        await chat.picker.refreshTask?.value
        chat.selectModel(model)
        await chat.saveTask?.value
        harness.reader.setSpeeds([model.ref.analyticsKey: 48.2])

        let run = harness.inference.enqueueRun()
        chat.draft = "  What is 2 + 2?  "
        #expect(chat.canSend)
        chat.send()
        #expect(chat.draft.isEmpty)
        #expect(chat.phase == .preparing)
        #expect(chat.isBusy)
        #expect(!chat.canSend)

        await run.emit(.started)
        // The response has begun with nothing to show: it stays out of the transcript, and
        // the line after the question says that the model is reading it.
        #expect(chat.phase == .reading(nil))
        #expect(chat.footer == .reading(nil))
        #expect(chat.messages.count == 2)
        let reply = try #require(chat.messages.last)
        #expect(chat.unshownResponseID == reply.id)
        #expect(chat.transcriptMessages.map(\.role) == [.user])
        #expect(reply.role == .assistant)
        #expect(reply.isStreaming)
        #expect(!reply.hasOutput)
        #expect(chat.statsLine(for: reply) == nil)
        #expect(!chat.canRegenerate(reply))

        await run.emit(.reading(0.4))
        #expect(chat.footer == .reading(0.4))

        await run.emit(.thinking("Let me add."), .text("2 + 2 "), .text("= 4"))
        #expect(reply.content.isEmpty, "Nothing reaches the screen before the frame tick")
        #expect(chat.footer == .reading(0.4), "Reading, until there is something to show")
        harness.ticker.tick()
        #expect(reply.thinking == "Let me add.")
        #expect(reply.content == "2 + 2 = 4")
        // The response takes the line's place.
        #expect(chat.phase == .generating)
        #expect(chat.footer == .none)
        #expect(chat.unshownResponseID == nil)
        #expect(chat.transcriptMessages.map(\.role) == [.user, .assistant])

        await run.emit(.progress(GenerationProgress(outputTokens: 12, tokensPerSecond: 51.5)))
        #expect(reply.liveTokensPerSecond == 51.5)
        #expect(chat.liveSpeed(for: reply)?.contains("51.5") == true)

        let metrics = GenerationMetrics.fixture()
        await run.end(.finished(metrics))
        await chat.generationTask?.value

        #expect(chat.phase == .idle)
        #expect(!reply.isStreaming)
        #expect(reply.status == .complete)
        #expect(reply.metrics == metrics)
        #expect(reply.liveTokensPerSecond == nil)
        #expect(chat.liveSpeed(for: reply) == nil)
        #expect(chat.canRegenerate(reply))
        #expect(chat.footer == .none)

        // The request: system prompt first, the whole history, settings resolved in spec order.
        let call = try #require(harness.inference.calls.first)
        #expect(call.model == model)
        #expect(call.request.conversationID == stored.id)
        #expect(call.request.messages.map(\.role) == [.system, .user])
        #expect(call.request.messages.map(\.content) == ["Be brief.", "What is 2 + 2?"])
        #expect(call.request.settings == GenerationSettings(temperature: 0.2, topP: 0.95, topK: 40, maxTokens: 99))

        // One metrics row, linked one way from the message.
        let record = try #require(harness.recorder.records.first)
        #expect(harness.recorder.records.count == 1)
        #expect(record.id == reply.generationID)
        #expect(record.modelRef == "mlx-community/Example-7B-8bit@abc123")
        #expect(record.engineVersion == "fake-engine 1.2.3")
        #expect(record.quantization == "8bit")
        #expect(record.anonymous == false)
        #expect(record.appVersion == "0.1-test")
        #expect(record.createdAt == Harness.now)
        #expect(record.metrics == metrics)

        // Both messages were saved; the metrics row was written before the message that points at it.
        let saved = store.storedMessages
        #expect(saved.map(\.role) == [.user, .assistant])
        #expect(saved.last?.content == "2 + 2 = 4")
        #expect(saved.last?.thinking == "Let me add.")
        #expect(saved.last?.generationID == record.id)
        #expect(saved.last?.status == .complete)
        let recordIndex = try #require(harness.log.index(of: "recorder.record"))
        #expect(harness.log.all.lastIndex(of: "store.append")! > recordIndex)

        // The picker's averages were refreshed after the response was recorded.
        #expect(chat.picker.speeds[model.ref.analyticsKey] == 48.2)
    }

    @Test("A second turn sends the whole history")
    func secondTurn() async throws {
        let (chat, store) = await harness.makeChat()
        await exchange(chat, "First", reply: "One")
        await exchange(chat, "Second", reply: "Two")

        let request = try #require(harness.inference.calls.last?.request)
        #expect(request.messages.map(\.content) == ["First", "One", "Second"])
        #expect(request.messages.map(\.role) == [.user, .assistant, .user])
        #expect(store.storedMessages.map(\.content) == ["First", "One", "Second", "Two"])
        #expect(harness.recorder.records.count == 2)
        #expect(chat.scrollToBottomToken == 2)
        // Metadata is saved after the first message only, unless it changes.
        #expect(store.calls.filter { $0 == .updateChat }.count == 2)
    }

    // MARK: Reading the prompt

    @Test("A prompt read in one go shows no bar; one read in parts shows how far the model has got")
    func readingProgress() async {
        let (chat, _) = await harness.makeChat()
        let first = harness.inference.enqueueRun()
        chat.send("Hello")
        await first.emit(.started, .reading(1))
        #expect(chat.footer == .reading(nil))
        await first.end(.finished(.fixture()))
        await chat.generationTask?.value

        let second = harness.inference.enqueueRun()
        chat.send("Again")
        await second.emit(.started, .reading(0.5))
        #expect(chat.phase == .reading(0.5))
        #expect(chat.footer == .reading(0.5))
        await second.emit(.reading(1))
        #expect(chat.footer == .reading(1))
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.footer == .none)
    }

    @Test("A response is shown once it has something to show, a live speed included")
    func shownWithALiveSpeed() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .progress(GenerationProgress(outputTokens: 1, tokensPerSecond: nil)))
        #expect(chat.footer == .reading(nil), "A first token with no speed yet has nothing to show")
        #expect(chat.transcriptMessages.count == 1)

        await run.emit(.progress(GenerationProgress(outputTokens: 9, tokensPerSecond: 36)))
        #expect(chat.phase == .generating)
        #expect(chat.footer == .none)
        let reply = try #require(chat.transcriptMessages.last)
        #expect(reply.role == .assistant)
        #expect(chat.liveSpeed(for: reply) != nil)
        // A report about the prompt that comes once the response is under way changes nothing.
        await run.emit(.reading(0.5))
        #expect(chat.phase == .generating)

        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }

    @Test("Stopped while the prompt is read: the line goes, and no empty response is left behind")
    func stoppedWhileReading() async {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .reading(0.3))
        chat.stop()
        await run.end(.finished(.fixture(stopReason: .cancelled)))
        await chat.generationTask?.value

        #expect(chat.phase == .idle)
        #expect(chat.unshownResponseID == nil)
        #expect(chat.messages.map(\.role) == [.user])
        #expect(chat.footer == .unanswered)
        #expect(store.storedMessages.map(\.role) == [.user])
    }

    @Test("A response that ends with nothing to show takes its place all the same, and says so")
    func emptyResponseIsShown() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started)
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        let reply = try #require(chat.transcriptMessages.last)
        #expect(reply.role == .assistant)
        #expect(chat.placeholder(for: reply) == ChatViewModel.emptyResponse)
        #expect(chat.footer == .none)
    }

    @Test("What the line says while the model reads the prompt")
    func readingText() {
        #expect(ChatViewModel.readingText(nil) == "Reading the prompt…")
        let percent = 0.456.formatted(.percent.precision(.fractionLength(0)))
        #expect(ChatViewModel.readingText(0.456) == "Reading the prompt… \(percent)")
        #expect(ChatViewModel.readingLabel == "Reading the prompt")
    }

    // MARK: Waiting and loading

    @Test("Queued and loading phases are shown, and progress is clamped")
    func queuedAndLoading() async {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        #expect(chat.footer == .preparing)

        await run.emit(.queued)
        #expect(chat.phase == .waitingForModel)
        #expect(chat.footer == .waitingForModel)
        #expect(chat.loadingProgress == nil)

        await run.emit(.loading(0.25))
        #expect(chat.phase == .loadingModel(0.25))
        #expect(chat.footer == .loadingModel(0.25))
        #expect(chat.loadingProgress == 0.25)
        await run.emit(.loading(1.7))
        #expect(chat.loadingProgress == 1)
        await run.emit(.loading(-3))
        #expect(chat.loadingProgress == 0)
        #expect(chat.messages.count == 1, "No response row before generation starts")

        // The composer stays usable while the model loads: what is sent now waits in the
        // queue (`MessageQueueTests`), and nothing more is asked of the model yet.
        chat.draft = "next"
        #expect(!chat.canSend)
        chat.send()
        #expect(chat.draft.isEmpty)
        #expect(chat.queuedMessages.map(\.text) == ["next"])
        #expect(harness.inference.calls.count == 1)
        chat.removeQueued(chat.queuedMessages[0].id)

        await run.emit(.started, .text("Hi"))
        await run.end(.finished(.fixture(loadMs: 2100)))
        await chat.generationTask?.value
        #expect(chat.messages.last?.content == "Hi")
        #expect(chat.messages.last?.metrics?.loadMs == 2100)
    }

    // MARK: Cancelling

    @Test("Stopping mid-stream keeps the partial text and records the metrics")
    func cancelMidStream() async throws {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Tell me a story")
        await run.emit(.started, .text("Once upon"))

        chat.stop()
        await chat.stopTask?.value
        #expect(harness.inference.cancelled == [chat.chat.id])

        await run.end(.finished(.fixture(outputTokens: 3, stopReason: .cancelled)))
        await chat.generationTask?.value

        let reply = try #require(chat.messages.last)
        #expect(reply.content == "Once upon", "Pending text is flushed before the terminal event")
        #expect(reply.status == .cancelled)
        #expect(!reply.isStreaming)
        #expect(chat.statsLine(for: reply)?.hasSuffix("stopped") == true)
        #expect(harness.recorder.records.count == 1)
        #expect(harness.recorder.records.first?.metrics.stopReason == .cancelled)
        #expect(store.storedMessages.last?.status == .cancelled)
        #expect(store.storedMessages.last?.content == "Once upon")
        #expect(chat.phase == .idle)
    }

    @Test("Cancelling while queued records nothing and leaves no empty response")
    func cancelWhileQueued() async throws {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.queued)
        chat.stop()
        await chat.stopTask?.value
        await run.end(.finished(GenerationMetrics(stopReason: .cancelled)))
        await chat.generationTask?.value

        #expect(harness.recorder.records.isEmpty)
        #expect(chat.messages.map(\.role) == [.user])
        #expect(store.storedMessages.map(\.role) == [.user])
        #expect(chat.generationError == nil)
        #expect(chat.footer == .unanswered)

        // The unanswered message can be answered without retyping it.
        let second = harness.inference.enqueueRun()
        chat.regenerate()
        await second.emit(.started, .text("Hi"))
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(store.calls.contains(.removeMessages) == false)
        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
        #expect(harness.inference.calls.last?.request.messages.map(\.content) == ["Hello"])
    }

    @Test("Stopping after the start but before any output records metrics and leaves no empty response")
    func cancelBeforeOutput() async {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started)
        #expect(chat.messages.count == 2)
        await run.end(.finished(GenerationMetrics(stopReason: .cancelled)))
        await chat.generationTask?.value

        #expect(harness.recorder.records.count == 1)
        #expect(chat.messages.map(\.role) == [.user])
        #expect(store.storedMessages.map(\.role) == [.user])
    }

    @Test("Stop pressed before the request has gone out means it is never sent")
    func stopBeforeRequest() async {
        let (chat, store) = await harness.makeChat()
        chat.send("Hello")
        chat.stop()
        await chat.generationTask?.value
        await chat.stopTask?.value

        #expect(harness.inference.calls.isEmpty)
        #expect(store.storedMessages.map(\.content) == ["Hello"])
        #expect(chat.footer == .unanswered)
        #expect(chat.phase == .idle)

        // The next turn is not affected.
        let run = harness.inference.enqueueRun()
        chat.regenerate()
        await run.emit(.started, .text("Hi"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
        #expect(harness.inference.cancelled.count == 1)
    }

    @Test("Stop pressed while the request is on its way is repeated once the service responds")
    func stopRepeated() async {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await eventually { self.harness.inference.calls.count == 1 }
        chat.stop()
        await chat.stopTask?.value
        await run.emit(.loading(0.1))
        #expect(harness.inference.cancelled.count == 2)
        await run.end(.finished(GenerationMetrics(stopReason: .cancelled)))
        await chat.generationTask?.value
        #expect(harness.inference.cancelled.count == 2)
        #expect(harness.recorder.records.isEmpty)
    }

    @Test("Stop does nothing when idle")
    func stopWhenIdle() async {
        let (chat, _) = await harness.makeChat()
        chat.stop()
        #expect(chat.stopTask == nil)
        #expect(harness.inference.cancelled.isEmpty)
    }

    // MARK: Failures

    @Test("A failure before any text shows an inline error with retry and no empty response")
    func failureBeforeText() async throws {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.loading(0.5))
        let error = InferenceError.loadFailed(detail: "weights.safetensors")
        await run.end(.failed(error, nil))
        await chat.generationTask?.value

        #expect(chat.generationError == error.userMessage)
        #expect(chat.footer == .error(error.userMessage))
        #expect(chat.messages.map(\.role) == [.user])
        #expect(harness.recorder.records.isEmpty)
        #expect(store.storedMessages.count == 1)
        #expect(chat.phase == .idle)

        // Retry runs the same turn again and clears the error.
        let second = harness.inference.enqueueRun()
        chat.retry()
        #expect(chat.generationError == nil)
        await second.emit(.started, .text("Hi"))
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
        #expect(harness.inference.calls.count == 2)
        #expect(harness.inference.calls.last?.request.messages.map(\.content) == ["Hello"])
    }

    @Test("A failure after the start but before any text records its metrics and shows no empty response")
    func failureAfterStartWithoutText() async {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started)
        await run.end(.failed(.generationFailed(detail: "boom"), .fixture(outputTokens: 0, stopReason: .error)))
        await chat.generationTask?.value

        #expect(chat.messages.map(\.role) == [.user])
        #expect(chat.generationError != nil)
        #expect(harness.recorder.records.count == 1)
        #expect(store.storedMessages.count == 1)
    }

    @Test("A failure mid-stream keeps the partial text, marks it interrupted, and can be retried")
    func failureAfterText() async throws {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .text("Partial ans"))
        let error = InferenceError.generationFailed(detail: "out of memory")
        let metrics = GenerationMetrics.fixture(outputTokens: 4, stopReason: .error)
        await run.end(.failed(error, metrics))
        await chat.generationTask?.value

        let partial = try #require(chat.messages.last)
        #expect(partial.content == "Partial ans")
        #expect(partial.status == .interrupted)
        #expect(partial.errorDescription == error.userMessage)
        #expect(partial.metrics == metrics)
        #expect(chat.generationError == nil, "The error is on the message, not floating")
        #expect(chat.statsLine(for: partial)?.hasSuffix("interrupted") == true)
        #expect(harness.recorder.records.count == 1)
        #expect(partial.generationID == harness.recorder.records.first?.id)
        #expect(store.storedMessages.last?.status == .interrupted)
        #expect(store.storedMessages.last?.errorDescription == error.userMessage)
        #expect(chat.canRegenerate(partial))

        let second = harness.inference.enqueueRun()
        chat.retry()
        await second.emit(.started, .text("Full answer"))
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.messages.map(\.content) == ["Hello", "Full answer"])
        #expect(store.storedMessages.map(\.content) == ["Hello", "Full answer"])
        #expect(harness.inference.calls.last?.request.messages.map(\.content) == ["Hello"])
    }

    @Test("A mid-stream failure without metrics still keeps the partial text")
    func failureAfterTextWithoutMetrics() async throws {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.text("Half"))
        await run.end(.failed(.generationFailed(detail: "x"), nil))
        await chat.generationTask?.value

        let partial = try #require(chat.messages.last)
        #expect(partial.status == .interrupted)
        #expect(partial.generationID == nil)
        #expect(harness.recorder.records.isEmpty)
        #expect(store.storedMessages.last?.content == "Half")
    }

    @Test("A stream that ends with no terminal event is treated as a failure")
    func streamEndsEarly() async {
        let (chat, _) = await harness.makeChat()
        // Nothing scripted: the fake's stream finishes immediately.
        chat.send("Hello")
        await chat.generationTask?.value

        #expect(chat.generationError?.contains("ended early") == true)
        #expect(chat.phase == .idle)
        #expect(chat.messages.count == 1)
    }

    @Test("Events after the terminal event are ignored")
    func eventsAfterTerminal() async throws {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .text("Done"), .finished(.fixture()), .text(" extra"), .finished(.fixture()))
        run.finish()
        await chat.generationTask?.value

        #expect(chat.messages.last?.content == "Done")
        #expect(harness.recorder.records.count == 1)
        #expect(store.storedMessages.count == 2)
        #expect(!harness.ticker.hasPending)
    }

    @Test("A plain chat offers no tools, and a tool call a model writes anyway is neither run nor shown")
    func toolCallsInAPlainChat() async throws {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("What is in this folder?")
        let call = ToolCall(id: "call-1", name: "list_files")
        let refused = RejectedToolCall(id: "call-2", reason: .malformed, toolName: "read_file")
        await run.emit(
            .started,
            .text("I cannot look, "),
            .toolCallDraft(ToolCallDraft(name: "list_files")),
            .toolCall(call),
            .rejectedToolCall(refused)
        )
        harness.ticker.tick()
        #expect(chat.phase == .generating)
        #expect(chat.messages.last?.toolCalls.isEmpty == true, "a call being written is not shown either")

        await run.emit(.text("but I can guess."))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        // The request offered nothing to call.
        #expect(harness.inference.calls.first?.request.tools.isEmpty == true)
        // The response carried on and was saved as an ordinary reply.
        let reply = try #require(chat.messages.last)
        #expect(reply.content == "I cannot look, but I can guess.")
        #expect(reply.status == .complete)
        #expect(chat.messages.count == 2)
        #expect(chat.phase == .idle)
        let saved = try #require(store.storedMessages.last)
        #expect(saved.toolCalls.isEmpty)
        #expect(saved.toolResult == nil)
        #expect(store.storedMessages.map(\.role) == [.user, .assistant])
        #expect(harness.recorder.records.count == 1)
    }

    @Test("A response reported as finished with an error stop reason is marked interrupted")
    func statusMapping() {
        #expect(ChatViewModel.status(for: .end) == .complete)
        #expect(ChatViewModel.status(for: .maxTokens) == .complete)
        #expect(ChatViewModel.status(for: .cancelled) == .cancelled)
        #expect(ChatViewModel.status(for: .error) == .interrupted)
    }

    // MARK: Regenerate and edit

    @Test("Regenerate replaces the last response")
    func regenerate() async throws {
        let (chat, store) = await harness.makeChat()
        await exchange(chat, "Question", reply: "First answer")
        let first = try #require(chat.messages.last)

        let run = harness.inference.enqueueRun()
        chat.regenerate()
        #expect(chat.isBusy)
        await run.emit(.started, .text("Second answer"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        #expect(chat.messages.map(\.content) == ["Question", "Second answer"])
        #expect(chat.messages.last?.id != first.id)
        #expect(store.storedMessages.map(\.content) == ["Question", "Second answer"])
        #expect(harness.inference.calls.last?.request.messages.map(\.content) == ["Question"])
        #expect(harness.recorder.records.count == 2, "Both responses were measured")
    }

    @Test("Regenerate does nothing on an empty chat or while busy")
    func regenerateIgnored() async {
        let (chat, _) = await harness.makeChat()
        chat.regenerate()
        #expect(chat.generationTask == nil)

        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started)
        chat.regenerate()
        chat.editAndResend("Other")
        chat.beginEdit()
        #expect(chat.editingMessageID == nil)
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(harness.inference.calls.count == 1)
    }

    @Test("Edit and resend replaces the last user message and everything after it")
    func editAndResend() async throws {
        let (chat, store) = await harness.makeChat()
        await exchange(chat, "First", reply: "One")
        await exchange(chat, "Secnd", reply: "Two")
        let target = chat.messages[2]
        #expect(chat.canEdit(target))
        #expect(!chat.canEdit(chat.messages[0]))

        chat.beginEdit()
        #expect(chat.isEditing(target))
        #expect(chat.editDraft == "Secnd")
        chat.cancelEdit()
        #expect(!chat.isEditing(target))
        #expect(chat.editDraft.isEmpty)

        chat.beginEdit()
        chat.editDraft = "  Second  "
        let run = harness.inference.enqueueRun()
        chat.commitEdit()
        #expect(chat.editingMessageID == nil)
        await run.emit(.started, .text("Two again"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        #expect(chat.messages.map(\.content) == ["First", "One", "Second", "Two again"])
        #expect(store.storedMessages.map(\.content) == ["First", "One", "Second", "Two again"])
        #expect(harness.inference.calls.last?.request.messages.map(\.content) == ["First", "One", "Second"])
        #expect(chat.chat.title == "First", "The title is only set once")
    }

    @Test("Edit and resend ignores blank text and a chat with no user message")
    func editAndResendIgnored() async {
        let (chat, _) = await harness.makeChat()
        chat.editAndResend("Hello")
        chat.beginEdit()
        #expect(chat.editingMessageID == nil)
        #expect(chat.generationTask == nil)

        await exchange(chat, "First", reply: "One")
        chat.editAndResend("   ")
        #expect(harness.inference.calls.count == 1)
        #expect(chat.messages.count == 2)
    }

    // MARK: Models

    @Test("Selecting a model saves it on the chat and as the last model used")
    func selectModel() async {
        let (chat, store) = await harness.makeChat(selecting: nil)
        #expect(chat.selectedModel == nil)
        #expect(chat.modelButtonTitle == "Select Model")
        chat.picker.present()
        chat.selectModel(.secondary)
        await chat.saveTask?.value

        #expect(chat.selectedModel == .secondary)
        #expect(chat.modelButtonTitle == "Other-3B-4bit")
        #expect(chat.chat.modelRef == ModelDescriptor.secondary.ref)
        #expect(store.storedChat.modelRef == ModelDescriptor.secondary.ref)
        #expect(harness.preferences.lastModel == ModelDescriptor.secondary.ref)
        #expect(!chat.picker.isPresented)

        // An unavailable model cannot be selected.
        chat.selectModel(.unavailable)
        #expect(chat.selectedModel == .secondary)
    }

    @Test("Switching model mid-chat applies to the next turn")
    func switchModelMidChat() async {
        let (chat, _) = await harness.makeChat()
        await exchange(chat, "First", reply: "One")
        chat.selectModel(.secondary)
        await exchange(chat, "Second", reply: "Two")

        #expect(harness.inference.calls.map(\.model) == [.primary, .secondary])
        #expect(harness.inference.calls.last?.request.messages.map(\.content) == ["First", "One", "Second"])
        #expect(
            harness.recorder.records.map(\.modelRef) == [
                ModelDescriptor.primary.ref.analyticsKey, ModelDescriptor.secondary.ref.analyticsKey,
            ]
        )
        #expect(harness.recorder.records.last?.quantization == "4bit")
    }

    @Test("Return in the picker's search field selects the first match")
    func selectFirstMatch() async {
        let (chat, _) = await harness.makeChat(selecting: nil)
        chat.picker.searchText = "other"
        chat.selectFirstMatch()
        #expect(chat.selectedModel == .secondary)

        chat.picker.searchText = "no such model"
        chat.selectFirstMatch()
        #expect(chat.selectedModel == .secondary)
    }

    @Test("A new chat starts with the last model used, if it is still available")
    func lastModelUsed() async {
        harness.preferences.lastModel = ModelDescriptor.secondary.ref
        let (chat, store) = await harness.makeChat(selecting: nil)
        #expect(chat.selectedModel == .secondary)
        #expect(chat.chat.modelRef == nil, "Not committed until the chat is used")

        await exchange(chat, "Hello", reply: "Hi")
        #expect(store.storedChat.modelRef == ModelDescriptor.secondary.ref)

        harness.preferences.lastModel = ModelDescriptor.unavailable.ref
        let (other, _) = await harness.makeChat(selecting: nil)
        #expect(other.selectedModel == nil)

        harness.preferences.lastModel = nil
        #expect(other.selectedModel == nil)
    }

    @Test("A chat's saved model wins over the last model used, and follows a new revision")
    func savedModel() async {
        harness.preferences.lastModel = ModelDescriptor.secondary.ref
        var old = ModelDescriptor.primary.ref
        old.revision = "older-revision"
        let store = FakeChatStore(mode: .persisted, chat: Chat(modelRef: old))
        let (chat, _) = await harness.makeChat(store: store, selecting: nil)
        #expect(chat.selectedModel == .primary)

        let gone = FakeChatStore(mode: .persisted, chat: Chat(modelRef: ModelDescriptor.unavailable.ref))
        let (other, _) = await harness.makeChat(store: gone, selecting: nil)
        #expect(other.selectedModel == nil, "A chat whose model is gone does not silently switch")
    }

    @Test("Sending with no model selected says so instead of doing nothing")
    func noModelSelected() async {
        let (chat, store) = await harness.makeChat(selecting: nil)
        #expect(chat.composerNotice == nil)
        chat.draft = "Hello"
        chat.send()

        #expect(chat.composerNotice == ChatViewModel.noModelNotice)
        #expect(chat.draft == "Hello", "The text is not lost")
        #expect(chat.messages.isEmpty)
        #expect(store.storedMessages.isEmpty)
        #expect(chat.phase == .idle)

        chat.selectModel(.primary)
        #expect(chat.composerNotice == nil)
    }

    @Test("Regenerate and edit also need a model")
    func noModelForRegenerate() async {
        let message = ChatMessage(role: .user, content: "Hello")
        let store = FakeChatStore(mode: .persisted, messages: [message])
        let (chat, _) = await harness.makeChat(store: store, selecting: nil)
        #expect(chat.footer == .unanswered)

        chat.regenerate()
        #expect(chat.composerNotice == ChatViewModel.noModelNotice)
        chat.editAndResend("Hi")
        #expect(chat.messages.map(\.content) == ["Hello"])
        #expect(chat.generationTask == nil)
        #expect(harness.inference.calls.isEmpty)
    }

    @Test("A model with no chat template is flagged")
    func completionOnlyNotice() async {
        let base = ModelDescriptor.fixture("org/Base-Model", hasChatTemplate: false)
        harness.catalog.setModels([base])
        let (chat, _) = await harness.makeChat(selecting: base)
        #expect(chat.composerNotice == ChatViewModel.completionOnlyNotice)
    }

    // MARK: Titles

    @Test("A persisted chat is titled from its first message")
    func title() async {
        let (chat, store) = await harness.makeChat()
        #expect(chat.displayTitle == "New Chat")
        await exchange(chat, "  How do\tI   cook rice?\nSecond line", reply: "Boil it.")
        #expect(chat.chat.title == "How do I cook rice?")
        #expect(chat.displayTitle == "How do I cook rice?")
        #expect(store.storedChat.title == "How do I cook rice?")
        #expect(store.storedChat.updatedAt == Harness.now)

        await exchange(chat, "Another question", reply: "Another answer")
        #expect(store.storedChat.title == "How do I cook rice?")
    }

    @Test("Titles are truncated")
    func titleTruncation() {
        let long = String(repeating: "word ", count: 30)
        let title = ChatViewModel.title(from: long)
        #expect(title.count <= ChatViewModel.titleLimit + 1)
        #expect(title.hasSuffix("…"))
        #expect(!title.contains(" …"))
        #expect(ChatViewModel.title(from: "Short") == "Short")
        #expect(ChatViewModel.title(from: " \n ") == "")
    }

    @Test("An existing title is kept")
    func existingTitle() async {
        let store = FakeChatStore(mode: .persisted, chat: Chat(title: "Rice"))
        let (chat, _) = await harness.makeChat(store: store)
        await exchange(chat, "Something else", reply: "OK")
        #expect(store.storedChat.title == "Rice")
    }

    // MARK: Privacy modes

    @Test("An anonymous chat's record is flagged anonymous and the chat gets no title")
    func anonymousRecord() async throws {
        let (chat, store) = await harness.makeChat(mode: .anonymous)
        #expect(chat.isAnonymous)
        await exchange(chat, "Private question", reply: "Private answer")

        #expect(harness.recorder.records.first?.anonymous == true)
        #expect(chat.chat.title.isEmpty)
        #expect(store.storedChat.title.isEmpty)
        #expect(chat.displayTitle == "New Chat")
    }

    @Test("A persisted chat's record is not flagged anonymous")
    func persistedRecord() async {
        let (chat, _) = await harness.makeChat(mode: .persisted)
        #expect(!chat.isAnonymous)
        await exchange(chat, "Question", reply: "Answer")
        #expect(harness.recorder.records.first?.anonymous == false)
    }

    // MARK: Coalescing

    @Test("Many chunks between two frames become one update")
    func coalescing() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Count")
        await run.emit(.started)
        let reply = try #require(chat.messages.last)

        let changes = ChangeCounter()
        changes.observe {
            _ = reply.content
            _ = reply.thinking
        }

        for index in 0..<200 {
            await run.emit(.text("\(index) "))
        }
        #expect(harness.ticker.scheduleCalls == 200)
        #expect(harness.ticker.hasPending)
        #expect(reply.content.isEmpty)

        harness.ticker.tick()
        let expected = (0..<200).map { "\($0) " }.joined()
        #expect(reply.content == expected)
        #expect(!harness.ticker.hasPending)
        await eventually { changes.count >= 1 }
        #expect(changes.count == 1, "200 chunks, one change to observable state")

        // A tick with nothing buffered changes nothing.
        harness.ticker.tick()
        await run.emit(.thinking("hm"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(reply.content == expected)
        #expect(reply.thinking == "hm")
        #expect(harness.ticker.cancelCalls >= 1)
    }

    // MARK: Ignored input

    @Test("Blank input is ignored")
    func blankInput() async {
        let (chat, _) = await harness.makeChat()
        chat.draft = "  \n\t "
        #expect(!chat.canSend)
        chat.send()
        #expect(chat.send("") == false)
        #expect(chat.messages.isEmpty)
        #expect(chat.generationTask == nil)
        #expect(chat.draft == "  \n\t ")
    }

    @Test("Sending before the chat has loaded is ignored")
    func sendBeforeLoad() async {
        let chat = ChatViewModel(
            store: FakeChatStore(mode: .persisted),
            environment: harness.environment,
            picker: await harness.makePicker(),
            pasteboard: harness.pasteboard
        )
        #expect(chat.emptyState == nil)
        #expect(chat.send("Hello") == false)
        chat.start()
        chat.start()
        await chat.loadTask?.value
        #expect(chat.isLoaded)
        #expect(chat.emptyState == .freshChat)
    }

    // MARK: Loading

    @Test("A stored chat loads with its messages and metrics")
    func loadStored() async {
        let reply = ChatMessage(role: .assistant, content: "Hi", metrics: .fixture())
        let store = FakeChatStore(
            mode: .persisted,
            chat: Chat(title: "Greetings"),
            messages: [ChatMessage(role: .user, content: "Hello"), reply]
        )
        let (chat, _) = await harness.makeChat(store: store)
        #expect(chat.displayTitle == "Greetings")
        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
        #expect(chat.messages.last?.snapshot == reply)
        #expect(chat.emptyState == nil)
        #expect(chat.footer == .none)
        #expect(chat.statsDetail(for: chat.messages[1]).isEmpty == false)
        #expect(chat.statsDetail(for: chat.messages[0]).isEmpty)
        #expect(chat.statsLine(for: chat.messages[0]) == nil)
    }

    @Test("The empty state explains how to get a model when there are none")
    func emptyStates() async throws {
        let empty = Harness(models: [.unavailable])
        let (chat, _) = await empty.makeChat(selecting: nil)
        guard case .noModels(let state) = chat.emptyState else {
            Issue.record("Expected the no-models empty state")
            return
        }
        #expect(state.folders == ["/models/hub"])
        #expect(state.exampleCommand.hasPrefix("hf download "))
    }

    // MARK: Storage failures

    @Test("A chat that cannot be loaded says so and stays usable")
    func loadFailure() async {
        let store = FakeChatStore(mode: .persisted)
        store.fail(.messages)
        let (chat, _) = await harness.makeChat(store: store)
        #expect(chat.storageError == ChatViewModel.loadFailure)
        #expect(chat.isLoaded)
        chat.dismissStorageError()
        #expect(chat.storageError == nil)
    }

    @Test("A message that cannot be saved raises a banner, and the chat carries on in memory")
    func saveFailure() async {
        let (chat, store) = await harness.makeChat()
        store.fail(.append, .removeMessages)
        await exchange(chat, "Hello", reply: "Hi")

        #expect(chat.storageError == ChatViewModel.saveFailure)
        #expect(chat.storageError?.contains(FakeFailure.secret) == false)
        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
        #expect(store.storedMessages.isEmpty)
        #expect(harness.recorder.records.count == 1)

        chat.dismissStorageError()
        let run = harness.inference.enqueueRun()
        chat.regenerate()
        await run.emit(.started, .text("Hi again"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.storageError == ChatViewModel.saveFailure)
        #expect(chat.messages.map(\.content) == ["Hello", "Hi again"])
    }

    @Test("Metrics that cannot be saved raise a banner and leave the message unlinked")
    func recordFailure() async throws {
        let (chat, store) = await harness.makeChat()
        harness.recorder.setFailing(true)
        await exchange(chat, "Hello", reply: "Hi")

        #expect(chat.storageError == ChatViewModel.metricsFailure)
        let reply = try #require(chat.messages.last)
        #expect(reply.generationID == nil)
        #expect(reply.metrics != nil, "The numbers are still shown for this session")
        #expect(store.storedMessages.last?.generationID == nil)
        #expect(store.storedMessages.last?.content == "Hi")
    }

    // MARK: Stats, copy

    @Test("A finished response with no text says so")
    func emptyResponse() async throws {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Say nothing")
        await run.emit(.started)
        let reply = try #require(chat.messages.last)
        #expect(chat.placeholder(for: reply) == nil, "Not while it is still streaming")
        await run.end(.finished(.fixture(outputTokens: 0)))
        await chat.generationTask?.value

        #expect(chat.messages.count == 2, "A response that ended normally is kept, even when empty")
        #expect(store.storedMessages.count == 2)
        #expect(chat.placeholder(for: reply) == ChatViewModel.emptyResponse)
        #expect(chat.placeholder(for: chat.messages[0]) == nil)
    }

    @Test("The stats line follows the preference")
    func statsLinePreference() async throws {
        let (chat, _) = await harness.makeChat()
        await exchange(chat, "Hello", reply: "Hi")
        let reply = try #require(chat.messages.last)
        #expect(chat.statsLine(for: reply)?.contains("tok/s") == true)
        #expect(chat.statsDetail(for: reply).contains { $0.label == "Generation speed" })

        harness.preferences.showStatsLine = false
        #expect(chat.statsLine(for: reply) == nil)
    }

    @Test("Thinking is on show until the answer begins, then folds away; the user's own choice stands")
    func displayThinking() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .thinking("Let me think."))
        harness.ticker.tick()
        let reply = try #require(chat.messages.last)
        #expect(reply.thinking == "Let me think.")
        #expect(chat.showsThinking(reply), "the thinking is all there is to see")

        // White space before the answer is not the answer yet.
        await run.emit(.text("\n\n"))
        harness.ticker.tick()
        #expect(chat.showsThinking(reply))
        await run.emit(.text("The answer"))
        harness.ticker.tick()
        #expect(!chat.showsThinking(reply), "the answer takes its place")
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(!chat.showsThinking(reply))

        // The toggle opens it again, and it stays as the user left it.
        chat.setShowsThinking(true, for: reply)
        #expect(chat.showsThinking(reply))
        harness.preferences.displayThinking = false
        #expect(chat.showsThinking(reply))
        chat.setShowsThinking(false, for: reply)
        #expect(!chat.showsThinking(reply))
        #expect(reply.snapshot == reply.storedSnapshot, "open or closed is not part of the message")
    }

    @Test("With Display thinking off, thinking starts folded away and can still be opened")
    func displayThinkingOff() async throws {
        harness.preferences.displayThinking = false
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .thinking("Let me think."))
        harness.ticker.tick()
        let reply = try #require(chat.messages.last)
        #expect(!chat.showsThinking(reply))
        chat.setShowsThinking(true, for: reply)
        #expect(chat.showsThinking(reply))

        await run.emit(.text("The answer"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.showsThinking(reply), "the user opened it, so it stays open")

        // A response that was all thinking, and one that went on to call tools.
        let thought = MessageViewModel(ChatMessage(role: .assistant, content: "", thinking: "Hm."))
        #expect(thought.showsThinking(displayThinking: true))
        #expect(!thought.showsThinking(displayThinking: false))
        let called = MessageViewModel(
            ChatMessage(role: .assistant, content: "", thinking: "Hm.", toolCalls: [ToolCall(id: "c", name: "search")])
        )
        #expect(!called.showsThinking(displayThinking: true), "the tool rows are the output")
    }

    @Test("Whether HTML is rendered follows the setting")
    func rendersHTML() async {
        let (chat, _) = await harness.makeChat()
        #expect(chat.rendersHTML)
        harness.preferences.renderHTML = false
        #expect(!chat.rendersHTML)
    }

    @Test("Copy takes the answer and leaves out the thinking")
    func copy() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.thinking("secret reasoning"), .text("The answer"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        chat.copy(try #require(chat.messages.last))
        #expect(harness.pasteboard.string(forType: .string) == "The answer")
        chat.copy(chat.messages[0])
        #expect(harness.pasteboard.string(forType: .string) == "Hello")
    }

    // MARK: Closing

    @Test("Closing a persisted chat mid-response stops it, saves the partial text, and discards the cache")
    func closePersisted() async {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .text("Partial"))

        chat.close()
        chat.close()
        await eventually { self.harness.inference.cancelled.count == 1 }
        // An event that arrives after closing makes sure the service heard the cancellation.
        await run.emit(.text(" more"))
        #expect(harness.inference.cancelled.count == 2)
        await run.end(.finished(.fixture(outputTokens: 2, stopReason: .cancelled)))
        await chat.closeTask?.value

        #expect(chat.isClosed)
        #expect(harness.inference.discarded == [chat.chat.id])
        #expect(store.storedMessages.map(\.content) == ["Hello", "Partial more"])
        #expect(store.storedMessages.last?.status == .cancelled)
        #expect(harness.recorder.records.count == 1)
        #expect(chat.messages.count == 2, "A persisted chat is not wiped")
        let discardIndex = harness.log.index(of: "inference.discard")!
        #expect(harness.log.all.lastIndex(of: "store.append")! < discardIndex)

        // Nothing works after closing.
        chat.draft = "again"
        chat.send()
        chat.stop()
        chat.selectModel(.secondary)
        #expect(chat.chat.modelRef == ModelDescriptor.primary.ref)
        #expect(harness.inference.calls.count == 1)
        await chat.shutdown()
        #expect(harness.inference.discarded.count == 1)
    }

    @Test("Closing stops the chat before it returns, and everyone who shuts it down waits for the same closing")
    func closeIsImmediateAndShared() async {
        let (chat, store) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .text("Partial"))
        chat.send("Queued")
        #expect(chat.queuedMessages.count == 1)

        chat.close()
        // Nothing is taken from here on, though the closing itself has not begun to run.
        #expect(chat.queuedMessages.isEmpty)
        #expect(!chat.send("Too late"))
        #expect(chat.queuedMessages.isEmpty)

        // A second caller does not come back while the first closing is still going on.
        var isBack = false
        let second = Task {
            await chat.shutdown()
            isBack = true
        }
        await eventually { self.harness.inference.cancelled.count == 1 }
        await run.emit(.text(" more"))
        #expect(!isBack)
        #expect(!chat.isClosed)

        await run.end(.finished(.fixture(outputTokens: 2, stopReason: .cancelled)))
        await second.value
        #expect(chat.isClosed)
        #expect(store.storedMessages.map(\.content) == ["Hello", "Partial more"])
        #expect(harness.inference.calls.count == 1)
        #expect(harness.inference.discarded == [chat.chat.id])
    }

    @Test("A chat that is held while every chat is deleted sends nothing, and says why")
    func heldForDeletion() async {
        let (chat, store) = await harness.makeChat()
        #expect(!chat.isHeldForDeletion)
        chat.holdForDeletion(true)
        chat.draft = "Hello"
        #expect(!chat.canSend)
        #expect(chat.composerNotice == ChatViewModel.deletionNotice)
        chat.send()
        chat.resumeQueue()
        #expect(chat.draft == "Hello")
        #expect(!chat.isBusy)
        #expect(store.storedMessages.isEmpty)
        #expect(harness.inference.calls.isEmpty)

        chat.holdForDeletion(false)
        #expect(chat.canSend)
        #expect(chat.composerNotice == nil)
        let run = harness.inference.enqueueRun()
        chat.send()
        #expect(chat.draft.isEmpty)
        await run.emit(.started, .text("Hi"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(store.storedMessages.map(\.content) == ["Hello", "Hi"])
    }

    @Test("Closing an anonymous chat drops the conversation from memory")
    func closeAnonymous() async {
        let seeded = FakeChatStore(mode: .anonymous, chat: Chat(systemPrompt: "A private persona"))
        let (chat, store) = await harness.makeChat(store: seeded)
        await exchange(chat, "Private question", reply: "Private answer")
        chat.draft = "half-typed private thought"
        chat.beginEdit()
        #expect(store.storedMessages.count == 2)

        await chat.shutdown()

        #expect(chat.isClosed)
        #expect(chat.messages.isEmpty)
        #expect(chat.draft.isEmpty)
        #expect(chat.editDraft.isEmpty)
        #expect(chat.editingMessageID == nil)
        #expect(store.storedMessages.isEmpty)
        #expect(store.storedChat.id == chat.chat.id)
        #expect(store.storedChat.systemPrompt.isEmpty)
        #expect(store.storedChat.modelRef == nil)
        #expect(chat.chat.systemPrompt.isEmpty)
        #expect(harness.inference.discarded == [chat.chat.id])
        #expect(harness.inference.cancelled == [chat.chat.id])
    }

    @Test("Closing an empty anonymous chat is harmless")
    func closeEmptyAnonymous() async {
        let (chat, store) = await harness.makeChat(mode: .anonymous)
        chat.close()
        await chat.closeTask?.value
        #expect(chat.isClosed)
        #expect(!store.calls.contains(.removeMessages))
    }

    @Test("A send that has not reached the model when the window closes never does")
    func closeBeforeGeneration() async {
        let (chat, store) = await harness.makeChat()
        chat.send("Hello")
        await chat.shutdown()

        #expect(harness.inference.calls.isEmpty)
        #expect(store.storedMessages.map(\.content) == ["Hello"])
        #expect(chat.isClosed)
    }

    // MARK: Helpers

    /// One complete, successful turn.
    private func exchange(_ chat: ChatViewModel, _ text: String, reply: String) async {
        let run = harness.inference.enqueueRun()
        chat.send(text)
        await run.emit(.started, .text(reply))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }
}
