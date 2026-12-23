import AgentTools
import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// An agent chat that makes videos: the real tool loop, tool session and inference service
/// under the chat's view model. The chat model and the video engine are scripted. See
/// docs/spec/video-generation.md.
@MainActor
@Suite("Agent chats that make videos", .hangBackstop)
struct VideoToolChatTests {
    /// A call for a one-second portrait video: short, so the tests make little of it.
    static func film(_ prompt: String = "a red kite over a beach", id: String = "film-1") -> ToolCall {
        ToolCall(
            id: id,
            name: "generate_video",
            arguments: ["prompt": .string(prompt), "seconds": 1, "shape": "portrait"]
        )
    }

    /// An agent chat with no folder and no server, on a Mac with the video model and its
    /// text encoder.
    static func chat(
        _ responses: [ScriptedEngine.Response] = [],
        models: [ModelDescriptor] = [.tools, .videoModel],
        mode: PrivacyMode = .persisted
    ) async -> (harness: Harness, chat: ChatViewModel, store: FakeChatStore, videos: ScriptedVideoEngine) {
        let videos = ScriptedVideoEngine()
        let harness = Harness(
            models: models,
            engine: ScriptedEngine(responses: responses),
            videoEngine: videos,
            makesVideos: true
        )
        let (chat, store) = await harness.makeChat(mode: mode, selecting: .tools)
        chat.setSessionType(.agent)
        await chat.saveTask?.value
        return (harness, chat, store, videos)
    }

    // MARK: Whether the chat has the tool

    @Test("With a video model installed, an agent chat can send with no folder and no server")
    func aVideoModelIsEnoughToSend() async throws {
        let (harness, chat, _, _) = await Self.chat()
        chat.draft = "Make a short video of a kite"
        #expect(chat.videoModel == .videoModel)
        #expect(chat.imageModel == nil)
        #expect(chat.sessionNotice == nil)
        #expect(!chat.offersFolderChoice)
        #expect(chat.canSend)
        #expect(chat.canChooseFolder, "a folder can still be chosen before the first message")

        // Turned off in Settings > Agent, the chat is back to needing a folder.
        harness.preferences.setEnabledTools(Set(ToolKind.allCases), videoTool: false)
        #expect(chat.videoModel == nil)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)
        #expect(!chat.canSend)
        harness.preferences.setEnabledTools(Set(ToolKind.allCases))
        #expect(chat.canSend)
    }

    @Test("Without a whole video model, or in a plain chat, there is no video tool")
    func noVideoModel() async throws {
        let (_, chat, _, _) = await Self.chat(models: [.tools])
        #expect(chat.videoModel == nil)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)

        // A video model whose text encoder is not installed is not one the tool can use.
        var undecoded = ModelDescriptor.videoModel
        undecoded.videoEncoders = []
        let (_, alone, _, _) = await Self.chat(models: [.tools, undecoded])
        #expect(alone.videoModel == nil)

        let (_, plain, _, _) = await Self.chat()
        plain.setSessionType(.chat)
        #expect(plain.videoModel == nil)
        #expect(plain.sessionNotice == nil)
    }

    @Test("A copy of the app that makes no videos never offers the tool, whatever is installed")
    func anEditionWithoutAVideoEngine() async throws {
        let harness = Harness(models: [.tools, .videoModel], makesVideos: false)
        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)
        #expect(chat.picker.videoModel() == .videoModel)
        #expect(chat.videoModel == nil)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)
        // And Settings > Agent has no row for it.
        #expect(!harness.session.makeSettings().agent.offersVideoTool)
        #expect(Harness(models: [.tools], makesVideos: true).session.makeSettings().agent.offersVideoTool)
    }

    @Test("The picker lists the video model as one that cannot be chosen, and says what it is for")
    func thePickerListsThemAsUnavailable() async throws {
        let harness = Harness(models: [.tools, .videoModel])
        let picker = await harness.makePicker()
        #expect(picker.videoModel() == .videoModel)
        #expect(picker.availableModels == [.tools])
        #expect(
            Set(picker.unavailableEntries.compactMap(\.unavailableReason)) == [
                "A video model. The agent's generate_video tool uses it."
            ]
        )
        // No video model: none to use.
        #expect(await Harness(models: [.tools]).makePicker().videoModel() == nil)
    }

    // MARK: A turn

    @Test("A video call written without its prompt has no target, and the row's video has its label")
    func aCallWithoutAPrompt() {
        let row = ToolCallViewModel(
            ToolCall(id: "film-2", name: "generate_video", arguments: ["seconds": 1]),
            isLive: true
        )
        #expect(row.isVideoCall)
        #expect(row.target == "")
        // What the chat window's page and assistive technology call the video.
        #expect(ToolCallViewModel.videoLabel == "Generated video")
    }

    @Test("The model asks for a video; it is made, shown in the call's row and saved with the chat")
    func aTurnThatMakesAVideo() async throws {
        let (harness, chat, store, videos) = await Self.chat([
            .calling(Self.film(), saying: "Making it."), .reply("Here is your kite."),
        ])
        chat.send("Make a short video of a red kite")
        await chat.generationTask?.value

        #expect(chat.generationError == nil)
        #expect(chat.turnNotice == nil)
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        #expect(row.name == "generate_video")
        #expect(row.isVideoCall)
        #expect(!row.isImageCall)
        #expect(row.target == "a red kite over a beach")
        #expect(row.symbolName == "film")
        #expect(row.title == "Make video")
        #expect(row.state == .finished(.succeeded))
        #expect(row.statusLabel == "Done")
        #expect(row.arguments.map(\.name) == ["prompt", "seconds", "shape"], "the prompt comes first when opened")
        #expect(row.images.isEmpty)

        // The video: an MP4 of the size and length asked for, read once for its row.
        let video = try #require(row.videos.first)
        #expect(row.videos.count == 1)
        #expect(row.madeMedia == [video])
        #expect(video.mediaType == "video/mp4")
        #expect(video.fileName == "video.mp4")
        let facts = try #require(row.facts(for: video))
        #expect(facts.width == 512)
        #expect(facts.height == 896)
        #expect(facts.frameCount == 25)
        #expect(facts.hasSound)
        #expect(row.facts(for: video) == facts, "read once")
        let playable = try #require(row.playable(for: video))
        #expect(playable.data == video.data)
        #expect(row.playable(for: video) === playable, "made once, and kept with the row")
        #expect(await videos.requests.map(\.prompt) == ["a red kite over a beach"])

        // The model answered after it, and was not shown the video.
        #expect(chat.messages.last?.content == "Here is your kite.")

        // Saved with the chat: the tool message carries the video in its result.
        let saved = store.storedMessages
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(saved[2].toolResult?.attachments == [video])
        #expect(saved[2].attachments.isEmpty)
        // Analytics knows a video was asked for, and nothing of what.
        #expect(harness.recorder.toolRuns.map(\.run.kind) == [.generateVideo])
        #expect(harness.recorder.toolRuns.map(\.run.outcome) == [.done])
        #expect(!String(describing: harness.recorder.toolRuns).contains("kite"))

        // A chat read back from its store shows the video again.
        let (reopened, _) = await harness.makeChat(store: store, selecting: .tools)
        let again = try #require(reopened.messages.flatMap(\.toolCalls).first)
        #expect(again.videos == [video])
        #expect(again.facts(for: video)?.height == 896)
    }

    @Test("While the video is being made the row says so; a video that could not be made is an error with none")
    func whileItRunsAndWhenItFails() async throws {
        let (_, chat, _, videos) = await Self.chat([.calling(Self.film()), .reply("Sorry.")])
        let gate = ScriptedEngine.Gate()
        await videos.setStepHook { step in
            if step == 2 { await gate.wait() }
        }
        chat.send("Make a video of a red kite")
        await eventually("the video is being made") {
            chat.messages.flatMap(\.toolCalls).first?.statusLabel == "Making the video, step 1 of 12"
        }
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        #expect(row.state == .running)
        #expect(row.videos.isEmpty)
        #expect(row.madeMedia.isEmpty)
        // Each stage has its words.
        let stages = ToolCallViewModel(Self.film(), isLive: true)
        stages.markRunning()
        #expect(stages.statusLabel == "Making the video")
        stages.note(video: .loading(0.25))
        #expect(stages.videoProgress == .loading(0.25))
        #expect(stages.statusLabel == "Loading the video model")
        stages.note(video: .encodingPrompt)
        #expect(stages.statusLabel == "Reading the prompt")
        stages.note(video: .denoising(step: 2, of: 3))
        #expect(stages.statusLabel == "Making the video, step 2 of 3")
        stages.note(video: .decoding)
        #expect(stages.statusLabel == "Finishing the video")
        // While the model writes the call, the prompt is what is being written.
        let writing = ToolCallViewModel(
            streaming: ToolCall(id: "", name: "generate_video", arguments: ["prompt": "a red ki"]),
            isComplete: false
        )
        #expect(writing.statusLabel == "Writing the prompt")
        #expect(writing.target == "a red ki")
        chat.stop()
        gate.open()
        await chat.generationTask?.value
        #expect(row.state == .finished(.stopped))
        #expect(row.videos.isEmpty)

        // A failure is an error on the row, and the model is told.
        let (_, failing, _, failingVideos) = await Self.chat([.calling(Self.film()), .reply("It did not work.")])
        await failingVideos.setLoadFailure(
            InferenceError.modelFilesMissing(
                detail: "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
            )
        )
        failing.send("Make a video of a red kite")
        await failing.generationTask?.value
        let failed = try #require(failing.messages.flatMap(\.toolCalls).first)
        #expect(failed.state == .finished(.failed))
        #expect(failed.videos.isEmpty)
        #expect(failed.output?.hasPrefix("No video was made.") == true)
        #expect(failing.messages.last?.content == "It did not work.")
    }

    @Test("A video's chip, which only a tool's result could have, says what it is")
    func aVideosChip() {
        let video = Attachment(
            kind: .video,
            fileName: "video.mp4",
            data: Data(count: 10),
            mediaType: "video/mp4",
            byteCount: 2_100_000
        )
        let chip = AttachmentChip(video, locale: Locale(identifier: "en_US"))
        #expect(chip.symbol == "film")
        #expect(!chip.isImage)
        #expect(chip.name == "video.mp4")
        #expect(chip.detail == "2.1 MB")
        #expect(chip.note.isEmpty)
    }

    @Test("A finished call says how long the video took, as every tool call does")
    func theTimeItTook() {
        let call = ToolCallViewModel(Self.film(), isLive: true)
        call.finish(
            with: ToolResult(callID: "film-1", toolName: "generate_video", content: "made", durationMs: 72_000)
        )
        #expect(call.statusText(locale: Locale(identifier: "en_US")) == "Done · 1 min 12 s")
    }

    @Test("An anonymous chat's video is kept in memory with the chat, and only content-free metrics are recorded")
    func anonymous() async throws {
        let (harness, chat, store, _) = await Self.chat(
            [.calling(Self.film("SECRET-PROMPT-W4Z7 a kite")), .reply("Done.")],
            mode: .anonymous
        )
        chat.send("Make it")
        await chat.generationTask?.value
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        #expect(row.videos.count == 1)
        #expect(store.privacyMode == .anonymous)
        #expect(store.storedMessages[2].toolResult?.attachments.map(\.kind) == [.video])
        #expect(harness.recorder.toolRuns.map(\.anonymous) == [true])
        #expect(!String(describing: harness.recorder.toolRuns).contains("SECRET-PROMPT-W4Z7"))
        #expect(!harness.defaultsDump.contains("SECRET-PROMPT-W4Z7"))
    }

    // MARK: Taking a video out of the chat

    @Test("Save is the user's own action, as an MP4, and where the save panel was is not kept")
    func save() async throws {
        let (harness, chat, _, _) = await Self.chat([.calling(Self.film()), .reply("Done.")])
        chat.send("Make a video of a red kite")
        await chat.generationTask?.value
        let video = try #require(chat.messages.flatMap(\.toolCalls).first?.videos.first)

        // The system's panel would leave the folder it showed in preferences.
        harness.defaults.set("/Users/someone/Movies", forKey: "NSNavLastRootDirectory")
        chat.saveVideo(video)
        await chat.exportTask?.value
        #expect(harness.exportedVideos.saved.map(\.video) == [video])
        #expect(harness.exportedVideos.saved.map(\.name) == ["Generated video.mp4"])
        #expect(harness.defaults.object(forKey: "NSNavLastRootDirectory") == nil)
        #expect(harness.exported.saved.isEmpty, "a video does not go through the image exporter")
    }

    // MARK: Hiding a video

    @Test("Hiding a video grays it out in its row and is saved with the chat; a reopened chat keeps it hidden")
    func hidingAVideo() async throws {
        let (harness, chat, store, _) = await Self.chat([.calling(Self.film()), .reply("Done.")])
        chat.send("Make a video of a red kite")
        await chat.generationTask?.value
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        let video = try #require(row.videos.first)
        #expect(!video.isHidden)
        #expect(!row.videosHidden)
        #expect(!row.mediaHidden)
        #expect(row.visibilityTitle == "Hide Video")
        #expect(row.visibilityHelp == "Hide the video")
        let updates = { store.calls.filter { $0 == .update }.count }
        let before = updates()

        chat.setVideo(video, hidden: true)
        #expect(row.videosHidden)
        #expect(row.mediaHidden)
        #expect(!row.imagesHidden)
        #expect(row.visibilityTitle == "Show Video")
        #expect(row.visibilityHelp == "Show the video")
        #expect(row.videos.map(\.isHidden) == [true])
        // Hidden, not gone: the video is still there to show again or save.
        #expect(row.facts(for: row.videos[0])?.width == 512)
        await chat.imageVisibilityTask?.value
        let saved = store.storedMessages[2]
        #expect(saved.toolResult?.attachments.map(\.isHidden) == [true])
        #expect(saved.toolResult?.attachments.first?.data == video.data)
        #expect(updates() == before + 1)
        chat.saveVideo(row.videos[0])
        await chat.exportTask?.value
        #expect(harness.exportedVideos.saved.map(\.video.id) == [video.id])

        // Hiding it again, or a video that is not this chat's, changes nothing and writes nothing.
        chat.setVideo(video, hidden: true)
        chat.setVideo(Attachment(kind: .video, fileName: "video.mp4", byteCount: 0), hidden: true)
        await chat.imageVisibilityTask?.value
        #expect(updates() == before + 1)

        // A chat read back from its store shows it hidden.
        let (reopened, _) = await harness.makeChat(store: store, selecting: .tools)
        let again = try #require(reopened.messages.flatMap(\.toolCalls).first)
        #expect(again.videosHidden)

        // The eye on the row's header shows it again.
        chat.setMedia(of: row, hidden: false)
        #expect(!row.videosHidden)
        await chat.imageVisibilityTask?.value
        #expect(store.storedMessages[2].toolResult?.attachments.map(\.isHidden) == [false])

        // Quick changes reach the store in order: it ends with the last.
        chat.setVideo(video, hidden: true)
        chat.setVideo(video, hidden: false)
        chat.setMedia(of: row, hidden: true)
        await chat.imageVisibilityTask?.value
        #expect(store.storedMessages[2].toolResult?.attachments.map(\.isHidden) == [true])
        #expect(chat.storageError == nil)

        // A call with no video has nothing to hide.
        #expect(!ToolCallViewModel(Self.film(), isLive: true).videosHidden)
    }

    @Test("An anonymous chat keeps a hidden video hidden in memory; a failed save says so and the row stays hidden")
    func hidingInAnAnonymousChatAndWhenTheSaveFails() async throws {
        let (harness, chat, store, _) = await Self.chat([.calling(Self.film()), .reply("Done.")], mode: .anonymous)
        chat.send("Make a video of a red kite")
        await chat.generationTask?.value
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        let video = try #require(row.videos.first)
        let preferencesBefore = harness.defaultsDump

        chat.setVideo(video, hidden: true)
        await chat.imageVisibilityTask?.value
        #expect(row.videosHidden)
        #expect(store.privacyMode == .anonymous)
        #expect(store.storedMessages[2].toolResult?.attachments.map(\.isHidden) == [true])
        #expect(harness.defaultsDump == preferencesBefore, "nothing about it is in preferences")

        let (_, failing, failingStore, _) = await Self.chat([.calling(Self.film()), .reply("Done.")])
        failing.send("Make a video of a red kite")
        await failing.generationTask?.value
        let failingRow = try #require(failing.messages.flatMap(\.toolCalls).first)
        failingStore.fail(.update)
        failing.setMedia(of: failingRow, hidden: true)
        await failing.imageVisibilityTask?.value
        #expect(failing.storageError == ChatViewModel.saveFailure)
        #expect(failingRow.videosHidden)
    }

    @Test("The eye on an image's row speaks of the image, and on a video's of the video")
    func theEyesWords() {
        let image = ToolCallViewModel(ToolCall(name: "generate_image", arguments: ["prompt": "a kite"]), isLive: true)
        let picture = Attachment(kind: .image, fileName: "image.png", data: Data([1]), byteCount: 1)
        image.finish(with: ToolResult(callID: "", toolName: "generate_image", content: "made", attachments: [picture]))
        #expect(image.madeMedia == [picture])
        #expect(image.visibilityTitle == "Hide Image")
        #expect(image.visibilityHelp == "Hide the image")
        image.setImage(picture.id, hidden: true)
        #expect(image.mediaHidden)
        #expect(image.visibilityTitle == "Show Image")
        #expect(image.visibilityHelp == "Show the image")
    }

}
