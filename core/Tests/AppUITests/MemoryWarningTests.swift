import AppCore
import AppKit
import Foundation
import Inference
import Testing

@testable import AppUI

/// The memory check before loading, as the user meets it: a flag in the picker, and a
/// question before a model that strains this Mac is first loaded.
/// See docs/spec/inference.md, "Memory check before loading".
///
/// The primary fixture model is 7.1 GB on disk, which is 6.61 GB in the binary units used
/// for memory. On a pretend 9 GB Mac that is a tight fit; on an 8 GB one it is too large.
@MainActor
@Suite("Memory warning", .hangBackstop)
struct MemoryWarningTests {
    let harness = Harness()
    let formatter = StatsFormatter(locale: Locale(identifier: "en_US"))

    static let tightSummary = "Tight fit: needs about 6.61 GB of memory and this Mac has 9 GB."
    static let tooLargeSummary = "Too large: needs about 6.61 GB of memory and this Mac has 8 GB."

    private func warning(memoryGibibytes: Int64, model: ModelDescriptor = .primary) -> MemoryWarning? {
        MemoryWarning(
            MemoryAssessment(model: model, physicalMemoryBytes: memoryGibibytes << 30),
            model: model,
            formatter: formatter
        )
    }

    /// One complete, successful turn.
    private func finishTurn(_ chat: ChatViewModel, _ run: StreamScript<GenerationEvent>, reply: String = "Hi") async {
        await run.emit(.started, .text(reply))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value
    }

    // MARK: Wording

    @Test("A model that fits has no warning")
    func fits() {
        #expect(warning(memoryGibibytes: 128) == nil)
        #expect(warning(memoryGibibytes: 16) == nil)
    }

    @Test("A tight fit is a plain warning with both numbers, and offers Load")
    func tight() throws {
        let warning = try #require(warning(memoryGibibytes: 9))

        #expect(warning.fit == .tight)
        #expect(warning.model == ModelDescriptor.primary.ref)
        #expect(warning.summary == Self.tightSummary)
        #expect(warning.title == "This model is a tight fit for this Mac")
        #expect(
            warning.message
                == "mlx-community/Example-7B-8bit needs about 6.61 GB of memory and this Mac has 9 GB. "
                + "It should load, but the Mac may slow down while it is in use."
        )
        #expect(warning.confirmTitle == "Load")
        #expect(warning.symbolName == "exclamationmark.triangle.fill")
        #expect(MemoryWarning.cancelTitle == "Cancel")
    }

    @Test("A model that is too large is refused in plain words, and offers Load Anyway")
    func tooLarge() throws {
        let warning = try #require(warning(memoryGibibytes: 8))

        #expect(warning.fit == .tooLarge)
        #expect(warning.summary == Self.tooLargeSummary)
        #expect(warning.title == "This model is too large for this Mac")
        #expect(
            warning.message
                == "mlx-community/Example-7B-8bit needs about 6.61 GB of memory and this Mac has 8 GB. "
                + "Loading it is likely to fail, or to leave the Mac unresponsive."
        )
        #expect(warning.confirmTitle == "Load Anyway")
        #expect(warning.symbolName == "exclamationmark.octagon.fill")
    }

    // MARK: The picker

    @Test("The picker flags tight and too-large models, and only those")
    func pickerFlags() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let picker = await harness.makePicker()

        let entries = picker.availableEntries
        #expect(entries.map(\.memoryWarning?.fit) == [.tight, nil])
        #expect(entries.first?.memoryWarning?.summary == Self.tightSummary)
        // A model that cannot be chosen at all is not also flagged for memory.
        #expect(picker.unavailableEntries.allSatisfy { $0.memoryWarning == nil })

        harness.inference.setPhysicalMemory(gibibytes: 8)
        #expect(picker.availableEntries.map(\.memoryWarning?.fit) == [.tooLarge, nil])
        #expect(picker.availableEntries.first?.memoryWarning?.summary == Self.tooLargeSummary)
        #expect(picker.memoryWarning(for: .secondary) == nil)

        harness.inference.setPhysicalMemory(gibibytes: 128)
        #expect(picker.availableEntries.allSatisfy { $0.memoryWarning == nil })
    }

    // MARK: Before loading

    @Test("A model that fits is loaded without a question")
    func noQuestionWhenItFits() async throws {
        let (chat, _) = await harness.makeChat()
        let run = harness.inference.enqueueRun()

        chat.send("Hello")

        #expect(chat.memoryPrompt == nil)
        #expect(chat.composerNotice == nil)
        await finishTurn(chat, run)
        #expect(harness.inference.calls.first?.request.allowsOversizedModel == false)
    }

    @Test("Sending with a tight model asks first, and Load sends the message")
    func tightAsksThenLoads() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let (chat, store) = await harness.makeChat()
        // Choosing the model already says so, above the composer.
        #expect(chat.composerNotice == Self.tightSummary)

        chat.draft = "Hello"
        chat.send()

        let prompt = try #require(chat.memoryPrompt)
        #expect(prompt.fit == .tight)
        #expect(prompt.confirmTitle == "Load")
        #expect(chat.composerNotice == nil, "The question says it; the line above the composer need not")
        // The message is held, not sent and not saved, and the composer is cleared.
        #expect(chat.draft.isEmpty)
        #expect(chat.messages.isEmpty)
        #expect(store.storedMessages.isEmpty)
        #expect(harness.inference.calls.isEmpty)
        #expect(chat.phase == .idle)
        // Nothing else can be sent until the question is answered.
        chat.draft = "Another"
        #expect(!chat.canSend)
        #expect(!chat.send("Another"))
        chat.draft = ""

        let run = harness.inference.enqueueRun()
        chat.confirmMemoryPrompt()
        #expect(chat.memoryPrompt == nil)
        await finishTurn(chat, run)

        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
        #expect(store.storedMessages.map(\.content) == ["Hello", "Hi"])
        #expect(harness.inference.calls.count == 1)
        // Once agreed to, the warning is not repeated, in the composer or on the next send.
        #expect(chat.composerNotice == nil)
        let second = harness.inference.enqueueRun()
        chat.send("Again")
        #expect(chat.memoryPrompt == nil)
        await finishTurn(chat, second)
        #expect(harness.inference.calls.count == 2)
    }

    @Test("Disabling the model while a load is awaiting consent returns the held draft")
    func disabledWhileAwaitingConsent() async {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let (chat, _) = await harness.makeChat()
        chat.draft = "Hello"
        chat.send()
        #expect(chat.memoryPrompt != nil)
        harness.preferences.setModel(ModelDescriptor.primary.ref, enabled: false)
        chat.confirmMemoryPrompt()
        #expect(chat.memoryPrompt == nil)
        #expect(chat.draft == "Hello")
        #expect(harness.inference.calls.isEmpty)
    }

    @Test("Cancel sends nothing and puts the message back in the composer")
    func cancelRestoresTheDraft() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let (chat, store) = await harness.makeChat()
        chat.draft = "  Hello there  "
        chat.send()
        #expect(chat.memoryPrompt != nil)

        chat.cancelMemoryPrompt()

        #expect(chat.memoryPrompt == nil)
        #expect(chat.draft == "Hello there")
        #expect(chat.canSend)
        #expect(chat.messages.isEmpty)
        #expect(store.storedMessages.isEmpty)
        #expect(harness.inference.calls.isEmpty)
        // Declining is not remembered: the question comes back with the next attempt.
        #expect(chat.composerNotice == Self.tightSummary)
        chat.send()
        #expect(chat.memoryPrompt != nil)
    }

    @Test("A model that is too large is only loaded after Load Anyway, which the request carries")
    func tooLargeNeedsLoadAnyway() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 8)
        let (chat, _) = await harness.makeChat()
        #expect(chat.composerNotice == Self.tooLargeSummary)

        chat.send("Hello")

        let prompt = try #require(chat.memoryPrompt)
        #expect(prompt.fit == .tooLarge)
        #expect(prompt.confirmTitle == "Load Anyway")
        #expect(prompt.summary == Self.tooLargeSummary)
        #expect(harness.inference.calls.isEmpty)

        let run = harness.inference.enqueueRun()
        chat.confirmMemoryPrompt()
        await finishTurn(chat, run)

        // The service refuses a too-large model unless the request says to load it anyway.
        let call = try #require(harness.inference.calls.first)
        #expect(call.request.allowsOversizedModel)
        #expect(call.model == .primary)
        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
    }

    @Test("The answer holds for that model in every window, for this run of the app only")
    func consentIsPerModelPerProcess() async throws {
        // Small enough that both fixture models are too large.
        harness.inference.setPhysicalMemory(gibibytes: 2)
        let (first, _) = await harness.makeChat()
        first.send("Hello")
        let run = harness.inference.enqueueRun()
        first.confirmMemoryPrompt()
        await finishTurn(first, run)

        // Another window, same model: no question, and the override still travels.
        let (second, _) = await harness.makeChat()
        let secondRun = harness.inference.enqueueRun()
        second.send("Hello again")
        #expect(second.memoryPrompt == nil)
        await finishTurn(second, secondRun)
        #expect(harness.inference.calls.last?.request.allowsOversizedModel == true)

        // Another model that is also too large has not been agreed to.
        let (third, _) = await harness.makeChat(selecting: .secondary)
        third.send("Hello")
        #expect(third.memoryPrompt?.model == ModelDescriptor.secondary.ref)
        #expect(harness.inference.calls.count == 2)

        // Nothing about the answer is saved, so a relaunch asks again.
        #expect(!harness.defaultsDump.contains("Example-7B-8bit"))
        let relaunched = Harness()
        relaunched.inference.setPhysicalMemory(gibibytes: 2)
        let (fresh, _) = await relaunched.makeChat()
        fresh.send("Hello")
        #expect(fresh.memoryPrompt != nil)
    }

    @Test("Regenerate and edit-and-resend ask too")
    func regenerateAndEditAsk() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let stored = FakeChatStore(mode: .persisted, messages: [ChatMessage(role: .user, content: "Helo")])
        let (chat, store) = await harness.makeChat(store: stored)

        // Regenerate: declined, then agreed to.
        chat.regenerate()
        #expect(chat.memoryPrompt != nil)
        #expect(chat.generationTask == nil)
        chat.cancelMemoryPrompt()
        #expect(chat.memoryPrompt == nil)
        #expect(chat.draft.isEmpty)
        #expect(harness.inference.calls.isEmpty)

        // Edit and resend: the edit stays open while the question is asked.
        chat.beginEdit()
        chat.editDraft = "Hello"
        chat.commitEdit()
        #expect(chat.memoryPrompt != nil)
        #expect(chat.editingMessageID != nil)
        #expect(store.storedMessages.map(\.content) == ["Helo"])

        let run = harness.inference.enqueueRun()
        chat.confirmMemoryPrompt()
        #expect(chat.editingMessageID == nil)
        await finishTurn(chat, run)
        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
        #expect(store.storedMessages.map(\.content) == ["Hello", "Hi"])
    }

    @Test("Regenerate goes ahead once the user agrees")
    func regenerateAfterAgreeing() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let stored = FakeChatStore(mode: .persisted, messages: [ChatMessage(role: .user, content: "Hello")])
        let (chat, _) = await harness.makeChat(store: stored)

        chat.retry()
        #expect(chat.memoryPrompt != nil)
        let run = harness.inference.enqueueRun()
        chat.confirmMemoryPrompt()
        await finishTurn(chat, run)

        #expect(chat.messages.map(\.content) == ["Hello", "Hi"])
        #expect(harness.inference.calls.count == 1)
    }

    @Test("Choosing another model withdraws the question and returns the message")
    func choosingAnotherModelCancels() async throws {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let (chat, _) = await harness.makeChat()
        chat.draft = "Hello"
        chat.send()
        #expect(chat.memoryPrompt != nil)

        chat.selectModel(.secondary)
        await chat.saveTask?.value

        #expect(chat.memoryPrompt == nil)
        #expect(chat.draft == "Hello")
        #expect(chat.composerNotice == nil)
        // The smaller model fits, so the message now goes straight out.
        let run = harness.inference.enqueueRun()
        chat.send()
        #expect(chat.memoryPrompt == nil)
        await finishTurn(chat, run)
        #expect(harness.inference.calls.first?.model == .secondary)
        #expect(harness.inference.calls.first?.request.allowsOversizedModel == false)
    }

    @Test("A message typed while the question is open is not overwritten by Cancel")
    func cancelKeepsNewerDraft() async {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let (chat, _) = await harness.makeChat()
        chat.draft = "First thought"
        chat.send()
        chat.draft = "Second thought"

        chat.cancelMemoryPrompt()

        #expect(chat.draft == "Second thought")
    }

    @Test("Closing the window drops a held message without sending it")
    func closingDropsTheHeldMessage() async {
        harness.inference.setPhysicalMemory(gibibytes: 9)
        let (chat, store) = await harness.makeChat(mode: .anonymous)
        chat.draft = "A private question"
        chat.send()
        #expect(chat.memoryPrompt != nil)

        await chat.shutdown()

        #expect(chat.memoryPrompt == nil)
        #expect(chat.draft.isEmpty)
        #expect(store.storedMessages.isEmpty)
        #expect(harness.inference.calls.isEmpty)
        // Answering a question that is no longer open does nothing.
        chat.confirmMemoryPrompt()
        chat.cancelMemoryPrompt()
        #expect(harness.inference.calls.isEmpty)
        #expect(chat.draft.isEmpty)
    }

    @Test("A model with no chat template keeps that notice, which matters more")
    func completionOnlyNoticeWins() async {
        harness.inference.setPhysicalMemory(gibibytes: 4)
        let base = ModelDescriptor.fixture("org/Base", hasChatTemplate: false)
        harness.catalog.setModels([base])
        let (chat, _) = await harness.makeChat(selecting: nil)
        chat.selectModel(base)
        await chat.saveTask?.value

        #expect(chat.composerNotice == ChatViewModel.completionOnlyNotice)
    }

    @Test("The override is granted and checked per model")
    func consent() {
        let consent = MemoryConsent()
        #expect(!consent.contains(ModelDescriptor.primary.ref))

        consent.grant(ModelDescriptor.primary.ref)
        consent.grant(ModelDescriptor.primary.ref)

        #expect(consent.contains(ModelDescriptor.primary.ref))
        #expect(!consent.contains(ModelDescriptor.secondary.ref))
    }
}
