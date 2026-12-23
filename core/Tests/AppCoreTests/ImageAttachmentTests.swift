import AppCore
import Foundation
import Testing

/// Images as attachments, as plain values: what a model is shown of a message, and which
/// model is shown its images. See docs/spec/attachments.md, "Images".
@Suite struct ImageAttachmentTests {
    static let chart = Attachment(
        kind: .image,
        fileName: "chart.png",
        data: Data([0x89, 0x50]),
        mediaType: "image/png",
        byteCount: 2
    )
    static let photo = Attachment(
        kind: .image,
        fileName: "photo.jpg",
        data: Data([0xFF]),
        mediaType: "image/jpeg",
        byteCount: 1
    )
    static let notes = Attachment(kind: .text, fileName: "notes.txt", text: "milk", byteCount: 4)

    static func model(takingImages: Bool) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/model", revision: "r1"),
            directory: URL(fileURLWithPath: "/models/org/model"),
            format: .mlx,
            availability: .available,
            hasChatTemplate: true,
            supportsImages: takingImages
        )
    }

    @Test func anImageAddsNothingToTheTextOfAMessage() {
        let message = ChatMessage(
            role: .user,
            content: "Compare these.",
            attachments: [Self.chart, Self.notes, Self.photo]
        )
        let words = ChatMessage(role: .user, content: "Compare these.", attachments: [Self.notes])

        #expect(message.promptText == words.promptText)
        #expect(message.promptText == "<attachment name=\"notes.txt\">\nmilk\n</attachment>\n\nCompare these.")
        #expect(message.promptImages == [Self.chart, Self.photo], "In the order they were attached")
        #expect(words.promptImages.isEmpty)
        #expect(ChatMessage(role: .user, content: "", attachments: [Self.chart]).promptText.isEmpty)
        #expect(Self.chart.promptBlock == nil)
        #expect(Self.chart.approximateTokenCount == 0)
        #expect(!Attachment.Kind.image.isTextual)
    }

    @Test func aMessageIsShownWholeToAModelThatTakesImagesAndWithoutThemToOneThatDoesNot() {
        let message = ChatMessage(
            role: .user,
            content: "Compare these.",
            attachments: [Self.chart, Self.notes, Self.photo]
        )

        #expect(message.shown(toModelTakingImages: true) == message)
        let hidden = message.shown(toModelTakingImages: false)
        #expect(hidden.attachments == [Self.notes])
        #expect(Data(hidden.promptText.utf8) == Data(message.promptText.utf8), "The text is the same to the byte")
        // Everything else about the message is as it was.
        var expected = message
        expected.attachments = [Self.notes]
        #expect(hidden == expected)
        // The same message and the same ability give the same answer every time.
        #expect(message.shown(toModelTakingImages: false) == hidden)
    }

    @Test func aRequestCountsItsImagesAndKnowsWhetherTheQuestionIsAboutOne() {
        let question = ChatMessage(role: .user, content: "What is this?", attachments: [Self.chart, Self.photo])
        let answer = ChatMessage(role: .assistant, content: "A chart.")
        let words = ChatMessage(role: .user, content: "Thanks.")
        func request(_ messages: [ChatMessage]) -> GenerationRequest {
            GenerationRequest(conversationID: UUID(), messages: messages, settings: GenerationSettings())
        }

        #expect(request([question, answer, words]).imageCount == 2)
        #expect(request([words]).imageCount == 0)
        #expect(request([question]).asksAboutImages)
        #expect(request([question, answer]).asksAboutImages, "A tool turn still answers the user's last message")
        #expect(!request([question, answer, words]).asksAboutImages)
        #expect(!request([]).asksAboutImages)

        let whole = request([question, answer, words])
        #expect(whole.shown(to: Self.model(takingImages: true)) == whole)
        let stripped = whole.shown(to: Self.model(takingImages: false))
        #expect(stripped.imageCount == 0)
        #expect(stripped.messages.map(\.content) == whole.messages.map(\.content))
        #expect(stripped.conversationID == whole.conversationID)
        #expect(request([words]).shown(to: Self.model(takingImages: false)).messages == [words])
    }

    @Test func aModelDoesNotTakeImagesUnlessTheCatalogSaysSo() throws {
        let plain = ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/model", revision: "r1"),
            directory: nil,
            format: .mlx,
            availability: .available
        )
        #expect(!plain.supportsImages)
        let vision = Self.model(takingImages: true)
        #expect(vision.supportsImages)
        #expect(vision != Self.model(takingImages: false))
        let decoded = try JSONDecoder().decode(ModelDescriptor.self, from: try JSONEncoder().encode(vision))
        #expect(decoded == vision)
    }

    @Test func theImageLimitsAreTheDocumentedOnes() {
        let limits = AttachmentLimits.standard
        #expect(limits.maxImageSide == 2048)
        #expect(limits.maxImagePixels == 100_000_000)
        #expect(limits.maxLosslessImageBytes == 2_000_000)
        // A caller that names only the limits M6 had gets the standard image limits.
        let custom = AttachmentLimits(maxFileBytes: 1, maxTextBytes: 2, maxAttachmentsPerMessage: 3)
        #expect(custom.maxImageSide == limits.maxImageSide)
        #expect(custom.maxImagePixels == limits.maxImagePixels)
        #expect(custom.maxLosslessImageBytes == limits.maxLosslessImageBytes)
    }
}
