import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// A message sent while the chat is busy keeps the files and images attached to it: they
/// wait in the queue with its text and leave with it (docs/spec/ui.md, "Queued messages";
/// docs/spec/attachments.md, "Attaching").
@MainActor
@Suite("Queued messages with attachments", .hangBackstop)
struct QueuedAttachmentTests {
    let harness = Harness(models: [.primary, .secondary, .vision])
    let files: ScratchFiles

    init() throws {
        files = try ScratchFiles(marker: "QUEUE-FOLDER-J2M5")
    }

    private static let notes = Attachment(kind: .text, fileName: "notes.txt", text: "milk\neggs\n", byteCount: 10)
    private static let picture = Attachment(
        kind: .image,
        fileName: "photo.png",
        text: "",
        data: Data([1, 2, 3]),
        mediaType: "image/png",
        byteCount: 3
    )

    /// A chat with a response under way, and the script that response follows.
    private func busyChat(
        mode: PrivacyMode = .persisted,
        model: ModelDescriptor = .primary
    ) async -> (chat: ChatViewModel, store: FakeChatStore, run: StreamScript<GenerationEvent>) {
        let (chat, store) = await harness.makeChat(mode: mode, selecting: model)
        let run = harness.inference.enqueueRun()
        chat.send("One")
        await run.emit(.started, .text("Answer to One"))
        return (chat, store, run)
    }

    @Test("Files attached to a message sent while the chat is busy wait with it and go out with it")
    func attachmentsWaitWithTheirMessage() async throws {
        let (chat, store, first) = await busyChat()
        let second = harness.inference.enqueueRun()
        let third = harness.inference.enqueueRun()

        // Attached in the composer while the first response is still arriving.
        chat.attach([try files.write("notes.txt", "milk\neggs\n")])
        #expect(!chat.canQueue, "not while the file is still being read")
        chat.draft = "What should I buy?"
        chat.send()
        #expect(chat.draft == "What should I buy?", "nothing is queued until the file is read")
        #expect(chat.queuedMessages.isEmpty)
        await chat.attachments.settle()
        #expect(chat.canQueue)
        chat.send()

        // The composer is free again, and the file is with the queued message.
        #expect(chat.draft.isEmpty)
        #expect(chat.attachments.isEmpty)
        #expect(chat.queuedMessages.map(\.text) == ["What should I buy?"])
        #expect(chat.queuedMessages.first?.attachments.map(\.fileName) == ["notes.txt"])
        #expect(chat.queuedMessages.first?.attachments.map(\.text) == ["milk\neggs\n"])
        #expect(chat.queuedMessages.first?.summary == "What should I buy?")
        #expect(chat.queuedMessages.first?.attachmentNote == "1 file")
        // A message that is only files can wait too, and is listed by their names.
        #expect(chat.send("", attachments: [Self.notes, Self.picture.renamed("chart.txt", kind: .text)]))
        #expect(chat.queuedMessages.last?.summary == "notes.txt, chart.txt")
        #expect(chat.queuedMessages.last?.attachmentNote == "2 files")
        #expect(QueuedMessage(text: "Plain").attachmentNote == nil)
        // Nothing of the queue has been sent or saved: not a message, and not a file's text.
        #expect(harness.inference.calls.count == 1)
        #expect(store.storedMessages.map(\.content) == ["One"])
        #expect(store.storedMessages.allSatisfy { $0.attachments.isEmpty })

        await first.end(.finished(.fixture()))
        await eventually("the queued message was sent") { self.harness.inference.calls.count == 2 }
        // It went out as it would have from the composer: the file before the question.
        let request = try #require(harness.inference.calls.last?.request)
        #expect(
            request.messages.last?.promptText
                == "<attachment name=\"notes.txt\">\nmilk\neggs\n</attachment>\n\nWhat should I buy?"
        )
        #expect(chat.messages.last?.attachments.map(\.fileName) == ["notes.txt"])
        #expect(store.storedMessages.last?.attachments.map(\.text) == ["milk\neggs\n"])
        await second.emit(.started, .text("Milk."))
        await second.end(.finished(.fixture()))
        await eventually("the message of files alone was sent") { self.harness.inference.calls.count == 3 }
        #expect(chat.messages.last?.content.isEmpty == true)
        #expect(chat.messages.last?.attachments.map(\.fileName) == ["notes.txt", "chart.txt"])
        await third.emit(.started, .text("Noted."))
        await third.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.queuedMessages.isEmpty)
        #expect(!chat.isBusy)
    }

    @Test("An image is not queued for a model that cannot be shown it, and is for one that can")
    func imagesInTheQueue() async throws {
        let (chat, _, first) = await busyChat()
        #expect(!chat.send("What is this?", attachments: [Self.picture]), "the selected model takes no images")
        #expect(chat.queuedMessages.isEmpty)
        await first.end(.finished(.fixture()))
        await chat.generationTask?.value

        let (seeing, store, run) = await busyChat(model: .vision)
        let next = harness.inference.enqueueRun()
        #expect(seeing.send("What is this?", attachments: [Self.picture]))
        #expect(seeing.queuedMessages.first?.attachments.map(\.kind) == [.image])
        await run.end(.finished(.fixture()))
        await eventually("the image went out with its message") { self.harness.inference.calls.count == 3 }
        #expect(harness.inference.calls.last?.request.messages.last?.promptImages.map(\.data) == [Data([1, 2, 3])])
        #expect(store.storedMessages.last?.attachments.map(\.mediaType) == ["image/png"])
        await next.emit(.started, .text("A picture."))
        await next.end(.finished(.fixture()))
        await seeing.generationTask?.value
    }

    @Test("An anonymous chat's queued attachment is in memory only, and dropped with the chat")
    func anonymousQueueWritesNothing() async throws {
        let (chat, store, first) = await busyChat(mode: .anonymous)
        chat.attach([try files.write("SECRET-NAME-J2M5.txt", "SECRET-TEXT-J2M5")])
        await chat.attachments.settle()
        chat.draft = "SECRET-QUESTION-J2M5"
        chat.send()
        #expect(chat.queuedMessages.first?.attachments.map(\.text) == ["SECRET-TEXT-J2M5"])

        // Queued, it is nowhere but in the view model: not in the chat's own store, not in
        // any other, not in preferences, and nothing was recorded for it.
        #expect(store.storedMessages.map(\.content) == ["One"])
        #expect(harness.library.storeRequests.isEmpty)
        for needle in ["J2M5", files.folder.lastPathComponent] {
            #expect(!harness.defaultsDump.contains(needle), "\(needle)")
        }
        #expect(harness.recorder.records.isEmpty)

        // Closing drops the queue with the conversation: the message is never sent.
        chat.close()
        await first.end(.finished(.fixture(stopReason: .cancelled)))
        await chat.closeTask?.value
        #expect(chat.queuedMessages.isEmpty)
        #expect(harness.inference.calls.count == 1)
        #expect(!harness.defaultsDump.contains("J2M5"))
    }
}

extension Attachment {
    /// The same attachment under another name and kind, for a second file in a test.
    fileprivate func renamed(_ fileName: String, kind: Attachment.Kind) -> Attachment {
        Attachment(kind: kind, fileName: fileName, text: "1,2,3", byteCount: 5)
    }
}
