import AppCore
import Foundation
import Testing

@testable import Inference

/// A message's images at the engine boundary: which model is shown them, how they travel
/// with their turn, and what they mean for the prompt cache, for token counts and for
/// trimming. See docs/spec/attachments.md, "Images", and docs/spec/inference.md, "Images".
@Suite struct ImagePromptTests {
    static func image(_ name: String, bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47]) -> Attachment {
        Attachment(kind: .image, fileName: name, data: Data(bytes), mediaType: "image/png", byteCount: bytes.count)
    }

    static let chart = image("chart.png")
    static let photo = image("photo.jpg", bytes: [0xFF, 0xD8, 0xFF])
    static let notes = Attachment(kind: .text, fileName: "notes.txt", text: "milk", byteCount: 4)
    static let notesBlock = "<attachment name=\"notes.txt\">\nmilk\n</attachment>"

    static let vision = Fixture.model("org/vision", supportsImages: true)
    static let plain = Fixture.model("org/plain")

    static let question = ChatMessage(role: .user, content: "What is this?", attachments: [chart, notes, photo])
    static let answer = ChatMessage(role: .assistant, content: "A chart and a photo.")

    func request(_ messages: [ChatMessage], conversation: UUID = UUID(), tools: [ToolSpec] = []) -> GenerationRequest {
        GenerationRequest(
            conversationID: conversation,
            messages: messages,
            settings: GenerationSettings(),
            tools: tools
        )
    }

    func service(_ engine: ScriptedEngine) -> InferenceService {
        InferenceService(engine: engine, idleUnloadInterval: nil, clock: TestClock())
    }

    func images(_ attachments: Attachment...) -> [PromptImage] {
        attachments.map { PromptImage(id: $0.id, data: $0.data ?? Data()) }
    }

    // MARK: What a model is shown

    @Test func theTextOfAMessageIsTheSameWhetherOrNotItsImagesAreShown() {
        let text = Self.notesBlock + "\n\nWhat is this?"
        #expect(Self.question.promptText == text)
        #expect(Self.question.promptImages == [Self.chart, Self.photo])

        let shown = Self.question.shown(toModelTakingImages: true)
        let hidden = Self.question.shown(toModelTakingImages: false)
        #expect(shown == Self.question)
        #expect(hidden.attachments == [Self.notes])
        #expect(hidden.promptImages.isEmpty)
        #expect(Data(hidden.promptText.utf8) == Data(text.utf8), "Byte for byte the same text")
        #expect(hidden.id == Self.question.id)
        // A message with no image is the same value for every model.
        #expect(Self.answer.shown(toModelTakingImages: false) == Self.answer)
    }

    @Test func aRequestIsMadeWhatAModelIsSent() {
        let later = ChatMessage(role: .user, content: "And in words?")
        let whole = request([Self.question, Self.answer, later], tools: [])

        #expect(whole.imageCount == 2)
        #expect(!whole.asksAboutImages, "The message to be answered is the last one from the user")
        #expect(request([Self.question]).asksAboutImages)
        #expect(request([Self.question, Self.answer]).asksAboutImages)
        #expect(!request([]).asksAboutImages)
        #expect(!request([Self.answer]).asksAboutImages)

        #expect(whole.shown(to: Self.vision) == whole)
        let stripped = whole.shown(to: Self.plain)
        #expect(stripped.imageCount == 0)
        #expect(stripped.messages.map(\.promptText) == whole.messages.map(\.promptText))
        #expect(stripped.messages.map(\.id) == whole.messages.map(\.id))
        #expect(stripped.conversationID == whole.conversationID)
        // Nothing to take off: the request is handed on as it is.
        let words = request([later])
        #expect(words.shown(to: Self.plain) == words)
        #expect(
            !ModelDescriptor(ref: Self.plain.ref, directory: nil, format: .mlx, availability: .available).supportsImages
        )
    }

    // MARK: The turns a chat template is given

    @Test func aTurnCarriesItsMessagesImagesInOrder() {
        let (_, turns) = PromptHistory.normalize([
            ChatMessage(role: .system, content: "Be brief."),
            Self.question,
            Self.answer,
            ChatMessage(role: .user, content: "Thanks."),
        ])

        #expect(turns.map(\.role) == [.user, .assistant, .user])
        #expect(turns[0].content == Self.notesBlock + "\n\nWhat is this?")
        #expect(turns[0].images == images(Self.chart, Self.photo))
        #expect(turns[1].images.isEmpty)
        #expect(turns[2].images.isEmpty)
    }

    @Test func anImageAloneIsATurnWithNoText() {
        let only = ChatMessage(role: .user, content: "", attachments: [Self.chart])
        let (_, turns) = PromptHistory.normalize([only])
        #expect(turns == [PromptTurn(role: .user, content: "", images: images(Self.chart))])
        // To a model that does not take images the turn is still there, empty.
        #expect(
            PromptHistory.normalize([only.shown(toModelTakingImages: false)]).turns == [
                PromptTurn(role: .user, content: "")
            ]
        )
    }

    @Test func neighbouringUserMessagesAreJoinedWithTheirImages() {
        let first = ChatMessage(role: .user, content: "One.", attachments: [Self.chart])
        let cancelled = ChatMessage(role: .assistant, content: "")
        let second = ChatMessage(role: .user, content: "Two.", attachments: [Self.photo])

        let (_, turns) = PromptHistory.normalize([first, cancelled, second])

        #expect(turns == [PromptTurn(role: .user, content: "One.\n\nTwo.", images: images(Self.chart, Self.photo))])
    }

    @Test func anImageRowWithoutBytesIsLeftOut() {
        let gone = Attachment(kind: .image, fileName: "gone.png", byteCount: 0)
        let message = ChatMessage(role: .user, content: "Look.", attachments: [gone, Self.chart])
        #expect(PromptHistory.normalize([message]).turns.first?.images == images(Self.chart))
    }

    // MARK: Continue or rebuild

    @Test func aFollowUpExtendsACacheThatHoldsImages() {
        let held = PromptHistory.normalize([Self.question, Self.answer]).turns
        let followUp = ChatMessage(role: .user, content: "Which is newer?")
        let incoming = PromptHistory.normalize([Self.question, Self.answer, followUp]).turns

        #expect(
            PromptHistory.plan(held: held, incoming: incoming)
                == .extend(pending: [PromptTurn(role: .user, content: "Which is newer?")])
        )
    }

    @Test func aNewTurnWithAnImageExtendsTheCacheAndCarriesTheImage() {
        let first = ChatMessage(role: .user, content: "Hello.")
        let reply = ChatMessage(role: .assistant, content: "Hi.")
        let held = PromptHistory.normalize([first, reply]).turns
        let withImage = ChatMessage(role: .user, content: "And this?", attachments: [Self.chart])
        let incoming = PromptHistory.normalize([first, reply, withImage]).turns

        let pending = [PromptTurn(role: .user, content: "And this?", images: images(Self.chart))]
        #expect(PromptHistory.plan(held: held, incoming: incoming) == .extend(pending: pending))
        // What a count of the prompt renders: the session's transcript, then the new turn
        // with its image.
        let transcript = [
            PromptTurn(role: .user, content: "Hello."), PromptTurn(role: .assistant, content: "<think>hm</think>Hi."),
        ]
        #expect(
            PromptHistory.renderedTurns(held: held, transcript: transcript, incoming: incoming) == transcript + pending
        )
    }

    @Test func aTurnWhoseImagesChangedIsAnotherTurnAndTheCacheIsRebuilt() {
        let held = PromptHistory.normalize([Self.question, Self.answer]).turns
        let followUp = ChatMessage(role: .user, content: "Which is newer?")
        func plan(_ attachments: [Attachment]) -> PromptHistory.Plan {
            var edited = Self.question
            edited.attachments = attachments
            let incoming = PromptHistory.normalize([edited, Self.answer, followUp]).turns
            return PromptHistory.plan(held: held, incoming: incoming)
        }
        func isRebuild(_ plan: PromptHistory.Plan) -> Bool {
            if case .rebuild = plan { true } else { false }
        }

        // The same attachments: the conversation continues.
        #expect(!isRebuild(plan([Self.chart, Self.notes, Self.photo])))
        // One image fewer, another image in its place, one more, or the same two in another order.
        #expect(isRebuild(plan([Self.chart, Self.notes])))
        #expect(isRebuild(plan([Self.chart, Self.notes, Self.image("other.png")])))
        #expect(isRebuild(plan([Self.chart, Self.notes, Self.photo, Self.image("third.png")])))
        #expect(isRebuild(plan([Self.photo, Self.notes, Self.chart])))
        // The same words and the same picture attached anew are another attachment.
        #expect(isRebuild(plan([Self.image("chart.png"), Self.notes, Self.photo])))
    }

    @Test func aSwitchToAModelThatDoesNotTakeImagesLeavesThemOutAndRebuilds() {
        let followUp = ChatMessage(role: .user, content: "And in words?")
        let conversation = request([Self.question, Self.answer, followUp])
        let held = PromptHistory.normalize(Array(conversation.shown(to: Self.vision).messages.prefix(2))).turns
        #expect(held.first?.images.count == 2)

        let incoming = PromptHistory.normalize(conversation.shown(to: Self.plain).messages).turns

        #expect(incoming.flatMap(\.images).isEmpty)
        #expect(
            incoming.map(\.content) == [Self.notesBlock + "\n\nWhat is this?", "A chart and a photo.", "And in words?"]
        )
        #expect(PromptHistory.plan(held: held, incoming: incoming) == .rebuild(all: incoming))
    }

    // MARK: Through the service

    @Test func aRequestCarriesTheImagesOfEachTurnInOrder() async throws {
        let engine = ScriptedEngine(responses: [.reply("A chart and a photo."), .reply("The photo.")])
        let service = service(engine)
        let conversation = UUID()
        let system = ChatMessage(role: .system, content: "Be brief.")
        let third = Self.image("third.png")
        let followUp = ChatMessage(role: .user, content: "And this one?", attachments: [third])

        _ = await allEvents(
            service.generate(request([system, Self.question], conversation: conversation), using: Self.vision)
        )
        let history = [system, Self.question, Self.answer, followUp]
        let events = await allEvents(service.generate(request(history, conversation: conversation), using: Self.vision))

        #expect(events.contains(.text("The photo.")))
        let requests = await engine.requests
        #expect(requests.map(\.messages) == [[system, Self.question], history], "The messages reach the engine whole")
        #expect(ScriptedEngine.promptImages(for: requests[0]) == [[Self.chart.id, Self.photo.id]])
        #expect(ScriptedEngine.promptImages(for: requests[1]) == [[Self.chart.id, Self.photo.id], [], [third.id]])
        #expect(requests.map(\.imageCount) == [2, 3])
        // The text is what it would be without the images, and the second prompt begins with the first.
        let first = ScriptedEngine.promptText(for: requests[0])
        #expect(first == "[system]\nBe brief.\n[user]\n\(Self.notesBlock)\n\nWhat is this?\n")
        #expect(ScriptedEngine.promptText(for: requests[1]).hasPrefix(first))
    }

    @Test func aQuestionAboutAnImageIsRefusedBeforeLoadingForAModelThatCannotSeeIt() async {
        let engine = ScriptedEngine(responses: [.reply("never")])
        let service = service(engine)

        let events = await allEvents(service.generate(request([Self.question]), using: Self.plain))

        #expect(events == [.failed(.imagesNotSupported, nil)])
        #expect(await engine.loadRequests.isEmpty)
        #expect(await engine.requests.isEmpty)
        #expect(await engine.tokenCountRequests.isEmpty)
        #expect(await service.loadedModels().isEmpty)
        // The same in a tool turn: the results being answered belong to a question with an image.
        let call = ToolCall(id: "c1", name: "read_file", arguments: [:])
        let toolTurn = [
            Self.question,
            ChatMessage(role: .assistant, content: "", toolCalls: [call]),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "c1", toolName: "read_file", content: "x")
            ),
        ]
        #expect(
            await allEvents(service.generate(request(toolTurn), using: Self.plain)) == [
                .failed(.imagesNotSupported, nil)
            ]
        )
    }

    @Test func earlierImagesAreLeftOutForAModelThatDoesNotTakeThem() async throws {
        let engine = ScriptedEngine(responses: [.reply("In words: growth.")])
        let service = service(engine)
        let followUp = ChatMessage(role: .user, content: "And in words?")

        let events = await allEvents(
            service.generate(request([Self.question, Self.answer, followUp]), using: Self.plain)
        )

        #expect(events.contains(.text("In words: growth.")))
        let sent = try #require(await engine.requests.first)
        #expect(sent.imageCount == 0)
        #expect(sent.messages.map(\.attachments) == [[Self.notes], [], []])
        #expect(ScriptedEngine.promptImages(for: sent) == [[], [], []])
        #expect(sent.messages.map(\.id) == [Self.question.id, Self.answer.id, followUp.id])
        // What is counted is what is sent.
        #expect(await engine.tokenCountRequests.allSatisfy { $0.imageCount == 0 })
    }

    @Test func aToolRequestCarriesImagesToo() async throws {
        let engine = ScriptedEngine(responses: [.reply("Done.")])
        let tool = ToolSpec(name: "read_file", description: "Reads a file.", parameters: [:])
        let model = Fixture.model("org/vision-tools", supportsTools: true, supportsImages: true)

        _ = await allEvents(service(engine).generate(request([Self.question], tools: [tool]), using: model))

        let sent = try #require(await engine.requests.first)
        #expect(sent.tools == [tool])
        #expect(ScriptedEngine.promptImages(for: sent) == [[Self.chart.id, Self.photo.id]])
    }

    // MARK: Token counts and the context window

    @Test func theScriptedEngineCountsAnImageAsAFixedNumberOfTokens() {
        #expect(ScriptedEngine.tokensPerImage == 64)
        // Four words of the file's block, three typed, and two images.
        #expect(ScriptedEngine.wordCount(request([Self.question])) == 4 + 3 + 2 * 64)
        #expect(ScriptedEngine.wordCount(request([Self.question]).shown(to: Self.plain)) == 4 + 3)
        #expect(ScriptedEngine.promptImages(for: request([])).isEmpty)
    }

    @Test func aFootprintGivesNoBoundForANewMessageWithImages() {
        let model = Self.vision.ref
        let first = ChatMessage(role: .user, content: "Hello.")
        let reply = ChatMessage(role: .assistant, content: "Hi.")
        let footprint = ContextFootprint(
            model: model,
            messages: [first],
            reply: "Hi.",
            promptTokens: 20,
            outputTokens: 5
        )
        let words = ChatMessage(role: .user, content: "ok")
        let picture = ChatMessage(role: .user, content: "ok", attachments: [Self.chart])

        #expect(footprint.upperBound(for: [first, reply, words], model: model) != nil)
        #expect(
            footprint.upperBound(for: [first, reply, picture], model: model) == nil,
            "An image's tokens cannot be bounded by its bytes"
        )
        #expect(footprint.upperBound(for: [first, picture], model: model) == nil)
    }

    @Test func imagesAlreadyCountedAreInTheBoundAndTellOneMessageFromAnother() {
        let model = Self.vision.ref
        let footprint = ContextFootprint(
            model: model,
            messages: [Self.question],
            reply: Self.answer.content,
            promptTokens: 300,
            outputTokens: 10
        )
        let words = ChatMessage(role: .user, content: "ok")
        let allowance = ContextFootprint.templateAllowance

        // The images of the first message were in the prompt that was counted.
        #expect(
            footprint.upperBound(for: [Self.question, Self.answer, words], model: model) == 310 + allowance + 2
                + allowance
        )
        // The same words with other images, or without them, are another message.
        var other = Self.question
        other.attachments = [Self.image("chart.png"), Self.notes, Self.photo]
        #expect(footprint.upperBound(for: [other, Self.answer, words], model: model) == nil)
        let hidden = Self.question.shown(toModelTakingImages: false)
        #expect(footprint.upperBound(for: [hidden, Self.answer, words], model: model) == nil)
    }

    /// A window of 400 tokens: 100 kept for the response, 300 for the prompt, 150 after a trim.
    static let smallVision = Fixture.model("org/small-vision", contextLength: 400, supportsImages: true)

    @Test func aFollowUpWithAnImageIsAlwaysCounted() async throws {
        let engine = ScriptedEngine(responses: [
            .reply("a", promptTokens: 10), .reply("b", promptTokens: 20), .reply("c"),
        ])
        let service = service(engine)
        let conversation = UUID()
        var history = [ChatMessage(role: .user, content: "Hello there")]
        _ = await allEvents(service.generate(request(history, conversation: conversation), using: Self.smallVision))
        #expect(await engine.tokenCountRequests.count == 1)

        // A few words more: bounded by their bytes, not counted.
        history += [ChatMessage(role: .assistant, content: "a"), ChatMessage(role: .user, content: "ok")]
        _ = await allEvents(service.generate(request(history, conversation: conversation), using: Self.smallVision))
        #expect(await engine.tokenCountRequests.count == 1)

        // A few words and an image: counted, whatever the image's size in bytes.
        history += [
            ChatMessage(role: .assistant, content: "b"),
            ChatMessage(role: .user, content: "ok", attachments: [Self.chart]),
        ]
        let events = await allEvents(
            service.generate(request(history, conversation: conversation), using: Self.smallVision)
        )
        #expect(await engine.tokenCountRequests.count == 2)
        #expect(await engine.tokenCountRequests.last?.imageCount == 1)
        #expect(events.contains(.text("c")))
    }

    @Test func anOldExchangeIsDroppedWithItsImages() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok")])
        let service = service(engine)
        // Four images are 256 tokens; with the words, and a fifth image after them, over 300.
        let album = (1...4).map { Self.image("\($0).png") }
        let messages = [
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "Look at these.", attachments: album),
            ChatMessage(role: .assistant, content: "Four pictures."),
            ChatMessage(role: .user, content: "And this?", attachments: [Self.chart]),
        ]

        let events = await allEvents(service.generate(request(messages), using: Self.smallVision))

        #expect(events.contains(.contextTrimmed(firstIncludedMessageID: messages[3].id)))
        let sent = try #require(await engine.requests.first)
        #expect(sent.messages == [messages[0], messages[3]])
        #expect(sent.imageCount == 1)
        #expect(ScriptedEngine.promptImages(for: sent) == [[Self.chart.id]])
    }

    @Test func aMessageWhoseImagesDoNotFitFailsAndNothingIsSent() async {
        let engine = ScriptedEngine(responses: [.reply("never")])
        let album = (1...5).map { Self.image("\($0).png") }
        let message = ChatMessage(role: .user, content: "Look.", attachments: album)

        let events = await allEvents(service(engine).generate(request([message]), using: Self.smallVision))

        #expect(events.last == .failed(.promptTooLong(promptTokens: 321, limit: 300), nil))
        #expect(await engine.requests.isEmpty)
    }
}
