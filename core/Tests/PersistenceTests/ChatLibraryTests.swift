import AppCore
import Foundation
import Testing

@testable import Persistence

@Suite(.timeLimit(.minutes(1))) struct ChatLibraryTests {
    /// Saves a chat with the given title and one message per `(content, thinking)` pair.
    @discardableResult
    private func saveChat(
        in library: DatabaseChatLibrary,
        title: String,
        updatedAt offset: Double,
        messages: [(content: String, thinking: String)] = [("Hello", "")]
    ) async throws -> UUID {
        let id = UUID()
        let store = library.store(forChatID: id)
        try await store.updateChat(Chat(id: id, title: title, createdAt: preciseDate(), updatedAt: preciseDate()))
        for message in messages {
            try await store.append(
                ChatMessage(
                    role: .assistant,
                    content: message.content,
                    thinking: message.thinking,
                    createdAt: preciseDate(offset)
                )
            )
        }
        return id
    }

    // MARK: Listing

    @Test func summariesListSavedChatsMostRecentlyUpdatedFirst() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        let oldest = try await saveChat(in: library, title: "Oldest", updatedAt: 1)
        let newest = try await saveChat(in: library, title: "Newest", updatedAt: 3)
        let middle = try await saveChat(in: library, title: "Middle", updatedAt: 2)

        #expect(
            try await library.summaries(matching: "") == [
                ChatSummary(id: newest, title: "Newest", updatedAt: preciseDate(3)),
                ChatSummary(id: middle, title: "Middle", updatedAt: preciseDate(2)),
                ChatSummary(id: oldest, title: "Oldest", updatedAt: preciseDate(1)),
            ]
        )

        // New activity in the oldest chat moves it to the top.
        try await library.store(forChatID: oldest).append(
            ChatMessage(role: .user, content: "More", createdAt: preciseDate(4))
        )
        #expect(try await library.summaries(matching: "").map(\.id) == [oldest, newest, middle])
    }

    @Test("A summary says what kind of chat it is, so the sidebar can mark tool chats")
    func summariesCarryTheSessionType() async throws {
        let database = try AppDatabase.inMemory()
        let library = database.chatLibrary
        var ids: [SessionType: UUID] = [:]
        for (offset, type) in SessionType.allCases.enumerated() {
            let id = UUID()
            let store = library.store(forChatID: id)
            try await store.updateChat(
                Chat(id: id, title: type.rawValue, sessionType: type, workingDirectory: type == .chat ? nil : "/work")
            )
            try await store.append(ChatMessage(role: .user, content: "Hello", createdAt: preciseDate(Double(offset))))
            ids[type] = id
        }

        let summaries = try await library.summaries(matching: "")
        #expect(summaries.count == SessionType.allCases.count)
        for summary in summaries {
            #expect(ids[summary.sessionType] == summary.id)
            #expect(summary.title == summary.sessionType.rawValue)
        }

        // A type written by a later version this one does not know is listed as a plain chat.
        try await database.write { db in
            try db.execute(sql: "UPDATE chats SET session_type = 'something_new'")
        }
        #expect(try await library.summaries(matching: "").map(\.sessionType) == [.chat, .chat])
    }

    @Test func chatsUpdatedAtTheSameInstantKeepAStableOrder() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        for index in 0..<4 {
            try await saveChat(in: library, title: "Chat \(index)", updatedAt: 1)
        }

        let first = try await library.summaries(matching: "")
        let second = try await library.summaries(matching: "")

        #expect(first.count == 4)
        #expect(first == second)
    }

    @Test func chatsWithoutMessagesNeverAppear() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        #expect(try await library.summaries(matching: "").isEmpty)

        // Opened and configured, never used.
        let unusedID = UUID()
        let unused = library.store(forChatID: unusedID)
        try await unused.updateChat(Chat(id: unusedID, title: "Findable title"))
        #expect(try await library.summaries(matching: "").isEmpty)
        #expect(try await library.summaries(matching: "Findable").isEmpty)

        // Used, then emptied.
        let message = ChatMessage(role: .user, content: "Hello", createdAt: preciseDate())
        try await unused.append(message)
        #expect(try await library.summaries(matching: "").map(\.id) == [unusedID])
        try await unused.removeMessages(startingAt: message.id)
        #expect(try await library.summaries(matching: "").isEmpty)
        #expect(try await library.summaries(matching: "Findable").isEmpty)
    }

    // MARK: Search

    @Test func searchMatchesTitlesMessageTextAndThinking() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        let byTitle = try await saveChat(in: library, title: "Sourdough starter", updatedAt: 1)
        let byContent = try await saveChat(
            in: library,
            title: "Untitled",
            updatedAt: 2,
            messages: [("Hello", ""), ("Feed the sourdough twice a day", "")]
        )
        let byThinking = try await saveChat(
            in: library,
            title: "Baking",
            updatedAt: 3,
            messages: [("Use rye flour.", "The user means sourdough.")]
        )
        try await saveChat(in: library, title: "Tax return", updatedAt: 4)

        #expect(try await library.summaries(matching: "sourdough").map(\.id) == [byThinking, byContent, byTitle])
        #expect(try await library.summaries(matching: "rye").map(\.id) == [byThinking])
        #expect(try await library.summaries(matching: "no such text").isEmpty)
    }

    @Test func searchIgnoresCase() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        let chat = try await saveChat(
            in: library,
            title: "Trip to Lisbon",
            updatedAt: 1,
            messages: [("Book the TRAIN tickets", "Check Timetables")]
        )

        for query in ["LISBON", "lisbon", "train", "TIMETABLES", "p to l"] {
            #expect(try await library.summaries(matching: query).map(\.id) == [chat], "query: \(query)")
        }
    }

    /// The limit stated in docs/spec/privacy-and-storage.md, "Search". If search becomes
    /// Unicode-aware, change the spec and this test together.
    @Test func searchFindsNonASCIITextButIgnoresCaseForASCIIOnly() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        let chat = try await saveChat(
            in: library,
            title: "École de musique",
            updatedAt: 1,
            messages: [("日本語のメッセージ 🎻", "")]
        )

        #expect(try await library.summaries(matching: "École").map(\.id) == [chat])
        #expect(try await library.summaries(matching: "cole DE mus").map(\.id) == [chat])
        #expect(try await library.summaries(matching: "のメッセ").map(\.id) == [chat])
        #expect(try await library.summaries(matching: "🎻").map(\.id) == [chat])
        #expect(try await library.summaries(matching: "école").isEmpty)
    }

    @Test func aChatMatchingInSeveralPlacesAppearsOnce() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        let chat = try await saveChat(
            in: library,
            title: "Kyoto plans",
            updatedAt: 1,
            messages: [("Kyoto in spring", "kyoto"), ("More about Kyoto", "Kyoto again"), ("Kyoto", "")]
        )

        #expect(try await library.summaries(matching: "kyoto").map(\.id) == [chat])
    }

    @Test func searchTreatsLikeWildcardsAsOrdinaryCharacters() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        let percent = try await saveChat(in: library, title: "Raise by 50% next year", updatedAt: 1)
        let underscore = try await saveChat(
            in: library,
            title: "Naming",
            updatedAt: 2,
            messages: [("Call it snake_case", "")]
        )
        let backslash = try await saveChat(
            in: library,
            title: "Paths",
            updatedAt: 3,
            messages: [("", #"Look in C:\temp for it"#)]
        )
        try await saveChat(in: library, title: "Raise by 500 next year", updatedAt: 4, messages: [("snakeXcase", "")])

        #expect(try await library.summaries(matching: "50%").map(\.id) == [percent])
        #expect(try await library.summaries(matching: "%").map(\.id) == [percent])
        #expect(try await library.summaries(matching: "snake_case").map(\.id) == [underscore])
        #expect(try await library.summaries(matching: "_").map(\.id) == [underscore])
        #expect(try await library.summaries(matching: #"C:\temp"#).map(\.id) == [backslash])
        #expect(try await library.summaries(matching: #"\"#).map(\.id) == [backslash])
    }

    @Test func likePatternsEscapeWildcardsAndTheEscapeCharacter() {
        #expect(DatabaseChatLibrary.likePattern(containing: "") == "%%")
        #expect(DatabaseChatLibrary.likePattern(containing: "plain text") == "%plain text%")
        #expect(DatabaseChatLibrary.likePattern(containing: #"50%_\"#) == #"%50\%\_\\%"#)
    }

    // MARK: Deleting one chat

    @Test func deleteChatRemovesThatChatAndItsMessagesOnly() async throws {
        let disk = try await DiskDatabase()
        let library = disk.database.chatLibrary
        let doomed = try await saveChat(in: library, title: "Doomed", updatedAt: 1, messages: [("a", ""), ("b", "")])
        let kept = try await saveChat(in: library, title: "Kept", updatedAt: 2, messages: [("c", "")])
        try await disk.database.metrics.record(sampleRecord())

        try await library.deleteChat(doomed)

        #expect(try await library.summaries(matching: "").map(\.id) == [kept])
        #expect(try disk.count("chats") == 1)
        #expect(try RawDatabase.rows(disk.url, "SELECT content FROM messages") == [["c"]])
        // Analytics are not part of a chat.
        #expect(try disk.count("generations") == 1)

        // Deleting it again, or deleting a chat that never existed, changes nothing.
        try await library.deleteChat(doomed)
        try await library.deleteChat(UUID())
        #expect(try await library.summaries(matching: "").map(\.id) == [kept])
    }

    // MARK: Change notifications

    @Test func everyWriteThatCanChangeTheSidebarSignalsChanges() async throws {
        let database = try AppDatabase.inMemory()
        let library = database.chatLibrary
        var changes = library.changes().makeAsyncIterator()
        let chatID = UUID()
        let store = library.store(forChatID: chatID)
        let message = ChatMessage(role: .user, content: "Hello")

        // Each step would wait forever (until the time limit) if the write did not signal.
        try await store.append(message)
        await expectSignal(&changes)

        try await store.updateChat(Chat(id: chatID, title: "Renamed"))
        await expectSignal(&changes)

        try await store.removeMessages(startingAt: message.id)
        await expectSignal(&changes)

        try await library.deleteChat(chatID)
        await expectSignal(&changes)

        try await database.eraser.deleteAllChats()
        await expectSignal(&changes)

        try await database.eraser.deleteAllAnalytics()
        await expectSignal(&changes)

        try await database.eraser.deleteEverything()
        await expectSignal(&changes)
    }

    @Test func everySubscriberIsSignalled() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        var first = library.changes().makeAsyncIterator()
        var second = library.changes().makeAsyncIterator()
        var viaAnotherLibraryValue = library.changes().makeAsyncIterator()

        try await library.store(forChatID: UUID()).append(ChatMessage(role: .user, content: "Hello"))

        await expectSignal(&first)
        await expectSignal(&second)
        await expectSignal(&viaAnotherLibraryValue)
    }

    /// Runs writes that must not signal, and returns a subscription made before them.
    /// When this returns, the database and its stores are released, which ends the stream.
    private func subscriptionAcrossQuietWrites() async throws -> AsyncStream<Void> {
        let database = try AppDatabase.inMemory()
        let chatID = UUID()
        let store = database.chatLibrary.store(forChatID: chatID)
        var message = ChatMessage(role: .assistant, content: "")
        try await store.append(message)

        let stream = database.chatLibrary.changes()
        // A streaming response being saved as it grows.
        message.content = "Partial answer"
        try await store.update(message)
        // An anonymous chat's metrics.
        try await database.metrics.record(sampleRecord(anonymous: true))
        // A chat that has no row yet being configured.
        let unusedID = UUID()
        try await database.chatLibrary.store(forChatID: unusedID).updateChat(Chat(id: unusedID, title: "Unused"))
        // Reads.
        _ = try await store.chat()
        _ = try await store.messages()
        _ = try await database.chatLibrary.summaries(matching: "")
        return stream
    }

    @Test func writesThatCannotChangeTheSidebarDoNotSignal() async throws {
        let stream = try await subscriptionAcrossQuietWrites()

        #expect(await drain(stream) == 0)
    }

    @Test func aBurstOfWritesIsCoalescedForASlowSubscriber() async throws {
        func burst() async throws -> AsyncStream<Void> {
            let library = try AppDatabase.inMemory().chatLibrary
            let stream = library.changes()
            let store = library.store(forChatID: UUID())
            for index in 0..<5 {
                try await store.append(ChatMessage(role: .user, content: "m\(index)"))
            }
            return stream
        }

        #expect(await drain(try await burst()) == 1)
    }
}
