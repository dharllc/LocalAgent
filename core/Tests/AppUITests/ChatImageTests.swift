import AppCore
import AppKit
import Foundation
import Inference
import Testing

@testable import AppUI

/// Images in a chat window: attaching and pasting them, a model that cannot take them, what
/// the transcript says after a model switch, editing and regenerating. See
/// docs/spec/attachments.md, "Images".
@MainActor
@Suite("Chat images", .hangBackstop)
struct ChatImageTests {
    /// The catalog has a model that takes images and two that do not.
    let harness = Harness(models: [.vision, .primary, .secondary])
    let files: ScratchFiles

    init() throws {
        files = try ScratchFiles(marker: "IMAGE-CHAT-FOLDER-T5N1")
    }

    private func chart() throws -> URL { try files.writeImage("chart.png", width: 320, height: 200) }
    private func notes() throws -> URL { try files.write("notes.txt", "milk\neggs\n") }

    private func attach(_ urls: [URL], to chat: ChatViewModel) async {
        chat.attach(urls)
        await chat.attachments.settle()
        await chat.editAttachments.settle()
    }

    private func finish(_ chat: ChatViewModel, _ run: StreamScript<GenerationEvent>, reply: String = "Done.") async {
        await run.emit(.started, .text(reply))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }

    /// A chat with one finished exchange with the vision model, whose question has the
    /// chart and the notes attached.
    private func chatWithAnImage(
        mode: PrivacyMode = .persisted
    ) async throws -> (chat: ChatViewModel, store: FakeChatStore) {
        let (chat, store) = await harness.makeChat(mode: mode, selecting: .vision)
        await attach([try chart(), try notes()], to: chat)
        let run = harness.inference.enqueueRun()
        chat.draft = "What does the chart show?"
        chat.send()
        await finish(chat, run, reply: "Sales rising.")
        return (chat, store)
    }

    // MARK: Attaching and sending

    @Test("An image is attached like a file, and sent with the message to a model that takes images")
    func attachAndSend() async throws {
        let (chat, store) = await harness.makeChat(selecting: .vision)

        chat.attach([try chart(), try notes()])
        #expect(!chat.canSend, "Not while the image is still being read")
        await chat.attachments.settle()

        #expect(chat.attachments.items.map(\.kind) == [.image, .text])
        #expect(chat.composerNotice == nil)
        #expect(chat.imageNotice == nil)
        #expect(chat.canSend, "An image alone is enough to send")
        #expect(store.storedMessages.isEmpty, "A pending image is part of the draft and is saved nowhere")

        let run = harness.inference.enqueueRun()
        chat.draft = "What does the chart show?"
        chat.send()
        await finish(chat, run, reply: "Sales rising.")

        #expect(chat.attachments.isEmpty)
        let sent = try #require(chat.messages.first)
        #expect(sent.attachments.map(\.fileName) == ["chart.png", "notes.txt"])
        #expect(store.storedMessages.first?.attachments == sent.attachments)
        let request = try #require(harness.inference.calls.first?.request)
        #expect(request.imageCount == 1)
        #expect(request.asksAboutImages)
        #expect(request.messages.last?.promptImages.map(\.fileName) == ["chart.png"])
        // The image adds nothing to the message's text; the file's block is there as ever.
        #expect(
            request.messages.last?.promptText
                == "<attachment name=\"notes.txt\">\nmilk\neggs\n</attachment>\n\nWhat does the chart show?"
        )
        // Every chip is shown to this model.
        #expect(sent.attachments.allSatisfy(chat.isShownToModel))
        #expect(!chat.chip(for: sent.attachments[0]).detail.contains("Not shown"))
    }

    @Test("A message can be an image alone, and is titled with the image's name")
    func imageOnly() async throws {
        let (chat, store) = await harness.makeChat(selecting: .vision)
        await attach([try chart()], to: chat)

        let run = harness.inference.enqueueRun()
        chat.send()
        await finish(chat, run)

        #expect(chat.messages.first?.content.isEmpty == true)
        #expect(chat.messages.first?.attachments.map(\.kind) == [.image])
        #expect(store.storedChat.title == "chart.png")
        #expect(harness.inference.calls.first?.request.messages.last?.promptText.isEmpty == true)
    }

    // MARK: Pasting

    @Test("Pasting a picture attaches it with a generic name; text beside it is pasted as text")
    func pasting() async throws {
        let (chat, _) = await harness.makeChat(selecting: .vision)

        harness.pasteboard.clearContents()
        harness.pasteboard.setData(TestImage.file(.png, width: 300, height: 200), forType: .png)
        #expect(chat.pasteFiles())
        await chat.attachments.settle()
        #expect(chat.attachments.items.map(\.fileName) == ["Pasted image.png"])
        #expect(chat.attachments.items.first?.kind == .image)
        #expect(chat.draft.isEmpty)

        // Text with a picture of itself: left for the text field.
        harness.pasteboard.clearContents()
        harness.pasteboard.setString("a table", forType: .string)
        harness.pasteboard.setData(TestImage.file(.png), forType: .png)
        #expect(!chat.pasteFiles())

        // Copied files win over anything else on the pasteboard.
        harness.pasteboard.clearContents()
        harness.pasteboard.writeObjects([try notes() as NSURL])
        #expect(chat.pasteFiles())
        await chat.attachments.settle()
        #expect(chat.attachments.items.map(\.fileName) == ["Pasted image.png", "notes.txt"])

        // A picture that cannot be read says so in the line above the composer.
        harness.pasteboard.clearContents()
        harness.pasteboard.setData(Data([1, 2, 3]), forType: .png)
        #expect(chat.pasteFiles())
        await chat.attachments.settle()
        #expect(chat.attachments.items.count == 2)
        #expect(chat.composerNotice == "The pasted image could not be opened as an image. It may be damaged.")
    }

    @Test("A picture pasted while a message is edited joins that message; nothing is pasted into a closed chat")
    func pastingElsewhere() async throws {
        let (chat, _) = try await chatWithAnImage()
        chat.beginEdit()
        harness.pasteboard.clearContents()
        harness.pasteboard.setData(TestImage.file(.png), forType: .png)

        #expect(chat.pasteFiles())
        await chat.editAttachments.settle()
        #expect(chat.editAttachments.items.map(\.fileName) == ["chart.png", "notes.txt", "Pasted image.png"])
        #expect(chat.attachments.isEmpty)

        await chat.shutdown()
        #expect(!chat.pasteFiles())
    }

    // MARK: A model that does not take images

    @Test("With a model that does not take images an image stays in the composer, and Send is off")
    func blockedComposer() async throws {
        let (chat, store) = await harness.makeChat(selecting: .primary)
        chat.draft = "What does the chart show?"
        #expect(chat.canSend)

        await attach([try chart()], to: chat)

        // Attaching is not an error: the image is there, and the line says what is in the way.
        #expect(chat.attachments.items.map(\.fileName) == ["chart.png"])
        #expect(chat.attachments.notice == nil)
        #expect(chat.imageNotice == ChatViewModel.noImageSupportNotice)
        #expect(
            chat.composerNotice
                == "This model cannot take images. Remove the image from the message, or choose a model marked Images."
        )
        #expect(!chat.canSend)

        chat.send()
        #expect(!chat.send("typed elsewhere", attachments: chat.attachments.items))
        await chat.generationTask?.value
        #expect(chat.draft == "What does the chart show?", "The message stays in the composer")
        #expect(chat.attachments.items.count == 1)
        #expect(chat.messages.isEmpty)
        #expect(store.storedMessages.isEmpty)
        #expect(harness.inference.calls.isEmpty)

        // A file's text is no obstacle beside it, and the same message without the image is.
        await attach([try notes()], to: chat)
        #expect(!chat.canSend)
        chat.attachments.remove(try #require(chat.attachments.items.first?.id))
        #expect(chat.composerNotice == nil)
        #expect(chat.canSend)

        // Choosing a model that takes images is the other way out.
        await attach([try chart()], to: chat)
        #expect(!chat.canSend)
        chat.selectModel(.vision)
        #expect(chat.composerNotice == nil)
        #expect(chat.canSend)
        let run = harness.inference.enqueueRun()
        chat.send()
        await finish(chat, run)
        #expect(chat.messages.first?.attachments.map(\.fileName) == ["notes.txt", "chart.png"])
        #expect(harness.inference.calls.first?.model == .vision)
    }

    @Test("With no model chosen nothing is said about images")
    func noModel() async throws {
        let (chat, _) = await harness.makeChat(selecting: nil)
        await attach([try chart()], to: chat)
        #expect(chat.selectedModel == nil)
        #expect(chat.imageNotice == nil)
        #expect(chat.isShownToModel(try #require(chat.attachments.items.first)))
    }

    @Test("The picker marks the models that take images")
    func picker() async {
        let picker = await harness.makePicker()
        let notes = Dictionary(uniqueKeysWithValues: picker.availableEntries.map { ($0.name, $0.imageNote) })
        #expect(notes[ModelDescriptor.vision.displayName] == "Images")
        #expect(notes[ModelDescriptor.primary.displayName] == .some(nil))
        #expect(notes[ModelDescriptor.secondary.displayName] == .some(nil))
        #expect(ModelPickerViewModel.imagesNote == "Images")
    }

    // MARK: After a model switch

    @Test("After a switch to a model that does not take images, the transcript says so on the image's chip")
    func notShownAfterASwitch() async throws {
        let (chat, _) = try await chatWithAnImage()
        let attachments = try #require(chat.messages.first?.attachments)
        let (image, file) = (attachments[0], attachments[1])
        #expect(chat.isShownToModel(image))

        chat.selectModel(.primary)

        #expect(!chat.isShownToModel(image))
        #expect(chat.isShownToModel(file), "A file's text is sent to every model")
        #expect(chat.chip(for: image).detail.hasSuffix("· Not shown to this model"))
        #expect(!chat.chip(for: file).detail.contains("Not shown"))
        // Nothing is in the way of carrying on in words: the notice is about a pending image only.
        #expect(chat.composerNotice == nil)
        chat.draft = "And in one word?"
        #expect(chat.canSend)
        let run = harness.inference.enqueueRun()
        chat.send()
        await finish(chat, run, reply: "Growth.")
        #expect(chat.messages.map(\.content).last == "Growth.")
        #expect(harness.inference.calls.last?.model == .primary)

        chat.selectModel(.vision)
        #expect(chat.isShownToModel(image))
    }

    // MARK: Edit-and-resend and regenerate

    @Test("Edit-and-resend keeps the message's image, and its chips can be removed or added to")
    func editKeepsTheImage() async throws {
        let (chat, store) = try await chatWithAnImage()
        let original = try #require(chat.messages.first?.attachments)

        chat.beginEdit()
        #expect(chat.editAttachments.items == original)
        #expect(chat.canCommitEdit)
        chat.editDraft = "What is the trend?"
        let run = harness.inference.enqueueRun()
        chat.commitEdit()
        await finish(chat, run, reply: "Upward.")

        #expect(chat.messages.map(\.content) == ["What is the trend?", "Upward."])
        #expect(chat.messages.first?.attachments == original)
        #expect(store.storedMessages.first?.attachments == original)
        #expect(harness.inference.calls.last?.request.messages.last?.promptImages == [original[0]])
    }

    @Test("A message with an image cannot be resent to a model that does not take images until the image is removed")
    func editBlocked() async throws {
        let (chat, _) = try await chatWithAnImage()
        chat.selectModel(.primary)
        let calls = harness.inference.calls.count

        chat.beginEdit()
        chat.editDraft = "What is the trend?"
        #expect(chat.composerNotice == ChatViewModel.noImageSupportNotice)
        #expect(!chat.canCommitEdit)
        chat.commitEdit()
        chat.editAndResend("In words only?")
        await chat.generationTask?.value
        #expect(chat.editingMessageID != nil, "The edit stays open")
        #expect(chat.messages.map(\.content) == ["What does the chart show?", "Sales rising."])
        #expect(harness.inference.calls.count == calls)

        // Without the image the edit goes through, with the file it still has.
        chat.editAttachments.remove(try #require(chat.editAttachments.items.first { $0.kind == .image }?.id))
        #expect(chat.composerNotice == nil)
        #expect(chat.canCommitEdit)
        let run = harness.inference.enqueueRun()
        chat.commitEdit()
        await finish(chat, run, reply: "Upward.")
        #expect(chat.messages.first?.attachments.map(\.fileName) == ["notes.txt"])
        #expect(harness.inference.calls.last?.request.imageCount == 0)
    }

    @Test("Regenerate keeps the message and its image")
    func regenerate() async throws {
        let (chat, store) = try await chatWithAnImage()
        let first = try #require(harness.inference.calls.first?.request)

        let run = harness.inference.enqueueRun()
        chat.regenerate()
        await finish(chat, run, reply: "Sales up.")

        let second = try #require(harness.inference.calls.last?.request)
        #expect(second.messages == first.messages, "The same message, image and all")
        #expect(second.imageCount == 1)
        #expect(store.storedMessages.first?.attachments.map(\.kind) == [.image, .text])
    }

    @Test("Regenerating an answer about an image with a model that cannot see it says why, in the transcript")
    func regenerateWithoutImageSupport() async throws {
        let (chat, _) = try await chatWithAnImage()
        chat.selectModel(.primary)

        let run = harness.inference.enqueueRun()
        chat.regenerate()
        // What the service answers such a request with, before anything is loaded.
        await run.end(.failed(.imagesNotSupported, nil))
        await chat.generationTask?.value

        #expect(chat.footer == .error(ChatViewModel.noImageSupportNotice))
        #expect(chat.messages.map(\.content) == ["What does the chart show?"], "The message is still there")
        #expect(chat.messages.first?.attachments.count == 2)
    }

    // MARK: Through the real service

    @Test("The service leaves earlier images out for a model that does not take them, and refuses a question about one")
    func throughTheService() async throws {
        let engine = ScriptedEngine(responses: [.reply("Sales rising."), .reply("Sales up."), .reply("Growth.")])
        let harness = Harness(models: [.vision, .primary], engine: engine)
        let (chat, _) = await harness.makeChat(selecting: .vision)
        await attach([try chart()], to: chat)
        chat.send("What does the chart show?", attachments: chat.attachments.items)
        await chat.generationTask?.value
        let image = try #require(chat.messages.first?.attachments.first)
        #expect(ScriptedEngine.promptImages(for: try #require(await engine.requests.first)) == [[image.id]])

        // Asking a model that does not take images about the image itself is refused,
        // before anything is loaded: the question stays, with the reason under it.
        chat.selectModel(.primary)
        chat.regenerate()
        await chat.generationTask?.value
        #expect(chat.footer == .error(ChatViewModel.noImageSupportNotice))
        #expect(chat.messages.map(\.content) == ["What does the chart show?"])
        #expect(await engine.loadRequests.map(\.ref) == [ModelDescriptor.vision.ref])
        #expect(await engine.requests.count == 1)

        // Retry with a model that takes images, and it is answered.
        chat.selectModel(.vision)
        chat.retry()
        await chat.generationTask?.value
        #expect(chat.messages.map(\.content) == ["What does the chart show?", "Sales up."])
        #expect(ScriptedEngine.promptImages(for: try #require(await engine.requests.last)) == [[image.id]])

        // A new question in words, to the model that does not take images: answered, with
        // the earlier image left out of what it is sent.
        chat.selectModel(.primary)
        chat.send("And in one word?")
        await chat.generationTask?.value
        #expect(chat.messages.map(\.content).last == "Growth.")
        let last = try #require(await engine.requests.last)
        #expect(last.imageCount == 0)
        #expect(ScriptedEngine.promptImages(for: last) == [[], [], []])
        #expect(last.messages.map(\.promptText) == ["What does the chart show?", "Sales up.", "And in one word?"])
        #expect(await engine.loadRequests.map(\.ref) == [ModelDescriptor.vision.ref, ModelDescriptor.primary.ref])
        // The transcript still has the image, and says the model is not shown it.
        #expect(chat.chip(for: image).detail.hasSuffix(AttachmentChip.notShownNote))
    }

    // MARK: Tool sessions

    @Test("A tool session's message can carry an image", arguments: [SessionType.agent, .agent])
    func toolSessions(type: SessionType) async throws {
        let session = try await ToolChat([.reply("A rising line.")], type: type, models: [.vision, .tools])
        session.chat.selectModel(.vision)
        await attach([try chart(), try notes()], to: session.chat)
        #expect(session.chat.composerNotice == nil)
        session.chat.draft = "What does the chart show?"

        session.chat.send()
        await session.chat.generationTask?.value

        #expect(session.chat.messages.map(\.content) == ["What does the chart show?", "A rising line."])
        let image = try #require(session.chat.messages.first?.attachments.first)
        let request = try #require(await session.engine.requests.first)
        #expect(!request.tools.isEmpty)
        #expect(ScriptedEngine.promptImages(for: request) == [[image.id]])
        #expect(session.store.storedMessages.first?.attachments.map(\.kind) == [.image, .text])
        // The image is not a file of the working folder, and no tool was run for it.
        #expect(try session.folder.listing().isEmpty)
        #expect(session.rows.isEmpty)

        // With the tool model that does not take images, an image waits in the composer.
        session.chat.selectModel(.tools)
        await attach([try chart()], to: session.chat)
        #expect(session.chat.composerNotice == ChatViewModel.noImageSupportNotice)
        #expect(!session.chat.canSend)
    }

    // MARK: Privacy

    @Test("An anonymous chat's image reaches its in-memory store and nothing that persists; closing lets go of it")
    func anonymous() async throws {
        let (chat, store) = try await chatWithAnImage(mode: .anonymous)
        let image = try #require(chat.messages.first?.attachments.first)
        #expect(store.privacyMode == .anonymous)
        #expect(store.storedMessages.first?.attachments.first == image)
        _ = chat.thumbnails.thumbnail(for: image)
        #expect(chat.thumbnails.count == 1)

        // Nothing about it in preferences, and nothing handed to anything that persists.
        #expect(!harness.defaultsDump.contains("chart.png"))
        #expect(!harness.defaultsDump.contains(files.path))

        await chat.shutdown()
        #expect(chat.thumbnails.count == 0)
        #expect(chat.messages.isEmpty)
        #expect(store.storedMessages.isEmpty)
    }

    @Test("A persisted chat keeps the image's name and stored copy, and nothing of where the file was")
    func persistedKeepsNoPath() async throws {
        let (chat, store) = try await chatWithAnImage()
        let saved = try #require(store.storedMessages.first?.attachments.first)
        #expect(saved.fileName == "chart.png")
        #expect(saved.data != nil)
        #expect(!String(describing: store.storedMessages).contains(files.path))
        #expect(!String(describing: store.storedChat).contains(files.path))
        #expect(!harness.defaultsDump.contains(files.path))
        #expect(!harness.defaultsDump.contains("T5N1"))
        await chat.shutdown()
        #expect(chat.thumbnails.count == 0)
        #expect(store.storedMessages.count == 2, "A persisted chat is not forgotten when its window closes")
    }
}
