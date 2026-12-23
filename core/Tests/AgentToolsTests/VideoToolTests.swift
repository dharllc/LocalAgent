import AppCore
import Foundation
import Inference
import Synchronization
import Testing

@testable import AgentTools

/// The video tool, `generate_video`: docs/spec/video-generation.md. A real tool session over
/// the real inference service; only the video engine is scripted.
@Suite("Video tool")
struct VideoToolTests {
    static let videoModel = ModelDescriptor(
        ref: ModelRef(sourceFolder: "/models", repoID: "Example/LTX-2.3-FP8", revision: "abc"),
        directory: URL(fileURLWithPath: "/models/ltx"),
        format: .videoGeneration,
        availability: .unavailable(reason: "A video model."),
        sizeOnDisk: 20 << 30,
        modelType: "LTX-2.3",
        videoEncoders: [
            .init(
                ref: ModelRef(sourceFolder: "/models", repoID: "gemma", revision: ""),
                directory: URL(fileURLWithPath: "/models/gemma")
            )
        ]
    )

    /// The habit the system prompt adds with the video tool, to the letter.
    static let habit =
        "You can make videos: generate_video really makes a short video with sound and shows it to the user in the"
        + " chat. Call it when the user asks for a video, a clip, an animation or a moving scene. Each call makes"
        + " exactly one video, so call it once for each video wanted. Write the prompt yourself, as a full"
        + " description of the video, of what moves in it and of what is heard: the video model sees only that"
        + " prompt. When the user names a length, give it as seconds; otherwise leave seconds out, and the video is"
        + " five seconds long. Never say you cannot make videos, and never describe a video you did not make. You"
        + " cannot see or hear the video afterwards."

    let sandbox: Sandbox
    let images = ScriptedImageEngine()
    let videos = ScriptedVideoEngine()
    let service: InferenceService
    let prompter = Prompter()

    init() throws {
        sandbox = try Sandbox()
        service = InferenceService(
            engine: ScriptedEngine(),
            imageEngine: images,
            videoEngine: videos,
            idleUnloadInterval: nil,
            clock: TestClock(),
            physicalMemory: { 128 << 30 }
        )
    }

    /// A session that can make videos, with the video model handed to it as a turn does.
    func session(
        type: SessionType = .agent,
        withFolder: Bool = true,
        limits: ToolLimits = ToolLimits(),
        clock: any Clock<Duration> = TestClock(),
        offering model: ModelDescriptor? = VideoToolTests.videoModel,
        images imageModel: ModelDescriptor? = nil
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
        session.setVideoModel(model)
        session.setImageModel(imageModel)
        return session
    }

    // MARK: What the model is told

    @Test(
        "The definition says one video a call, what to write, how long a video is, and that the model will not see it"
    )
    func definition() throws {
        let spec = VideoTool.spec
        #expect(spec.name == "generate_video")
        #expect(
            spec.description
                == "Make one short video with sound from a text description and show it to the user in the chat. Each"
                + " call makes exactly one video: for several videos, call it once for each. You write the prompt:"
                + " describe the whole video in plain English, with the subject, what moves and how, the setting, the"
                + " style (realistic footage, an animation, a painting), the lighting, the camera's movement, and what"
                + " is heard: speech in quotation marks, music, noises. The video is made from this prompt alone: the"
                + " video model sees nothing else of the conversation and remembers no earlier video, so a changed"
                + " video needs the whole description again. A video is about five seconds long; give seconds only"
                + " when the user asks for another length. It takes a few minutes. You cannot see or hear the video"
                + " afterwards."
        )
        #expect(spec.parameters["required"] == ["prompt"])
        let properties = try #require(spec.parameters["properties"]?.objectValue)
        #expect(Set(properties.keys) == ["prompt", "seconds", "shape"])
        #expect(properties["shape"]?.objectValue?["enum"] == ["landscape", "portrait", "square"])
        #expect(properties["shape"]?.objectValue?["type"] == "string")
        #expect(properties["seconds"]?.objectValue?["type"] == "number")
        #expect(
            properties["seconds"]?.objectValue?["description"]
                == "How long the video is, in seconds, from 1 to 10. Leave it out for 5."
        )
        #expect(properties["seconds"]?.objectValue?["enum"] == nil)
        #expect(properties["prompt"]?.objectValue?["type"] == "string")
    }

    @Test("A turn has the tool when it was given a video model, in an agent chat that can make videos")
    func whenItIsOffered() throws {
        let six = ToolKind.allCases.map(\.rawValue)
        let with = try session()
        #expect(with.offersVideoTool)
        #expect(with.offer().videoTool)
        #expect(!with.offer().imageTool)
        #expect(with.toolSpecs.map(\.name) == six + ["generate_video"])
        #expect(
            with.systemPrompt.contains(
                "\n- generate_video: make one short video with sound from a description you write, and show it to the user\n"
            )
        )
        #expect(with.systemPrompt.contains("\n- " + Self.habit + "\n"))
        #expect(ToolSessionProfile.videoHabit(withImages: false) == Self.habit)

        // No video model this turn: none is installed, or the user turned the tool off.
        let without = try session(offering: nil)
        #expect(!without.offersVideoTool)
        #expect(without.toolSpecs.map(\.name) == six)
        #expect(!without.systemPrompt.contains("generate_video"))
        #expect(without.systemPrompt == ToolSessionProfile(.agent).systemPrompt(workingFolder: sandbox.work))
        // And it comes and goes from turn to turn.
        without.setVideoModel(Self.videoModel)
        #expect(without.offersVideoTool)

        // A plain chat has no tools at all, and a session that cannot make videos never has this one.
        #expect(try !session(type: .chat).offersVideoTool)
        let unable = try ToolSession.make(in: sandbox)
        unable.setVideoModel(Self.videoModel)
        #expect(!unable.offersVideoTool)
        #expect(unable.toolSpecs.map(\.name) == six)
    }

    @Test("Beside the image tool, the video tool comes after it, and its habit says which is for stills")
    func besideTheImageTool() throws {
        let session = try session(images: ImageToolTests.imageModel)
        #expect(session.toolSpecs.map(\.name).suffix(2) == ["generate_image", "generate_video"])
        let prompt = session.systemPrompt
        #expect(
            prompt.contains(
                "\n- generate_image: make one image from a description you write, and show it to the user\n"
                    + "- generate_video: make one short video with sound from a description you write, and show it to the user\n"
            )
        )
        #expect(
            prompt.contains(
                "\n- " + ToolSessionProfile.imageHabit(editing: false) + "\n- " + Self.habit
                    + " Keep generate_image for still pictures.\n"
            )
        )
        // Only the built-in tools that are left on are listed before them.
        let offer = session.offer([.readFile])
        #expect(offer.specs.map(\.name) == ["read_file", "generate_image", "generate_video"])
    }

    @Test("Without a folder, or with every built-in tool off, the video tool is all there is and the prompt says so")
    func withoutAFolder() throws {
        let expected = """
            You are a helpful assistant running on the user's Mac. In this chat you can make videos.

            Your tools:
            - generate_video: make one short video with sound from a description you write, and show it to the user

            How to use them:
            - Answer directly when you can. Call a tool only when the user asks for what it does, or when the \
            answer depends on what it returns.
            - You can make videos: generate_video really makes a short video with sound and shows it to the user in \
            the chat. Call it when the user asks for a video, a clip, an animation or a moving scene. Each call \
            makes exactly one video, so call it once for each video wanted. Write the prompt yourself, as a full \
            description of the video, of what moves in it and of what is heard: the video model sees only that \
            prompt. When the user names a length, give it as seconds; otherwise leave seconds out, and the video is \
            five seconds long. Never say you cannot make videos, and never describe a video you did not make. You \
            cannot see or hear the video afterwards.
            - If a tool returns an error, read it, correct the call and try again. Do not repeat a call that \
            failed without changing it.
            - When you have what you need, stop calling tools and answer the user.
            """
        let folderless = try session(withFolder: false)
        #expect(folderless.workingFolder == nil)
        #expect(folderless.toolSpecs.map(\.name) == ["generate_video"])
        #expect(folderless.systemPrompt == expected)

        // In a folder with every built-in tool off it is the same prompt: no folder is named.
        let allOff = try session().offer([])
        #expect(allOff.specs.map(\.name) == ["generate_video"])
        #expect(allOff.systemPrompt == expected)
    }

    @Test("Without a folder and with both tools, the prompt says the chat makes images and videos")
    func bothWithoutAFolder() throws {
        let expected = """
            You are a helpful assistant running on the user's Mac. In this chat you can make images and videos.

            Your tools:
            - generate_image: make one image from a description you write, and show it to the user
            - generate_video: make one short video with sound from a description you write, and show it to the user

            How to use them:
            - Answer directly when you can. Call a tool only when the user asks for what it does, or when the \
            answer depends on what it returns.
            - You can make images: generate_image really makes a picture and shows it to the user in the chat. \
            Call it when the user asks for an image, a picture, a drawing or a photo of something. Each call \
            makes exactly one image, so call it once for each image wanted. Write the prompt yourself, as a \
            full description of the picture: the image model sees only that prompt. Never say you cannot make \
            images, and never describe an image you did not make. You cannot see the image afterwards.
            - You can make videos: generate_video really makes a short video with sound and shows it to the user in \
            the chat. Call it when the user asks for a video, a clip, an animation or a moving scene. Each call \
            makes exactly one video, so call it once for each video wanted. Write the prompt yourself, as a full \
            description of the video, of what moves in it and of what is heard: the video model sees only that \
            prompt. When the user names a length, give it as seconds; otherwise leave seconds out, and the video is \
            five seconds long. Never say you cannot make videos, and never describe a video you did not make. You \
            cannot see or hear the video afterwards. \
            Keep generate_image for still pictures.
            - If a tool returns an error, read it, correct the call and try again. Do not repeat a call that \
            failed without changing it.
            - When you have what you need, stop calling tools and answer the user.
            """
        let both = try session(withFolder: false, images: ImageToolTests.imageModel)
        #expect(both.toolSpecs.map(\.name) == ["generate_image", "generate_video"])
        #expect(both.systemPrompt == expected)

        // With an image model that changes pictures, the opening says so too.
        let editing = try session(withFolder: false, images: ImageEditingTests.klein)
        #expect(
            editing.systemPrompt.hasPrefix(
                "You are a helpful assistant running on the user's Mac. In this chat you can make and change images"
                    + " and make videos.\n"
            )
        )
        #expect(editing.systemPrompt.contains(ToolSessionProfile.imageHabit(editing: true)))
    }

    @Test("With servers' tools and no folder, the prompt covers both kinds")
    func withServerTools() async throws {
        let fixture = await ServerFixture()
        let session = try await fixture.session(in: sandbox, inference: service, withFolder: false)
        session.setVideoModel(Self.videoModel)
        #expect(session.toolSpecs.map(\.name).prefix(2) == ["generate_video", "Notes__search"])
        let prompt = session.systemPrompt
        #expect(
            prompt.hasPrefix(
                "You are a helpful assistant running on the user's Mac. In this chat you can make videos, and use"
                    + " tools that other programs on this Mac provide. Each of those tools' names begins with the name"
                    + " of the program that provides it.\n"
            )
        )
        #expect(prompt.contains("Your tools:\n- generate_video: make one short video"))
        #expect(prompt.contains("\n- Notes__search: Search the notes\n"))
        #expect(prompt.contains("- Your tools really act: a call is carried out and returns its real result."))
        #expect(prompt.contains("- The user may be asked to approve a call to another program's tool."))
        #expect(prompt.contains(Self.habit))

        // In a folder, beside the built-in tools, the video tool is listed before the servers'.
        let inFolder = try await fixture.session(in: sandbox, inference: service)
        inFolder.setVideoModel(Self.videoModel)
        let names = inFolder.toolSpecs.map(\.name)
        #expect(names.firstIndex(of: "generate_video") == 6)
        #expect(names.firstIndex(of: "Notes__search") == 7)
        #expect(inFolder.systemPrompt.hasPrefix("You are a coding agent"))
        #expect(inFolder.systemPrompt.contains("- generate_video: make one short video"))
    }

    // MARK: Making a video

    @Test("A call makes one five-second video, keeps it with the result as an MP4, and asks nothing")
    func makesAVideo() async throws {
        // Read when the call begins and when it has its result, 10 ms apart, and moved on by
        // two seconds at each of the video model's twelve steps.
        let clock = TimingClock()
        await videos.setStepHook { _ in clock.advance(by: .seconds(2)) }
        let session = try session(clock: clock)
        let before = try sandbox.snapshot()
        let result = await session.run("generate_video", ["prompt": "a red kite over a beach"])

        #expect(!result.isError)
        #expect(
            result.content
                == "One landscape video with sound (896 by 512 pixels, 5 seconds) was made from your prompt and is shown"
                + " to the user in the chat. You cannot see or hear it: tell the user in a sentence what you asked for,"
                + " and do not describe details you did not ask for. For another video or a change, call generate_video"
                + " again with a full new prompt."
        )
        #expect(result.durationMs == 24_010)
        let video = try #require(result.attachments.first)
        #expect(result.attachments.count == 1)
        #expect(video.kind == .video)
        #expect(video.fileName == "video.mp4")
        #expect(video.mediaType == "video/mp4")
        #expect(video.text.isEmpty)
        let mp4 = try #require(video.data)
        #expect(video.byteCount == mp4.count)
        let facts = try #require(MP4Encoder.facts(of: mp4))
        #expect(facts.width == 896)
        #expect(facts.height == 512)
        #expect(facts.frameCount == 121)
        #expect(abs(facts.seconds - 121.0 / 24) < 0.001)
        #expect(facts.hasSound)

        // The video model was given the prompt as written, the shape's size, five seconds of
        // frames at its own rate, its own steps and the seed.
        #expect(
            await videos.requests == [
                VideoGenerationRequest(
                    prompt: "a red kite over a beach",
                    width: 896,
                    height: 512,
                    frameCount: 121,
                    framesPerSecond: 24,
                    seed: 43
                )
            ]
        )
        #expect(
            await videos.loads == [
                .init(
                    directory: URL(fileURLWithPath: "/models/ltx"),
                    textEncoder: URL(fileURLWithPath: "/models/gemma")
                )
            ]
        )
        // Nothing on the Mac is changed, so nobody is asked, and no file is listed as changed.
        #expect(prompter.requests.isEmpty)
        #expect(await session.changedFiles.isEmpty)
        #expect(try sandbox.snapshot() == before, "nothing is written to the working folder")
    }

    @Test(arguments: [
        ("landscape", JSONValue.int(1), 896, 512, 25, "1 second"),
        // Made in whole groups of eight frames: 2.5 seconds is 65 frames, which play for 2.7.
        ("portrait", .double(2.5), 512, 896, 65, "2.7 seconds"),
        (" Square ", .string("1"), 640, 640, 25, "1 second"),
        ("PORTRAIT", .string("2 seconds"), 512, 896, 49, "2 seconds"),
        ("square", .string(" 1.5 sec "), 640, 640, 33, "1.4 seconds"),
        ("landscape", .string("1s"), 896, 512, 25, "1 second"),
    ])
    func theShapeAndTheLengthDecideTheVideo(
        shape: String,
        seconds: JSONValue,
        width: Int,
        height: Int,
        frames: Int,
        length: String
    ) async throws {
        let session = try session(withFolder: false)
        let result = await session.run(
            "generate_video",
            ["prompt": "a lighthouse", "shape": .string(shape), "seconds": seconds]
        )
        #expect(!result.isError)
        #expect(await videos.requests.map(\.width) == [width])
        #expect(await videos.requests.map(\.height) == [height])
        #expect(await videos.requests.map(\.frameCount) == [frames])
        #expect(result.content.contains("(\(width) by \(height) pixels, \(length))"))
        #expect(result.attachments.count == 1)
    }

    @Test("A model is loose with how it writes the length, and the length is told to a tenth of a second")
    func secondsAreReadLoosely() {
        let read: [(JSONValue, Double?)] = [
            (5, 5), (2.5, 2.5), ("5", 5), (" 7 ", 7), ("5 seconds", 5), ("1 second", 1), ("3 secs", 3),
            ("4 sec", 4), ("6s", 6), ("8.25 Seconds", 8.25), ("five", nil), ("", nil), ("s", nil),
            ("nan", nil), ("inf", nil), (.double(.infinity), nil), (true, nil), (["5"], nil),
        ]
        for (written, expected) in read {
            #expect(VideoTool.seconds(written) == expected, "\(written)")
        }
        #expect(VideoTool.written(12) == "12")
        #expect(VideoTool.written(0.5) == "0.5")
        #expect(VideoTool.written(-3) == "-3")
        #expect(VideoTool.written(1e300) == "1e+300")
        #expect(VideoTool.length(121.0 / 24) == "5 seconds")
        #expect(VideoTool.length(25.0 / 24) == "1 second")
        #expect(VideoTool.length(61.0 / 24) == "2.5 seconds")
        #expect(VideoTool.length(241.0 / 24) == "10 seconds")
    }

    @Test("A call that is not valid makes nothing, and says what to correct")
    func malformedCalls() async throws {
        let session = try session(
            limits: {
                var limits = ToolLimits()
                limits.videoPromptMaxCharacters = 20
                return limits
            }()
        )
        let usage =
            "Arguments of generate_video: prompt (string, required), seconds (number, optional), shape (string, optional)."
        let cases: [([String: JSONValue], String)] = [
            ([:], "- Missing required argument \"prompt\"."),
            (["prompt": ""], "- \"prompt\" must not be empty."),
            (["prompt": 3], "- \"prompt\" must be a string."),
            (["prompt": "a kite", "shape": "round"], "- \"shape\" must be one of: landscape, portrait, square."),
            (["prompt": "a kite", "shape": 2], "- \"shape\" must be a string."),
            (["prompt": "a kite", "seconds": 12], "- \"seconds\" must be from 1 to 10, but is 12."),
            (["prompt": "a kite", "seconds": 0.5], "- \"seconds\" must be from 1 to 10, but is 0.5."),
            (["prompt": "a kite", "seconds": "0 seconds"], "- \"seconds\" must be from 1 to 10, but is 0."),
            (["prompt": "a kite", "seconds": "a while"], "- \"seconds\" must be a number of seconds, from 1 to 10."),
            (["prompt": "a kite", "seconds": true], "- \"seconds\" must be a number of seconds, from 1 to 10."),
            (["prompt": "a kite", "count": 4], "- Unknown argument \"count\"."),
            (
                ["prompt": "a very long description of a kite"],
                "- \"prompt\" is 33 characters long. Describe the video in at most 20."
            ),
            (
                ["seconds": 20, "shape": "wide"],
                "- Missing required argument \"prompt\".\n- \"seconds\" must be from 1 to 10, but is 20.\n"
                    + "- \"shape\" must be one of: landscape, portrait, square."
            ),
        ]
        for (arguments, problem) in cases {
            let call = ToolCall(name: "generate_video", arguments: arguments)
            let expected = "The call to generate_video is not valid:\n\(problem)\n\(usage)"
            #expect(session.validate(call)?.content == expected)
            let result = await session.execute(call)
            #expect(result.isError)
            #expect(result.content == expected)
            #expect(result.attachments.isEmpty)
        }
        let leftOut = ToolCall(
            name: "generate_video",
            arguments: ["prompt": "a kite", "shape": .null, "seconds": .null]
        )
        #expect(session.validate(leftOut) == nil)
        #expect(await videos.requests.isEmpty)
    }

    @Test("A turn without the tool refuses a call to it, and a turn with it lists it among the tools there are")
    func unknownNames() async throws {
        let without = try session(offering: nil)
        let refused = await without.run("generate_video", ["prompt": "a kite"])
        #expect(refused.isError)
        #expect(
            refused.content
                == "There is no tool named \"generate_video\". The tools are: list_files, read_file, search, write_file,"
                + " edit_file, run_command."
        )
        #expect(without.validate(ToolCall(name: "generate_video", arguments: ["prompt": "a kite"]))?.isError == true)
        #expect(await videos.requests.isEmpty)

        let with = try session(images: ImageToolTests.imageModel)
        #expect(
            await with.run("film").content
                == "There is no tool named \"film\". The tools are: list_files, read_file, search, write_file,"
                + " edit_file, run_command, generate_image, generate_video."
        )
        let folderless = try session(withFolder: false)
        #expect(
            await folderless.run("read_file", ["path": "a.txt"]).content
                == "There is no tool named \"read_file\". The tools are: generate_video."
        )
    }

    /// A video is not a picture: generate_image cannot start from one, so the pictures of a
    /// chat it numbers leave videos out, and "latest" is the latest picture.
    @Test("The pictures generate_image can start from leave the chat's videos out")
    func videosAreNotPicturesToChange() throws {
        let picture = try ImageEditingTests.picture(64, 48)
        let video = VideoTool.attachment(mp4: Data([0, 0, 0, 24]))
        let made = ToolResult(callID: "v", toolName: "generate_video", content: "made", attachments: [video])
        let conversation = [
            ChatMessage(role: .user, content: "Here is a photo.", attachments: [picture]),
            ChatMessage(role: .tool, content: "made", toolResult: made),
        ]
        #expect(ConversationImages.of(conversation) == [picture])
        // A tool message saved before results were kept has nothing to start from either.
        #expect(ConversationImages.of([ChatMessage(role: .tool, content: "old")]).isEmpty)
        let latest = try ConversationImages.pick(.latest, in: ConversationImages.of(conversation))
        #expect(latest.image == picture)
        #expect(latest.number == 1)
        // And no model is shown the video: it is not one of a message's images.
        #expect(conversation.allSatisfy { $0.promptImages.allSatisfy { $0.kind == .image } })
        #expect(conversation[1].promptText == "made")
    }

    // MARK: When it goes wrong

    @Test("What the video model could not do is told to the model in the app's own words")
    func failures() async throws {
        let session = try session()
        await videos.setGenerateFailure(InferenceError.generationFailed(detail: "the size is not a multiple of 32"))
        let failed = await session.run("generate_video", ["prompt": "a kite"])
        #expect(failed.isError)
        #expect(!failed.wasDenied)
        #expect(failed.attachments.isEmpty)
        #expect(
            failed.content
                == "No video was made. Generation stopped unexpectedly (the size is not a multiple of 32). Tell the user"
                + " so. Do not call generate_video again unless something changed."
        )
        #expect(failed.durationMs != nil)

        await videos.setGenerateFailure(nil)
        await service.unloadModel()
        await videos.setLoadFailure(
            InferenceError.modelFilesMissing(
                detail: "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
            )
        )
        let unloaded = await session.run("generate_video", ["prompt": "a kite"])
        #expect(
            unloaded.content.hasPrefix(
                "No video was made. The model's files are missing or incomplete (split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors)."
            )
        )

        // A Mac the video model cannot fit is told so, before anything is loaded.
        let small = InferenceService(
            engine: ScriptedEngine(),
            videoEngine: videos,
            idleUnloadInterval: nil,
            clock: TestClock(),
            physicalMemory: { 16 << 30 }
        )
        let tooSmall = try ToolSession.make(in: sandbox, inference: small)
        tooSmall.setVideoModel(Self.videoModel)
        let refused = await tooSmall.run("generate_video", ["prompt": "a kite"])
        #expect(refused.content.hasPrefix("No video was made. Not enough memory to load this model: it needs about"))
        #expect(
            refused.content.hasSuffix(" Tell the user so. Do not call generate_video again unless something changed.")
        )
    }

    @Test("An error of another kind, or frames that cannot be encoded, is reported without what it said")
    func otherFailures() async throws {
        struct Secret: Error, CustomStringConvertible {
            var description: String { "a red kite over a beach" }
        }
        let throwing = try ToolSession.make(in: sandbox, inference: OddVideos(failure: Secret()))
        throwing.setVideoModel(Self.videoModel)
        let failed = await throwing.run("generate_video", ["prompt": "a red kite over a beach"])
        #expect(failed.isError)
        #expect(failed.content.hasPrefix("No video was made. Generation stopped unexpectedly ("))
        #expect(!failed.content.contains("a red kite"))

        let broken = try ToolSession.make(in: sandbox, inference: OddVideos(failure: nil))
        broken.setVideoModel(Self.videoModel)
        let unencoded = await broken.run("generate_video", ["prompt": "a kite"])
        #expect(unencoded.isError)
        #expect(
            unencoded.content
                == "No video was made. The video model's output could not be written as an MP4. Tell the user so. Do"
                + " not call generate_video again unless something changed."
        )
        #expect(unencoded.attachments.isEmpty)
    }

    @Test("Stop ends a video at the video model's next step, and the model is told it was stopped")
    func stop() async throws {
        let gate = ScriptedEngine.Gate()
        let reached = Mutex(false)
        await videos.setStepHook { step in
            guard step == 2 else { return }
            reached.withLock { $0 = true }
            await gate.wait()
        }
        let session = try session()
        let running = Task { await session.run("generate_video", ["prompt": "a kite", "seconds": 1]) }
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
            ToolCall(name: "generate_video", arguments: ["prompt": "a kite"]),
            isStopped: { true }
        )
        #expect(unstarted.outcome == .stopped)
        #expect(await videos.requests.count == 1)
    }

    // MARK: The row's words

    @Test("A call's row is told its prompt")
    func rowWords() {
        let call = ToolCall(name: "generate_video", arguments: ["prompt": "a kite", "shape": "Square"])
        #expect(VideoTool.target(of: call) == "a kite")
        #expect(VideoTool.target(of: ToolCall(name: "generate_video", arguments: ["prompt": 3])) == nil)
        #expect(VideoTool.target(of: ToolCall(name: "generate_video")) == nil)
    }

    @Test("A video's seed is one a 32-bit seed can be, and differs from call to call")
    func seeds() {
        let seeds = (0..<64).map { _ in ToolSession.randomVideoSeed() }
        #expect(seeds.allSatisfy { $0 <= UInt64(UInt32.max) })
        #expect(Set(seeds).count > 1)
    }
}

/// An inference service whose videos fail in ways the scripted engine's do not: with an
/// error of no known kind, or with frames that are not what they say they are.
private struct OddVideos: InferenceServing {
    let failure: (any Error)?
    let engineVersion = "odd"

    func generateVideo(
        _ request: VideoGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> GeneratedVideo {
        if let failure { throw failure }
        return GeneratedVideo(
            width: request.width,
            height: request.height,
            frameCount: request.frameCount,
            framesPerSecond: request.framesPerSecond,
            rgb: Data([1, 2, 3])
        )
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

/// The video tool in a turn of the real loop.
@Suite("Video tool in a turn")
struct VideoToolTurnTests {
    @Test(
        "The model calls generate_video, the video comes back with the tool message, and analytics learns only the kind"
    )
    func aTurn() async throws {
        let call = ToolCall(
            id: "c1",
            name: "generate_video",
            arguments: ["prompt": "a red kite in the wind", "shape": "square", "seconds": 1]
        )
        let engine = ScriptedEngine(responses: [
            .calling(call, saying: "Making it."), .reply("Here is your kite."),
            .calling(ToolCall(id: "c2", name: "generate_video", arguments: ["prompt": "a blue kite"])),
            .reply("Sorry."),
        ])
        let videos = ScriptedVideoEngine()
        let service = InferenceService(
            engine: engine,
            videoEngine: videos,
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
            videoSeed: { 9 },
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
            loop.run(request("Make a short clip of a red kite"), using: model, videoModel: VideoToolTests.videoModel)
        )
        #expect(turn.ending == .answered)
        expectCallsAndResultsPaired(turn.messages)
        #expect(turn.permissionRequests.isEmpty)
        #expect(turn.started.map(\.name) == ["generate_video"])

        // The model was offered the tool and told about it.
        let first = try #require(inference.requests.first)
        #expect(first.tools == [VideoTool.spec])
        #expect(first.messages.first?.role == .system)
        #expect(first.messages.first?.content.contains(VideoToolTests.habit) == true)

        // The video is with the tool message's result, and the model is sent the text alone.
        let result = try #require(turn.results.first)
        #expect(result.attachments.count == 1)
        #expect(result.attachments.first?.kind == .video)
        #expect(result.attachments.first?.mediaType == "video/mp4")
        let toolMessage = try #require(turn.messages.first { $0.role == .tool })
        #expect(toolMessage.content == result.content)
        #expect(toolMessage.attachments.isEmpty, "a tool message has no attachments of a user's")
        #expect(toolMessage.promptImages.isEmpty)
        #expect(toolMessage.promptText == result.content, "the model reads the result's text, and nothing of the video")
        #expect(inference.requests.count == 2)
        #expect(inference.requests[1].imageCount == 0, "the video is not shown to the model")
        #expect(inference.requests[1].messages.allSatisfy { $0.attachments.allSatisfy { $0.kind != .video } })
        #expect(
            await videos.requests == [
                VideoGenerationRequest(
                    prompt: "a red kite in the wind",
                    width: 640,
                    height: 640,
                    frameCount: 25,
                    seed: 9
                )
            ]
        )

        // The turn hears where the video has got to, between the call starting and its result.
        let labels = turn.events.map(\.label)
        let started = try #require(labels.firstIndex(of: "run generate_video"))
        let finished = try #require(labels.firstIndex(of: "result of generate_video"))
        #expect(
            Array(labels[(started + 1)..<finished]) == [
                "video progress: loading(0.0)", "video progress: loading(0.5)", "video progress: loading(1.0)",
                "video progress: encodingPrompt",
            ] + (1...12).map { "video progress: denoising(step: \($0), of: 12)" } + [
                "video progress: decoding"
            ]
        )
        #expect(
            turn.events.contains(.toolVideoProgress(callID: "c1", .decoding)),
            "the progress names the call it is about"
        )

        // Analytics is told that a video was asked for, how it ended and how long it took.
        #expect(turn.runs.map(\.kind) == [.generateVideo])
        #expect(turn.runs.map(\.outcome) == [.done])
        #expect(!String(describing: turn.runs).contains("kite"))

        // A turn that was given no video model has no such tool: the call is answered as
        // one to a tool that does not exist, and nothing is made.
        let without = await record(loop.run(request("Make a blue kite video"), using: model))
        #expect(inference.requests[2].tools.isEmpty)
        #expect(without.results.first?.isError == true)
        #expect(without.results.first?.content.hasPrefix("There is no tool named \"generate_video\".") == true)
        #expect(without.runs.map(\.outcome) == [.malformed])
        #expect(await videos.requests.count == 1)
    }
}
