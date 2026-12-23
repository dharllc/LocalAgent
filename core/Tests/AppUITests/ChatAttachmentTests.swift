import AppCore
import AppKit
import Foundation
import Inference
import Testing

@testable import AppUI

/// Attachments in a chat window: attaching, the chips, sending, editing, regenerating.
/// See docs/spec/attachments.md.
@MainActor
@Suite("Chat attachments", .hangBackstop)
struct ChatAttachmentTests {
    let harness = Harness()
    let files: ScratchFiles

    init() throws {
        files = try ScratchFiles(marker: "ATTACH-FOLDER-G4T7")
    }

    static let notesBlock = "<attachment name=\"notes.txt\">\nmilk\neggs\n</attachment>"
    static let reportBlock = "<attachment name=\"report.pdf\">\nSales rose.\n</attachment>"

    private func notes() throws -> URL { try files.write("notes.txt", "milk\neggs\n") }
    private func report() throws -> URL { try files.writePDF("report.pdf", pages: ["Sales rose."]) }

    /// Attaches files to whatever is being written and waits until they have been read.
    private func attach(_ urls: [URL], to chat: ChatViewModel) async {
        chat.attach(urls)
        await chat.attachments.settle()
        await chat.editAttachments.settle()
    }

    /// Lets a turn that was just started run to a finished reply.
    private func finish(_ chat: ChatViewModel, _ run: StreamScript<GenerationEvent>, reply: String = "Done.") async {
        await run.emit(.started, .text(reply))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }

    /// A chat with one finished exchange whose question has the notes and the report attached.
    private func chatWithAnExchange(
        mode: PrivacyMode = .persisted
    ) async throws -> (chat: ChatViewModel, store: FakeChatStore) {
        let (chat, store) = await harness.makeChat(mode: mode)
        await attach([try notes(), try report()], to: chat)
        let run = harness.inference.enqueueRun()
        chat.draft = "What should I buy?"
        chat.send()
        await finish(chat, run, reply: "Milk and eggs.")
        return (chat, store)
    }

    // MARK: Attaching and sending

    @Test("Files become chips above the composer and are sent with the message, once")
    func attachAndSend() async throws {
        let (chat, store) = await harness.makeChat()
        #expect(chat.canAttach)
        #expect(!chat.canSend)

        chat.attach([try notes(), try report()])
        #expect(chat.attachments.isReading)
        #expect(!chat.canSend, "Not while a file is still being read")
        chat.draft = "What should I buy?"
        #expect(!chat.canSend)
        chat.send()
        #expect(chat.draft == "What should I buy?", "Send does nothing until the files are read")
        await chat.attachments.settle()

        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt", "report.pdf"])
        #expect(chat.attachments.items.map(\.kind) == [.text, .pdf])
        #expect(chat.composerNotice == nil)
        #expect(chat.canSend)
        // Nothing about a pending attachment is saved: it is part of the draft.
        #expect(!store.calls.contains(.append))
        #expect(store.storedMessages.isEmpty)

        let run = harness.inference.enqueueRun()
        chat.send()
        #expect(chat.draft.isEmpty)
        #expect(chat.attachments.isEmpty, "The chips leave the composer with the message")
        await finish(chat, run, reply: "Milk and eggs.")

        // In the transcript the message carries its attachments.
        let question = try #require(chat.messages.first)
        #expect(question.content == "What should I buy?")
        #expect(question.attachments.map(\.fileName) == ["notes.txt", "report.pdf"])
        #expect(question.attachments.map(\.text) == ["milk\neggs\n", "Sales rose."])
        #expect(chat.transcriptMessages.count == 2)
        // The model was sent them, as part of the message.
        let request = try #require(harness.inference.calls.first?.request)
        #expect(request.messages.map(\.attachments.count) == [2])
        #expect(
            request.messages.first?.promptText
                == Self.notesBlock + "\n\n" + Self.reportBlock + "\n\nWhat should I buy?"
        )
        // And they were saved with it, through the chat's store.
        #expect(store.storedMessages.first?.attachments == question.attachments)
        #expect(store.storedMessages.first == question.snapshot)
        #expect(store.storedChat.title == "What should I buy?")

        // A later message does not repeat them: attachments belong to their message.
        let second = harness.inference.enqueueRun()
        chat.send("And to drink?")
        await finish(chat, second, reply: "Tea.")
        #expect(chat.messages.map(\.attachments.count) == [2, 0, 0, 0])
        let followUp = try #require(harness.inference.calls.last?.request)
        #expect(followUp.messages.map(\.attachments.count) == [2, 0, 0])
        #expect(followUp.messages.last?.promptText == "And to drink?")
        // The first message is handed back exactly as it was sent.
        #expect(followUp.messages.first == request.messages.first)
    }

    @Test("A message can be attachments alone, with nothing typed")
    func attachmentsOnly() async throws {
        let (chat, store) = await harness.makeChat()
        await attach([try notes()], to: chat)
        #expect(chat.draft.isEmpty)
        #expect(chat.canSend)

        let run = harness.inference.enqueueRun()
        chat.send()
        await finish(chat, run)

        let message = try #require(chat.messages.first)
        #expect(message.content.isEmpty)
        #expect(message.attachments.map(\.fileName) == ["notes.txt"])
        #expect(harness.inference.calls.first?.request.messages.first?.promptText == Self.notesBlock)
        #expect(store.storedMessages.first?.attachments.count == 1)
        // With nothing typed there is nothing to copy, and the chat is titled with the file's name.
        #expect(!chat.canCopy(message))
        #expect(store.storedChat.title == "notes.txt")
        #expect(chat.footer == .none)
    }

    @Test("The transcript shows a stored chat's attachments")
    func loadingAStoredChat() async throws {
        let attachment = Attachment(kind: .pdf, fileName: "report.pdf", text: "Sales rose.", byteCount: 9_000)
        let stored = [
            ChatMessage(role: .user, content: "Summarize.", attachments: [attachment]),
            ChatMessage(role: .assistant, content: "They rose."),
        ]
        let store = FakeChatStore(mode: .persisted, messages: stored)

        let (chat, _) = await harness.makeChat(store: store)

        #expect(chat.messages.map(\.attachments) == [[attachment], []])
        #expect(chat.messages.map(\.snapshot) == stored)
        #expect(chat.attachments.isEmpty, "A stored message's attachments are not put back in the composer")
    }

    // MARK: Refusing and removing

    @Test("A refused file shows its reason above the composer and adds nothing")
    func refusing() async throws {
        let (chat, store) = await harness.makeChat()

        await attach([try files.write("photo.png", data: Data([1, 2, 3]))], to: chat)

        #expect(chat.attachments.isEmpty)
        #expect(chat.composerNotice == "photo.png could not be opened as an image. It may be damaged.")
        #expect(!chat.canSend)
        #expect(store.storedMessages.isEmpty)

        // A scan, a folder and a binary file each say why.
        await attach([try files.writePDF("scan.pdf", pages: [""])], to: chat)
        #expect(chat.composerNotice == "scan.pdf has no text that can be read. It may be a scan.")
        await attach([files.folder], to: chat)
        #expect(chat.composerNotice == AttachmentRefusal.folder(name: files.folder.lastPathComponent).userMessage)
        await attach([try files.write("a.zip", data: Data([0, 1, 2]))], to: chat)
        #expect(chat.composerNotice == "a.zip is not a text file, a PDF or an image, so it cannot be attached.")
        #expect(chat.attachments.isEmpty)

        // A file that can be attached clears the line.
        await attach([try notes()], to: chat)
        #expect(chat.composerNotice == nil)
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
    }

    @Test("Only the composer's own refusal can be put away with its ✕")
    func dismissingARefusal() async throws {
        let (chat, _) = await harness.makeChat()
        #expect(!chat.canDismissComposerNotice, "No line, nothing to dismiss")

        await attach([try files.write("photo.png", data: Data([1, 2, 3]))], to: chat)
        #expect(chat.composerNotice != nil)
        #expect(chat.canDismissComposerNotice)
        chat.attachments.dismissNotice()
        #expect(chat.composerNotice == nil)
        #expect(!chat.canDismissComposerNotice)
    }

    @Test("The limits come from the environment")
    func limits() async throws {
        var environment = harness.environment
        environment.attachmentLimits = AttachmentLimits(maxFileBytes: 8, maxTextBytes: 8, maxAttachmentsPerMessage: 1)
        let chat = ChatViewModel(
            store: FakeChatStore(mode: .persisted),
            environment: environment,
            picker: await harness.makePicker(),
            pasteboard: harness.pasteboard
        )
        await chat.load()

        await attach([try notes()], to: chat)
        #expect(chat.composerNotice == AttachmentRefusal.tooLarge(name: "notes.txt", bytes: 10, limit: 8).userMessage)
        await attach([try files.write("a.txt", "A"), try files.write("b.txt", "B")], to: chat)
        #expect(chat.attachments.items.map(\.fileName) == ["a.txt"])
        #expect(chat.composerNotice == "A message can have at most 1 attachments.")
    }

    @Test("Removing a chip takes the file off the message")
    func removing() async throws {
        let (chat, _) = await harness.makeChat()
        await attach([try notes(), try report()], to: chat)

        chat.attachments.remove(chat.attachments.items[0].id)
        #expect(chat.attachments.items.map(\.fileName) == ["report.pdf"])
        #expect(chat.canSend)
        chat.attachments.remove(chat.attachments.items[0].id)
        #expect(chat.attachments.isEmpty)
        #expect(!chat.canSend)

        // Nothing is sent with a message that has neither text nor a file.
        chat.send()
        #expect(harness.inference.calls.isEmpty)
        #expect(chat.messages.isEmpty)
    }

    // MARK: Ways of attaching

    @Test("The attach button asks for files; a cancelled choice changes nothing")
    func choosing() async throws {
        let (chat, _) = await harness.makeChat()

        chat.chooseAttachments()
        #expect(chat.isChoosingAttachments)
        chat.isChoosingAttachments = false
        chat.attachmentsChosen(.failure(CocoaError(.userCancelled)))
        #expect(chat.attachments.readTask == nil)

        chat.attachmentsChosen(.success([try notes(), try report()]))
        await chat.attachments.settle()
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt", "report.pdf"])
    }

    @Test("Pasting attaches files copied in the Finder, and leaves anything else to the text field")
    func pasting() async throws {
        let (chat, _) = await harness.makeChat()
        harness.pasteboard.clearContents()
        harness.pasteboard.setString("ordinary text", forType: .string)
        #expect(!chat.pasteFiles())
        #expect(chat.attachments.readTask == nil)

        harness.pasteboard.clearContents()
        harness.pasteboard.writeObjects([try notes() as NSURL, try report() as NSURL])
        #expect(chat.pasteFiles())
        await chat.attachments.settle()

        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt", "report.pdf"])
        #expect(chat.draft.isEmpty, "The files' names are not typed into the message")
    }

    @Test("Dropping files on the window attaches them")
    func dropping() async throws {
        let (chat, _) = await harness.makeChat()
        chat.isDropTargeted = true

        chat.attachDropped([
            NSItemProvider(object: try notes() as NSURL),
            NSItemProvider(object: "dragged text" as NSString),
            NSItemProvider(object: try files.write("photo.png", data: Data([1])) as NSURL),
        ])
        #expect(!chat.isDropTargeted, "The drag is over once the files are dropped")
        await chat.dropTask?.value
        await chat.attachments.settle()

        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
        #expect(chat.composerNotice == "photo.png could not be opened as an image. It may be damaged.")
    }

    @Test("Files can be attached while a response is streaming, for the next message")
    func attachingWhileBusy() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()
        chat.send("Hello")
        await run.emit(.started, .text("Hi"))
        #expect(chat.isBusy)

        await attach([try notes()], to: chat)
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])
        #expect(!chat.canSend)

        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
        #expect(chat.canSend)
        #expect(chat.messages.first?.attachments.isEmpty == true)
    }

    @Test("Nothing is attached to a chat that is closed or has not loaded")
    func closedOrUnloaded() async throws {
        let unloaded = ChatViewModel(
            store: FakeChatStore(mode: .persisted),
            environment: harness.environment,
            picker: await harness.makePicker(),
            pasteboard: harness.pasteboard
        )
        harness.pasteboard.clearContents()
        harness.pasteboard.writeObjects([try notes() as NSURL])
        #expect(!unloaded.canAttach)
        unloaded.attach([try notes()])
        unloaded.chooseAttachments()
        unloaded.attachDropped([NSItemProvider(object: try notes() as NSURL)])
        #expect(!unloaded.pasteFiles())
        #expect(unloaded.attachments.readTask == nil)
        #expect(unloaded.dropTask == nil)
        #expect(!unloaded.isChoosingAttachments)

        let (chat, _) = await harness.makeChat()
        await attach([try notes()], to: chat)
        chat.close()
        await chat.closeTask?.value
        #expect(!chat.canAttach)
        chat.attach([try report()])
        #expect(!chat.pasteFiles())
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"], "A persisted window keeps what it had")
    }

    // MARK: Edit-and-resend and regenerate

    @Test("Edit-and-resend keeps the message's attachments")
    func editKeepsAttachments() async throws {
        let (chat, store) = try await chatWithAnExchange()
        let original = try #require(chat.messages.first?.attachments)

        let run = harness.inference.enqueueRun()
        chat.editAndResend("What should I cook?")
        await finish(chat, run, reply: "An omelette.")

        #expect(chat.messages.map(\.content) == ["What should I cook?", "An omelette."])
        #expect(chat.messages.first?.attachments == original)
        #expect(store.storedMessages.map(\.attachments) == [original, []])
        let request = try #require(harness.inference.calls.last?.request)
        #expect(
            request.messages.map(\.promptText)
                == [Self.notesBlock + "\n\n" + Self.reportBlock + "\n\nWhat should I cook?"]
        )
        // The old message, with its attachments, was removed from the store first.
        #expect(store.calls.filter { $0 == .removeMessages }.count == 1)
    }

    @Test("While a message is edited its attachments can be removed and added to")
    func editingAttachments() async throws {
        let (chat, store) = try await chatWithAnExchange()
        #expect(chat.editAttachments.isEmpty)

        chat.beginEdit()
        #expect(chat.editDraft == "What should I buy?")
        #expect(chat.editAttachments.items.map(\.fileName) == ["notes.txt", "report.pdf"])
        #expect(chat.canCommitEdit)

        // One is taken off, and a file attached now goes to the message being edited.
        chat.editAttachments.remove(chat.editAttachments.items[0].id)
        chat.attach([try files.write("recipe.md", "# Omelette\n")])
        #expect(!chat.canCommitEdit, "Not while the new file is still being read")
        chat.commitEdit()
        #expect(chat.editingMessageID != nil, "Committing waits for the file")
        await chat.editAttachments.settle()
        #expect(chat.editAttachments.items.map(\.fileName) == ["report.pdf", "recipe.md"])
        #expect(chat.attachments.isEmpty, "The composer's own attachments are untouched")
        // A refusal while editing is said in the same line above the composer.
        await attach([try files.write("photo.png", data: Data([1]))], to: chat)
        #expect(chat.composerNotice == "photo.png could not be opened as an image. It may be damaged.")
        #expect(!chat.canDismissComposerNotice, "The editor's refusal goes when the edit ends")
        #expect(chat.transcriptMessages.first?.attachments.count == 2, "Nothing changes until it is sent")

        let run = harness.inference.enqueueRun()
        chat.editDraft = "What can I make?"
        chat.commitEdit()
        #expect(chat.editingMessageID == nil)
        #expect(chat.editAttachments.isEmpty)
        #expect(chat.composerNotice == nil)
        await finish(chat, run, reply: "An omelette.")

        let question = try #require(chat.messages.first)
        #expect(question.attachments.map(\.fileName) == ["report.pdf", "recipe.md"])
        #expect(store.storedMessages.first?.attachments == question.attachments)
        #expect(
            harness.inference.calls.last?.request.messages.first?.promptText
                == Self.reportBlock
                + "\n\n<attachment name=\"recipe.md\">\n# Omelette\n</attachment>\n\nWhat can I make?"
        )
    }

    @Test("An edit can leave only attachments, or only text, but not nothing")
    func editingDownToOnePart() async throws {
        let (chat, _) = try await chatWithAnExchange()

        // Every attachment removed and the text cleared: there is nothing to send.
        chat.beginEdit()
        chat.editAttachments.remove(chat.editAttachments.items[0].id)
        chat.editAttachments.remove(chat.editAttachments.items[0].id)
        chat.editDraft = "  "
        #expect(!chat.canCommitEdit)
        chat.commitEdit()
        #expect(harness.inference.calls.count == 1)
        #expect(chat.editingMessageID != nil)

        // Cancelling leaves the message as it was and empties the editor.
        chat.cancelEdit()
        #expect(chat.editAttachments.isEmpty)
        #expect(chat.messages.first?.attachments.count == 2)

        // Only the text removed: the attachments are the message.
        chat.beginEdit()
        chat.editDraft = ""
        #expect(chat.canCommitEdit)
        let run = harness.inference.enqueueRun()
        chat.commitEdit()
        await finish(chat, run)
        #expect(chat.messages.first?.content.isEmpty == true)
        #expect(chat.messages.first?.attachments.count == 2)

        // Only the attachments removed: an ordinary message.
        chat.beginEdit()
        chat.editAttachments.replace()
        chat.editDraft = "Never mind the files."
        let second = harness.inference.enqueueRun()
        chat.commitEdit()
        await finish(chat, second)
        #expect(chat.messages.first?.attachments.isEmpty == true)
        #expect(harness.inference.calls.last?.request.messages.first?.promptText == "Never mind the files.")
        // And with neither given to it directly, nothing happens.
        chat.editAndResend("  ", attachments: [])
        #expect(harness.inference.calls.count == 3)
    }

    @Test("Regenerate keeps the message and its attachments")
    func regenerateKeepsAttachments() async throws {
        let (chat, store) = try await chatWithAnExchange()
        let first = try #require(harness.inference.calls.first?.request)

        let run = harness.inference.enqueueRun()
        chat.regenerate()
        await finish(chat, run, reply: "Eggs and milk.")

        let second = try #require(harness.inference.calls.last?.request)
        #expect(second.messages == first.messages, "The same message, attachments and all")
        #expect(chat.messages.map(\.content) == ["What should I buy?", "Eggs and milk."])
        #expect(chat.messages.first?.attachments.count == 2)
        #expect(store.storedMessages.first?.attachments.count == 2)
        #expect(store.storedMessages.count == 2)
    }

    // MARK: Memory warning

    @Test("A message held by the memory warning keeps its attachments, sent or put back")
    func heldByTheMemoryWarning() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let (chat, store) = await harness.makeChat()
        await attach([try notes()], to: chat)
        chat.draft = "What is this?"

        chat.send()
        #expect(chat.memoryPrompt != nil)
        #expect(chat.draft.isEmpty)
        #expect(chat.attachments.isEmpty)
        #expect(store.storedMessages.isEmpty)

        // Cancel: the text and the files go back to the composer.
        chat.cancelMemoryPrompt()
        #expect(chat.draft == "What is this?")
        #expect(chat.attachments.items.map(\.fileName) == ["notes.txt"])

        // Unless something new is there by then.
        chat.send()
        await attach([try report()], to: chat)
        chat.cancelMemoryPrompt()
        #expect(chat.attachments.items.map(\.fileName) == ["report.pdf"])
        #expect(chat.draft == "What is this?")

        // Load: the message is sent with its attachments.
        chat.draft = "And this?"
        chat.send()
        let run = harness.inference.enqueueRun()
        chat.confirmMemoryPrompt()
        await finish(chat, run)
        #expect(chat.messages.first?.attachments.map(\.fileName) == ["report.pdf"])
        #expect(harness.inference.calls.first?.request.messages.first?.attachments.count == 1)
    }

    // MARK: Too long for the context window

    @Test("A message too long for the context window because of its attachments says so")
    func tooLongWithAttachments() async throws {
        let (chat, _) = await harness.makeChat()
        await attach([try notes()], to: chat)
        let run = harness.inference.enqueueRun()
        chat.draft = "Summarize."
        chat.send()
        await run.end(.failed(.promptTooLong(promptTokens: 9_500, limit: 7_168), nil))
        await chat.generationTask?.value

        #expect(
            chat.generationError
                == "This message and its attachments are too long for the model's context window: together they take "
                + "9500 tokens and there is room for 7168. Edit the message to remove an attachment, or choose a model "
                + "with a larger context window."
        )
        #expect(chat.footer == .error(ChatViewModel.attachmentsTooLong(promptTokens: 9_500, limit: 7_168)))
        // The message stays, and can be edited to take the attachment off.
        #expect(chat.messages.map(\.attachments.count) == [1])
        #expect(chat.canEdit(chat.messages[0]))

        // Without attachments the wording is the plain one, and other errors are untouched.
        let plain = harness.inference.enqueueRun()
        chat.editAndResend("Summarize.", attachments: [])
        await plain.end(.failed(.promptTooLong(promptTokens: 9_500, limit: 7_168), nil))
        await chat.generationTask?.value
        #expect(chat.generationError == InferenceError.promptTooLong(promptTokens: 9_500, limit: 7_168).userMessage)

        let other = harness.inference.enqueueRun()
        chat.editAndResend(
            "Summarize.",
            attachments: [Attachment(kind: .text, fileName: "a.txt", text: "A", byteCount: 1)]
        )
        await other.end(.failed(.noChatTemplate, nil))
        await chat.generationTask?.value
        #expect(chat.generationError == InferenceError.noChatTemplate.userMessage)
    }

    // MARK: Tool sessions

    @Test("A tool session's model is shown the attachment too", arguments: [SessionType.agent, .agent])
    func toolSessions(type: SessionType) async throws {
        let session = try await ToolChat([.reply("It lists milk and eggs.")], type: type)
        await attach([try notes()], to: session.chat)
        session.chat.draft = "What does my list say?"

        session.chat.send()
        await session.chat.generationTask?.value

        #expect(session.chat.messages.map(\.content) == ["What does my list say?", "It lists milk and eggs."])
        #expect(session.chat.messages.first?.attachments.map(\.fileName) == ["notes.txt"])
        let request = try #require(await session.engine.requests.first)
        #expect(!request.tools.isEmpty)
        #expect(
            ScriptedEngine.promptText(for: request).hasSuffix("[user]\n\(Self.notesBlock)\n\nWhat does my list say?\n")
        )
        #expect(session.store.storedMessages.first?.attachments.map(\.text) == ["milk\neggs\n"])
        // The attached file is not a file of the working folder, and no tool was run for it.
        #expect(try session.folder.listing().isEmpty)
        #expect(session.rows.isEmpty)
    }

    @Test("In a tool session a message too long because of its attachments says so")
    func toolSessionTooLong() async throws {
        let session = try await ToolChat([.reply("never")])
        // The tools model's window is 8,192 tokens: 7,168 for the prompt. The scripted
        // engine counts a token a word.
        let long = try files.write("long.txt", Array(repeating: "w", count: 8_000).joined(separator: " "))
        await attach([long], to: session.chat)

        session.chat.send()
        await session.chat.generationTask?.value

        let error = try #require(session.chat.generationError)
        #expect(error.hasPrefix("This message and its attachments are too long for the model's context window"))
        #expect(error.contains("Edit the message to remove an attachment"))
        #expect(await session.engine.requests.isEmpty)
        #expect(session.chat.messages.map(\.attachments.count) == [1])
    }

    // MARK: Privacy

    @Test("An anonymous chat's attachments reach its in-memory store and nothing that persists")
    func anonymous() async throws {
        let window = harness.session.makeAnonymousWindow()
        let chat = window.chat
        await chat.load()
        chat.picker.refresh()
        await chat.picker.refreshTask?.value
        chat.selectModel(.primary)
        await chat.saveTask?.value
        let secret = try files.write("ATTACH-NAME-G4T7.txt", "ATTACH-TEXT-G4T7 my diagnosis")

        await attach([secret], to: chat)
        let run = harness.inference.enqueueRun()
        chat.draft = "What does it mean?"
        chat.send()
        await finish(chat, run)
        // A second file left pending, and one in an edit left open.
        await attach([try files.write("ATTACH-PENDING-G4T7.txt", "ATTACH-DRAFT-G4T7")], to: chat)
        chat.beginEdit()
        await attach([try files.write("ATTACH-EDITING-G4T7.txt", "ATTACH-EDITED-G4T7")], to: chat)

        // The conversation is in the one anonymous store, attachment and all.
        let store = try #require(harness.anonymousStores.all.first)
        #expect(store.privacyMode == .anonymous)
        #expect(store.storedMessages.first?.attachments.map(\.fileName) == ["ATTACH-NAME-G4T7.txt"])
        // What reached anything that persists: one metrics row, which cannot carry any of it.
        #expect(harness.library.storeRequests.isEmpty)
        let records = String(decoding: try JSONEncoder().encode(harness.recorder.records), as: UTF8.self)
        #expect(harness.recorder.records.count == 1)
        for text in [records, harness.defaultsDump] {
            #expect(!text.contains("G4T7"))
            #expect(!text.contains(files.folder.lastPathComponent))
            #expect(!text.contains("diagnosis"))
        }
        // The control: preferences do hold something, the model that was used.
        #expect(harness.defaultsDump.contains("Example-7B-8bit"))

        // Closing drops the attachments with the rest: sent, pending and in the editor.
        window.close()
        await chat.closeTask?.value
        #expect(chat.messages.isEmpty)
        #expect(chat.attachments.isEmpty)
        #expect(chat.editAttachments.isEmpty)
        #expect(store.storedMessages.isEmpty)
        #expect(!harness.defaultsDump.contains("G4T7"))
    }

    /// The system's open panel keeps the folder it last showed in the app's preferences
    /// (`NSOSPLastRootDirectory`), which is a record of where a file was. The app removes it.
    @Test("Where a chooser last was is not left in preferences")
    func openPanelFolderIsForgotten() async throws {
        let (chat, _) = await harness.makeChat()
        let defaults = harness.defaults
        func leaveAFolderBehind() {
            for key in Preferences.openPanelFolderKeys {
                defaults.set(Data("a bookmark to \(files.path)".utf8), forKey: key)
            }
            defaults.set("{800, 448}", forKey: "NSNavPanelExpandedSizeForOpenMode")
        }
        func foldersLeft() -> [String] {
            Preferences.openPanelFolderKeys.filter { defaults.object(forKey: $0) != nil }
        }
        #expect(Preferences.openPanelFolderKeys.contains("NSOSPLastRootDirectory"))

        // The attach button's chooser, with files chosen and cancelled.
        leaveAFolderBehind()
        #expect(foldersLeft().count == 3)
        chat.attachmentsChosen(.success([try notes()]))
        #expect(foldersLeft().isEmpty)
        await chat.attachments.settle()
        #expect(chat.attachments.items.count == 1)
        leaveAFolderBehind()
        chat.attachmentsChosen(.failure(CocoaError(.userCancelled)))
        #expect(foldersLeft().isEmpty)

        // The working folder's chooser, and anything an earlier run left, at launch.
        leaveAFolderBehind()
        chat.workingFolderChosen(.failure(CocoaError(.userCancelled)))
        #expect(foldersLeft().isEmpty)
        leaveAFolderBehind()
        await harness.environment.applyPreferences()
        #expect(foldersLeft().isEmpty)

        // Only the folder goes. What else the panel keeps (its size) holds no path and stays.
        #expect(defaults.string(forKey: "NSNavPanelExpandedSizeForOpenMode") == "{800, 448}")
        #expect(harness.environment.preferences.lastModel == ModelDescriptor.primary.ref)
    }

    @Test("A persisted chat keeps a file's name and text, and nothing of where it was")
    func persistedKeepsNoPath() async throws {
        let (chat, store) = await harness.makeChat()
        await attach([try files.write("ATTACH-NAME-G4T7.txt", "ATTACH-TEXT-G4T7")], to: chat)
        let run = harness.inference.enqueueRun()
        chat.send()
        await finish(chat, run)

        // Everything the store, the recorder and preferences were given.
        let saved =
            String(decoding: try JSONEncoder().encode(store.storedMessages), as: UTF8.self)
            + String(decoding: try JSONEncoder().encode(store.storedChat), as: UTF8.self)
        #expect(saved.contains("ATTACH-NAME-G4T7.txt"))
        #expect(saved.contains("ATTACH-TEXT-G4T7"))
        let everything = [
            saved, String(decoding: try JSONEncoder().encode(harness.recorder.records), as: UTF8.self),
            harness.defaultsDump,
            String(decoding: try JSONEncoder().encode(harness.inference.calls.map(\.request.messages)), as: UTF8.self),
        ]
        for text in everything {
            #expect(!text.contains("ATTACH-FOLDER-G4T7"))
            #expect(!text.contains(files.path))
        }
        #expect(!harness.defaultsDump.contains("G4T7"))
    }
}
