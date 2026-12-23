import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// The context meter as a value: what it counts, what it estimates, and what it says.
/// docs/spec/ui.md, "Context meter".
@Suite("ContextMeter", .hangBackstop)
struct ContextMeterTests {
    private let locale = Locale(identifier: "en_US")

    private func model(_ repo: String = "org/Big-8B", contextLength: Int? = 262_144) -> ModelDescriptor {
        var model = ModelDescriptor.fixture(repo)
        model.contextLength = contextLength
        return model
    }

    private func user(_ text: String, attachments: [Attachment] = []) -> ChatMessage {
        ChatMessage(role: .user, content: text, attachments: attachments)
    }

    /// A response with the engine's counts, or without (`prompt: nil`).
    private func answer(
        _ text: String = "An answer.",
        prompt: Int?,
        cached: Int = 0,
        output: Int = 0,
        toolCalls: [ToolCall] = []
    ) -> ChatMessage {
        let metrics = prompt.map {
            GenerationMetrics(promptTokens: $0, promptTokensCached: cached, outputTokens: output)
        }
        return ChatMessage(role: .assistant, content: text, metrics: metrics, toolCalls: toolCalls)
    }

    /// The meter for a transcript given oldest first, as a chat holds it.
    private func meter(
        _ transcript: [ChatMessage] = [],
        streaming: UUID? = nil,
        contextStart: UUID? = nil,
        basis: ContextMeter.Basis = ContextMeter.Basis(),
        systemPrompt: String = "",
        draft: String = "",
        pending: Int = 0,
        pendingImages: Int = 0,
        offersTools: Bool = false,
        model: ModelDescriptor? = nil,
        settings: GenerationSettings = GenerationSettings()
    ) -> ContextMeter {
        ContextMeter(
            newestFirst: transcript.reversed().map { ContextMeter.Entry($0, isStreaming: $0.id == streaming) },
            contextStart: contextStart,
            basis: basis,
            systemPrompt: systemPrompt,
            draft: draft,
            pendingAttachmentTokens: pending,
            pendingImages: pendingImages,
            offersTools: offersTools,
            model: model ?? self.model(),
            settings: settings
        )
    }

    private func values(_ meter: ContextMeter) -> [String] {
        meter.rows(locale: locale).map { "\($0.label): \($0.value)" }
    }

    // MARK: Exact after a response

    @Test("After a response the number is exact: that response's prompt tokens plus its output tokens")
    func exactAfterAResponse() {
        let meter = meter([
            user("What is MLX?"),
            answer("An array framework.", prompt: 12_000, cached: 11_800, output: 340),
        ])

        #expect(
            meter.counted == ContextMeter.Counted(promptTokens: 12_000, promptTokensCached: 11_800, outputTokens: 340)
        )
        #expect(meter.counted?.tokens == 12_340)
        #expect(meter.conversationEstimate == 0)
        #expect(meter.composerEstimate == 0)
        #expect(meter.used == 12_340)
        #expect(!meter.isEstimate)
        #expect(meter.window == 262_144)
        #expect(meter.label(locale: locale) == "12,340 of 262,144")
        #expect(meter.fraction == 12_340.0 / 262_144)
        #expect(meter.level == .normal)
        #expect(
            values(meter) == [
                "Last prompt: 12,000 tokens", "From the prompt cache: 11,800 tokens", "Last response: 340 tokens",
                "In use: 12,340 tokens", "Context window: 262,144 tokens", "Left: 249,804 tokens",
            ]
        )
        #expect(meter.notes == [ContextMeter.countedNote])
        #expect(Set(meter.rows(locale: locale).map(\.id)).count == 6)
    }

    @Test("Numbers follow the locale")
    func localizedNumbers() {
        let meter = meter([user("Hi"), answer(prompt: 12_000, output: 340)])
        #expect(meter.label(locale: Locale(identifier: "de_DE")) == "12.340 of 262.144")
    }

    // MARK: Estimated on top of it

    @Test("What is typed and attached since is estimated, and the total is then worded as an estimate")
    func estimatedWithADraftAndPendingAttachments() {
        let transcript = [user("What is MLX?"), answer(prompt: 12_000, cached: 11_800, output: 340)]
        // 400 bytes of typing is 100 tokens; the attached files' chips say 1,660 between them.
        let draft = String(repeating: "word ", count: 80)
        let meter = meter(transcript, draft: draft, pending: 1_660)

        #expect(meter.counted?.tokens == 12_340, "What was counted stays exact")
        #expect(meter.conversationEstimate == 0)
        #expect(meter.composerEstimate == 1_760)
        #expect(meter.used == 14_100)
        #expect(meter.isEstimate)
        #expect(meter.label(locale: locale) == "about 14,100 of 262,144")
        #expect(
            values(meter) == [
                "Last prompt: 12,000 tokens", "From the prompt cache: 11,800 tokens", "Last response: 340 tokens",
                "In the composer: about 1,760 tokens", "In use: about 14,100 tokens", "Context window: 262,144 tokens",
                "Left: about 248,044 tokens",
            ]
        )
        #expect(meter.notes == [ContextMeter.countedNote, ContextMeter.estimateNote])

        // Typing alone, and attachments alone.
        #expect(self.meter(transcript, draft: "abcde").composerEstimate == 2)
        #expect(self.meter(transcript, pending: 7).composerEstimate == 7)
        // White space is not a message: it would not be sent.
        let blank = self.meter(transcript, draft: "  \n\t ")
        #expect(blank.composerEstimate == 0)
        #expect(!blank.isEstimate)
        #expect(blank.label(locale: locale) == "12,340 of 262,144")
    }

    @Test("A message sent and not yet answered, and a response still streaming, are estimated")
    func estimatedWhileAResponseIsOnItsWay() {
        let question = user(String(repeating: "x", count: 400))
        var streaming = ChatMessage(role: .assistant, content: String(repeating: "y", count: 80))
        streaming.thinking = String(repeating: "z", count: 120)
        let transcript = [user("First"), answer(prompt: 1_000, output: 200), question, streaming]

        let meter = meter(transcript, streaming: streaming.id)
        // 100 for the question, 50 for the response so far, thinking included: the engine
        // has not said how many tokens it has written yet.
        #expect(meter.counted?.tokens == 1_200)
        #expect(meter.conversationEstimate == 100)
        #expect(meter.response == ContextMeter.Response(tokens: 50, isCounted: false))
        #expect(meter.used == 1_350)
        #expect(meter.label(locale: locale) == "about 1,350 of 262,144")
        #expect(values(meter).contains("Added since: about 100 tokens"))
        #expect(values(meter).contains("Response so far: about 50 tokens"))
        #expect(meter.notes == [ContextMeter.countedNote, ContextMeter.estimateNote])

        // Once it has ended with a count, that count is the size of the context.
        var finished = streaming
        finished.metrics = GenerationMetrics(promptTokens: 1_310, promptTokensCached: 1_200, outputTokens: 55)
        let after = self.meter([transcript[0], transcript[1], question, finished])
        #expect(after.used == 1_365)
        #expect(!after.isEstimate)
        #expect(after.label(locale: locale) == "1,365 of 262,144")
    }

    @Test("A response that was stopped, or failed, has no prompt count: the one before it is used")
    func aResponseWithoutAPromptCountIsEstimated() {
        var stopped = ChatMessage(role: .assistant, content: "partial", status: .cancelled)
        stopped.thinking = String(repeating: "t", count: 4_000)
        stopped.metrics = GenerationMetrics(outputTokens: 30, stopReason: .cancelled)
        let transcript = [user("One"), answer(prompt: 500, output: 50), user("Two!"), stopped]

        let meter = meter(transcript)
        #expect(ContextMeter.Counted(stopped) == nil)
        #expect(meter.counted?.tokens == 550)
        // "Two!" is one token, "partial" is two. Its thinking is not sent again.
        #expect(meter.conversationEstimate == 3)
        #expect(meter.label(locale: locale) == "about 553 of 262,144")

        // Only a response can be measured from, and only with counts.
        #expect(ContextMeter.Counted(user("One")) == nil)
        #expect(ContextMeter.Counted(answer(prompt: nil)) == nil)
        #expect(ContextMeter.Counted(role: .user, metrics: GenerationMetrics(promptTokens: 9)) == nil)
        #expect(ContextMeter.Counted(answer(prompt: 9, output: 1))?.tokens == 10)
    }

    // MARK: Before the first response

    @Test("Before a chat's first response everything is an estimate, the system prompt included")
    func beforeTheFirstResponse() {
        let small = model(contextLength: 8_192)
        // 18 bytes is five tokens, and the nine of the system prompt are three.
        let meter = meter([user("Hello there, model")], systemPrompt: "Be brief.", model: small)

        #expect(meter.counted == nil)
        #expect(meter.conversationEstimate == 8)
        #expect(meter.isEstimate)
        #expect(meter.label(locale: locale) == "about 8 of 8,192")
        #expect(
            values(meter) == [
                "Conversation: about 8 tokens", "In use: about 8 tokens", "Context window: 8,192 tokens",
                "Left: about 8,184 tokens",
            ]
        )
        #expect(meter.notes == [ContextMeter.uncountedNote, ContextMeter.estimateNote])

        // Once a response has counted the prompt, the system prompt is in that count and
        // is not estimated on top of it.
        let counted = self.meter(
            [user("Hello there, model"), answer(prompt: 30, output: 4)],
            systemPrompt: "Be brief.",
            model: small
        )
        #expect(counted.used == 34)
        #expect(!counted.isEstimate)
    }

    @Test("A chat with nothing in it yet uses nothing")
    func emptyChat() {
        let meter = meter(model: model(contextLength: 8_192))
        #expect(meter.used == 0)
        #expect(!meter.isEstimate)
        #expect(meter.label(locale: locale) == "0 of 8,192")
        #expect(meter.fraction == 0)
        #expect(values(meter) == ["In use: 0 tokens", "Context window: 8,192 tokens", "Left: 8,192 tokens"])
        #expect(meter.notes == [ContextMeter.uncountedNote])
    }

    // MARK: The window

    @Test("The window is the model's maximum, or the context window setting if lower")
    func theWindowInEffect() {
        let small = model(contextLength: 8_192)
        #expect(meter(model: small).window == 8_192)
        #expect(meter(model: small, settings: GenerationSettings(contextWindow: 4_096)).window == 4_096)
        #expect(meter(model: small, settings: GenerationSettings(contextWindow: 16_384)).window == 8_192)
        // It is the same rule the service fits requests by, in one function.
        #expect(
            ContextWindow.inEffect(settings: GenerationSettings(contextWindow: 4_096), modelContextLength: 8_192)
                == 4_096
        )
        #expect(ContextWindow.inEffect(settings: GenerationSettings(), modelContextLength: nil) == nil)
        #expect(ContextWindow.inEffect(settings: GenerationSettings(contextWindow: 0), modelContextLength: 0) == nil)
    }

    @Test("A model that states no maximum, with no setting, has no window: only the count is shown")
    func noWindow() {
        let unbounded = model(contextLength: nil)
        let meter = meter([user("Hi"), answer(prompt: 12_000, output: 340)], model: unbounded)
        #expect(meter.window == nil)
        #expect(meter.fraction == nil)
        #expect(meter.level == .normal)
        #expect(meter.label(locale: locale) == "12,340 tokens")
        #expect(!values(meter).contains { $0.hasPrefix("Context window") || $0.hasPrefix("Left") })
        #expect(values(meter).last == "In use: 12,340 tokens")
        #expect(self.meter(draft: "Hi", model: unbounded).label(locale: locale) == "about 1 token")
        // With a setting there is one after all.
        #expect(self.meter(model: unbounded, settings: GenerationSettings(contextWindow: 2_048)).window == 2_048)
    }

    // MARK: Thresholds

    @Test(
        "Quiet below three quarters of the window, a warning from there, and the strongest colour from nine tenths",
        arguments: [
            (0, ContextMeter.Level.normal), (749, .normal), (750, .warning), (899, .warning), (900, .critical),
            (1_000, .critical), (1_500, .critical),
        ]
    )
    func thresholds(used: Int, level: ContextMeter.Level) {
        let transcript = used > 0 ? [user("Hi"), answer(prompt: used, output: 0)] : []
        let meter = meter(transcript, model: model(contextLength: 1_000))
        #expect(meter.used == used)
        #expect(meter.level == level)
        #expect(meter.notes.contains(ContextMeter.limitNote) == (level != .normal))
        #expect(ContextMeter.warningShare == 0.75)
        #expect(ContextMeter.criticalShare == 0.9)
    }

    @Test("Past the end of the window the bar stays full and the number goes on counting")
    func pastTheWindow() {
        let meter = meter([user("Hi"), answer(prompt: 1_400, output: 100)], model: model(contextLength: 1_000))
        #expect(meter.fraction == 1)
        #expect(meter.label(locale: locale) == "1,500 of 1,000")
        #expect(values(meter).last == "Left: 0 tokens")
        // An estimate can cross a threshold too.
        let typed = self.meter(draft: String(repeating: "a", count: 3_600), model: model(contextLength: 1_000))
        #expect(typed.used == 900)
        #expect(typed.level == .critical)
        #expect(typed.fraction == 0.9)
    }

    // MARK: After a trim

    @Test("After the conversation is trimmed, counts made before the trim are not used")
    func afterATrim() {
        let first = user(String(repeating: "a", count: 4_000))
        let firstAnswer = answer(String(repeating: "b", count: 4_000), prompt: 3_000, output: 200)
        let second = user(String(repeating: "c", count: 400))
        let secondAnswer = answer(String(repeating: "d", count: 80), prompt: 3_600, output: 300)
        let third = user(String(repeating: "e", count: 40))
        let before = [first, firstAnswer, second, secondAnswer, third]
        let small = model(contextLength: 4_096)

        // The third question did not fit: the service trimmed the conversation, and what
        // is sent now begins at the second question.
        var basis = ContextMeter.Basis()
        basis.trimmed(before.map(\.id))
        #expect(!basis.isCurrent(secondAnswer.id))
        let trimmed = meter(before, contextStart: second.id, basis: basis, systemPrompt: "Be brief.", model: small)
        // The second answer counted 3,900 tokens of a prompt that is no longer what is
        // sent. What is sent is estimated: 100 + 20 + 10, and 3 for the system prompt.
        #expect(trimmed.counted == nil)
        #expect(trimmed.conversationEstimate == 133)
        #expect(trimmed.label(locale: locale) == "about 133 of 4,096")
        #expect(trimmed.level == .normal)

        // The response to the trimmed prompt counted it: that is what is sent, exactly.
        let thirdAnswer = answer(prompt: 160, cached: 0, output: 25)
        let after = meter(before + [thirdAnswer], contextStart: second.id, basis: basis, model: small)
        #expect(basis.isCurrent(thirdAnswer.id))
        #expect(after.counted?.tokens == 185)
        #expect(after.label(locale: locale) == "185 of 4,096")

        // And from then on, as ever: that count, and an estimate of what is added.
        let fourth = user(String(repeating: "f", count: 400))
        let next = meter(before + [thirdAnswer, fourth], contextStart: second.id, basis: basis, model: small)
        #expect(next.label(locale: locale) == "about 285 of 4,096")
    }

    @Test("A chat that was reopened takes its stored counts as they are, and nothing before the marker")
    func aReopenedTrimmedChat() {
        let first = user(String(repeating: "a", count: 4_000))
        let firstAnswer = answer(prompt: 3_000, output: 200)
        let second = user(String(repeating: "c", count: 400))
        let secondAnswer = answer(prompt: 480, output: 20)
        // The marker is on the second question and the answer after it counted the
        // trimmed prompt. Nothing is remembered from before the relaunch.
        let meter = meter([first, firstAnswer, second, secondAnswer], contextStart: second.id)
        #expect(meter.label(locale: locale) == "500 of 262,144")

        // With no count after the marker, only what follows the marker is estimated: the
        // count before it is of messages the model is no longer sent.
        let uncounted = self.meter([first, firstAnswer, second], contextStart: second.id)
        #expect(uncounted.counted == nil)
        #expect(uncounted.conversationEstimate == 100)
    }

    // MARK: Another model

    @Test("After another model is selected the window is its own and the count is an estimate")
    func modelSwitch() {
        let big = model("org/Big-8B", contextLength: 262_144)
        let small = model("org/Small-1B", contextLength: 32_768)
        let transcript = [user("Hi"), answer(prompt: 12_000, cached: 11_800, output: 340)]

        var basis = ContextMeter.Basis()
        basis.modelChanged(from: big.ref, to: small.ref, transcript.map(\.id))
        let switched = meter(transcript, basis: basis, model: small)
        #expect(switched.counted?.tokens == 12_340, "The other model's count is still the best there is")
        #expect(!switched.isCountedBySelectedModel)
        #expect(switched.isEstimate)
        #expect(switched.window == 32_768)
        #expect(switched.label(locale: locale) == "about 12,340 of 32,768")
        #expect(switched.notes == [ContextMeter.otherModelNote])
        #expect(values(switched).contains("In use: about 12,340 tokens"))

        // The model that counted is selected again: its count is exact again.
        let back = meter(transcript, basis: basis, model: big)
        #expect(back.isCountedBySelectedModel)
        #expect(back.label(locale: locale) == "12,340 of 262,144")

        // The new model answers: that response is its own count.
        let fresh = answer(prompt: 13_000, output: 100)
        let answered = meter(transcript + [user("Again"), fresh], basis: basis, model: small)
        #expect(answered.label(locale: locale) == "13,100 of 32,768")
        // Going back once more, the count is the small model's, and stays put down to it.
        basis.modelChanged(from: small.ref, to: big.ref, (transcript + [fresh]).map(\.id))
        #expect(!basis.wasCounted(fresh.id, by: big.ref))
        #expect(basis.wasCounted(fresh.id, by: small.ref))
        #expect(basis.wasCounted(transcript[1].id, by: big.ref), "An earlier attribution is kept")
        #expect(!meter(transcript + [fresh], basis: basis, model: big).isCountedBySelectedModel)
    }

    @Test("Selecting the same model, or the first model of a chat, changes nothing")
    func modelChangesThatAreNot() {
        let big = model()
        let id = UUID()
        var basis = ContextMeter.Basis()
        basis.modelChanged(from: big.ref, to: big.ref, [id])
        basis.modelChanged(from: nil, to: big.ref, [id])
        #expect(basis == ContextMeter.Basis())
        #expect(basis.wasCounted(id, by: big.ref))
        #expect(basis.isCurrent(id))
    }

    // MARK: Tool chats

    @Test("In a tool chat the tool definitions are inside the last prompt's count, and not in an estimate")
    func toolChat() {
        let small = model(contextLength: 8_192)
        let call = ToolCall(id: "call-1", name: "read_file", arguments: ["path": "notes.txt"])
        let question = user(String(repeating: "q", count: 40))

        // Before the first response nothing has counted the definitions, and saying how
        // many tokens they take would need the engine. The meter says that they are missing.
        let before = meter([question], offersTools: true, model: small)
        #expect(before.omitsToolDefinitions)
        #expect(before.conversationEstimate == 10)
        #expect(before.notes == [ContextMeter.uncountedNote, ContextMeter.toolsNote, ContextMeter.estimateNote])

        // The first response's prompt was 700 tokens, nearly all of it definitions: the
        // question alone is ten. The count has them.
        let first = answer("Reading.", prompt: 700, output: 40, toolCalls: [call])
        let result = ChatMessage(
            role: .tool,
            content: "",
            toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: String(repeating: "r", count: 400))
        )
        let running = meter([question, first, result], offersTools: true, model: small)
        #expect(!running.omitsToolDefinitions)
        #expect(running.counted?.promptTokens == 700)
        #expect(running.conversationEstimate == 100, "The result the model has not seen yet")
        #expect(running.label(locale: locale) == "about 840 of 8,192")
        #expect(values(running).contains("Added since: about 100 tokens"))
        #expect(running.notes == [ContextMeter.countedNote, ContextMeter.estimateNote])

        // The next response counted the result too.
        let done = meter(
            [question, first, result, answer(prompt: 850, cached: 740, output: 60)],
            offersTools: true,
            model: small
        )
        #expect(done.label(locale: locale) == "910 of 8,192")
        #expect(done.notes == [ContextMeter.countedNote])

        // A plain chat has no definitions to miss.
        #expect(!meter([question], model: small).omitsToolDefinitions)
        #expect(!meter([question], model: small).notes.contains(ContextMeter.toolsNote))
    }

    // MARK: Images

    @Test("Images are in no estimate: the meter says how many are not counted yet, until a response counts them")
    func images() {
        var vision = ModelDescriptor.fixture("org/Vision-4B", supportsImages: true)
        vision.contextLength = 8_192
        let photo = Attachment(
            kind: .image,
            fileName: "photo.png",
            data: Data(count: 50_000),
            mediaType: "image/png",
            byteCount: 50_000
        )

        // Attached in the composer, with a question typed: the question is estimated, and
        // the pictures are said to be missing from the number.
        let pending = meter(draft: "What is this?", pendingImages: 2, model: vision)
        #expect(pending.uncountedImages == 2)
        #expect(pending.composerEstimate == 4)
        #expect(pending.isEstimate)
        #expect(pending.label(locale: locale) == "about 4 of 8,192")
        #expect(values(pending).contains("Images not counted yet: 2"))
        #expect(
            pending.notes == [ContextMeter.uncountedNote, ContextMeter.estimateNote, ContextMeter.imagesNote]
        )
        // A picture and nothing typed: no tokens can be put to it, and the number says it
        // is not the whole of it.
        let only = meter(pendingImages: 1, model: vision)
        #expect(only.used == 0)
        #expect(only.isEstimate)
        #expect(only.label(locale: locale) == "about 0 of 8,192")
        #expect(only.notes == [ContextMeter.uncountedNote, ContextMeter.imagesNote])

        // Sent and not answered yet: still not counted.
        let question = user("What is this?", attachments: [photo])
        let sent = meter([question], model: vision)
        #expect(sent.uncountedImages == 1)
        #expect(sent.conversationEstimate == 4)
        #expect(ContextMeter.Entry(question).images == 1)

        // Answered: the response's prompt count has the picture in it, exactly.
        let answered = meter([question, answer(prompt: 300, output: 20)], model: vision)
        #expect(answered.uncountedImages == 0)
        #expect(!answered.isEstimate)
        #expect(answered.label(locale: locale) == "320 of 8,192")
        #expect(answered.notes == [ContextMeter.countedNote])
        // A picture attached to the next message is the only one still to count.
        #expect(
            meter([question, answer(prompt: 300, output: 20)], pendingImages: 1, model: vision).uncountedImages == 1
        )

        // A model that does not take images is not sent them, so there is nothing to count.
        let text = meter([question], draft: "And this?", pendingImages: 1, model: model(contextLength: 8_192))
        #expect(text.uncountedImages == 0)
        #expect(!text.notes.contains(ContextMeter.imagesNote))
        #expect(!values(text).contains { $0.hasPrefix("Images") })
    }

    // MARK: Estimates

    @Test("The estimate is one token for every four bytes, rounded up, as an attachment's chip has it")
    func estimates() {
        #expect(ContextMeter.bytesPerToken == 4)
        #expect([0, 1, 4, 5, 400].map(ContextMeter.estimatedTokens(forBytes:)) == [0, 1, 1, 2, 100])
        #expect(ContextMeter.estimatedTokens(of: user("")) == 0)
        #expect(ContextMeter.estimatedTokens(of: user("abcd")) == 1)
        #expect(ContextMeter.estimatedTokens(of: user("abcde")) == 2)
        // Bytes, not characters.
        #expect(ContextMeter.estimatedTokens(of: user("ééééé")) == 3)

        // A message with files: what was typed, and each file as its chip says.
        let notes = Attachment(
            kind: .text,
            fileName: "notes.txt",
            text: String(repeating: "n", count: 1_000),
            byteCount: 1_000
        )
        let paper = Attachment(
            kind: .pdf,
            fileName: "paper.pdf",
            text: String(repeating: "p", count: 300),
            byteCount: 9_000
        )
        let photo = Attachment(
            kind: .image,
            fileName: "photo.png",
            data: Data(count: 50_000),
            mediaType: "image/png",
            byteCount: 50_000
        )
        #expect(notes.approximateTokenCount > 250)
        #expect(photo.approximateTokenCount == 0, "What an image costs is not known until a model has counted it")
        #expect(
            ContextMeter.estimatedTokens(of: user("abcd", attachments: [notes, paper, photo]))
                == 1 + notes.approximateTokenCount + paper.approximateTokenCount
        )

        // A response: its answer. Its thinking only while it streams.
        var response = ChatMessage(role: .assistant, content: String(repeating: "a", count: 40))
        response.thinking = String(repeating: "t", count: 80)
        #expect(ContextMeter.estimatedTokens(of: response) == 10)
        #expect(ContextMeter.estimatedTokens(of: response, isStreaming: true) == 30)
        #expect(ContextMeter.Entry(response, isStreaming: true).estimatedTokens == 30)
        #expect(ContextMeter.Entry(response).estimatedTokens == 10)
        #expect(ContextMeter.Entry(response).counted == nil)
        #expect(ContextMeter.Entry(response).id == response.id)

        // A tool call by its name and arguments, a tool result by its text.
        let call = ToolCall(id: "c", name: "read_file", arguments: ["path": "notes.txt"])
        let calling = ChatMessage(role: .assistant, content: "", toolCalls: [call])
        let json = JSONValue.object(call.arguments).jsonString()
        #expect(ContextMeter.estimatedTokens(of: calling) == ("read_file".utf8.count + json.utf8.count + 3) / 4)
        let result = ChatMessage(
            role: .tool,
            content: "ignored",
            toolResult: ToolResult(callID: "c", toolName: "read_file", content: String(repeating: "r", count: 12))
        )
        #expect(ContextMeter.estimatedTokens(of: result) == 3)
    }

    // MARK: Cost

    /// Counts how many entries a meter asks for.
    private final class Counter: @unchecked Sendable {
        var asked = 0
    }

    private func counting(_ transcript: [ChatMessage], _ counter: Counter) -> AnySequence<ContextMeter.Entry> {
        AnySequence(
            transcript.reversed().lazy.map { message -> ContextMeter.Entry in
                counter.asked += 1
                return ContextMeter.Entry(message)
            }
        )
    }

    @Test("The transcript is read only as far back as the last counted response, or the start of the context")
    func readsOnlyTheTail() {
        var transcript: [ChatMessage] = []
        for index in 0..<500 {
            transcript.append(user("Question \(index)"))
            transcript.append(answer(prompt: 100 * (index + 1), output: 10))
        }
        let question = user("One more")

        // A long chat, a new question: two messages are looked at, not a thousand.
        let counter = Counter()
        let meter = ContextMeter(
            newestFirst: counting(transcript + [question], counter),
            model: model(),
            settings: GenerationSettings()
        )
        #expect(counter.asked == 2)
        #expect(meter.counted?.tokens == 50_010)
        #expect(meter.conversationEstimate == 2)

        // With no counts at all, as far as the context goes and no further.
        let uncounted = transcript.map { message -> ChatMessage in
            var message = message
            message.metrics = nil
            return message
        }
        let tail = Counter()
        _ = ContextMeter(
            newestFirst: counting(uncounted, tail),
            contextStart: uncounted[990].id,
            model: model(),
            settings: GenerationSettings()
        )
        #expect(tail.asked == 10)
    }

    // MARK: The tooltip

    @Test("The tooltip is the breakdown as lines of text, with where the numbers come from")
    func help() {
        let meter = meter([user("Hi"), answer(prompt: 12_000, cached: 11_800, output: 340)], draft: "abcd")
        #expect(
            meter.help(locale: locale)
                == """
                Last prompt: 12,000 tokens
                From the prompt cache: 11,800 tokens
                Last response: 340 tokens
                In the composer: about 1 token
                In use: about 12,341 tokens
                Context window: 262,144 tokens
                Left: about 249,803 tokens
                \(ContextMeter.countedNote)
                \(ContextMeter.estimateNote)
                """
        )
    }
}

/// The meter of a real chat view model: what it follows, and that it costs and stores nothing.
@MainActor
@Suite("ContextMeter in a chat", .hangBackstop)
struct ChatContextMeterTests {
    private let locale = Locale(identifier: "en_US")

    private static let big: ModelDescriptor = {
        var model = ModelDescriptor.fixture("mlx-community/Big-30B-4bit", revision: "b1g", bits: 4)
        model.contextLength = 32_768
        return model
    }()

    private func metrics(prompt: Int, cached: Int = 0, output: Int, window: Int? = 8_192) -> GenerationMetrics {
        GenerationMetrics(
            promptTokens: prompt,
            promptTokensCached: cached,
            outputTokens: output,
            generationMs: 100,
            contextWindow: window
        )
    }

    private func exchange(
        _ chat: ChatViewModel,
        in harness: Harness,
        _ text: String,
        reply: String = "An answer.",
        metrics: GenerationMetrics = .fixture()
    ) async {
        let run = harness.inference.enqueueRun()
        chat.send(text)
        await run.emit(.started, .text(reply))
        await run.end(.finished(metrics))
        await chat.generationTask?.value
    }

    private func label(_ chat: ChatViewModel) -> String? {
        chat.contextMeter?.label(locale: locale)
    }

    @Test("A chat with no model has no meter, and neither has one that has not loaded")
    func noModelNoMeter() async {
        let harness = Harness()
        let (chat, _) = await harness.makeChat(selecting: nil)
        #expect(chat.selectedModel == nil)
        #expect(chat.contextMeter == nil)
        chat.draft = "Typed with no model chosen"
        #expect(chat.contextMeter == nil)
        #expect(chat.contextMeterRefreshKey == ContextMeterRefreshKey(model: nil, lastWindow: nil))

        // With one chosen there is a window to measure against.
        chat.selectModel(.primary)
        #expect(label(chat) == "about 7 of 8,192")
        await chat.saveTask?.value
        await chat.settingsTask?.value

        // Not loaded yet: nothing is known of the conversation.
        harness.preferences.lastModel = ModelDescriptor.primary.ref
        let unloaded = ChatViewModel(
            store: FakeChatStore(mode: .persisted, log: harness.log),
            environment: harness.environment,
            picker: await harness.makePicker(),
            pasteboard: harness.pasteboard
        )
        #expect(unloaded.selectedModel != nil)
        #expect(unloaded.contextMeter == nil)
    }

    @Test("Through an exchange: an estimate while typing and streaming, exact once the response has its counts")
    func throughAnExchange() async throws {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        #expect(label(chat) == "0 of 8,192")

        chat.draft = "What is MLX?"
        #expect(label(chat) == "about 3 of 8,192")

        let run = harness.inference.enqueueRun()
        chat.send()
        await run.emit(.started)
        // The question is in the conversation now, not in the composer.
        var meter = try #require(chat.contextMeter)
        #expect(meter.conversationEstimate == 3)
        #expect(meter.composerEstimate == 0)

        await run.emit(.thinking("Let me think."), .text("An array framework."))
        harness.ticker.tick()
        // 13 bytes of thinking and 19 of answer: 8 more.
        #expect(label(chat) == "about 11 of 8,192")

        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        meter = try #require(chat.contextMeter)
        #expect(meter.counted == ContextMeter.Counted(promptTokens: 1_024, promptTokensCached: 256, outputTokens: 512))
        #expect(!meter.isEstimate)
        #expect(label(chat) == "1,536 of 8,192")
        #expect(meter.rows(locale: locale).first == StatsRow(label: "Last prompt", value: "1,024 tokens"))

        // Typing the next message, and attaching to it: each file as its chip says.
        chat.draft = "And then?"
        #expect(label(chat) == "about 1,539 of 8,192")
        let notes = Attachment(
            kind: .text,
            fileName: "notes.txt",
            text: String(repeating: "n", count: 2_000),
            byteCount: 2_000
        )
        let photo = Attachment(
            kind: .image,
            fileName: "photo.png",
            data: Data(count: 9),
            mediaType: "image/png",
            byteCount: 9
        )
        chat.attachments.replace(with: [notes, photo])
        meter = try #require(chat.contextMeter)
        #expect(meter.composerEstimate == 3 + notes.approximateTokenCount)
        let chipCount = notes.approximateTokenCount.formatted(.number.locale(locale))
        #expect(AttachmentChip(notes, locale: locale).detail.contains("about \(chipCount) tokens"))
        chat.attachments.replace()
        chat.draft = ""
        #expect(label(chat) == "1,536 of 8,192")

        // Regenerating takes the response away: nothing is counted until the new one is.
        let again = harness.inference.enqueueRun()
        chat.regenerate()
        await again.emit(.started, .text("Another."))
        #expect(chat.contextMeter?.counted == nil)
        await again.end(.finished(metrics(prompt: 1_024, cached: 1_000, output: 12)))
        await chat.generationTask?.value
        #expect(label(chat) == "1,036 of 8,192")
    }

    @Test("A pending image is not counted, and the meter says so, for a model that takes images")
    func pendingImages() async throws {
        let harness = Harness(models: [.vision, .primary])
        let (chat, _) = await harness.makeChat(selecting: .vision)
        let photo = Attachment(
            kind: .image,
            fileName: "photo.png",
            data: Data(count: 9),
            mediaType: "image/png",
            byteCount: 9
        )
        let notes = Attachment(kind: .text, fileName: "notes.txt", text: "milk", byteCount: 4)
        chat.attachments.replace(with: [photo, notes, photo])
        var meter = try #require(chat.contextMeter)
        #expect(meter.uncountedImages == 2)
        #expect(meter.composerEstimate == notes.approximateTokenCount)
        #expect(meter.notes.contains(ContextMeter.imagesNote))
        #expect(meter.label(locale: locale).hasPrefix("about "))

        // Sent: the image is on a message the model has not answered yet.
        let run = harness.inference.enqueueRun()
        chat.draft = "What is this?"
        chat.send()
        await run.emit(.started)
        meter = try #require(chat.contextMeter)
        #expect(meter.uncountedImages == 2)
        // Answered: counted, with everything else in the prompt.
        await run.emit(.text("A cat."))
        await run.end(.finished(metrics(prompt: 420, output: 6)))
        await chat.generationTask?.value
        meter = try #require(chat.contextMeter)
        #expect(meter.uncountedImages == 0)
        #expect(label(chat) == "426 of 8,192")

        // The text model is not sent images: the composer says why it cannot send, and
        // the meter has nothing of them to wait for.
        chat.attachments.replace(with: [photo])
        #expect(chat.contextMeter?.uncountedImages == 1)
        chat.selectModel(.primary)
        #expect(chat.imageNotice != nil)
        #expect(chat.contextMeter?.uncountedImages == 0)
        await chat.saveTask?.value
        await chat.settingsTask?.value
    }

    @Test("Before the first response the system prompt is estimated; afterwards it is in the count")
    func systemPrompt() async {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        chat.systemPromptEditor.text = "Be brief."
        #expect(label(chat) == "about 3 of 8,192")

        await exchange(chat, in: harness, "Hello", metrics: metrics(prompt: 30, output: 5))
        #expect(label(chat) == "35 of 8,192")
    }

    @Test("After a trim the meter shows what is actually sent")
    func afterATrim() async throws {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        await exchange(chat, in: harness, "First", metrics: metrics(prompt: 3_000, output: 3_000))
        await exchange(chat, in: harness, "Second", metrics: metrics(prompt: 6_100, output: 900))
        #expect(label(chat) == "7,000 of 8,192")
        #expect(chat.contextMeter?.level == .warning)

        // The third question does not fit. The service trims to the second question.
        let secondQuestion = try #require(chat.messages.first { $0.content == "Second" }).id
        let run = harness.inference.enqueueRun()
        chat.send(String(repeating: "q", count: 400))
        await run.emit(.contextTrimmed(firstIncludedMessageID: secondQuestion), .started)
        #expect(chat.chat.contextStartMessageID == secondQuestion)
        // Neither earlier count describes the trimmed prompt. From the marker on: the
        // second question and its answer (2 and 3 tokens) and the new question (100).
        var meter = try #require(chat.contextMeter)
        #expect(meter.counted == nil)
        #expect(meter.conversationEstimate == 105)
        #expect(meter.level == .normal)

        // The response counted the trimmed prompt.
        await run.emit(.text("Trimmed and answered."))
        await run.end(.finished(metrics(prompt: 1_200, output: 80)))
        await chat.generationTask?.value
        meter = try #require(chat.contextMeter)
        #expect(label(chat) == "1,280 of 8,192")
        #expect(!meter.isEstimate)

        // The messages before the marker stay in the transcript and out of the meter.
        #expect(chat.messages.count == 6)
        #expect(chat.contextMarkerMessageID == secondQuestion)
    }

    @Test("Selecting another model: its window at once, and the count an estimate until it answers")
    func modelSwitch() async throws {
        let harness = Harness(models: [.primary, Self.big])
        let (chat, _) = await harness.makeChat()
        await exchange(chat, in: harness, "Hello")
        #expect(label(chat) == "1,536 of 8,192")
        let keyBefore = chat.contextMeterRefreshKey
        #expect(keyBefore == ContextMeterRefreshKey(model: ModelDescriptor.primary.ref, lastWindow: 8_192))

        chat.selectModel(Self.big)
        var meter = try #require(chat.contextMeter)
        #expect(label(chat) == "about 1,536 of 32,768")
        #expect(meter.notes == [ContextMeter.otherModelNote])
        #expect(chat.contextMeterRefreshKey != keyBefore, "The new model's saved settings are read")

        // Back to the model that counted: exact again, in its own window.
        chat.selectModel(.primary)
        #expect(label(chat) == "1,536 of 8,192")

        // The other model answers: its own count.
        chat.selectModel(Self.big)
        await exchange(chat, in: harness, "Again", metrics: metrics(prompt: 1_700, output: 100, window: 32_768))
        meter = try #require(chat.contextMeter)
        #expect(label(chat) == "1,800 of 32,768")
        #expect(meter.notes == [ContextMeter.countedNote])
        chat.selectModel(.primary)
        #expect(label(chat) == "about 1,800 of 8,192")
        await chat.saveTask?.value
        await chat.settingsTask?.value
    }

    @Test("The window follows the chat's settings at once, and the model's saved settings once they are read again")
    func theWindowFollowsTheSettings() async throws {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        await chat.settingsTask?.value
        #expect(chat.contextMeter?.window == 8_192)

        // Saved for the model in Settings while the chat is open: not known to the chat yet.
        harness.modelSettings.seed(ModelSettings(generation: .init(contextWindow: 2_048)), for: .primary)
        #expect(chat.contextMeter?.window == 8_192)
        // A response made with it says that another window was in effect, which is the
        // meter's cue to have the settings read again.
        let keyBefore = chat.contextMeterRefreshKey
        await exchange(chat, in: harness, "Hello", metrics: metrics(prompt: 100, output: 20, window: 2_048))
        #expect(chat.contextMeterRefreshKey != keyBefore)
        #expect(chat.contextMeterRefreshKey.lastWindow == 2_048)
        await chat.refreshModelSettings()
        #expect(chat.contextMeter?.window == 2_048)
        #expect(label(chat) == "120 of 2,048")
        // With the same window again the key holds still: no read per response.
        let keyAfter = chat.contextMeterRefreshKey
        await exchange(chat, in: harness, "More", metrics: metrics(prompt: 150, output: 20, window: 2_048))
        #expect(chat.contextMeterRefreshKey == keyAfter)

        // The chat's own setting applies as it is made.
        chat.settingsEditor.contextWindow = 1_024
        #expect(chat.contextMeter?.window == 1_024)
        #expect(label(chat) == "170 of 1,024")
        chat.settingsEditor.isContextWindowOn = false
        #expect(chat.contextMeter?.window == 8_192)
        await chat.saveTask?.value
    }

    @Test(
        "Reading the meter asks nothing and writes nothing; a pause's count asks the service once and keeps a number, also in an anonymous chat"
    )
    func costsAndStoresNothing() async throws {
        let harness = Harness()
        let (chat, store) = await harness.makeChat(mode: .anonymous)
        await chat.settingsTask?.value
        await exchange(chat, in: harness, "A private question", reply: "A private answer")
        let events = harness.log.all
        let storeCalls = store.calls
        let settingsCalls = harness.modelSettings.calls
        let inferenceCalls = harness.inference.calls.count
        let preferences = harness.defaultsDump
        let records = harness.recorder.records

        // Typing a long message, a character at a time, with the meter read at every step.
        var labels: Set<String> = []
        for _ in 0..<200 {
            chat.draft += "word "
            let meter = try #require(chat.contextMeter)
            labels.insert(meter.label(locale: locale))
            _ = meter.rows(locale: locale)
            _ = meter.help(locale: locale)
            _ = chat.contextMeterRefreshKey
        }
        #expect(labels.count == 200)
        #expect(label(chat) == "about 1,786 of 8,192")

        #expect(harness.log.all == events, "No store, recorder, inference or eraser call")
        #expect(store.calls == storeCalls)
        #expect(harness.modelSettings.calls == settingsCalls)
        #expect(harness.inference.calls.count == inferenceCalls)
        #expect(harness.recorder.records == records)
        #expect(harness.defaultsDump == preferences)
        // What the chat remembers for it is ids and numbers, and for the response which
        // model answered it: exactly that one entry, and nothing of what was said.
        var expected = ContextMeter.Basis()
        expected.responseBegan(try #require(chat.messages.last).id, by: ModelDescriptor.primary.ref)
        #expect(chat.meterMemory.basis == expected)
        let remembered = String(describing: chat.meterMemory.basis)
        #expect(!remembered.contains("private"))
        #expect(!remembered.contains("question"))
        #expect(!remembered.contains("answer"))

        // Typing pauses: the inference service is asked for one count, and nothing else
        // happens. What the chat keeps of it is a number, and what it was of as numbers.
        harness.inference.setPromptCounter { _, _ in 1_900 }
        await chat.countContext()
        #expect(harness.log.all == events + ["inference.count"])
        #expect(harness.inference.countRequests.count == 1)
        #expect(store.calls == storeCalls)
        #expect(harness.modelSettings.calls == settingsCalls)
        #expect(harness.inference.calls.count == inferenceCalls)
        #expect(harness.recorder.records == records)
        #expect(harness.defaultsDump == preferences)
        #expect(label(chat) == "1,900 of 8,192")
        let count = try #require(chat.meterMemory.promptCount)
        #expect(count.tokens == 1_900)
        let kept = String(describing: count)
        #expect(!kept.contains("private"))
        #expect(!kept.contains("word"))
        #expect(!kept.contains("answer"))
    }

    @Test(
        "An estimate is made once for a finished message and for an attached file, and again for a response as it streams"
    )
    func memory() {
        let memory = ContextMeterMemory()
        let question = MessageViewModel(ChatMessage(role: .user, content: String(repeating: "q", count: 40)))
        #expect(memory.entry(for: question).estimatedTokens == 10)
        #expect(memory.entry(for: question) == ContextMeter.Entry(id: question.id, counted: nil, estimatedTokens: 10))

        // A response is measured as it streams, and its counts are read as they arrive.
        let response = MessageViewModel(ChatMessage(role: .assistant, content: ""), isStreaming: true)
        #expect(memory.entry(for: response).estimatedTokens == 0)
        response.content = String(repeating: "a", count: 40)
        response.thinking = String(repeating: "t", count: 40)
        #expect(memory.entry(for: response).estimatedTokens == 20)
        #expect(memory.entry(for: response).generatedTokens == nil)
        // Once the engine has said how far it has got, that is its count.
        response.liveOutputTokens = 9
        #expect(memory.entry(for: response).generatedTokens == 9)
        #expect(memory.entry(for: response).isStreaming)
        response.isStreaming = false
        #expect(memory.entry(for: response).estimatedTokens == 10, "Thinking is not sent again")
        #expect(memory.entry(for: response).counted == nil)
        response.metrics = GenerationMetrics(promptTokens: 90, promptTokensCached: 80, outputTokens: 12)
        #expect(
            memory.entry(for: response).counted
                == ContextMeter.Counted(promptTokens: 90, promptTokensCached: 80, outputTokens: 12)
        )
        // A user message's metrics would not be a response's counts.
        #expect(memory.entry(for: question).counted == nil)

        let notes = Attachment(
            kind: .text,
            fileName: "notes.txt",
            text: String(repeating: "n", count: 2_000),
            byteCount: 2_000
        )
        let paper = Attachment(kind: .pdf, fileName: "paper.pdf", text: "A paper.", byteCount: 900)
        let expected = notes.approximateTokenCount + paper.approximateTokenCount
        #expect(memory.tokens(of: [notes, paper]) == expected)
        #expect(memory.tokens(of: [notes, paper]) == expected)
        #expect(memory.tokens(of: []) == 0)

        // A finished message's fingerprint is made once, and a count is kept for what it
        // was of, the last one only.
        #expect(memory.fingerprint(of: question) == ContextCountKey.fingerprint(question.snapshot))
        #expect(memory.fingerprint(of: question) == ContextCountKey.fingerprint(question.snapshot))
        let key = ContextCountKey(
            model: ModelDescriptor.primary.ref,
            setup: 1,
            messages: [memory.fingerprint(of: question)]
        )
        #expect(memory.tokens(for: key) == nil)
        memory.counted(42, for: key)
        #expect(memory.tokens(for: key) == 42)
        #expect(memory.tokens(for: ContextCountKey(model: key.model, setup: 2, messages: key.messages)) == nil)
        memory.counted(43, for: ContextCountKey(model: key.model, setup: 2, messages: key.messages))
        #expect(memory.tokens(for: key) == nil)

        memory.conversationTrimmed([question.id])
        #expect(!memory.basis.isCurrent(question.id))
        let first = ModelDescriptor.primary.ref
        memory.modelChanged(from: first, to: ModelDescriptor.secondary.ref, [response.id])
        #expect(memory.basis.wasCounted(response.id, by: first))
        #expect(!memory.basis.wasCounted(response.id, by: ModelDescriptor.secondary.ref))
    }

    @Test("A tool chat: the tool definitions are inside the last prompt's count")
    func toolChat() async throws {
        let toolChat = try await ToolChat([
            .calling(.write("notes.txt", "hello\n"), saying: "Writing.", promptTokens: 700),
            .reply("Done.", promptTokens: 760, promptTokensCached: 709),
        ])
        let chat = toolChat.chat
        // Nothing has counted the definitions yet, and the meter says they are missing.
        chat.draft = "Write it"
        var meter = try #require(chat.contextMeter)
        #expect(meter.omitsToolDefinitions)
        #expect(meter.label(locale: locale) == "about 2 of 8,192")
        #expect(meter.notes.contains(ContextMeter.toolsNote))
        chat.draft = ""

        // The first response asks to write, and waits for permission. Its prompt was 700
        // tokens for a two-token question: the rest is the six tools' definitions.
        await toolChat.runUntilAsked("Write it")
        meter = try #require(chat.contextMeter)
        let first = try #require(chat.messages.last { $0.role == .assistant }?.metrics)
        #expect(first.toolsOffered > 0)
        #expect(first.toolCalls == 1)
        #expect(first.promptTokens == 700)
        #expect(meter.counted?.promptTokens == 700)
        #expect(meter.used == 700 + first.outputTokens)
        #expect(!meter.isEstimate)
        #expect(!meter.omitsToolDefinitions)

        // Allowed: the result joins the conversation, and the next response counts it.
        chat.answerPermission(.allowOnce)
        await chat.generationTask?.value
        meter = try #require(chat.contextMeter)
        let last = try #require(chat.messages.last?.metrics)
        #expect(last.promptTokens == 760)
        #expect(meter.counted == ContextMeter.Counted(promptTokens: 760, promptTokensCached: 709, outputTokens: 1))
        #expect(meter.label(locale: locale) == "761 of 8,192")
        #expect(meter.notes == [ContextMeter.countedNote])

        // Reading the meter asks the engine for no count and no response of its own.
        let counts = await toolChat.engine.tokenCountRequests.count
        let requests = await toolChat.engine.requests.count
        for _ in 0..<50 {
            chat.draft += "more "
            _ = chat.contextMeter?.help(locale: locale)
        }
        #expect(await toolChat.engine.tokenCountRequests.count == counts)
        #expect(await toolChat.engine.requests.count == requests)
        #expect(requests == 2)
    }

    @Test("The chat window snapshot includes the context meter")
    func chatWindowMeter() throws {
        let bridge = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "electron/Bridge", directoryHint: .isDirectory)
        let snapshot = try String(contentsOf: bridge.appending(path: "ChatSnapshot.swift"), encoding: .utf8)
        #expect(snapshot.contains(#"state["context"] = context"#))
    }
}
