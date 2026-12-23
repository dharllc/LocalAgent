import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// The context meter's counts beyond the last response's: the response being written,
/// counted by the engine as it goes, and the next prompt, counted by the model once typing
/// pauses. docs/spec/ui.md, "Context meter".
@Suite("ContextMeter: what the model counts", .hangBackstop)
struct ContextMeterCountTests {
    private let locale = Locale(identifier: "en_US")
    private let model: ModelDescriptor = {
        var model = ModelDescriptor.fixture("org/Big-8B")
        model.contextLength = 262_144
        return model
    }()

    private func user(_ text: String) -> ChatMessage {
        ChatMessage(role: .user, content: text)
    }

    private func answer(prompt: Int, cached: Int = 0, output: Int) -> ChatMessage {
        let metrics = GenerationMetrics(promptTokens: prompt, promptTokensCached: cached, outputTokens: output)
        return ChatMessage(role: .assistant, content: "An answer.", metrics: metrics)
    }

    private func values(_ meter: ContextMeter) -> [String] {
        meter.rows(locale: locale).map { "\($0.label): \($0.value)" }
    }

    // MARK: The response being written

    @Test("A response being written is the engine's count of it, once the engine has said")
    func theResponseIsCounted() {
        let question = user(String(repeating: "x", count: 400))
        var streaming = ChatMessage(role: .assistant, content: String(repeating: "y", count: 80))
        streaming.thinking = String(repeating: "z", count: 120)
        let transcript = [user("First"), answer(prompt: 1_000, output: 200), question]
        func entries(generated: Int?) -> [ContextMeter.Entry] {
            ([ContextMeter.Entry(streaming, isStreaming: true, generatedTokens: generated)]
                + transcript.reversed().map { ContextMeter.Entry($0) })
        }

        // The question is still estimated; the response is the engine's 37 tokens, not the
        // 50 its text would be estimated at.
        let counting = ContextMeter(newestFirst: entries(generated: 37), model: model, settings: GenerationSettings())
        #expect(counting.response == ContextMeter.Response(tokens: 37, isCounted: true))
        #expect(counting.used == 1_337)
        #expect(counting.label(locale: locale) == "about 1,337 of 262,144")
        #expect(values(counting).contains("Response so far: 37 tokens"))
        #expect(
            counting.notes == [ContextMeter.countedNote, ContextMeter.responseNote, ContextMeter.estimateNote]
        )

        // With the prompt counted before it was sent, nothing is estimated at all.
        let answering = ContextMeter(
            newestFirst: entries(generated: 37),
            prompt: ContextMeter.Prompt(tokens: 1_310, includesComposer: false),
            model: model,
            settings: GenerationSettings()
        )
        #expect(answering.used == 1_347)
        #expect(!answering.isEstimate)
        #expect(answering.conversationEstimate == 0)
        #expect(
            values(answering) == [
                "Prompt being answered: 1,310 tokens", "Response so far: 37 tokens", "In use: 1,347 tokens",
                "Context window: 262,144 tokens", "Left: 260,797 tokens",
            ]
        )
        #expect(answering.notes == [ContextMeter.answeringNote, ContextMeter.responseNote])

        // What is typed meanwhile is not in that prompt: it is estimated.
        let typing = ContextMeter(
            newestFirst: entries(generated: 37),
            draft: "abcd",
            pendingImages: 1,
            prompt: ContextMeter.Prompt(tokens: 1_310, includesComposer: false),
            model: ModelDescriptor.fixture("org/Vision-4B", supportsImages: true),
            settings: GenerationSettings()
        )
        #expect(typing.composerEstimate == 1)
        #expect(typing.uncountedImages == 1)
        #expect(typing.label(locale: locale) == "about 1,348 of 8,192")
        #expect(values(typing).contains("In the composer: about 1 token"))

        // Before the engine has said anything, and before there is any text, nothing of the
        // response is estimated either.
        let starting = ContextMeter(
            newestFirst: [ContextMeter.Entry(ChatMessage(role: .assistant, content: ""), isStreaming: true)]
                + transcript.reversed().map { ContextMeter.Entry($0) },
            prompt: ContextMeter.Prompt(tokens: 1_310, includesComposer: false),
            model: model,
            settings: GenerationSettings()
        )
        #expect(starting.label(locale: locale) == "1,310 of 262,144")
        #expect(values(starting).contains("Response so far: 0 tokens"))
        #expect(starting.notes == [ContextMeter.answeringNote])
    }

    // MARK: The next prompt

    @Test("The model's count of the next prompt is the number, with the composer, images and tools in it")
    func theNextPromptIsCounted() {
        var vision = ModelDescriptor.fixture("org/Vision-4B", supportsImages: true)
        vision.contextLength = 262_144
        let transcript = [user("What is MLX?"), answer(prompt: 12_000, cached: 11_800, output: 340)]
        let next = ContextMeter(
            newestFirst: transcript.reversed().map { ContextMeter.Entry($0) },
            systemPrompt: "Be brief.",
            draft: String(repeating: "word ", count: 80),
            pendingAttachmentTokens: 1_660,
            pendingImages: 1,
            offersTools: true,
            prompt: ContextMeter.Prompt(tokens: 14_000, includesComposer: true),
            canCount: true,
            model: vision,
            settings: GenerationSettings()
        )
        #expect(next.used == 14_000)
        #expect(!next.isEstimate)
        #expect(next.composerEstimate == 0)
        #expect(next.uncountedImages == 0)
        #expect(!next.omitsToolDefinitions)
        #expect(next.label(locale: locale) == "14,000 of 262,144")
        #expect(
            values(next) == [
                "Next prompt: 14,000 tokens", "In use: 14,000 tokens", "Context window: 262,144 tokens",
                "Left: 248,144 tokens",
            ]
        )
        #expect(next.notes == [ContextMeter.nextPromptNote])

        // Less than the context after the last response: the template left part of the
        // answer out, and the breakdown says why.
        let shorter = ContextMeter(
            newestFirst: transcript.reversed().map { ContextMeter.Entry($0) },
            draft: "Thanks",
            prompt: ContextMeter.Prompt(tokens: 12_100, includesComposer: true),
            model: model,
            settings: GenerationSettings()
        )
        #expect(shorter.label(locale: locale) == "12,100 of 262,144")
        #expect(shorter.notes == [ContextMeter.nextPromptNote, ContextMeter.shorterNote])

        // Another model's count says nothing of this one's: no comparison is made.
        var basis = ContextMeter.Basis()
        basis.modelChanged(from: ModelDescriptor.fixture("org/Small-1B").ref, to: model.ref, transcript.map(\.id))
        let switched = ContextMeter(
            newestFirst: transcript.reversed().map { ContextMeter.Entry($0) },
            basis: basis,
            draft: "Thanks",
            prompt: ContextMeter.Prompt(tokens: 12_100, includesComposer: true),
            model: model,
            settings: GenerationSettings()
        )
        #expect(!switched.isEstimate)
        #expect(switched.notes == [ContextMeter.nextPromptNote])

        // Before any response: the system prompt is in the count, not estimated on top.
        let first = ContextMeter(
            newestFirst: [ContextMeter.Entry(user("Hello there, model"))],
            systemPrompt: "Be brief.",
            prompt: ContextMeter.Prompt(tokens: 21, includesComposer: true),
            model: model,
            settings: GenerationSettings()
        )
        #expect(first.used == 21)
        #expect(first.conversationEstimate == 0)
        #expect(values(first).first == "Next prompt: 21 tokens")
    }

    @Test("What is estimated says when the model will count it, where it would")
    func theBreakdownSaysWhenItIsCounted() {
        let transcript = [user("What is MLX?"), answer(prompt: 1_200, output: 34)]
        func meter(draft: String = "", pendingImages: Int = 0, canCount: Bool) -> ContextMeter {
            ContextMeter(
                newestFirst: transcript.reversed().map { ContextMeter.Entry($0) },
                draft: draft,
                pendingImages: pendingImages,
                canCount: canCount,
                model: ModelDescriptor.fixture("org/Vision-4B", supportsImages: true),
                settings: GenerationSettings()
            )
        }

        #expect(
            meter(draft: "And then?", canCount: true).notes
                == [ContextMeter.countedNote, ContextMeter.estimateNote, ContextMeter.countingNote]
        )
        // Not while it would not: a response is under way, or an agent chat's tools are
        // not known yet.
        #expect(
            meter(draft: "And then?", canCount: false).notes == [ContextMeter.countedNote, ContextMeter.estimateNote]
        )
        // An image alone is counted with the rest too.
        #expect(
            meter(pendingImages: 1, canCount: true).notes
                == [ContextMeter.countedNote, ContextMeter.countingNote, ContextMeter.imagesNote]
        )
        // Nothing to count: nothing said.
        #expect(meter(canCount: true).notes == [ContextMeter.countedNote])
    }

    // MARK: Telling one prompt from another

    @Test("A message is told apart by what it adds to a prompt, not by its id or its time")
    func fingerprints() {
        let notes = Attachment(kind: .text, fileName: "notes.txt", text: "milk", byteCount: 4)
        let typed = ChatMessage(role: .user, content: "What is this?", attachments: [notes])
        let sent = ChatMessage(
            id: UUID(),
            role: .user,
            content: "What is this?",
            createdAt: Date(timeIntervalSince1970: 0),
            attachments: [notes]
        )
        #expect(ContextCountKey.fingerprint(typed) == ContextCountKey.fingerprint(sent))

        var other = sent
        other.content = "What is that?"
        #expect(ContextCountKey.fingerprint(other) != ContextCountKey.fingerprint(sent))
        other = sent
        other.attachments = []
        #expect(ContextCountKey.fingerprint(other) != ContextCountKey.fingerprint(sent))
        other = sent
        other.role = .assistant
        #expect(ContextCountKey.fingerprint(other) != ContextCountKey.fingerprint(sent))

        // A tool's result is its text; a picture with it being hidden changes nothing sent.
        let picture = Attachment(
            kind: .image,
            fileName: "Generated image.png",
            data: Data(count: 9),
            mediaType: "image/png",
            byteCount: 9
        )
        let result = ToolResult(callID: "c1", toolName: "generate_image", content: "Made it.", attachments: [picture])
        let tool = ChatMessage(role: .tool, content: "", toolResult: result)
        var hidden = tool
        hidden.toolResult?.attachments[0].isHidden = true
        #expect(ContextCountKey.fingerprint(hidden) == ContextCountKey.fingerprint(tool))
        var changed = tool
        changed.toolResult?.content = "Made another."
        #expect(ContextCountKey.fingerprint(changed) != ContextCountKey.fingerprint(tool))
    }
}

/// The counts in a real chat view model: when the model is asked, what it is asked to
/// count, and what the meter makes of the answer.
@MainActor
@Suite("ContextMeter: counts in a chat", .hangBackstop)
struct ChatContextCountTests {
    private let locale = Locale(identifier: "en_US")

    private func label(_ chat: ChatViewModel) -> String? {
        chat.contextMeter?.label(locale: locale)
    }

    private func exchange(_ chat: ChatViewModel, in harness: Harness, _ text: String, prompt: Int, output: Int) async {
        let run = harness.inference.enqueueRun()
        chat.send(text)
        await run.emit(.started, .text("An answer."))
        await run.end(.finished(GenerationMetrics(promptTokens: prompt, outputTokens: output, contextWindow: 8_192)))
        await chat.generationTask?.value
    }

    @Test("Once typing pauses the model counts the next prompt, and the number is exact until it changes")
    func theNextPromptIsCounted() async throws {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        await exchange(chat, in: harness, "Hello", prompt: 30, output: 5)
        #expect(label(chat) == "35 of 8,192")
        // Nothing to count: the conversation ends with a response and the composer is empty.
        #expect(chat.contextCountKey == nil)
        await chat.countContext()
        #expect(harness.inference.countRequests.isEmpty)

        // The model counts one token per message, and fifty for the conversation so far.
        harness.inference.setPromptCounter { request, _ in 50 + request.messages.count }
        chat.draft = "And then?"
        #expect(label(chat) == "about 38 of 8,192")
        let key = try #require(chat.contextCountKey)
        await chat.countContext()
        let asked = try #require(harness.inference.countRequests.first)
        #expect(asked.model == ModelDescriptor.primary)
        #expect(asked.request.conversationID == chat.chat.id)
        #expect(asked.request.messages.map(\.content) == ["Hello", "An answer.", "And then?"])
        #expect(asked.request.tools.isEmpty)
        #expect(chat.meterMemory.tokens(for: key) == 53)
        var meter = try #require(chat.contextMeter)
        #expect(meter.prompt == ContextMeter.Prompt(tokens: 53, includesComposer: true))
        #expect(label(chat) == "53 of 8,192")
        #expect(meter.notes == [ContextMeter.nextPromptNote])

        // Asked again for the same: nothing to do.
        await chat.countContext()
        #expect(harness.inference.countRequests.count == 1)

        // More typed: an estimate again, until the next pause.
        chat.draft = "And then? And after that?"
        #expect(label(chat) == "about 42 of 8,192")
        #expect(chat.contextMeter?.notes.contains(ContextMeter.countingNote) == true)
        // White space around what is typed is not sent, and not counted.
        chat.draft = "  And then?\n"
        #expect(chat.contextCountKey == key)
        #expect(label(chat) == "53 of 8,192")

        // Sent as it was counted: the response's prompt is that count, and the response is
        // the engine's count of it so far.
        let run = harness.inference.enqueueRun()
        chat.send()
        await run.emit(.started)
        #expect(chat.contextCountKey == nil, "Nothing is counted while a response is under way")
        meter = try #require(chat.contextMeter)
        #expect(meter.prompt == ContextMeter.Prompt(tokens: 53, includesComposer: false))
        #expect(label(chat) == "53 of 8,192")
        await run.emit(.text("Then this."), .progress(GenerationProgress(outputTokens: 7, tokensPerSecond: 20)))
        harness.ticker.tick()
        #expect(label(chat) == "60 of 8,192")
        #expect(chat.messages.last?.liveOutputTokens == 7)
        meter = try #require(chat.contextMeter)
        #expect(meter.rows(locale: locale).first == StatsRow(label: "Prompt being answered", value: "53 tokens"))
        #expect(meter.notes == [ContextMeter.answeringNote, ContextMeter.responseNote])

        // What is typed meanwhile is estimated.
        chat.draft = "Next"
        #expect(label(chat) == "about 61 of 8,192")
        chat.draft = ""

        // The response ends with counts of its own.
        await run.end(.finished(GenerationMetrics(promptTokens: 53, outputTokens: 9, contextWindow: 8_192)))
        await chat.generationTask?.value
        #expect(chat.messages.last?.liveOutputTokens == nil)
        #expect(label(chat) == "62 of 8,192")
        #expect(chat.contextMeter?.prompt == nil)
        #expect(harness.inference.countRequests.count == 1)
    }

    @Test("The model is asked only when there is something to count and nothing in the way")
    func whenTheModelIsAsked() async throws {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        // An empty chat has no next prompt.
        #expect(chat.contextCountKey == nil)

        // A service whose model is not in memory, or that is busy, answers nothing: the
        // estimate stays, and says when it would be counted.
        chat.systemPromptEditor.text = "Be brief."
        chat.draft = "Hello there"
        await chat.countContext()
        let asked = try #require(harness.inference.countRequests.first)
        #expect(asked.request.messages.map(\.role) == [.system, .user])
        #expect(asked.request.messages.first?.id == chat.chat.id)
        #expect(label(chat) == "about 6 of 8,192")
        #expect(chat.contextMeter?.notes.contains(ContextMeter.countingNote) == true)

        // A pause that is cut short asks nothing.
        harness.inference.setPromptCounter { _, _ in 9 }
        let cut = Task { await chat.countContext() }
        cut.cancel()
        await cut.value
        #expect(harness.inference.countRequests.count == 1)

        // A message sent before it was counted, and not answered, is the next prompt.
        let run = harness.inference.enqueueRun()
        chat.send()
        await run.end(.failed(.generationFailed(detail: "boom"), nil))
        await chat.generationTask?.value
        #expect(chat.messages.last?.role == .user)
        #expect(label(chat) == "about 6 of 8,192")
        await chat.countContext()
        #expect(harness.inference.countRequests.last?.request.messages.map(\.content) == ["Be brief.", "Hello there"])
        #expect(label(chat) == "9 of 8,192")

        // A chat that is closing asks nothing more.
        chat.draft = "Goodbye"
        chat.close()
        #expect(chat.contextCountKey == nil)
        await chat.closeTask?.value
    }

    @Test("In an agent chat the count has the next turn's tools, once a turn has found them")
    func anAgentChat() async throws {
        let toolChat = try await ToolChat([.reply("Done.", promptTokens: 700)])
        let chat = toolChat.chat
        // No turn has found the tools: a count would mean starting servers.
        chat.draft = "Write it"
        #expect(chat.contextCountKey == nil)
        var meter = try #require(chat.contextMeter)
        #expect(meter.omitsToolDefinitions)
        #expect(meter.notes == [ContextMeter.uncountedNote, ContextMeter.toolsNote, ContextMeter.estimateNote])

        await toolChat.run("Write it")
        chat.draft = "And now read it back"
        let key = try #require(chat.contextCountKey)
        // The service is done with the turn a moment after the chat is: until then it is
        // busy, and answers nothing.
        while chat.contextMeter?.prompt == nil, !Task.isCancelled {
            await Task.yield()
            await chat.countContext()
        }
        // The engine counted the next turn's first request: its tools and its system prompt.
        let counted = try #require(await toolChat.engine.tokenCountRequests.last)
        let loop = try #require(chat.tools.loop)
        #expect(counted.tools == loop.session.offer(chat.harnessEnabledTools).specs)
        #expect(counted.messages.first?.role == .system)
        #expect(counted.messages.last?.content == "And now read it back")
        meter = try #require(chat.contextMeter)
        #expect(meter.prompt?.tokens == ScriptedEngine.wordCount(counted))
        #expect(!meter.isEstimate)
        #expect(chat.meterMemory.tokens(for: key) != nil)

        // Another server switched on would be found again first: not known, so not counted.
        #expect(loop.knowsTools(servers: [UUID()], skills: SkillChoice()) == false)
    }
}

extension ChatViewModel {
    /// The built-in tools the user left on, as a turn of this chat reads them.
    fileprivate var harnessEnabledTools: [ToolKind] { environment.preferences.enabledTools }
}
