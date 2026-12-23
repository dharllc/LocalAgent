import AgentTools
import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// An agent chat that makes images: the real tool loop, tool session and inference service
/// under the chat's view model. The chat model and the image engine are scripted. See
/// docs/spec/image-generation.md.
@MainActor
@Suite("Agent chats that make images", .hangBackstop)
struct ImageToolChatTests {
    static func draw(_ prompt: String = "a red kite over a beach", id: String = "draw-1") -> ToolCall {
        ToolCall(id: id, name: "generate_image", arguments: ["prompt": .string(prompt), "shape": "landscape"])
    }

    /// An agent chat with no folder and no server, on a Mac with an image model.
    static func chat(
        _ responses: [ScriptedEngine.Response] = [],
        models: [ModelDescriptor] = [.tools, .imageModel],
        mode: PrivacyMode = .persisted
    ) async -> (harness: Harness, chat: ChatViewModel, store: FakeChatStore, images: ScriptedImageEngine) {
        let images = ScriptedImageEngine()
        let harness = Harness(models: models, engine: ScriptedEngine(responses: responses), imageEngine: images)
        let (chat, store) = await harness.makeChat(mode: mode, selecting: .tools)
        chat.setSessionType(.agent)
        await chat.saveTask?.value
        return (harness, chat, store, images)
    }

    // MARK: Whether the chat has the tool

    @Test("With an image model installed, an agent chat can send with no folder and no server")
    func anImageModelIsEnoughToSend() async throws {
        let (harness, chat, _, _) = await Self.chat()
        chat.draft = "Draw a kite"
        #expect(chat.imageModel == .imageModel)
        #expect(chat.sessionNotice == nil)
        #expect(!chat.offersFolderChoice)
        #expect(chat.canSend)
        #expect(chat.canChooseFolder, "a folder can still be chosen before the first message")

        // Turned off in Settings > Agent, the chat is back to needing a folder.
        harness.preferences.setEnabledTools(Set(ToolKind.allCases), imageTool: false)
        #expect(chat.imageModel == nil)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)
        #expect(!chat.canSend)
        harness.preferences.setEnabledTools(Set(ToolKind.allCases))
        #expect(chat.canSend)
    }

    @Test("Without an image model, or in a plain chat, there is no image tool")
    func noImageModel() async throws {
        let (_, chat, _, _) = await Self.chat(models: [.tools])
        #expect(chat.imageModel == nil)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)

        let (_, plain, _, _) = await Self.chat()
        plain.setSessionType(.chat)
        #expect(plain.imageModel == nil)
        #expect(plain.sessionNotice == nil)
    }

    @Test("A copy of the app that makes no images never offers the tool, whatever is installed")
    func anEditionWithoutAnImageEngine() async throws {
        let harness = Harness(models: [.tools, .imageModel], makesImages: false)
        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)
        #expect(chat.picker.imageModel == .imageModel)
        #expect(chat.imageModel == nil)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)
        // And Settings > Agent has no row for it.
        #expect(!harness.session.makeSettings().agent.offersImageTool)
        #expect(Harness(models: [.tools]).session.makeSettings().agent.offersImageTool)
    }

    @Test("A turn uses the image model chosen in Settings, or the first installed when it is not")
    func theChosenImageModel() async throws {
        let harness = Harness(models: [.tools, .imageModel, .zImageModel])
        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)
        #expect(chat.imageModel == .imageModel)
        harness.preferences.imageModel = "Z-Image-Turbo"
        #expect(chat.imageModel == .zImageModel)
        harness.preferences.imageModel = "org/gone"
        #expect(chat.imageModel == .imageModel)
        #expect(harness.preferences.preferredImageModel(in: [.tools]) == nil)
    }

    @Test("The picker lists the image model as one that cannot be chosen, and says what it is for")
    func thePickerListsItAsUnavailable() async throws {
        let harness = Harness(models: [.tools, .imageModel])
        let picker = await harness.makePicker()
        #expect(picker.imageModel == .imageModel)
        #expect(picker.availableModels == [.tools])
        #expect(
            picker.unavailableEntries.map(\.unavailableReason) == [
                "An image model. The agent's generate_image tool uses it."
            ]
        )
        // No image model: none to use.
        #expect(await Harness(models: [.tools]).makePicker().imageModel == nil)
    }

    // MARK: A turn

    @Test("The model asks for an image; it is made, shown in the call's row and saved with the chat")
    func aTurnThatMakesAnImage() async throws {
        let (harness, chat, store, images) = await Self.chat([
            .calling(Self.draw(), saying: "Making it."), .reply("Here is your kite."),
        ])
        chat.send("Draw a red kite")
        await chat.generationTask?.value

        #expect(chat.generationError == nil)
        #expect(chat.turnNotice == nil)
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        #expect(row.name == "generate_image")
        #expect(row.isImageCall)
        #expect(row.target == "a red kite over a beach")
        #expect(row.symbolName == "photo")
        #expect(row.title == "Make image")
        #expect(row.state == .finished(.succeeded))
        #expect(row.statusLabel == "Done")
        #expect(row.arguments.map(\.name) == ["prompt", "shape"], "the prompt comes first when the row is opened")

        // The picture: a PNG of the size asked for, decoded once for showing.
        let image = try #require(row.images.first)
        #expect(row.images.count == 1)
        #expect(image.mediaType == "image/png")
        let picture = try #require(row.picture(for: image))
        #expect(picture.width == 1344)
        #expect(picture.height == 768)
        #expect(row.picture(for: image) === picture, "decoded once")
        #expect(await images.requests.map(\.prompt) == ["a red kite over a beach"])

        // The model answered after it, and was not shown the picture.
        #expect(chat.messages.last?.content == "Here is your kite.")

        // Saved with the chat: the tool message carries the picture in its result.
        let saved = store.storedMessages
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(saved[2].toolResult?.attachments == [image])
        #expect(saved[2].attachments.isEmpty)
        // Analytics knows an image was asked for, and nothing of what.
        #expect(harness.recorder.toolRuns.map(\.run.kind) == [.generateImage])
        #expect(harness.recorder.toolRuns.map(\.run.outcome) == [.done])
        #expect(!String(describing: harness.recorder.toolRuns).contains("kite"))

        // A chat read back from its store shows the picture again.
        let (reopened, _) = await harness.makeChat(store: store, selecting: .tools)
        let again = try #require(reopened.messages.flatMap(\.toolCalls).first)
        #expect(again.images == [image])
        #expect(again.picture(for: image)?.width == 1344)
    }

    @Test("While the image is being made the row says so; an image that could not be made is an error with no picture")
    func whileItRunsAndWhenItFails() async throws {
        let (_, chat, _, images) = await Self.chat([.calling(Self.draw()), .reply("Sorry.")])
        let gate = ScriptedEngine.Gate()
        await images.setStepHook { step in
            if step == 2 { await gate.wait() }
        }
        chat.send("Draw a red kite")
        await eventually("the image is being made") {
            chat.messages.flatMap(\.toolCalls).first?.statusLabel == "Making the image, step 1 of 4"
        }
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        #expect(row.state == .running)
        #expect(row.images.isEmpty)
        // Each stage has its words.
        let stages = ToolCallViewModel(Self.draw(), isLive: true)
        stages.markRunning()
        #expect(stages.statusLabel == "Making the image")
        stages.note(.loading(0.25))
        #expect(stages.statusLabel == "Loading the image model")
        stages.note(.encodingPrompt)
        #expect(stages.statusLabel == "Reading the prompt")
        stages.note(.decoding)
        #expect(stages.statusLabel == "Finishing the image")
        chat.stop()
        gate.open()
        await chat.generationTask?.value
        #expect(row.state == .finished(.stopped))
        #expect(row.images.isEmpty)

        // A failure is an error on the row, and the model is told.
        let (_, failing, _, failingImages) = await Self.chat([.calling(Self.draw()), .reply("It did not work.")])
        await failingImages.setLoadFailure(InferenceError.modelFilesMissing(detail: "vae/config.json"))
        failing.send("Draw a red kite")
        await failing.generationTask?.value
        let failed = try #require(failing.messages.flatMap(\.toolCalls).first)
        #expect(failed.state == .finished(.failed))
        #expect(failed.images.isEmpty)
        #expect(failed.output?.hasPrefix("No image was made.") == true)
        #expect(failing.messages.last?.content == "It did not work.")
    }

    @Test("An anonymous chat's image is kept in memory with the chat, and only content-free metrics are recorded")
    func anonymous() async throws {
        let (harness, chat, store, _) = await Self.chat(
            [.calling(Self.draw("SECRET-PROMPT-V3X9 a kite")), .reply("Done.")],
            mode: .anonymous
        )
        chat.send("Draw it")
        await chat.generationTask?.value
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        #expect(row.images.count == 1)
        #expect(store.privacyMode == .anonymous)
        #expect(store.storedMessages[2].toolResult?.attachments.count == 1)
        #expect(harness.recorder.toolRuns.map(\.anonymous) == [true])
        #expect(!String(describing: harness.recorder.toolRuns).contains("SECRET-PROMPT-V3X9"))
        #expect(!harness.defaultsDump.contains("SECRET-PROMPT-V3X9"))
    }

    // MARK: Taking an image out of the chat

    @Test("Copy and Save are the user's own actions, and where the save panel was is not kept")
    func copyAndSave() async throws {
        let (harness, chat, _, _) = await Self.chat([.calling(Self.draw()), .reply("Done.")])
        chat.send("Draw a red kite")
        await chat.generationTask?.value
        let image = try #require(chat.messages.flatMap(\.toolCalls).first?.images.first)

        chat.copyImage(image)
        #expect(harness.exported.copied == [image])

        // The system's panel would leave the folder it showed in preferences.
        harness.defaults.set("/Users/someone/Pictures", forKey: "NSNavLastRootDirectory")
        chat.saveImage(image)
        await chat.exportTask?.value
        #expect(harness.exported.saved.map(\.image) == [image])
        #expect(harness.exported.saved.map(\.name) == ["Generated image.png"])
        #expect(harness.defaults.object(forKey: "NSNavLastRootDirectory") == nil)
    }

    // MARK: Hiding an image

    @Test("Hiding an image grays it out in its row and is saved with the chat; a reopened chat keeps it hidden")
    func hidingAnImage() async throws {
        let (harness, chat, store, _) = await Self.chat([.calling(Self.draw()), .reply("Done.")])
        chat.send("Draw a red kite")
        await chat.generationTask?.value
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        let image = try #require(row.images.first)
        #expect(!image.isHidden)
        #expect(!row.imagesHidden)
        let updates = { store.calls.filter { $0 == .update }.count }
        let before = updates()

        chat.setImage(image, hidden: true)
        #expect(row.imagesHidden)
        #expect(row.images.map(\.isHidden) == [true])
        // Hidden, not gone: the picture is still there to show again, copy or save.
        #expect(row.picture(for: image)?.width == 1344)
        await chat.imageVisibilityTask?.value
        let saved = store.storedMessages[2]
        #expect(saved.toolResult?.attachments.map(\.isHidden) == [true])
        #expect(saved.toolResult?.attachments.first?.data == image.data)
        #expect(saved.content.isEmpty, "a tool message's output is saved once, in its result")
        #expect(updates() == before + 1)
        chat.copyImage(row.images[0])
        #expect(harness.exported.copied.map(\.id) == [image.id])

        // Hiding it again, or an image that is not this chat's, changes nothing and writes nothing.
        chat.setImage(image, hidden: true)
        chat.setImage(Attachment(kind: .image, fileName: "image.png", byteCount: 0), hidden: true)
        await chat.imageVisibilityTask?.value
        #expect(updates() == before + 1)

        // A chat read back from its store shows it hidden.
        let (reopened, _) = await harness.makeChat(store: store, selecting: .tools)
        let again = try #require(reopened.messages.flatMap(\.toolCalls).first)
        #expect(again.imagesHidden)

        // The eye on the row's header shows it again.
        chat.setImages(of: row, hidden: false)
        #expect(!row.imagesHidden)
        await chat.imageVisibilityTask?.value
        #expect(store.storedMessages[2].toolResult?.attachments.map(\.isHidden) == [false])

        // Quick changes reach the store in order: it ends with the last.
        chat.setImage(image, hidden: true)
        chat.setImage(image, hidden: false)
        chat.setImage(image, hidden: true)
        await chat.imageVisibilityTask?.value
        #expect(store.storedMessages[2].toolResult?.attachments.map(\.isHidden) == [true])
        #expect(chat.storageError == nil)

        // A call with no picture has nothing to hide.
        #expect(!ToolCallViewModel(Self.draw(), isLive: true).imagesHidden)
    }

    @Test("An anonymous chat keeps a hidden image hidden in memory; a failed save says so and the row stays hidden")
    func hidingInAnAnonymousChatAndWhenTheSaveFails() async throws {
        let (harness, chat, store, _) = await Self.chat([.calling(Self.draw()), .reply("Done.")], mode: .anonymous)
        chat.send("Draw a red kite")
        await chat.generationTask?.value
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        let image = try #require(row.images.first)
        let preferencesBefore = harness.defaultsDump

        chat.setImage(image, hidden: true)
        await chat.imageVisibilityTask?.value
        #expect(row.imagesHidden)
        #expect(store.privacyMode == .anonymous)
        #expect(store.storedMessages[2].toolResult?.attachments.map(\.isHidden) == [true])
        #expect(harness.defaultsDump == preferencesBefore, "nothing about it is in preferences")

        let (_, failing, failingStore, _) = await Self.chat([.calling(Self.draw()), .reply("Done.")])
        failing.send("Draw a red kite")
        await failing.generationTask?.value
        let failingRow = try #require(failing.messages.flatMap(\.toolCalls).first)
        failingStore.fail(.update)
        failing.setImages(of: failingRow, hidden: true)
        await failing.imageVisibilityTask?.value
        #expect(failing.storageError == ChatViewModel.saveFailure)
        #expect(failingRow.imagesHidden)
    }

}
