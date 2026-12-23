import AppCore
import Foundation
import Inference
import Synchronization
import Testing

@testable import AgentTools

/// `generate_image` changing a picture of the conversation: docs/spec/image-generation.md,
/// "Changing a picture". A real tool session over the real inference service; only the image
/// engine is scripted.
@Suite("Changing a picture with the image tool")
struct ImageEditingTests {
    static func imageModel(_ pipeline: String) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/\(pipeline)", revision: "abc"),
            directory: URL(fileURLWithPath: "/models/\(pipeline)"),
            format: .imageGeneration,
            availability: .unavailable(reason: "An image model."),
            sizeOnDisk: 16 << 30,
            modelType: pipeline
        )
    }

    static let klein = imageModel("Flux2KleinPipeline")
    static let zImage = imageModel("ZImagePipeline")

    /// A picture as the app keeps one: a PNG of `width` by `height` pixels.
    static func picture(_ width: Int, _ height: Int, shade: UInt8 = 120, name: String = "photo.png") throws
        -> AppCore.Attachment
    {
        let rgb = Data(repeating: shade, count: width * height * 3)
        let png = try #require(PNGEncoder.encode(GeneratedPixels(width: width, height: height, rgb: rgb)))
        return AppCore.Attachment(kind: .image, fileName: name, data: png, mediaType: "image/png", byteCount: png.count)
    }

    let sandbox: Sandbox
    let images = ScriptedImageEngine()
    let service: InferenceService

    init() throws {
        sandbox = try Sandbox()
        service = InferenceService(
            engine: ScriptedEngine(),
            imageEngine: images,
            idleUnloadInterval: nil,
            clock: TestClock(),
            physicalMemory: { 128 << 30 }
        )
    }

    func session(offering model: ModelDescriptor = ImageEditingTests.klein) throws -> ToolSession {
        let session = try ToolSession.make(in: sandbox, inference: service, withFolder: false)
        session.setImageModel(model)
        return session
    }

    func call(_ arguments: [String: JSONValue]) -> ToolCall {
        ToolCall(id: "draw-1", name: "generate_image", arguments: arguments)
    }

    // MARK: What the model is told

    @Test("With an image model that can change a picture, the tool says so and takes image")
    func theDefinitionOffersImage() throws {
        let session = try session()
        #expect(session.editsImages)
        let spec = try #require(session.toolSpecs.first { $0.name == "generate_image" })
        #expect(spec == ImageTool.spec(editing: true))
        #expect(spec.description.hasPrefix("Make one image and show it to the user in the chat: a new one from a"))
        #expect(spec.description.contains("To change a picture the user attached or one you made, name it as image"))
        #expect(spec.description.contains("You cannot see the image afterwards."))
        let properties = try #require(spec.parameters["properties"]?.objectValue)
        #expect(Set(properties.keys) == ["prompt", "shape", "image"])
        #expect(properties["image"]?.objectValue?["type"] == "string")
        #expect(spec.parameters["required"] == ["prompt"])
        // The system prompt lists it as able to change a picture, and says how.
        let prompt = session.systemPrompt
        #expect(
            prompt.hasPrefix("You are a helpful assistant running on the user's Mac. In this chat you can make and")
        )
        #expect(prompt.contains("- generate_image: make one image from a description you write, or change a picture"))
        #expect(prompt.contains("\n- " + ToolSessionProfile.imageHabit(editing: true) + "\n"))
        #expect(ToolSessionProfile.imageHabit(editing: true).contains("call generate_image with image set to it"))

        // With a folder too.
        let inFolder = try ToolSession.make(in: sandbox, inference: service)
        inFolder.setImageModel(Self.klein)
        #expect(inFolder.systemPrompt.contains("\n- " + ToolSessionProfile.imageHabit(editing: true) + "\n"))
    }

    @Test("With an image model that cannot, the tool is as it always was, and image is an argument it lacks")
    func anImageModelThatCannotChangeAPicture() async throws {
        let session = try session(offering: Self.zImage)
        #expect(session.offersImageTool)
        #expect(!session.editsImages)
        #expect(session.toolSpecs.first { $0.name == "generate_image" } == ImageTool.spec(editing: false))
        #expect(session.systemPrompt.contains("In this chat you can make images."))
        #expect(!session.systemPrompt.contains("change a picture"))

        let image = try Self.picture(40, 24)
        let result = await session.execute(call(["prompt": "gray hair", "image": "latest"]), images: [image])
        #expect(result.isError)
        #expect(result.content.contains("Unknown argument \"image\"."))
        #expect(session.validate(call(["prompt": "gray hair", "image": "latest"])) != nil)
        #expect(await images.requests.isEmpty)
    }

    // MARK: Changing a picture

    @Test("A call that names a picture starts from it, at the picture's own proportions")
    func startsFromThePictureItNames() async throws {
        let session = try session()
        let photo = try Self.picture(40, 24, shade: 90)
        let earlier = try Self.picture(16, 16, shade: 10)
        let stages = ProgressLog()

        let result = await session.execute(
            call(["prompt": "Make his hair fully gray. Keep everything else the same.", "image": "latest"]),
            images: [earlier, photo]
        ) { stages.note($0) }
        let progress = stages.all

        #expect(!result.isError)
        #expect(
            result.content
                == "One image (32 by 16 pixels) was made from image 2 and your prompt, and is shown to the user in"
                + " the chat. It is image 3 of this chat. You cannot see it: tell the user in a sentence what you"
                + " changed, and do not describe details you did not ask for. To change it again, call"
                + " generate_image with image 3."
        )
        let request = try #require(await images.requests.first)
        #expect(request.references == [try #require(photo.data)])
        #expect(request.width == 32)
        #expect(request.height == 16)
        #expect(request.prompt == "Make his hair fully gray. Keep everything else the same.")
        // The picture is read between the prompt and the first step.
        let prompt = try #require(progress.firstIndex(of: .encodingPrompt))
        #expect(Array(progress[(prompt + 1)...].prefix(2)) == [.encodingImages, .denoising(step: 1, of: 4)])
        // The new picture is kept with the result, as for any image.
        #expect(result.attachments.map(\.fileName) == ["image.png"])
    }

    @Test("A number names an image by its place; a shape asked for is kept")
    func aNumberAndAShape() async throws {
        let session = try session()
        let first = try Self.picture(48, 32, shade: 1)
        let second = try Self.picture(40, 24, shade: 2)

        let result = await session.execute(
            call(["prompt": "Make it night.", "image": 1, "shape": "landscape"]),
            images: [first, second]
        )

        #expect(!result.isError)
        #expect(result.content.hasPrefix("One landscape image (1344 by 768 pixels) was made from image 1 and your"))
        let request = try #require(await images.requests.first)
        #expect(request.references == [try #require(first.data)])
        #expect((request.width, request.height) == (1344, 768))
    }

    @Test("A new image says its number, so the model can change it later")
    func aNewImageSaysItsNumber() async throws {
        let session = try session()
        let result = await session.execute(call(["prompt": "a red kite"]), images: [try Self.picture(16, 16)])

        #expect(
            result.content
                == "One square image (1024 by 1024 pixels) was made from your prompt and is shown to the user in the"
                + " chat. It is image 2 of this chat. You cannot see it: tell the user in a sentence what you asked"
                + " for, and do not describe details you did not ask for. To change it, call generate_image with"
                + " image 2 and a prompt that says what to change; for a new image, call it with a full new prompt."
        )
        #expect(try #require(await images.requests.first).references.isEmpty)
    }

    @Test("A picture that is not there, cannot be read or is too small is an error the model can act on")
    func picturesThatCannotBeUsed() async throws {
        let session = try session()
        func run(_ image: JSONValue, in pictures: [AppCore.Attachment]) async -> ToolResult {
            await session.execute(call(["prompt": "gray hair", "image": image]), images: pictures)
        }

        let none = await run("latest", in: [])
        #expect(none.isError)
        #expect(none.content == ImageTool.noImageToChange)

        let picture = try Self.picture(40, 24)
        let missing = await run(3, in: [picture, picture])
        #expect(
            missing.content
                == "There is no image 3 in this chat: it has 2 images, numbered from 1. Name one of them, or \"latest\"."
        )
        #expect(await run(2, in: [picture]).content.contains("it has 1 image, numbered from 1."))

        let broken = AppCore.Attachment(kind: .image, fileName: "broken.png", data: Data([1, 2, 3]), byteCount: 3)
        #expect(await run("latest", in: [broken]).content == ImageTool.unreadableImage)

        #expect(await run("latest", in: [try Self.picture(8, 40)]).content == ImageTool.tooSmallImage)

        // A call that cannot name a picture this way is malformed: nothing is run.
        let wrong = await run("the photo", in: [picture])
        #expect(wrong.content.contains("\"image\" must be \"latest\" or the number of an image in this chat, from 1."))
        #expect(await images.requests.isEmpty)
    }

    // MARK: The parts

    @Test("A model is loose with how it names a picture")
    func howAPictureIsNamed() {
        #expect(ImageTool.source("latest") == .latest)
        #expect(ImageTool.source(" Last ") == .latest)
        #expect(ImageTool.source(2) == .number(2))
        #expect(ImageTool.source("2") == .number(2))
        #expect(ImageTool.source("image 2") == .number(2))
        #expect(ImageTool.source("Image #3") == .number(3))
        #expect(ImageTool.source("#1") == .number(1))
        #expect(ImageTool.source(0) == nil)
        #expect(ImageTool.source("0") == nil)
        #expect(ImageTool.source(-1) == nil)
        #expect(ImageTool.source("two") == nil)
        #expect(ImageTool.source(true) == nil)
    }

    @Test("The conversation's images are the user's attached images and the ones the tool made, in order")
    func theConversationsImages() throws {
        let attached = try Self.picture(16, 16, name: "a.png")
        let notes = AppCore.Attachment(kind: .text, fileName: "notes.txt", text: "hi", byteCount: 2)
        let made = try Self.picture(16, 16, name: "image.png")
        let unread = AppCore.Attachment(kind: .image, fileName: "gone.png", byteCount: 0)
        let messages = [
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "Look", attachments: [notes, attached, unread]),
            ChatMessage(role: .assistant, content: "Drawing."),
            ChatMessage(
                role: .tool,
                content: "made",
                toolResult: ToolResult(callID: "c1", toolName: "generate_image", content: "made", attachments: [made])
            ),
            ChatMessage(
                role: .tool,
                content: "listed",
                toolResult: ToolResult(callID: "c2", toolName: "list_files", content: "")
            ),
            // A tool message that carries no result has no pictures to give.
            ChatMessage(role: .tool, content: "orphan"),
        ]
        #expect(ConversationImages.of(messages) == [attached, made])
    }

    @Test("Through a turn: the user's picture is changed, and a later call in the same turn changes that")
    func throughATurn() async throws {
        let photo = try Self.picture(40, 24)
        let question = ChatMessage(role: .user, content: "Make his hair gray", attachments: [photo])
        let engine = ScriptedEngine(responses: [
            .calling(
                ToolCall(id: "c1", name: "generate_image", arguments: ["prompt": "gray hair", "image": "latest"]),
                ToolCall(id: "c2", name: "generate_image", arguments: ["prompt": "and a hat", "image": 2]),
                saying: "Changing it."
            ),
            .reply("Done."),
        ])
        let turnImages = ScriptedImageEngine()
        let service = InferenceService(
            engine: engine,
            imageEngine: turnImages,
            idleUnloadInterval: nil,
            clock: TestClock(),
            physicalMemory: { 128 << 30 }
        )
        let loop = try ToolLoop(
            inference: service,
            workingFolder: nil,
            sessionType: .agent,
            privacyMode: .anonymous,
            permissionStore: InMemoryPermissionStore(),
            shell: .test,
            clock: TestClock(),
            imageSeed: { 9 },
            now: { LoopHarness.date }
        )
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [question],
            settings: GenerationSettings(maxTokens: 64)
        )

        // A chat model that takes images: only such a model is sent a message with a picture.
        var model = LoopHarness.model()
        model.supportsImages = true
        let turn = await record(loop.run(request, using: model, imageModel: Self.klein))

        #expect(turn.ending == .answered)
        #expect(turn.results.map(\.isError) == [false, false])
        let requests = await turnImages.requests
        #expect(requests.count == 2)
        #expect(requests[0].references == [try #require(photo.data)])
        // The second starts from the first call's picture: image 2 of the chat.
        let first = try #require(turn.results[0].attachments.first?.data)
        #expect(requests[1].references == [first])
        #expect(turn.results[1].content.contains("was made from image 2 and your prompt"))
        #expect(turn.results[1].content.contains("It is image 3 of this chat."))
        // The model was offered image, and told how to change a picture.
        #expect(try #require(await engine.requests.first).tools == [ImageTool.spec(editing: true)])
    }
}

/// Collects what an image call reports, from any thread.
final class ProgressLog: Sendable {
    private let log = Mutex<[ImageGenerationProgress]>([])

    func note(_ progress: ImageGenerationProgress) {
        log.withLock { $0.append(progress) }
    }

    var all: [ImageGenerationProgress] { log.withLock { $0 } }
}
