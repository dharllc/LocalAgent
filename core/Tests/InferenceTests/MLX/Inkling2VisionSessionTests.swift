import CoreImage
import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import Inference

/// A tokenizer for the fixture models, whose vocabulary is numbers: the text "3 17 5" is
/// the tokens 3, 17 and 5. Its chat template writes each message's parts one after the
/// other, an image as the image token, which is how the released model's template marks
/// one (among its own markers, which the fixtures have no tokens for).
struct NumberTokenizer: MLXLMCommon.Tokenizer {
    static let imageToken = "<|img|>"
    static let imageTokenID = 118

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        text.split(separator: " ").compactMap { $0 == Self.imageToken ? Self.imageTokenID : Int($0) }
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map { "\($0) " }.joined()
    }

    func convertTokenToId(_ token: String) -> Int? {
        token == Self.imageToken ? Self.imageTokenID : Int(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        id == Self.imageTokenID ? Self.imageToken : "\(id)"
    }

    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        messages.flatMap { message -> [Int] in
            if let text = message["content"] as? String { return encode(text: text, addSpecialTokens: false) }
            let parts = message["content"] as? [[String: String]] ?? []
            return parts.flatMap { part in
                part["type"] == "image"
                    ? [Self.imageTokenID] : encode(text: part["text"] ?? "", addSpecialTokens: false)
            }
        }
    }
}

/// A request's way to an Inkling 2 model through the library's own types: chat messages
/// with images on them, the model's input processor, and the library's chat session with
/// its prompt cache. With the fixture models, so in the default suite.
@Suite(.serialized) struct Inkling2VisionSessionTests {
    typealias Fixture = Inkling2VisionReferenceTests.Fixture

    static func text(_ tokens: some Sequence<Int32>) -> String {
        tokens.map { "\($0)" }.joined(separator: " ")
    }

    static func processor(_ fixture: Fixture) -> Inkling2InputProcessor {
        Inkling2InputProcessor(
            text: TextProcessor(),
            tokenizer: NumberTokenizer(),
            settings: fixture.settings,
            imageTokenID: fixture.model.configuration.imageTokenID
        )
    }

    /// Stands in for the library's processor of language models: the chat template alone.
    struct TextProcessor: UserInputProcessor {
        func prepare(input: UserInput) throws -> LMInput {
            let messages = Inkling2MessageGenerator().generate(from: input)
            return LMInput(tokens: MLXArray(try NumberTokenizer().applyChatTemplate(messages: messages)))
        }
    }

    /// The fixture's prompt as a conversation: the images on the messages that show them,
    /// each held a different way.
    static func conversation(_ fixture: Fixture) throws -> [Chat.Message] {
        let tokens = fixture.tokens
        let first = try #require(CIImage(contentsOf: Fixture.imageURL("a")))
        return [
            .user(text(tokens[0..<7])),
            .user(text(tokens[13..<22]), images: [.ciImage(first)]),
            .user(text(tokens[28..<34]), images: [.url(Fixture.imageURL("b"))]),
            .assistant(text(tokens[34..<42])),
            .user(text(tokens[44..<50]), images: [.url(Fixture.imageURL("c"))]),
        ]
    }

    /// The processor renders a conversation with images to the reference processor's
    /// tokens (one placeholder per block of each image) and the reference's pixels, from
    /// images held as files and as images in memory.
    @Test func preparesAConversationWithImagesAsTheReferenceDoes() async throws {
        let fixture = try Fixture("vision-f32")
        let input = UserInput(chat: try Self.conversation(fixture))
        #expect(input.images.count == 3)
        let prepared = try await Self.processor(fixture).prepare(input: input)

        #expect(prepared.text.tokens.asArray(Int32.self) == fixture.tokens)
        #expect(prepared.text.tokens.ndim == 1 && prepared.text.mask == nil)
        let image = try #require(prepared.image)
        #expect(image.frames?.map { [$0.t, $0.h, $0.w] } == [[1, 2, 3], [1, 3, 2], [1, 2, 1]])
        let reference = try #require(fixture.expected["pixel_values"])
        #expect(image.pixels.shape == reference.shape)
        #expect(image.pixels.asArray(Float.self) == reference.asArray(Float.self))
    }

    /// The session's wish to have every image at 512 by 512 is not followed: an image keeps
    /// its own size, and its own number of tokens.
    @Test func doesNotResizeAnImageToTheSessionsDefault() async throws {
        let fixture = try Fixture("vision-f32")
        var input = UserInput(chat: [.user("1 2", images: [.url(Fixture.imageURL("a"))])])
        input.processing.resize = CGSize(width: 512, height: 512)
        let prepared = try await Self.processor(fixture).prepare(input: input)
        #expect(prepared.image?.frames?.map { [$0.h, $0.w] } == [[2, 3]])
        #expect(prepared.text.tokens.size == 2 + 6)
    }

    /// A request without images is the text processor's, untouched.
    @Test func leavesARequestWithoutImagesToTheLibrarysProcessor() async throws {
        let fixture = try Fixture("vision-f32")
        let prepared = try await Self.processor(fixture).prepare(input: UserInput(chat: [.user("4 5 6")]))
        #expect(prepared.text.tokens.asArray(Int32.self) == [4, 5, 6])
        #expect(prepared.image == nil)
    }

    /// An image the request names but that cannot be read fails the request, and so does a
    /// message whose own text holds the image placeholder.
    @Test func failsARequestWhoseImagesCannotBePlaced() async throws {
        let fixture = try Fixture("vision-f32")
        let processor = Self.processor(fixture)
        let missing = UserInput(chat: [.user("1", images: [.url(URL(fileURLWithPath: "/nonexistent/picture.png"))])])
        await #expect(throws: Inkling2ImageError.unreadable) { _ = try await processor.prepare(input: missing) }
        let typed = UserInput(chat: [.user("1 <|img|> 2", images: [.url(Fixture.imageURL("a"))])])
        await #expect(throws: Inkling2ImageError.placeholderMismatch(images: 1, placeholders: 2)) {
            _ = try await processor.prepare(input: typed)
        }
        // An image on a message the model's template takes no images in is not placed.
        let misplaced = UserInput(chat: [.assistant("1", images: [.url(Fixture.imageURL("a"))]), .user("2")])
        await #expect(throws: Inkling2ImageError.placeholderMismatch(images: 1, placeholders: 0)) {
            _ = try await processor.prepare(input: misplaced)
        }
    }

    /// An image held as an array of pixel values is read too.
    @Test func readsAnImageGivenAsAnArray() async throws {
        let fixture = try Fixture("vision-f32")
        let pixels = try #require(try Inkling2ImageFixture.expected()["image_c"])
        let input = UserInput(chat: [.user("1", images: [.array(pixels)])])
        let prepared = try await Self.processor(fixture).prepare(input: input)
        let fromFile = try await Self.processor(fixture).prepare(
            input: UserInput(chat: [.user("1", images: [.url(Fixture.imageURL("c"))])])
        )
        #expect(prepared.image?.pixels.asArray(Float.self) == fromFile.image?.pixels.asArray(Float.self))
    }

    /// How a message with images is handed to the chat template: its images first, then
    /// its text, each a part of its own, as the reference lays one out. An image's name
    /// goes before it in square brackets, unless it holds a character that image
    /// placeholders are made of.
    @Test func writesAMessagesImagesBeforeItsText() throws {
        let image = UserInput.Image.url(Fixture.imageURL("a"))
        let generator = Inkling2MessageGenerator()

        let plain = generator.generate(message: .user("What is this?", images: [image, image]))
        #expect(plain["role"] as? String == "user")
        #expect(
            plain["content"] as? [[String: String]] == [
                ["type": "image"], ["type": "image"], ["type": "text", "text": "What is this?"],
            ]
        )
        // No text: the part is still written, empty, as in the reference.
        let silent = generator.generate(message: .user("", images: [image]))
        #expect(silent["content"] as? [[String: String]] == [["type": "image"], ["type": "text", "text": ""]])

        let named = generator.generate(
            message: .user(
                "Compare.",
                images: [.url(Fixture.imageURL("a"), label: "before.png"), .url(Fixture.imageURL("b"), label: "<|x|>")]
            )
        )
        #expect(
            named["content"] as? [[String: String]] == [
                ["type": "text", "text": "[before.png]"], ["type": "image"], ["type": "image"],
                ["type": "text", "text": "Compare."],
            ]
        )

        // A tool's result may carry an image; a message without one stays plain text.
        let tool = generator.generate(
            message: Chat.Message(role: .tool, content: "shot", images: [image], tool: .result(id: "1", name: "grab"))
        )
        #expect(tool["content"] as? [[String: String]] == [["type": "image"], ["type": "text", "text": "shot"]])
        #expect(tool["name"] as? String == "grab")
        #expect(generator.generate(message: .user("Hello"))["content"] as? String == "Hello")
        #expect(generator.generate(message: .system("Be brief", images: [image]))["content"] as? String == "Be brief")
    }

    // MARK: - Through the library's chat session

    struct Turn {
        var tokens: [Int]
        var processed: Int
        var cached: Int
    }

    /// One turn through a session: the tokens it generated, and how much of the prompt was
    /// evaluated and how much came from the cache.
    static func respond(_ session: ChatSession, to messages: [Chat.Message]) async throws -> Turn {
        var text = ""
        var turn = Turn(tokens: [], processed: 0, cached: 0)
        for try await item in session.streamDetails(to: messages) {
            switch item {
            case .chunk(let chunk): text += chunk
            case .info(let info):
                (turn.processed, turn.cached) = (info.promptTokenCount, info.cachedPromptTokenCount)
            default: break
            }
        }
        turn.tokens = NumberTokenizer().encode(text: text, addSpecialTokens: false)
        return turn
    }

    /// The most likely token after `tokens`, shown the given images, worked out apart from
    /// any session: the whole prompt fed at once into a fresh cache.
    static func nextToken(_ fixture: Fixture, after tokens: [Int32], images names: [String]) throws -> Int {
        let (pixels, grids) = try fixture.blocks(of: names)
        let features = try fixture.model.imageFeatures(pixels, grids: grids)
        let embeddings = fixture.model.embeddings(of: MLXArray(tokens, [1, tokens.count]), imageFeatures: features)
        let logits = fixture.model.logits(fixture.model.backbone(embeddings: embeddings, cache: nil))
        return argMax(logits[0, -1], axis: -1).item(Int.self)
    }

    /// A conversation through `ChatSession`, as the engine holds one: a first turn with two
    /// images, a follow-up of text, and a turn that brings a third image.
    ///
    /// The session renders the whole conversation on every turn, images included. What it
    /// evaluates is only what is new: the follow-up continues the prompt cache past the
    /// images, and the turn with the new image continues it too, the tower seeing that
    /// image alone. Each turn's first token is the one the model gives when the same
    /// conversation is fed whole into a fresh cache.
    @Test func continuesASessionsCacheAcrossTurnsWithImages() async throws {
        let fixture = try Fixture("vision-f32")
        let tokens = fixture.tokens
        let context = ModelContext(
            configuration: ModelConfiguration(directory: fixture.directory),
            model: fixture.model,
            processor: Self.processor(fixture),
            tokenizer: NumberTokenizer()
        )
        let session = ChatSession(
            ModelContainer(context: context),
            generateParameters: GenerateParameters(maxTokens: 3, temperature: 0)
        )
        let first = try #require(CIImage(contentsOf: Fixture.imageURL("a")))

        // The prompt of the fixture: 34 tokens, 12 of them the two images.
        let opening: [Chat.Message] = [
            .user(Self.text(tokens[0..<7])),
            .user(Self.text(tokens[13..<22]), images: [.ciImage(first)]),
            .user(Self.text(tokens[28..<34]), images: [.url(Fixture.imageURL("b"))]),
        ]
        let one = try await Self.respond(session, to: opening)
        #expect(one.processed == 34 && one.cached == 0)
        #expect(one.tokens.count == 3)
        // The reference's own most likely token after the prompt.
        let reference = try #require(fixture.expected["logits_single"])
        let expected = argMax(reference[33, ..<fixture.realVocabulary], axis: -1).item(Int.self)
        #expect(one.tokens.first == expected)
        var history = Array(tokens[0..<34]) + one.tokens.map { Int32($0) }
        try #require(!one.tokens.contains(NumberTokenizer.imageTokenID))

        // A follow-up of text: everything before it comes from the cache.
        let followUp = Array(tokens[34..<40])
        let two = try await Self.respond(session, to: [.user(Self.text(followUp))])
        #expect(two.cached == 37 && two.processed == 6)
        #expect(two.tokens.first == (try Self.nextToken(fixture, after: history + followUp, images: ["a", "b"])))
        history += followUp + two.tokens.map { Int32($0) }
        try #require(!two.tokens.contains(NumberTokenizer.imageTokenID))

        // A turn with a new image: the cache is continued, and only the new image's two
        // tokens and its text are evaluated.
        let later = Array(tokens[44..<50])
        let three = try await Self.respond(
            session,
            to: [.user(Self.text(later), images: [.url(Fixture.imageURL("c"))])]
        )
        #expect(three.cached == 46 && three.processed == 8)
        let withImage = history + [Int32(NumberTokenizer.imageTokenID), Int32(NumberTokenizer.imageTokenID)] + later
        #expect(three.tokens.first == (try Self.nextToken(fixture, after: withImage, images: ["a", "b", "c"])))
    }
}
