import AppCore
import AppKit
import Foundation
import Inference
import Synchronization
import Testing

@testable import AppUI

/// A dropped file whose address arrives when the test says so. A real drop answers the
/// question "which file?" on its own time, after the drop itself is over.
final class HeldDrop: Sendable {
    private struct State {
        var isReleased = false
        var waiting: [@Sendable (Data?, (any Error)?) -> Void] = []
    }

    private let state = Mutex(State())
    private let address: Data

    init(_ url: URL) {
        address = url.dataRepresentation
    }

    /// What the drop hands the window.
    var provider: NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: "public.file-url", visibility: .all) { completion in
            let isReleased = self.state.withLock { state in
                if !state.isReleased { state.waiting.append(completion) }
                return state.isReleased
            }
            if isReleased { completion(self.address, nil) }
            return nil
        }
        return provider
    }

    /// Whether the window has asked for the file's address and is waiting for it.
    var isAsked: Bool { state.withLock { !$0.waiting.isEmpty } }

    /// The address arrives.
    func release() {
        let waiting = state.withLock { state in
            state.isReleased = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for completion in waiting { completion(address, nil) }
    }
}

/// A file that is on its way into a message is never left behind by that message: Send is
/// off from the moment a file is offered until it has been read, and a drop counts from
/// the drop, before the window knows which file it was (docs/spec/attachments.md).
@MainActor
@Suite("A file on its way into a message", .hangBackstop)
struct ChatAttachmentDropTests {
    let harness = Harness()
    let files: ScratchFiles

    init() throws {
        files = try ScratchFiles(marker: "DROP-FOLDER-K2M8")
    }

    private func notes() throws -> URL { try files.write("notes.txt", "milk\neggs\n") }
    private func list() throws -> URL { try files.write("list.txt", "bread\n") }

    /// Waits until everything offered to the chat's trays has been read.
    private func settle(_ chat: ChatViewModel) async {
        await chat.dropTask?.value
        await chat.attachments.settle()
        await chat.editAttachments.settle()
    }

    private func finish(_ chat: ChatViewModel, _ run: StreamScript<GenerationEvent>, reply: String = "Done.") async {
        await run.emit(.started, .text(reply))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }

    /// A chat with one finished exchange.
    private func chatWithAnExchange() async -> ChatViewModel {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("What should I buy?")
        await finish(chat, run, reply: "Milk.")
        return chat
    }

    // MARK: A drop

    @Test("Send is off from the drop itself, so the dropped file goes with the message it was dropped for")
    func sendWaitsForADrop() async throws {
        let (chat, store) = await harness.makeChat()
        let drop = HeldDrop(try notes())
        chat.draft = "What is in it?"
        #expect(chat.canSend)

        chat.attachDropped([drop.provider])
        // Which file was dropped is not known yet. The message cannot leave without it.
        #expect(chat.attachments.isReading)
        #expect(chat.attachments.isEmpty)
        #expect(!chat.canSend)
        chat.send()
        await eventually("the drop was asked for its file") { drop.isAsked }
        chat.send()
        #expect(chat.draft == "What is in it?", "Send does nothing until the file is read")
        #expect(chat.messages.isEmpty)
        #expect(harness.inference.calls.isEmpty)
        #expect(store.storedMessages.isEmpty)

        drop.release()
        await settle(chat)
        #expect(!chat.attachments.isReading)
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
        #expect(chat.canSend)

        let run = harness.inference.enqueueRun()
        chat.send()
        await finish(chat, run)
        #expect(chat.messages.first?.content == "What is in it?")
        #expect(chat.messages.first?.attachments.map(\.fileName) == ["notes.txt"])
        #expect(store.storedMessages.first?.attachments.map(\.fileName) == ["notes.txt"])
        // Nothing of it is left over for the next message.
        #expect(chat.attachments.isEmpty)
        #expect(!chat.attachments.isReading)
    }

    @Test("A drop belongs to what was being written when it was dropped: the composer, or the edited message")
    func aDropGoesWhereItWasDropped() async throws {
        let chat = await chatWithAnExchange()

        // Dropped on the composer, and then the last message is opened for editing.
        let forComposer = HeldDrop(try notes())
        chat.attachDropped([forComposer.provider])
        chat.beginEdit()
        #expect(chat.attachments.isReading)
        #expect(!chat.editAttachments.isReading)
        #expect(chat.canCommitEdit, "The edited message is not waiting for the composer's file")
        forComposer.release()
        await settle(chat)
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
        #expect(chat.editAttachments.isEmpty)

        // Dropped on the editor: the edit cannot be sent until the file is read.
        let forEdit = HeldDrop(try list())
        chat.attachDropped([forEdit.provider])
        #expect(chat.editAttachments.isReading)
        #expect(!chat.canCommitEdit)
        chat.commitEdit()
        #expect(chat.editingMessageID != nil, "The edit does nothing until the file is read")
        #expect(harness.inference.calls.count == 1)
        forEdit.release()
        await settle(chat)
        #expect(chat.editAttachments.items.map(\.fileName) == ["list.txt"])
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
        #expect(chat.canCommitEdit)

        let run = harness.inference.enqueueRun()
        chat.commitEdit()
        await finish(chat, run)
        #expect(chat.messages.first?.attachments.map(\.fileName) == ["list.txt"])
        // What was dropped on the composer is still there, for the next message.
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
    }

    @Test("A drop for an edit that is cancelled before the file arrives is attached nowhere")
    func aDropForACancelledEdit() async throws {
        let chat = await chatWithAnExchange()
        chat.beginEdit()
        let drop = HeldDrop(try notes())
        chat.attachDropped([drop.provider])
        #expect(chat.editAttachments.isReading)

        chat.cancelEdit()
        #expect(!chat.editAttachments.isReading)
        drop.release()
        await settle(chat)
        #expect(chat.editAttachments.isEmpty)
        #expect(chat.attachments.isEmpty, "It does not turn up in the composer instead")
        #expect(chat.composerNotice == nil)
    }

    @Test("Stopping the read lets go of a drop whose file has not arrived")
    func stoppingTheReadOfADrop() async throws {
        let (chat, _) = await harness.makeChat()
        let drop = HeldDrop(try notes())
        chat.attachDropped([drop.provider])
        #expect(chat.attachments.isReading)

        chat.attachments.cancelReading()
        #expect(!chat.attachments.isReading)
        chat.draft = "Never mind the file"
        #expect(chat.canSend)
        drop.release()
        await settle(chat)
        #expect(chat.attachments.isEmpty)
    }

    @Test("Files offered after a drop come after it, and a drop with no file in it changes nothing")
    func orderAndEmptyDrops() async throws {
        let (chat, _) = await harness.makeChat()
        let drop = HeldDrop(try notes())
        chat.attachDropped([drop.provider])
        chat.attach([try list()])
        #expect(chat.attachments.isReading)
        drop.release()
        await settle(chat)
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt", "list.txt"])

        // A drop of something that is not a file: nothing is read, and the line that said
        // why a file was refused stays.
        chat.attach([try files.write("a.zip", data: Data([0, 1, 2]))])
        await settle(chat)
        let refusal = try #require(chat.composerNotice)
        chat.attachDropped([NSItemProvider(object: "dragged text" as NSString)])
        #expect(!chat.attachments.isReading)
        chat.attachDropped([])
        #expect(!chat.attachments.isReading)
        #expect(chat.composerNotice == refusal)
        // A drop that says it is a file and then gives no address adds nothing.
        let broken = NSItemProvider()
        broken.registerDataRepresentation(forTypeIdentifier: "public.file-url", visibility: .all) { completion in
            completion(nil, CocoaError(.fileNoSuchFile))
            return nil
        }
        chat.attachDropped([broken])
        #expect(chat.attachments.isReading)
        await settle(chat)
        #expect(!chat.attachments.isReading)
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt", "list.txt"])
    }

    // MARK: The question about memory

    @Test("A message that comes back from the memory question does not stop a file that is being read")
    func puttingAMessageBackKeepsTheRead() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let (chat, _) = await harness.makeChat()
        chat.attach([try list()])
        await settle(chat)
        chat.draft = "What is this?"
        chat.send()
        #expect(chat.memoryPrompt != nil)
        #expect(chat.attachments.isEmpty)

        // A file is dropped for the next message while the question is showing, and is
        // still on its way when the user says no.
        let drop = HeldDrop(try notes())
        chat.attachDropped([drop.provider])
        chat.cancelMemoryPrompt()
        #expect(chat.draft == "What is this?")
        #expect(chat.attachments.isReading, "The file that is on its way is not let go of")
        drop.release()
        await settle(chat)
        // Something new was there, so the held message's own file did not come back, as
        // when the new file had already been read.
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
    }

    @Test("A file attached while an edit waits for the memory question is for the next message")
    func attachingWhileAnEditIsHeld() async throws {
        let chat = await chatWithAnExchange()
        chat.beginEdit()
        chat.editDraft = "What should I cook?"
        harness.inference.setPhysicalMemory(gibibytes: 9)
        chat.commitEdit()
        #expect(chat.memoryPrompt != nil)

        // The edited message has been sent as far as its files go. What is attached now
        // would be thrown away with the editor, so it goes to the composer, in view.
        chat.attach([try notes()])
        await settle(chat)
        #expect(chat.editAttachments.isEmpty)
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])

        let run = harness.inference.enqueueRun()
        chat.confirmMemoryPrompt()
        await finish(chat, run)
        #expect(chat.messages.first?.content == "What should I cook?")
        #expect(chat.messages.first?.attachments.isEmpty == true)
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
    }
}
