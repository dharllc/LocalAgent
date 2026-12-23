import CoreImage
import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import Inference

/// A tokenizer for the Qwen4-Exp fixture models, whose vocabulary is numbers: the text
/// "3 17 5" is the tokens 3, 17 and 5. Its chat template writes each message's parts one
/// after the other, an image as the released template writes one: the vision start token,
/// one image token, the vision end token.
struct Qwen4ExpNumberTokenizer: MLXLMCommon.Tokenizer {
    static let (visionStart, visionEnd, imageToken) = (94, 95, 96)

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        text.split(separator: " ").compactMap { convertTokenToId(String($0)) }
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map { "\($0) " }.joined()
    }

    func convertTokenToId(_ token: String) -> Int? {
        token == Qwen4ExpInputProcessor.imageTokenText ? Self.imageToken : Int(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        id == Self.imageToken ? Qwen4ExpInputProcessor.imageTokenText : "\(id)"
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
                    ? [Self.visionStart, Self.imageToken, Self.visionEnd]
                    : encode(text: part["text"] ?? "", addSpecialTokens: false)
            }
        }
    }
}

/// A request's way to a Qwen4-Exp model through the library's own types: chat messages
/// with images on them, the model's input processor, the model's `prepare`, and the
/// library's chat session with its prompt cache. With the fixture models, so in the
/// default suite.
@Suite(.serialized) struct Qwen4ExpVisionSessionTests {
    typealias Fixture = Qwen4ExpVisionReferenceTests.Fixture

    static func text(_ tokens: some Sequence<Int32>) -> String {
        tokens.map { "\($0)" }.joined(separator: " ")
    }

    static func imageURL(_ name: String) throws -> URL {
        try Fixture.folder("images").appending(path: "\(name).png")
    }

    static func processor(_ fixture: Fixture) throws -> Qwen4ExpInputProcessor {
        try Qwen4ExpLoader.processor(
            for: fixture.model,
            tokenizer: Qwen4ExpNumberTokenizer(),
            directory: fixture.directory
        )
    }

    /// The fixture's prompt as a conversation: image A on the second message, held in
    /// memory as the app hands images over, image B on the third, held as a file.
    static func conversation(_ fixture: Fixture) throws -> [Chat.Message] {
        let tokens = fixture.tokens
        let first = try #require(CIImage(contentsOf: try imageURL("a")))
        return [
            .user(text(tokens[0..<3])),
            .user(text(tokens[11..<16]), images: [.ciImage(first)]),
            .user(text(tokens[30..<40]), images: [.url(try imageURL("b"))]),
        ]
    }

    // MARK: - The processor

    /// The processor renders a conversation with images to the fixture's tokens (one image
    /// token for every token of each image) and the reference processor's pixels.
    @Test func preparesAConversationWithImagesAsTheReferenceDoes() async throws {
        let fixture = try Fixture("vision-f32")
        let input = UserInput(chat: try Self.conversation(fixture))
        #expect(input.images.count == 2)
        let prepared = try Self.processor(fixture).prepare(input: input)

        #expect(prepared.text.tokens.asArray(Int32.self) == Array(fixture.tokens[..<40]))
        // One dimension and no mask: with a mask the library's session rebuilds its cache.
        #expect(prepared.text.tokens.ndim == 1 && prepared.text.mask == nil)
        let image = try #require(prepared.image)
        #expect(image.frames?.map { [$0.t, $0.h, $0.w] } == [[1, 4, 6], [1, 8, 6]])
        let reference = concatenated([
            try #require(fixture.processed["a.pixel_values"]), try #require(fixture.processed["b.pixel_values"]),
        ])
        #expect(image.pixels.shape == reference.shape)
        #expect(image.pixels.asArray(Float.self) == reference.asArray(Float.self))
    }

    /// The session's wish to have every image at 512 by 512 is not followed: the model's
    /// own processor decides an image's size, as in the reference.
    @Test func doesNotResizeAnImageToTheSessionsDefault() async throws {
        let fixture = try Fixture("vision-f32")
        var input = UserInput(chat: [.user("1 2", images: [.url(try Self.imageURL("a"))])])
        input.processing.resize = CGSize(width: 512, height: 512)
        let prepared = try Self.processor(fixture).prepare(input: input)
        #expect(prepared.image?.frames?.map { [$0.h, $0.w] } == [[4, 6]])
        #expect(prepared.text.tokens.size == 2 + 2 + 6)
    }

    /// A request without images is the chat template's tokens and nothing else, as before
    /// the model took images.
    @Test func aRequestWithoutImagesIsItsTokens() async throws {
        let fixture = try Fixture("vision-f32")
        let prepared = try Self.processor(fixture).prepare(input: UserInput(chat: [.user("4 5 6")]))
        #expect(prepared.text.tokens.asArray(Int32.self) == [4, 5, 6])
        #expect(prepared.text.tokens.ndim == 1 && prepared.text.mask == nil && prepared.image == nil)
    }

    /// An image that cannot be read fails the request, and so does a message whose own text
    /// holds the image placeholder, or a model whose files have no tower.
    @Test func failsARequestWhoseImagesCannotBePlaced() async throws {
        let fixture = try Fixture("vision-f32")
        let processor = try Self.processor(fixture)
        let missing = UserInput(chat: [.user("1", images: [.url(URL(fileURLWithPath: "/nonexistent/picture.png"))])])
        #expect(throws: Inkling2ImageError.unreadable) { _ = try processor.prepare(input: missing) }
        let typed = UserInput(chat: [.user("1 <|image_pad|> 2", images: [.url(try Self.imageURL("a"))])])
        #expect(throws: Qwen4ExpImageError.placeholders(expected: 1, found: 2)) {
            _ = try processor.prepare(input: typed)
        }

        // The text fixtures describe a tower in their config and have no weights for one.
        let textOnly = try Qwen4ExpReferenceTests.Fixture("dense-f32")
        #expect(textOnly.model.configuration.vision != nil && textOnly.model.visionTower == nil)
        let directory = try Fixture.folder("dense-f32")
        let plain = try Qwen4ExpLoader.processor(
            for: textOnly.model,
            tokenizer: Qwen4ExpNumberTokenizer(),
            directory: directory
        )
        #expect(plain.images == nil)
        #expect(throws: Qwen4ExpImageError.noVisionTower) {
            _ = try plain.prepare(input: UserInput(chat: [.user("1", images: [.url(try Self.imageURL("a"))])]))
        }
        #expect(try plain.prepare(input: UserInput(chat: [.user("1 2")])).text.tokens.asArray(Int32.self) == [1, 2])
    }

    /// At load the processor's settings are held against the tower's, and the image token
    /// the template writes against the one the model is told.
    @Test func refusesAProcessorThatDoesNotFitTheModel() throws {
        let fixture = try Fixture("vision-f32")
        struct OtherTokenizer: MLXLMCommon.Tokenizer {
            let base = Qwen4ExpNumberTokenizer()
            func encode(text: String, addSpecialTokens: Bool) -> [Int] {
                base.encode(text: text, addSpecialTokens: false)
            }
            func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
                base.decode(tokenIds: tokenIds, skipSpecialTokens: false)
            }
            func convertTokenToId(_ token: String) -> Int? { 97 }
            func convertIdToToken(_ id: Int) -> String? { nil }
            var bosToken: String? { nil }
            var eosToken: String? { nil }
            var unknownToken: String? { nil }
            func applyChatTemplate(
                messages: [[String: any Sendable]],
                tools: [[String: any Sendable]]?,
                additionalContext: [String: any Sendable]?
            ) throws -> [Int] { [] }
        }
        #expect(throws: Qwen4ExpConfigurationError.invalid("the image token is not the one the model is told")) {
            _ = try Qwen4ExpLoader.processor(
                for: fixture.model,
                tokenizer: OtherTokenizer(),
                directory: fixture.directory
            )
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"patch_size": 14}"#.utf8).write(to: directory.appending(path: "preprocessor_config.json"))
        #expect(
            throws: Qwen4ExpConfigurationError.invalid("the image processor's patches are not the vision tower's")
        ) {
            _ = try Qwen4ExpLoader.processor(
                for: fixture.model,
                tokenizer: Qwen4ExpNumberTokenizer(),
                directory: directory
            )
        }
    }

    /// How a message with images is handed to the chat template: its images first, then
    /// its text, each a part of its own, as the reference lays one out. Messages without
    /// images are as they were.
    @Test func writesAMessagesImagesBeforeItsText() throws {
        let image = UserInput.Image.url(try Self.imageURL("a"))
        let generator = Qwen4ExpMessageGenerator()
        let plain = generator.generate(message: .user("What is this?", images: [image, image]))
        #expect(plain["role"] as? String == "user")
        #expect(
            plain["content"] as? [[String: String]] == [
                ["type": "image"], ["type": "image"], ["type": "text", "text": "What is this?"],
            ]
        )
        let silent = generator.generate(message: .user("", images: [image]))
        #expect(silent["content"] as? [[String: String]] == [["type": "image"], ["type": "text", "text": ""]])
        #expect(generator.generate(message: .user("Hello"))["content"] as? String == "Hello")
        let reply = generator.generate(message: .assistant("thinking</think>\n\nPink."))
        #expect(reply["content"] as? String == "\n\nPink." && reply["reasoning_content"] as? String == "thinking")
    }

    // MARK: - The model's entry point

    /// The last position's output after `prepare`, and the outputs of the tokens fed after.
    static func outputs(_ fixture: Fixture, after result: PrepareResult, cache: [KVCache]) throws -> MLXArray {
        guard case .logits(let output) = result else {
            Issue.record("a call with images answers with its outputs")
            return MLXArray.zeros([0])
        }
        #expect(output.logits.shape == [1, 1, 100])
        return concatenated([output.logits[0]] + (try fixture.decode(cache: cache)), axis: 0)
    }

    /// The prompt with both images through `prepare`, as the library's generation calls
    /// it: in one piece, and in chunks of 7 tokens, which cut through both images. The
    /// output for the prompt's last token and for the six tokens after it are the
    /// reference's.
    @Test(arguments: [nil, 7] as [Int?])
    func preparesAPromptWithImagesAsTheLibraryAsksIt(stepSize: Int?) throws {
        let fixture = try Fixture("vision-f32")
        let cache = try fixture.model.newCache(parameters: nil)
        let input = LMInput(
            text: .init(tokens: MLXArray(Array(fixture.tokens[..<40]))),
            image: try fixture.processedImage(["a", "b"])
        )
        let progress = ProgressLog()
        let result = try fixture.model.prepare(
            input,
            cache: cache,
            state: nil,
            prefill: PrefillParameters(stepSize: stepSize) { processed, total in progress.add(processed, total) }
        )
        let outputs = try Self.outputs(fixture, after: result, cache: cache)
        let reference = try #require(fixture.expected["logits_single"])[39...]
        let differences = abs(outputs - reference).max(axis: -1).asArray(Float.self)
        #expect(differences.allSatisfy { $0 < 1e-4 }, "\(differences)")
        // Progress ends at the whole prompt.
        #expect(progress.last == [40, 40])
        #expect(stepSize == nil || progress.count == 7)
    }

    final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [[Int]] = []
        func add(_ processed: Int, _ total: Int) { lock.withLock { entries.append([processed, total]) } }
        var last: [Int]? { lock.withLock { entries.last } }
        var count: Int { lock.withLock { entries.count } }
    }

    /// A conversation as the library's session feeds one: a first turn with image A, then
    /// only what is new, which is the rest of the prompt with image B, carved out of the
    /// whole conversation by the model itself. The second turn's positions carry on from
    /// the first's. Then a turn of text alone, which is prefilled as text. Every output
    /// compared is the reference's for the whole prompt fed at once.
    @Test(arguments: ["vision-f32", "vision-quant"])
    func continuesACachedPromptWithANewImage(variant: String) throws {
        let fixture = try Fixture(variant)
        let model = fixture.model
        let cache = try model.newCache(parameters: nil)
        let whole = LMInput(
            text: .init(tokens: MLXArray(Array(fixture.tokens[..<40]))),
            image: try fixture.processedImage(["a", "b"])
        )
        let opening = LMInput(
            text: .init(tokens: MLXArray(Array(fixture.tokens[..<16]))),
            image: try fixture.processedImage(["a"])
        )
        let first = try model.prepare(opening, cache: cache, state: nil, prefill: PrefillParameters())
        guard case .logits(let afterFirst) = first else {
            Issue.record("a call with images answers with its outputs")
            return
        }
        let reference = try #require(fixture.expected["logits_single"])
        let tolerance: Float = variant == "vision-f32" ? 1e-4 : 0.3
        #expect(abs(afterFirst.logits[0, 0].asType(.float32) - reference[15]).max().item(Float.self) < tolerance)

        let rest = try #require(model.splitPreparedInput(whole, droppingFirst: 16))
        #expect(rest.text.tokens.asArray(Int32.self) == Array(fixture.tokens[16..<40]))
        #expect(rest.image?.frames?.map { [$0.h, $0.w] } == [[8, 6]] && rest.image?.pixels.dim(0) == 48)
        let second = try model.prepare(rest, cache: cache, state: nil, prefill: PrefillParameters())
        let outputs = try Self.outputs(fixture, after: second, cache: cache).asType(.float32)
        let differences = abs(outputs - reference[39...]).max(axis: -1).asArray(Float.self)
        ModelTests.note("\(variant) as a conversation: \(Qwen4ExpVisionReferenceTests.summary(differences))")
        #expect(differences.allSatisfy { $0 < tolerance }, "\(differences)")
    }

    /// After an image, text handed to `prepare` is prefilled the library's way and still
    /// lands on the positions the image left: the six tokens after the prompt, as one turn.
    @Test func prefillsTextAfterAnImageTheLibrarysWay() throws {
        let fixture = try Fixture("vision-f32")
        let model = fixture.model
        let cache = try model.newCache(parameters: nil)
        let whole = LMInput(
            text: .init(tokens: MLXArray(Array(fixture.tokens[..<40]))),
            image: try fixture.processedImage(["a", "b"])
        )
        _ = try model.prepare(whole, cache: cache, state: nil, prefill: PrefillParameters())
        let followUp = LMInput(tokens: MLXArray(Array(fixture.tokens[40...])))
        // In chunks of 2: all but the last token go into the cache, the last is handed back.
        guard
            case .tokens(let remaining) = try model.prepare(
                followUp,
                cache: cache,
                state: nil,
                prefill: PrefillParameters(stepSize: 2)
            )
        else {
            Issue.record("text is handed back as tokens")
            return
        }
        #expect(remaining.tokens.asArray(Int32.self) == [fixture.tokens[45]])
        let output = model(remaining.tokens.reshaped(1, -1), cache: cache)
        let reference = try #require(fixture.expected["logits_single"])
        #expect(abs(output[0, 0] - reference[45]).max().item(Float.self) < 1e-4)
    }

    /// What the model declines to split: a cut inside an image, input it did not prepare.
    @Test func splitsAPreparedPromptOnlyWhereItCan() throws {
        let fixture = try Fixture("vision-f32")
        let model = fixture.model
        let tokens = MLXArray(Array(fixture.tokens[..<40]))
        let image = try fixture.processedImage(["a", "b"])
        let whole = LMInput(text: .init(tokens: tokens), image: image)

        // Before image A: everything is new. After both images: only text is.
        let all = try #require(model.splitPreparedInput(whole, droppingFirst: 3))
        #expect(all.text.tokens.size == 37 && all.image?.frames?.count == 2 && all.image?.pixels.dim(0) == 72)
        let tail = try #require(model.splitPreparedInput(whole, droppingFirst: 30))
        #expect(tail.text.tokens.asArray(Int32.self) == Array(fixture.tokens[30..<40]) && tail.image == nil)

        // Image A is tokens 4 to 9, image B tokens 17 to 28.
        #expect(model.splitPreparedInput(whole, droppingFirst: 6) == nil)
        #expect(model.splitPreparedInput(whole, droppingFirst: 20) == nil)
        #expect(model.splitPreparedInput(whole, droppingFirst: 40) == nil)
        #expect(model.splitPreparedInput(whole, droppingFirst: -1) == nil)
        #expect(model.splitPreparedInput(LMInput(tokens: tokens), droppingFirst: 3) == nil)
        let masked = LMInput(text: .init(tokens: tokens, mask: MLXArray.ones([40])), image: image)
        #expect(model.splitPreparedInput(masked, droppingFirst: 3) == nil)
        let unframed = LMInput(text: .init(tokens: tokens), image: .init(pixels: image.pixels))
        #expect(model.splitPreparedInput(unframed, droppingFirst: 3) == nil)
    }

    /// Images the model cannot place are refused, not guessed at.
    @Test func refusesImagesThatDoNotMatchThePrompt() throws {
        let fixture = try Fixture("vision-f32")
        let model = fixture.model
        let tokens = MLXArray(Array(fixture.tokens[..<40]))
        let image = try fixture.processedImage(["a", "b"])
        func prepare(_ input: LMInput, with model: Qwen4ExpModel = model) throws {
            _ = try model.prepare(input, cache: try model.newCache(parameters: nil), state: nil, prefill: .init())
        }
        // Patches that are not the sizes given, and sizes that are not whole image tokens.
        #expect(throws: Qwen4ExpImageError.unreadable) {
            try prepare(
                LMInput(text: .init(tokens: tokens), image: .init(pixels: image.pixels[1...], frames: image.frames))
            )
        }
        #expect(throws: Qwen4ExpImageError.unreadable) {
            try prepare(
                LMInput(
                    text: .init(tokens: tokens),
                    image: .init(pixels: image.pixels, frames: [THW(1, 3, 8), THW(1, 8, 6)])
                )
            )
        }
        // One image for a prompt that marks two.
        #expect(throws: Qwen4ExpImageError.placeholders(expected: 1, found: 1)) {
            try prepare(LMInput(text: .init(tokens: tokens), image: try fixture.processedImage(["a"])))
        }
        // A model whose files have no tower.
        let textOnly = try Qwen4ExpReferenceTests.Fixture("dense-f32")
        #expect(throws: Qwen4ExpImageError.noVisionTower) {
            try prepare(LMInput(text: .init(tokens: tokens), image: image), with: textOnly.model)
        }
    }

    // MARK: - Text alone

    /// A model with a tower gives text the outputs it gave without one. The language
    /// model's weights here are those of the text fixture, so its reference answers apply:
    /// fed directly, and through `prepare`, which for text is the library's own prefill.
    @Test func textAloneIsUnchangedByTheTower() throws {
        let fixture = try Fixture("vision-f32")
        let model = fixture.model
        let text = try loadArrays(url: try Fixture.folder("dense-f32").appending(path: "expected.safetensors"))
        let tokens = try #require(text["input_ids"]).asArray(Int32.self)
        let reference = try #require(text["logits_single"])

        let direct = model(MLXArray(Array(tokens[..<40]), [1, 40]), cache: try model.newCache(parameters: nil))
        #expect(abs(direct[0] - reference[..<40]).max().item(Float.self) < 1e-4)

        let cache = try model.newCache(parameters: nil)
        let result = try model.prepare(
            LMInput(tokens: MLXArray(Array(tokens[..<40]))),
            cache: cache,
            state: nil,
            prefill: PrefillParameters(stepSize: 16)
        )
        guard case .tokens(let remaining) = result else {
            Issue.record("text is handed back as tokens")
            return
        }
        #expect(remaining.tokens.size == 1)
        let last = model(remaining.tokens.reshaped(1, -1), cache: cache)
        #expect(abs(last[0, 0] - reference[39]).max().item(Float.self) < 1e-4)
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
        turn.tokens = Qwen4ExpNumberTokenizer().encode(text: text, addSpecialTokens: false)
        return turn
    }

    /// The most likely token after `tokens`, shown the given images, worked out apart from
    /// any session: the whole prompt fed at once into a fresh cache.
    static func nextToken(_ fixture: Fixture, after tokens: [Int32], images names: [String]) throws -> Int {
        let input = LMInput(text: .init(tokens: MLXArray(tokens)), image: try fixture.processedImage(names))
        let cache = try fixture.model.newCache(parameters: nil)
        let result = try fixture.model.prepare(input, cache: cache, state: nil, prefill: PrefillParameters())
        guard case .logits(let output) = result else { return -1 }
        return argMax(output.logits[0, -1], axis: -1).item(Int.self)
    }

    /// A conversation through `ChatSession`, as the engine holds one, with the processing
    /// the engine asks for: a first turn with two images, a follow-up of text, and a turn
    /// that brings a third image.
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
            processor: try Self.processor(fixture),
            tokenizer: Qwen4ExpNumberTokenizer()
        )
        let session = ChatSession(
            ModelContainer(context: context),
            generateParameters: GenerateParameters(maxTokens: 3, temperature: 0),
            processing: MLXToolBridge.imageProcessing
        )

        // The prompt of the fixture: 40 tokens, 18 of them the two images.
        let one = try await Self.respond(session, to: try Self.conversation(fixture))
        #expect(one.processed == 40 && one.cached == 0)
        #expect(one.tokens.count == 3)
        // The reference's own most likely token after the prompt.
        let reference = try #require(fixture.expected["logits_single"])
        #expect(one.tokens.first == argMax(reference[39], axis: -1).item(Int.self))
        var history = Array(tokens[..<40]) + one.tokens.map { Int32($0) }
        let special = [
            Qwen4ExpNumberTokenizer.visionStart, Qwen4ExpNumberTokenizer.visionEnd, Qwen4ExpNumberTokenizer.imageToken,
        ]
        try #require(!one.tokens.contains(where: special.contains))

        // A follow-up of text: everything before it comes from the cache.
        let followUp = Array(tokens[40..<46])
        let two = try await Self.respond(session, to: [.user(Self.text(followUp))])
        #expect(two.cached == 43 && two.processed == 6)
        #expect(two.tokens.first == (try Self.nextToken(fixture, after: history + followUp, images: ["a", "b"])))
        history += followUp + two.tokens.map { Int32($0) }
        try #require(!two.tokens.contains(where: special.contains))

        // A turn with a new image, of 2 by 2 tokens: the cache is continued, and only the
        // new image, the two tokens around it and its text are evaluated.
        let later: [Int32] = [51, 52, 53]
        let three = try await Self.respond(
            session,
            to: [.user(Self.text(later), images: [.url(try Self.imageURL("half"))])]
        )
        #expect(three.cached == 52 && three.processed == 2 + 4 + 3)
        let withImage = history + [94, 96, 96, 96, 96, 95] + later
        #expect(three.tokens.first == (try Self.nextToken(fixture, after: withImage, images: ["a", "b", "half"])))
    }
}
