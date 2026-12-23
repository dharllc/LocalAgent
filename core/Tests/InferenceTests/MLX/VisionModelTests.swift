import AppCore
import CoreGraphics
import Foundation
import ImageIO
import ModelCatalog
import Testing

@testable import Inference

/// Image input against real weights: a vision model of the engine library's, loaded through
/// `InferenceService` and `MLXEngine`, shown pictures drawn in memory.
///
/// Off by default, like every test that loads a model: run with `LOCALAGENT_MODEL_TESTS=1`
/// (`make test-model`). The model is found the way the app finds one: the real catalog
/// scans the Hugging Face cache and the real image-support check says which models take
/// images. The suite selects the smallest eligible library checkpoint with a chat template.
/// `LOCALAGENT_VISION_TEST_MODEL` selects one by repository. With no eligible match the
/// suite reports that it skipped the image checks.
///
/// The results for individual checkpoints are recorded in docs/spec/inference.md, "Images".
@Suite(.enabled(if: ModelTests.isEnabled), .serialized)
struct VisionModelTests {
    /// The vision model to test with, found through the catalog. `nil` when there is none.
    static func findModel() async -> ModelDescriptor? {
        let catalog = ModelCatalog(
            folders: [ModelTests.hubFolder],
            isArchitectureSupported: MLXSupport.isArchitectureSupported,
            memoryBytes: MLXSupport.memoryBytes(of:),
            takesImages: MLXSupport.takesImages
        )
        let candidates = await catalog.models().filter { model in
            model.availability.isAvailable && model.supportsImages && model.hasChatTemplate
                && !ImageSupport.inAppArchitectures.contains(model.modelType ?? "")
        }
        if let wanted = ProcessInfo.processInfo.environment["LOCALAGENT_VISION_TEST_MODEL"] {
            return candidates.first { $0.ref.repoID == wanted }
        }
        // The smallest: the tests ask nothing a small model cannot answer.
        return candidates.min { $0.sizeOnDisk < $1.sizeOnDisk }
    }

    /// One engine and service for the suite, so the model is loaded once.
    static let engine = SummaryRecordingEngine(ModelTests.makeEngine())
    static let service = InferenceService(engine: engine, idleUnloadInterval: nil)

    struct Reply {
        var text: String
        var metrics: GenerationMetrics
    }

    /// A picture of one colour, as the app stores an image: a PNG with nothing but pixels.
    static func picture(red: CGFloat, green: CGFloat, blue: CGFloat, name: String) -> Attachment {
        let side = 448
        let context = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        let data = output as Data
        return Attachment(kind: .image, fileName: name, data: data, mediaType: "image/png", byteCount: data.count)
    }

    static let red = picture(red: 1, green: 0, blue: 0, name: "red.png")
    static let blue = picture(red: 0, green: 0, blue: 1, name: "blue.png")

    func request(_ messages: [ChatMessage], conversation: UUID) -> GenerationRequest {
        GenerationRequest(
            conversationID: conversation,
            messages: messages,
            // Reasoning tokens share the reply budget with the visible answer.
            settings: GenerationSettings(temperature: 0, maxTokens: 2048, seed: 1)
        )
    }

    /// Sends the conversation and returns the answer, or the failure it ended with.
    func ask(_ messages: [ChatMessage], conversation: UUID, model: ModelDescriptor) async -> Result<
        Reply, InferenceError
    > {
        let events = await allEvents(Self.service.generate(request(messages, conversation: conversation), using: model))
        let text = events.reduce(into: "") { text, event in
            if case .text(let part) = event { text += part }
        }
        switch events.last {
        case .finished(let metrics): return .success(Reply(text: text, metrics: metrics))
        case .failed(let error, _): return .failure(error)
        default: return .failure(.generationFailed(detail: "the response did not end"))
        }
    }

    func model() async -> ModelDescriptor? {
        let model = await Self.findModel()
        if model == nil {
            ModelTests.note("no vision model of the engine library's is on disk: image input was not checked")
        }
        return model
    }

    @Test func theModelIsShownAnImageAndSaysWhatIsInIt() async throws {
        guard let model = await model() else { return }
        ModelTests.note("vision model: \(model.ref.repoID) (\(model.modelType ?? "?"))")
        let conversation = UUID()
        let question = ChatMessage(
            role: .user,
            content: "What colour is this picture? Answer with one word.",
            attachments: [Self.red]
        )
        // What the engine counts for the prompt, before anything is generated, with and
        // without the image: the image's tokens are in the count.
        _ = try await ask([ChatMessage(role: .user, content: "Hello.")], conversation: UUID(), model: model).get()
        let counted = try await Self.engine.promptTokenCount(
            for: request([question], conversation: UUID()),
            using: model.ref
        )
        let wordsOnly = try await Self.engine.promptTokenCount(
            for: request([question.shown(toModelTakingImages: false)], conversation: UUID()),
            using: model.ref
        )
        #expect(counted > wordsOnly + 16, "The image takes tokens: \(counted) against \(wordsOnly)")

        let reply = try await ask([question], conversation: conversation, model: model).get()

        ModelTests.note("image answer: \(reply.text.prefix(80)); prompt \(reply.metrics.promptTokens) tokens")
        #expect(reply.text.lowercased().contains("red"))
        // The count made beforehand is the prompt that was processed.
        #expect(reply.metrics.promptTokens == counted)
        #expect(reply.metrics.outputTokens > 0)

        // A follow-up in words continues the conversation, whose earlier turn has the image.
        let history = [
            question,
            ChatMessage(role: .assistant, content: reply.text),
            ChatMessage(role: .user, content: "Is that a warm colour or a cold one? Answer with one word."),
        ]
        let followUp = try await ask(history, conversation: conversation, model: model).get()
        ModelTests.note(
            "follow-up: \(followUp.text.prefix(80)); \(followUp.metrics.promptTokensCached) of "
                + "\(followUp.metrics.promptTokens) prompt tokens from the cache"
        )
        #expect(followUp.text.lowercased().contains("warm"))
        #expect(followUp.metrics.promptTokens > reply.metrics.promptTokens)
    }

    @Test func aSecondImageInALaterTurnIsSeenOrRefusedWithAReason() async throws {
        guard let model = await model() else { return }
        let conversation = UUID()
        let first = ChatMessage(role: .user, content: "What colour is this picture? One word.", attachments: [Self.red])
        let answer = try await ask([first], conversation: conversation, model: model).get()
        let second = ChatMessage(role: .user, content: "And this one? One word.", attachments: [Self.blue])

        let result = await ask(
            [first, ChatMessage(role: .assistant, content: answer.text), second],
            conversation: conversation,
            model: model
        )

        switch result {
        case .success(let reply):
            ModelTests.note("second image: \(reply.text.prefix(80))")
            #expect(reply.text.lowercased().contains("blue"))
        case .failure(let error):
            // Several of the library's models take one image in a whole conversation.
            ModelTests.note("second image refused: \(error.userMessage)")
            #expect(error == .singleImageOnly)
        }
    }

    @Test func aChatInWordsWithAVisionModelWorksAsWithAnyModel() async throws {
        guard let model = await model() else { return }
        let conversation = UUID()
        let question = ChatMessage(role: .user, content: "What is the capital of France? Answer in one word.")

        let reply = try await ask([question], conversation: conversation, model: model).get()
        #expect(reply.text.contains("Paris"))
        #expect(reply.metrics.promptTokens > 0)

        let history = [
            question,
            ChatMessage(role: .assistant, content: reply.text),
            ChatMessage(role: .user, content: "And of Italy? One word."),
        ]
        let followUp = try await ask(history, conversation: conversation, model: model).get()
        ModelTests.note(
            "words only, follow-up: \(followUp.metrics.promptTokensCached) of \(followUp.metrics.promptTokens) "
                + "prompt tokens from the cache"
        )
        #expect(followUp.text.contains("Rome"))
    }

    /// A system prompt and an earlier turn are in the prompt the model is given, in a
    /// conversation in words and in one that holds an image.
    ///
    /// Three of the library's input processors build the prompt from the last message
    /// alone (`LibraryVisionProcessors`), and the app does not load a model with one of
    /// them as a vision model. This is the check that the model found here is not such a
    /// one in practice: first by counting, which needs no answer from the model (the
    /// engine's count is the prompt its processor prepares), then by asking for something
    /// only the system prompt says and something only the earlier turn says.
    @Test func theSystemPromptAndAnEarlierTurnAreInThePromptTheModelIsGiven() async throws {
        guard let model = await model() else { return }
        // Loaded, so that the engine can count.
        _ = try await ask([ChatMessage(role: .user, content: "Hello.")], conversation: UUID(), model: model).get()
        let system = ChatMessage(
            role: .system,
            content: "You are the harbour pilot for today's exercise, named MARIGOLD. "
                + "Use the harbour log to answer questions about the exercise and the boats taking part."
        )
        let earlier = ChatMessage(role: .user, content: "My boat is called Kittiwake. Please remember its name.")
        let reply = ChatMessage(role: .assistant, content: "I will remember that your boat is called Kittiwake.")
        let question = ChatMessage(
            role: .user,
            content: "What is today's exercise called, and what is my boat called? Answer in one short sentence."
        )

        for (kind, picture) in [("in words", [Attachment]()), ("with an image", [Self.red])] {
            var first = earlier
            first.attachments = picture
            let whole = [system, first, reply, question]

            // The count of the whole conversation holds the system prompt and the earlier
            // turn: it is larger than the last message's by at least their words, and
            // taking either away makes it smaller.
            let count = { (messages: [ChatMessage]) in
                try await Self.engine.promptTokenCount(for: request(messages, conversation: UUID()), using: model.ref)
            }
            let all = try await count(whole)
            let lastAlone = try await count([question])
            let withoutSystem = try await count([first, reply, question])
            let withoutEarlier = try await count([system, question])
            ModelTests.note(
                "\(kind): prompt \(all) tokens; \(lastAlone) for the last message alone, "
                    + "\(withoutSystem) without the system prompt, \(withoutEarlier) without the earlier turn"
            )
            #expect(all >= lastAlone + 30, "\(kind): the conversation before the last message is in the prompt")
            #expect(all >= withoutSystem + 15, "\(kind): the system prompt is in the prompt")
            #expect(all >= withoutEarlier + 15, "\(kind): the earlier turn is in the prompt")

            // And the model answers from both.
            let answer = try await ask(whole, conversation: UUID(), model: model).get()
            ModelTests.note(
                "\(kind): \(answer.text.prefix(120)) "
                    + "(\(answer.metrics.outputTokens) output tokens, \(answer.metrics.stopReason.rawValue))"
            )
            #expect(answer.metrics.promptTokens == all, "\(kind): the count is the prompt that was processed")
            #expect(answer.text.uppercased().contains("MARIGOLD"), "\(kind): from the system prompt")
            #expect(answer.text.lowercased().contains("kittiwake"), "\(kind): from the earlier turn")
        }
    }

    /// The model found is one whose input processor is recorded as carrying the whole
    /// conversation: the catalog marks no other as taking images.
    @Test func theModelsProcessorIsOneRecordedAsCarryingTheConversation() async throws {
        guard let model = await model(), let directory = model.directory, let type = model.modelType else { return }
        let file = ImageSupport.processorFiles.map { directory.appending(path: $0) }.first {
            FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
        }
        let config = try Data(contentsOf: directory.appending(path: "config.json"))
        let declared =
            file.flatMap(ImageSupport.processorClass(inFile:))
            ?? MLXSupport.visionLibrary.reconstructedProcessor(type, config)
        let name = try #require(LibraryVisionProcessors.processor(modelType: type, declared: declared))
        ModelTests.note("vision model's input processor: \(name)")
        #expect(LibraryVisionProcessors.entry(for: name)?.conversation == .whole)
        #expect(await MLXSupport.unsupportedReason(for: model) == nil)
    }

    @Test func aModelThatDoesNotTakeImagesIsNeverLoadedForAQuestionAboutOne() async throws {
        guard let model = await model() else { return }
        var blind = model
        blind.supportsImages = false
        let question = ChatMessage(role: .user, content: "What is this?", attachments: [Self.red])

        let result = await ask([question], conversation: UUID(), model: blind)

        #expect(result.map(\.text) == .failure(.imagesNotSupported))
        await Self.service.unloadModel()
    }
}
