import AppCore
import Foundation
import Testing

@testable import AppUI

/// The UI layer's half of the anonymous guarantee (docs/spec/privacy-and-storage.md): an
/// anonymous chat hands exactly one kind of thing to anything that can reach disk, a
/// content-free `GenerationRecord`.
@MainActor
@Suite("Privacy", .hangBackstop)
struct PrivacyTests {
    let harness = Harness()

    static let prompt = "PRIVATE-PROMPT what is my diagnosis"
    static let thinking = "PRIVATE-THINKING the user seems worried"
    static let answer = "PRIVATE-ANSWER here is what it means"
    static let draft = "PRIVATE-DRAFT half-typed follow-up"
    static let edit = "PRIVATE-EDIT a reworded question"
    static let secrets = [prompt, thinking, answer, draft, edit]

    private func runExchange(in chat: ChatViewModel) async {
        chat.picker.refresh()
        await chat.picker.refreshTask?.value
        chat.selectModel(.primary)
        await chat.saveTask?.value

        let first = harness.inference.enqueueRun()
        chat.draft = Self.prompt
        chat.send()
        await first.emit(.started, .thinking(Self.thinking), .text(Self.answer))
        harness.ticker.tick()
        await first.end(.finished(.fixture()))
        await chat.generationTask?.value

        // Edit and resend, then leave a draft and an edit in progress.
        let second = harness.inference.enqueueRun()
        chat.editAndResend(Self.edit)
        await second.emit(.started, .text(Self.answer))
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        chat.copy(chat.messages[1])
        chat.draft = Self.draft
        chat.beginEdit()
    }

    @Test("An anonymous exchange hands nothing but content-free metrics to anything persistent")
    func anonymousExchange() async throws {
        let window = harness.session.makeAnonymousWindow()
        await window.chat.load()
        await runExchange(in: window.chat)

        // The only thing a persistence dependency received: two metrics rows.
        let records = harness.recorder.records
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.anonymous })
        let encoded = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        for secret in Self.secrets {
            #expect(!encoded.contains(secret))
            #expect(!encoded.contains("PRIVATE"))
        }

        // The chat library, and so every database-backed store, saw nothing at all.
        #expect(harness.library.storeRequests.isEmpty)
        #expect(harness.library.queries.isEmpty)
        #expect(harness.library.deleted.isEmpty)
        #expect(harness.eraser.calls.isEmpty)
        #expect(!harness.log.all.contains { $0.hasPrefix("library.") || $0.hasPrefix("eraser.") })

        // The conversation lives only in the window's own in-memory store.
        #expect(harness.anonymousStores.all.count == 1)
        let store = try #require(harness.anonymousStores.all.first)
        #expect(store.privacyMode == .anonymous)
        #expect(store.storedMessages.count == 2)
        #expect(store.storedChat.title.isEmpty, "An anonymous chat is not even titled")

        // Preferences hold a model identifier and nothing from the conversation.
        let dump = harness.defaultsDump
        #expect(dump.contains("Example-7B-8bit"))
        for secret in Self.secrets {
            #expect(!dump.contains(secret))
        }
        #expect(!dump.contains("PRIVATE"))

        // Closing drops the conversation from memory and clears the engine's cache for it.
        let id = window.chat.chat.id
        window.close()
        await window.chat.closeTask?.value
        #expect(store.storedMessages.isEmpty)
        #expect(window.chat.messages.isEmpty)
        #expect(window.chat.draft.isEmpty)
        #expect(window.chat.editDraft.isEmpty)
        #expect(harness.inference.discarded == [id])
        #expect(harness.recorder.records.count == 2)
        #expect(!harness.defaultsDump.contains("PRIVATE"))
    }

    @Test("A persisted exchange is saved through the library's store, and still keeps content out of preferences")
    func persistedExchange() async throws {
        let id = UUID()
        let window = harness.session.makeWindow(chatID: id)
        await window.chat.load()
        await runExchange(in: window.chat)

        #expect(harness.library.storeRequests == [id])
        let store = try #require(harness.library.existingStore(for: id))
        #expect(store.storedMessages.map(\.content) == [Self.edit, Self.answer])
        #expect(harness.recorder.records.allSatisfy { !$0.anonymous })
        #expect(harness.anonymousStores.all.isEmpty)

        // Drafts are never saved, in either mode.
        #expect(!harness.defaultsDump.contains("PRIVATE"))
        #expect(!String(describing: store.storedChat).contains(Self.draft))
    }
}
