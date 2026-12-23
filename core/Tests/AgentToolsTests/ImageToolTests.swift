import AppCore
import Foundation
import Inference
import Synchronization
import Testing

@testable import AgentTools

/// The image tool, `generate_image`: docs/spec/image-generation.md. A real tool session over
/// the real inference service; only the image engine is scripted.
@Suite("Image tool")
struct ImageToolTests {
    static let imageModel = ModelDescriptor(
        ref: ModelRef(sourceFolder: "/models", repoID: "black-forest-labs/FLUX.2-klein-4B", revision: "abc"),
        directory: URL(fileURLWithPath: "/models/klein"),
        format: .imageGeneration,
        availability: .unavailable(reason: "An image model."),
        sizeOnDisk: 16 << 30
    )

    let sandbox: Sandbox
    let images = ScriptedImageEngine()
    let service: InferenceService
    let prompter = Prompter()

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

    /// A session that can make images, with the image model handed to it as a turn does.
    func session(
        type: SessionType = .agent,
        withFolder: Bool = true,
        limits: ToolLimits = ToolLimits(),
        clock: any Clock<Duration> = TestClock(),
        offering model: ModelDescriptor? = ImageToolTests.imageModel
    ) throws -> ToolSession {
        let session = try ToolSession.make(
            in: sandbox,
            type: type,
            limits: limits,
            clock: clock,
            prompter: prompter,
            inference: service,
            withFolder: withFolder
        )
        session.setImageModel(model)
        return session
    }

    // MARK: What the model is told

    @Test("The definition says one image a call, and that the model writes the prompt")
    func definition() throws {
        let spec = ImageTool.spec(editing: false)
        #expect(spec.name == "generate_image")
        #expect(spec.description.hasPrefix("Make one image from a text description and show it to the user"))
        #expect(spec.description.contains("Each call makes exactly one image"))
        #expect(spec.description.contains("You write the prompt"))
        #expect(spec.description.contains("the image model sees nothing else of the conversation"))
        #expect(spec.description.contains("You cannot see the image afterwards."))
        #expect(spec.parameters["required"] == ["prompt"])
        let properties = try #require(spec.parameters["properties"]?.objectValue)
        #expect(Set(properties.keys) == ["prompt", "shape"])
        #expect(properties["shape"]?.objectValue?["enum"] == ["square", "landscape", "portrait"])
        #expect(properties["prompt"]?.objectValue?["enum"] == nil)
        #expect(properties["prompt"]?.objectValue?["type"] == "string")
    }

    @Test("A turn has the tool when it was given an image model, in an agent chat that can make images")
    func whenItIsOffered() throws {
        let six = ToolKind.allCases.map(\.rawValue)
        let with = try session()
        #expect(with.offersImageTool)
        #expect(with.offer().imageTool)
        #expect(with.toolSpecs.map(\.name) == six + ["generate_image"])
        #expect(with.systemPrompt.contains("\n- generate_image: make one image from a description you write"))
        #expect(with.systemPrompt.contains("\n- " + ToolSessionProfile.imageHabit(editing: false) + "\n"))

        // No image model this turn: none is installed, or the user turned the tool off.
        let without = try session(offering: nil)
        #expect(!without.offersImageTool)
        #expect(without.toolSpecs.map(\.name) == six)
        #expect(!without.systemPrompt.contains("generate_image"))
        #expect(without.systemPrompt == ToolSessionProfile(.agent).systemPrompt(workingFolder: sandbox.work))
        // And it comes and goes from turn to turn.
        without.setImageModel(Self.imageModel)
        #expect(without.offersImageTool)

        // A plain chat has no tools at all, and a session that cannot make images never has this one.
        #expect(try !session(type: .chat).offersImageTool)
        let unable = try ToolSession.make(in: sandbox)
        unable.setImageModel(Self.imageModel)
        #expect(!unable.offersImageTool)
        #expect(unable.toolSpecs.map(\.name) == six)
    }

    @Test("The image tool is offered beside the built-in tools that are left on")
    func besideTheToolsLeftOn() throws {
        let session = try session()
        let offer = session.offer([.readFile])
        #expect(offer.specs.map(\.name) == ["read_file", "generate_image"])
        #expect(
            offer.systemPrompt.contains("Your tools:\n- read_file: read a file, with line numbers\n- generate_image:")
        )
    }

    @Test("Without a folder, or with every built-in tool off, the image tool is all there is and the prompt says so")
    func withoutAFolder() throws {
        let expected = """
            You are a helpful assistant running on the user's Mac. In this chat you can make images.

            Your tools:
            - generate_image: make one image from a description you write, and show it to the user

            How to use them:
            - Answer directly when you can. Call a tool only when the user asks for what it does, or when the \
            answer depends on what it returns.
            - You can make images: generate_image really makes a picture and shows it to the user in the chat. \
            Call it when the user asks for an image, a picture, a drawing or a photo of something. Each call \
            makes exactly one image, so call it once for each image wanted. Write the prompt yourself, as a \
            full description of the picture: the image model sees only that prompt. Never say you cannot make \
            images, and never describe an image you did not make. You cannot see the image afterwards.
            - If a tool returns an error, read it, correct the call and try again. Do not repeat a call that \
            failed without changing it.
            - When you have what you need, stop calling tools and answer the user.
            """
        let folderless = try session(withFolder: false)
        #expect(folderless.workingFolder == nil)
        #expect(folderless.toolSpecs.map(\.name) == ["generate_image"])
        #expect(folderless.systemPrompt == expected)

        // In a folder with every built-in tool off it is the same prompt: no folder is named.
        let allOff = try session().offer([])
        #expect(allOff.specs.map(\.name) == ["generate_image"])
        #expect(allOff.systemPrompt == expected)

        // With nothing at all, a chat in a folder has no session prompt, as before.
        #expect(try session(offering: nil).offer([]).systemPrompt.isEmpty)
        // And a chat without a folder and without the image tool is told it has no tools.
        #expect(try session(withFolder: false, offering: nil).systemPrompt.contains("(none are available right now)"))
    }

    @Test("With servers' tools and no folder, the prompt covers both kinds")
    func withServerTools() async throws {
        let fixture = await ServerFixture()
        let session = try await fixture.session(in: sandbox, inference: service, withFolder: false)
        session.setImageModel(Self.imageModel)
        #expect(session.toolSpecs.map(\.name).prefix(2) == ["generate_image", "Notes__search"])
        let prompt = session.systemPrompt
        #expect(
            prompt.hasPrefix(
                "You are a helpful assistant running on the user's Mac. In this chat you can make images, and use"
                    + " tools that other programs on this Mac provide."
            )
        )
        #expect(prompt.contains("Your tools:\n- generate_image: make one image"))
        #expect(prompt.contains("\n- Notes__search: Search the notes\n"))
        #expect(prompt.contains("- Your tools really act: a call is carried out and returns its real result."))
        #expect(prompt.contains("- The user may be asked to approve a call to another program's tool."))
        #expect(prompt.contains(ToolSessionProfile.imageHabit(editing: false)))

        // In a folder, beside the built-in tools, the image tool is listed before the servers'.
        let inFolder = try await fixture.session(in: sandbox, inference: service)
        inFolder.setImageModel(Self.imageModel)
        let names = inFolder.toolSpecs.map(\.name)
        #expect(names.firstIndex(of: "generate_image") == 6)
        #expect(names.firstIndex(of: "Notes__search") == 7)
        #expect(inFolder.systemPrompt.hasPrefix("You are a coding agent"))
        #expect(inFolder.systemPrompt.contains("- generate_image: make one image"))
    }

    // MARK: Making an image

    @Test("A call makes one image, keeps it with the result as a PNG, and asks nothing")
    func makesAnImage() async throws {
        // Read when the call begins and when it has its result, 10 ms apart, and moved on by
        // two seconds at each of the image model's four steps.
        let clock = TimingClock()
        await images.setStepHook { _ in clock.advance(by: .seconds(2)) }
        let session = try session(clock: clock)
        let before = try sandbox.snapshot()
        let result = await session.run("generate_image", ["prompt": "a red kite over a beach"])

        #expect(!result.isError)
        #expect(
            result.content
                == "One square image (1024 by 1024 pixels) was made from your prompt and is shown to the user in the"
                + " chat. You cannot see it: tell the user in a sentence what you asked for, and do not describe"
                + " details you did not ask for. For another image or a change, call generate_image again with a"
                + " full new prompt."
        )
        #expect(result.durationMs == 8_010)
        let picture = try #require(result.attachments.first)
        #expect(result.attachments.count == 1)
        #expect(picture.kind == .image)
        #expect(picture.fileName == "image.png")
        #expect(picture.mediaType == "image/png")
        #expect(picture.text.isEmpty)
        let png = try #require(picture.data)
        #expect(picture.byteCount == png.count)
        #expect(Array(png.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])

        // The image model was given the prompt as written, the shape's size, four steps and the seed.
        #expect(
            await images.requests == [
                ImageGenerationRequest(prompt: "a red kite over a beach", width: 1024, height: 1024, seed: 42)
            ]
        )
        #expect(await images.loads == [URL(fileURLWithPath: "/models/klein")])
        // Nothing on the Mac is changed, so nobody is asked, and no file is listed as changed.
        #expect(prompter.requests.isEmpty)
        #expect(await session.changedFiles.isEmpty)
        #expect(try sandbox.snapshot() == before, "nothing is written to the working folder")
    }

    @Test(arguments: [
        ("landscape", 1344, 768), ("portrait", 768, 1344), (" Portrait ", 768, 1344), ("SQUARE", 1024, 1024),
    ])
    func theShapeDecidesTheSize(shape: String, width: Int, height: Int) async throws {
        let session = try session(withFolder: false)
        let result = await session.run("generate_image", ["prompt": "a lighthouse", "shape": .string(shape)])
        #expect(!result.isError)
        #expect(await images.requests.map(\.width) == [width])
        #expect(await images.requests.map(\.height) == [height])
        #expect(result.attachments.count == 1)
    }

    @Test("A call that is not valid makes nothing, and says what to correct")
    func malformedCalls() async throws {
        let session = try session(
            limits: {
                var limits = ToolLimits()
                limits.imagePromptMaxCharacters = 20
                return limits
            }()
        )
        let usage = "Arguments of generate_image: prompt (string, required), shape (string, optional)."
        let cases: [([String: JSONValue], String)] = [
            ([:], "- Missing required argument \"prompt\"."),
            (["prompt": ""], "- \"prompt\" must not be empty."),
            (["prompt": 3], "- \"prompt\" must be a string."),
            (
                ["prompt": "a kite", "shape": "round"],
                "- \"shape\" must be one of: square, landscape, portrait."
            ),
            (["prompt": "a kite", "shape": 2], "- \"shape\" must be a string."),
            (["prompt": "a kite", "count": 4], "- Unknown argument \"count\"."),
            (
                ["prompt": "a very long description of a kite"],
                "- \"prompt\" is 33 characters long. Describe the picture in at most 20."
            ),
        ]
        for (arguments, problem) in cases {
            let call = ToolCall(name: "generate_image", arguments: arguments)
            let expected = "The call to generate_image is not valid:\n\(problem)\n\(usage)"
            #expect(session.validate(call)?.content == expected)
            let result = await session.execute(call)
            #expect(result.isError)
            #expect(result.content == expected)
            #expect(result.attachments.isEmpty)
        }
        #expect(
            session.validate(ToolCall(name: "generate_image", arguments: ["prompt": "a kite", "shape": .null])) == nil
        )
        #expect(await images.requests.isEmpty)
    }

    @Test("A turn without the tool refuses a call to it, and a turn with it lists it among the tools there are")
    func unknownNames() async throws {
        let without = try session(offering: nil)
        let refused = await without.run("generate_image", ["prompt": "a kite"])
        #expect(refused.isError)
        #expect(
            refused.content
                == "There is no tool named \"generate_image\". The tools are: list_files, read_file, search, write_file,"
                + " edit_file, run_command."
        )
        #expect(without.validate(ToolCall(name: "generate_image", arguments: ["prompt": "a kite"]))?.isError == true)
        #expect(await images.requests.isEmpty)

        let with = try session()
        #expect(
            await with.run("draw").content
                == "There is no tool named \"draw\". The tools are: list_files, read_file, search, write_file,"
                + " edit_file, run_command, generate_image."
        )
        let folderless = try session(withFolder: false)
        #expect(
            await folderless.run("read_file", ["path": "a.txt"]).content
                == "There is no tool named \"read_file\". The tools are: generate_image."
        )
    }

    // MARK: When it goes wrong

    @Test("What the image model could not do is told to the model in the app's own words")
    func failures() async throws {
        let session = try session()
        await images.setGenerateFailure(InferenceError.generationFailed(detail: "the size is not a multiple of 16"))
        let failed = await session.run("generate_image", ["prompt": "a kite"])
        #expect(failed.isError)
        #expect(!failed.wasDenied)
        #expect(failed.attachments.isEmpty)
        #expect(
            failed.content
                == "No image was made. Generation stopped unexpectedly (the size is not a multiple of 16). Tell the user"
                + " so. Do not call generate_image again unless something changed."
        )
        #expect(failed.durationMs != nil)

        await images.setGenerateFailure(nil)
        await images.unload()
        await service.unloadModel()
        await images.setLoadFailure(InferenceError.modelFilesMissing(detail: "vae/config.json"))
        let unloaded = await session.run("generate_image", ["prompt": "a kite"])
        #expect(
            unloaded.content.hasPrefix(
                "No image was made. The model's files are missing or incomplete (vae/config.json)."
            )
        )
    }

    @Test("An error of another kind, or pixels that cannot be encoded, is reported without what it said")
    func otherFailures() async throws {
        struct Secret: Error, CustomStringConvertible {
            var description: String { "a red kite over a beach" }
        }
        let throwing = try ToolSession.make(in: sandbox, inference: OddImages(failure: Secret()))
        throwing.setImageModel(Self.imageModel)
        let failed = await throwing.run("generate_image", ["prompt": "a red kite over a beach"])
        #expect(failed.isError)
        #expect(failed.content.hasPrefix("No image was made. Generation stopped unexpectedly ("))
        #expect(!failed.content.contains("a red kite"))

        let broken = try ToolSession.make(in: sandbox, inference: OddImages(failure: nil))
        broken.setImageModel(Self.imageModel)
        let unencoded = await broken.run("generate_image", ["prompt": "a kite"])
        #expect(unencoded.isError)
        #expect(
            unencoded.content
                == "No image was made. The image model's output could not be written as a PNG. Tell the user so. Do not"
                + " call generate_image again unless something changed."
        )
        #expect(unencoded.attachments.isEmpty)
    }

    @Test("Stop ends an image at the image model's next step, and the model is told it was stopped")
    func stop() async throws {
        let gate = ScriptedEngine.Gate()
        let reached = Mutex(false)
        await images.setStepHook { step in
            guard step == 2 else { return }
            reached.withLock { $0 = true }
            await gate.wait()
        }
        let session = try session()
        let running = Task { await session.run("generate_image", ["prompt": "a kite"]) }
        try await waitUntil { reached.withLock { $0 } }
        session.cancel()
        gate.open()
        let result = await running.value
        #expect(result.isError)
        #expect(result.content == "Stopped by the user before it finished.")
        #expect(result.outcome == .stopped)
        #expect(result.attachments.isEmpty)

        // A call that was stopped before it began makes nothing.
        let unstarted = await session.execute(
            ToolCall(name: "generate_image", arguments: ["prompt": "a kite"]),
            isStopped: { true }
        )
        #expect(unstarted.outcome == .stopped)
        #expect(await images.requests.count == 1)
    }

    // MARK: The row's words

    @Test("A call's row is told its prompt and its shape")
    func rowWords() {
        let call = ToolCall(name: "generate_image", arguments: ["prompt": "a kite", "shape": "Landscape"])
        #expect(ImageTool.target(of: call) == "a kite")
        #expect(ImageTool.shape(of: call) == .landscape)
        #expect(ImageTool.target(of: ToolCall(name: "generate_image", arguments: ["prompt": 3])) == nil)
        #expect(ImageTool.shape(of: ToolCall(name: "generate_image", arguments: ["shape": "round"])) == nil)
        #expect(ImageTool.shape(of: ToolCall(name: "generate_image")) == nil)
    }

    @Test("An image's seed is one a 32-bit seed can be, and differs from call to call")
    func seeds() {
        let seeds = (0..<64).map { _ in ToolSession.randomImageSeed() }
        #expect(seeds.allSatisfy { $0 <= UInt64(UInt32.max) })
        #expect(Set(seeds).count > 1)
    }
}

/// An inference service whose images fail in ways the scripted engine's do not: with an
/// error of no known kind, or with pixels that are not what they say they are.
private struct OddImages: InferenceServing {
    let failure: (any Error)?
    let engineVersion = "odd"

    func generateImage(
        _ request: ImageGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws -> GeneratedPixels {
        if let failure { throw failure }
        return GeneratedPixels(width: request.width, height: request.height, rgb: Data([1, 2, 3]))
    }

    func generate(_ request: GenerationRequest, using model: ModelDescriptor) -> AsyncStream<GenerationEvent> {
        AsyncStream { $0.finish() }
    }

    func memoryAssessment(for model: ModelDescriptor) -> MemoryAssessment {
        MemoryAssessment(model: model, physicalMemoryBytes: 0)
    }

    func cancelGeneration(conversationID: UUID) async {}
    func discardConversation(_ id: UUID) async {}
    func unloadModel() async {}
    func setIdleUnloadInterval(_ interval: Duration?) async {}
    func setResponsesAtOnce(_ count: Int) async {}
}

/// The image tool in a turn of the real loop.
@Suite("Image tool in a turn")
struct ImageToolTurnTests {
    @Test(
        "The model calls generate_image, the picture comes back with the tool message, and analytics learns only the kind"
    )
    func aTurn() async throws {
        let call = ToolCall(id: "c1", name: "generate_image", arguments: ["prompt": "a red kite", "shape": "portrait"])
        let engine = ScriptedEngine(responses: [
            .calling(call, saying: "Making it."), .reply("Here is your kite."),
            .calling(ToolCall(id: "c2", name: "generate_image", arguments: ["prompt": "a blue kite"])),
            .reply("Sorry."),
        ])
        let images = ScriptedImageEngine()
        let service = InferenceService(
            engine: engine,
            imageEngine: images,
            idleUnloadInterval: nil,
            clock: TestClock(),
            physicalMemory: { 128 << 30 }
        )
        let inference = RecordingInference(service)
        let loop = try ToolLoop(
            inference: inference,
            workingFolder: nil,
            sessionType: .agent,
            privacyMode: .anonymous,
            permissionStore: InMemoryPermissionStore(),
            shell: .test,
            clock: TestClock(),
            imageSeed: { 9 },
            now: { LoopHarness.date }
        )
        let model = LoopHarness.model()
        func request(_ text: String) -> GenerationRequest {
            GenerationRequest(
                conversationID: UUID(),
                messages: [ChatMessage(role: .user, content: text)],
                settings: GenerationSettings(maxTokens: 64)
            )
        }

        let turn = await record(
            loop.run(request("Draw a red kite"), using: model, imageModel: ImageToolTests.imageModel)
        )
        #expect(turn.ending == .answered)
        expectCallsAndResultsPaired(turn.messages)
        #expect(turn.permissionRequests.isEmpty)
        #expect(turn.started.map(\.name) == ["generate_image"])

        // The model was offered the tool and told about it.
        let first = try #require(inference.requests.first)
        #expect(first.tools == [ImageTool.spec(editing: false)])
        #expect(first.messages.first?.role == .system)
        #expect(first.messages.first?.content.contains(ToolSessionProfile.imageHabit(editing: false)) == true)

        // The picture is with the tool message's result, and the model is sent the text alone.
        let result = try #require(turn.results.first)
        #expect(result.attachments.count == 1)
        #expect(result.attachments.first?.mediaType == "image/png")
        let toolMessage = try #require(turn.messages.first { $0.role == .tool })
        #expect(toolMessage.content == result.content)
        #expect(toolMessage.attachments.isEmpty, "a tool message has no attachments of a user's")
        #expect(toolMessage.promptImages.isEmpty)
        #expect(inference.requests.count == 2)
        #expect(inference.requests[1].imageCount == 0, "the generated image is not shown to the model")
        #expect(
            await images.requests == [
                ImageGenerationRequest(prompt: "a red kite", width: 768, height: 1344, seed: 9)
            ]
        )

        // The turn hears where the image has got to, between the call starting and its result.
        let labels = turn.events.map(\.label)
        let started = try #require(labels.firstIndex(of: "run generate_image"))
        let finished = try #require(labels.firstIndex(of: "result of generate_image"))
        #expect(
            Array(labels[(started + 1)..<finished]) == [
                "progress: loading(0.0)", "progress: loading(0.5)", "progress: loading(1.0)",
                "progress: encodingPrompt",
                "progress: denoising(step: 1, of: 4)", "progress: denoising(step: 2, of: 4)",
                "progress: denoising(step: 3, of: 4)", "progress: denoising(step: 4, of: 4)",
                "progress: decoding",
            ]
        )
        #expect(
            turn.events.contains(.toolProgress(callID: "c1", .decoding)),
            "the progress names the call it is about"
        )

        // Analytics is told that an image was asked for, how it ended and how long it took.
        #expect(turn.runs.map(\.kind) == [.generateImage])
        #expect(turn.runs.map(\.outcome) == [.done])
        #expect(!String(describing: turn.runs).contains("kite"))

        // A turn that was given no image model has no such tool: the call is answered as
        // one to a tool that does not exist, and nothing is made.
        let without = await record(loop.run(request("Draw a blue kite"), using: model))
        #expect(inference.requests[2].tools.isEmpty)
        #expect(without.results.first?.isError == true)
        #expect(without.results.first?.content.hasPrefix("There is no tool named \"generate_image\".") == true)
        #expect(without.runs.map(\.outcome) == [.malformed])
        #expect(await images.requests.count == 1)
    }
}
