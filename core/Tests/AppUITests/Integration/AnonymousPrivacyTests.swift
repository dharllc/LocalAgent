import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// The privacy test docs/spec/privacy-and-storage.md requires, run through the whole app:
/// after an anonymous exchange nothing about the conversation is on disk (AGENTS.md, hard
/// rules 3 and 4).
///
/// The module-level tests make the same checks against one layer each, with fakes for the
/// others. This one uses the live wiring, so it also covers what sits between the layers:
/// which store a window is given, what the view model saves and where, what the inference
/// service is told, and what reaches preferences.
@MainActor
@Suite("Anonymous chat, end to end", .hangBackstop)
struct AnonymousPrivacyTests {
    /// In every anonymous marker and nowhere else, so one search catches a marker that was
    /// cut short (a title is the start of the first message) or split.
    static let tag = "Z8Q4"
    static let question = "Z8Q4-ANON-QUESTION what does my diagnosis mean"
    static let thinking = "Z8Q4-ANON-THINKING the user seems worried"
    static let answer = "Z8Q4-ANON-ANSWER here is what it means"
    static let edit = "Z8Q4-ANON-EDIT a reworded question"
    static let secondAnswer = "Z8Q4-ANON-SECOND a different answer"
    static let draft = "Z8Q4-ANON-DRAFT a half-typed follow-up"
    static let markers = [tag, question, thinking, answer, edit, secondAnswer, draft]

    /// The persisted chat that shares the database: the positive control.
    static let persistedQuestion = "K3W9-PERSISTED-QUESTION is this saved"
    static let persistedThinking = "K3W9-PERSISTED-THINKING it should be"
    static let persistedAnswer = "K3W9-PERSISTED-ANSWER yes it is"

    static func reply(thinking: String, answer: String) -> ScriptedEngine.Response {
        .reply("<think>", thinking, "</think>\n\n", answer, promptTokens: 9)
    }

    @Test("An anonymous exchange leaves one content-free metrics row on disk and nothing else")
    func anonymousExchange() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()

        // A persisted chat first, in the same database, so the baseline is not an empty
        // file, and so the byte search is shown to find text that really is stored.
        let persistedID = UUID()
        let persistedWindow = await harness.openWindow(chatID: persistedID)
        try await harness.selectChatModel(in: persistedWindow.chat)
        await harness.exchange(
            in: persistedWindow.chat,
            Self.persistedQuestion,
            reply: Self.reply(thinking: Self.persistedThinking, answer: Self.persistedAnswer)
        )
        for control in [Self.persistedQuestion, Self.persistedThinking, Self.persistedAnswer] {
            #expect(try sandbox.filesContaining(control) == ["Database/localagent.sqlite"], "\(control)")
        }
        #expect(try sandbox.filesContaining(anyOf: [persistedID.bytes]) == ["Database/localagent.sqlite"])
        #expect(try sandbox.count("chats") == 1)
        #expect(try sandbox.count("messages") == 2)
        #expect(try sandbox.count("generations") == 1)
        // The preferences search can find things too: the model that was used is saved.
        #expect(try sandbox.preferencesDump().contains(LiveSandbox.chatModel))

        // The anonymous exchange: a question, a reply with thinking, an edit and a second
        // reply, a copy, and then a draft and an edit left unfinished.
        let window = await harness.openAnonymousWindow()
        let chat = window.chat
        let anonymousID = chat.chat.id
        #expect(chat.isAnonymous)
        let model = try await harness.selectChatModel(in: chat)
        await harness.exchange(in: chat, Self.question, reply: Self.reply(thinking: Self.thinking, answer: Self.answer))
        #expect(chat.messages.map(\.content) == [Self.question, Self.answer])
        #expect(chat.messages.last?.thinking == Self.thinking)
        #expect(chat.messages.last?.metrics?.outputTokens == 4)
        try await assertNothingAnonymousOnDisk(sandbox, anonymousChat: anonymousID, anonymousRows: 1)

        await harness.engine.enqueue(.reply(Self.secondAnswer))
        chat.editAndResend(Self.edit)
        await chat.generationTask?.value
        #expect(chat.messages.map(\.content) == [Self.edit, Self.secondAnswer])
        chat.copy(chat.messages[1])
        chat.draft = Self.draft
        chat.beginEdit()
        #expect(chat.editDraft == Self.edit)
        #expect(chat.storageError == nil)
        #expect(chat.displayTitle == ChatViewModel.untitled, "An anonymous chat is not even titled")

        // The conversation exists, in memory: in the one store the live factory handed
        // out, which is the in-memory kind, and in what the engine was sent.
        #expect(harness.anonymousStores.all.count == 1)
        let store = try #require(harness.anonymousStores.all.first as? InMemoryChatStore)
        #expect(store.privacyMode == .anonymous)
        #expect(await store.messages().map(\.content) == [Self.edit, Self.secondAnswer])
        #expect(await store.chat().title.isEmpty)
        let anonymousRequests = await harness.engine.requests.filter { $0.conversationID == anonymousID }
        #expect(anonymousRequests.map { $0.messages.map(\.content) } == [[Self.question], [Self.edit]])

        // On disk: the persisted chat as it was, and one metrics row per anonymous response.
        try await assertNothingAnonymousOnDisk(sandbox, anonymousChat: anonymousID, anonymousRows: 2)
        #expect(
            try sandbox.rows(
                "SELECT model_ref, engine_version, quantization, app_version, stop_reason FROM generations "
                    + "WHERE anonymous = 1 ORDER BY created_at"
            )
                == Array(
                    repeating: [model.ref.analyticsKey, "scripted-engine", "4bit", LiveHarness.appVersion, "end"],
                    count: 2
                )
        )
        // A plain chat in a window: no tools, no calls, no images, in every row.
        #expect(
            try sandbox.metricsCounts() == [
                ["0", "0", "0", "0", "0", "window"],
                ["1", "0", "0", "0", "0", "window"],
                ["1", "0", "0", "0", "0", "window"],
            ]
        )
        // The library, and so the sidebar, knows only the persisted chat.
        #expect(try await harness.environment.library.summaries(matching: "").map(\.id) == [persistedID])
        #expect(try await harness.environment.library.summaries(matching: Self.tag).isEmpty)
        #expect(persistedWindow.sidebar.groups.flatMap(\.chats).map(\.id) == [persistedID])
        // Through the app's own reader, the anonymous rows say nothing but numbers.
        let records = try await harness.environment.metricsReader.allRecords()
        #expect(records.map(\.anonymous).sorted { !$0 && $1 } == [false, true, true])
        let encoded = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        #expect(!encoded.contains(Self.tag))

        // Closing the window drops the conversation from memory and has the engine drop
        // its prompt cache for it. There is no confirmation and nothing to restore.
        window.close()
        await chat.closeTask?.value
        #expect(chat.isClosed)
        #expect(chat.messages.isEmpty)
        #expect(chat.draft.isEmpty)
        #expect(chat.editDraft.isEmpty)
        #expect(await store.messages().isEmpty)
        let forgotten = await store.chat()
        #expect(forgotten.id == anonymousID)
        #expect(forgotten.title.isEmpty)
        #expect(forgotten.modelRef == nil)
        #expect(forgotten.systemPrompt.isEmpty)
        #expect(await harness.engine.discardedConversations == [anonymousID])
        try await assertNothingAnonymousOnDisk(sandbox, anonymousChat: anonymousID, anonymousRows: 2)

        // The persisted chat is untouched, and its text is still where the search finds it.
        #expect(persistedWindow.chat.messages.map(\.content) == [Self.persistedQuestion, Self.persistedAnswer])
        #expect(try sandbox.filesContaining(Self.persistedAnswer) == ["Database/localagent.sqlite"])
        await harness.endWindowTasks()
    }

    /// The disk half of the guarantee, checked without going through the app: the rows in
    /// the database file, the raw bytes of every file in the sandbox (the database's
    /// directory and the model folder), and the preferences suite.
    private func assertNothingAnonymousOnDisk(
        _ sandbox: LiveSandbox,
        anonymousChat: UUID,
        anonymousRows: Int,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        // No new rows in `chats` or `messages`: only the persisted chat's.
        #expect(try sandbox.count("chats") == 1, sourceLocation: sourceLocation)
        #expect(try sandbox.count("messages") == 2, sourceLocation: sourceLocation)
        #expect(
            try sandbox.rows("SELECT COUNT(*) FROM chats WHERE hex(id) = '\(anonymousChat.databaseHex)'") == [["0"]],
            sourceLocation: sourceLocation
        )
        #expect(
            try sandbox.rows("SELECT COUNT(*) FROM messages WHERE hex(chat_id) = '\(anonymousChat.databaseHex)'")
                == [["0"]],
            sourceLocation: sourceLocation
        )
        // One metrics row per anonymous response, and no message points at any of them.
        #expect(
            try sandbox.rows("SELECT anonymous, COUNT(*) FROM generations GROUP BY anonymous ORDER BY anonymous")
                == [["0", "1"], ["1", "\(anonymousRows)"]],
            sourceLocation: sourceLocation
        )
        #expect(
            try sandbox.rows(
                "SELECT COUNT(*) FROM generations WHERE anonymous = 1 "
                    + "AND id IN (SELECT generation_id FROM messages WHERE generation_id IS NOT NULL)"
            ) == [["0"]],
            sourceLocation: sourceLocation
        )

        // Every metrics row is the documented columns' values and nothing else.
        #expect(try sandbox.metricsProblems() == [], sourceLocation: sourceLocation)

        // None of the text, and not the chat's id either, is in the bytes of any file.
        for marker in Self.markers {
            #expect(try sandbox.filesContaining(marker).isEmpty, "\(marker)", sourceLocation: sourceLocation)
        }
        let id = anonymousChat
        let idForms = [
            id.bytes, Data(id.uuidString.utf8), Data(id.uuidString.lowercased().utf8), Data(id.databaseHex.utf8),
        ]
        #expect(try sandbox.filesContaining(anyOf: idForms).isEmpty, sourceLocation: sourceLocation)
        // The database is a single file at rest: no journal, write-ahead log or scratch file.
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"], sourceLocation: sourceLocation)

        // Preferences hold a model identifier and nothing from the conversation.
        let preferences = try sandbox.preferencesDump()
        #expect(!preferences.contains(Self.tag), sourceLocation: sourceLocation)
        #expect(!preferences.localizedCaseInsensitiveContains(id.uuidString), sourceLocation: sourceLocation)
    }
}
