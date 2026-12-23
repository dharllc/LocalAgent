import AppCore
import Foundation
import Persistence
import Testing

/// The implementations of `ChatStore`, which must behave the same to their callers.
enum StoreKind: String, CaseIterable, Sendable {
    case databaseOnDisk
    case databaseInMemory
    case inMemory
}

/// One store of the given kind, with whatever it needs kept alive.
struct StoreHarness {
    let chatID = UUID()
    let store: any ChatStore
    private let directory: TemporaryDirectory?

    init(_ kind: StoreKind) async throws {
        switch kind {
        case .databaseOnDisk:
            let disk = try await DiskDatabase()
            directory = disk.directory
            store = disk.database.chatLibrary.store(forChatID: chatID)
        case .databaseInMemory:
            directory = nil
            store = try AppDatabase.inMemory().chatLibrary.store(forChatID: chatID)
        case .inMemory:
            directory = nil
            store = InMemoryChatStore(chat: Chat(id: chatID))
        }
    }
}

/// Behavior every `ChatStore` shares, run against each implementation.
@Suite struct ChatStoreBehaviorTests {
    @Test(arguments: StoreKind.allCases)
    func aNewStoreHoldsAFreshEmptyChat(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)

        let chat = try await harness.store.chat()
        #expect(chat.id == harness.chatID)
        #expect(chat.title.isEmpty)
        #expect(chat.modelRef == nil)
        #expect(chat.sessionType == .chat)
        #expect(try await harness.store.messages().isEmpty)
        #expect(harness.store.privacyMode == (kind == .inMemory ? .anonymous : .persisted))
    }

    @Test(arguments: StoreKind.allCases)
    func chatMetadataRoundTripsBeforeAndAfterTheFirstMessage(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        var chat = Chat(
            id: harness.chatID,
            title: "Planning a trip",
            createdAt: preciseDate(),
            updatedAt: preciseDate(5),
            sessionType: .agent,
            modelRef: ModelRef(sourceFolder: "/models", repoID: "mlx-community/Example-7B-8bit", revision: "abc123"),
            systemPrompt: "Be brief.",
            settings: GenerationSettingsOverrides(temperature: 0.2, topK: 40, maxTokens: 512, seed: .max),
            workingDirectory: "/tmp/project"
        )

        try await harness.store.updateChat(chat)
        #expect(try await harness.store.chat() == chat)

        try await harness.store.append(ChatMessage(role: .user, content: "Hello", createdAt: preciseDate(1)))
        #expect(try await harness.store.chat() == chat)

        chat.title = "Renamed"
        chat.modelRef = nil
        chat.workingDirectory = nil
        chat.settings = GenerationSettingsOverrides()
        try await harness.store.updateChat(chat)
        #expect(try await harness.store.chat() == chat)
    }

    @Test(arguments: StoreKind.allCases)
    func updatingWithAnotherChatIsRejected(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)

        await #expect(throws: ChatStoreError.chatIDMismatch) {
            try await harness.store.updateChat(Chat(title: "Someone else"))
        }
        #expect(try await harness.store.chat().title.isEmpty)
    }

    /// The MCP servers switched on in a chat (M5). `nil` is "not chosen yet" and an empty
    /// list is "none": a store keeps the two apart, before and after the first message.
    @Test(arguments: StoreKind.allCases)
    func theChatsServersRoundTripAndNoChoiceIsNotAnEmptyChoice(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        #expect(try await harness.store.chat().servers == nil)
        var chat = Chat(
            id: harness.chatID,
            createdAt: preciseDate(),
            updatedAt: preciseDate(),
            sessionType: .agent
        )
        let notes = ChatServer(id: UUID(), name: "Notes")
        let awkward = ChatServer(id: UUID(), name: "Files (work) \"quoted\" / émoji 🙂")
        // In the order they were switched on, which is not sorted, and two servers may
        // have the same name.
        let choices: [[ChatServer]?] = [
            nil, [], [notes],
            [awkward, notes, ChatServer(id: UUID(), name: "Notes"), ChatServer(id: UUID(), name: "")],
            [], nil, [notes],
        ]

        for servers in choices {
            chat.servers = servers
            try await harness.store.updateChat(chat)
            #expect(try await harness.store.chat() == chat)
            #expect(try await harness.store.chat().servers == servers)
        }

        try await harness.store.append(ChatMessage(role: .user, content: "Hello", createdAt: preciseDate()))
        #expect(try await harness.store.chat().servers == [notes])

        for servers in choices {
            chat.servers = servers
            try await harness.store.updateChat(chat)
            #expect(try await harness.store.chat() == chat)
            #expect(try await harness.store.chat().servers == servers)
        }
    }

    /// The first message of a chat whose servers were never chosen saves "not chosen".
    @Test(arguments: StoreKind.allCases)
    func aChatSavedWithoutAChoiceOfServersHasNone(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)

        try await harness.store.append(ChatMessage(role: .user, content: "Hello"))

        #expect(try await harness.store.chat().servers == nil)
    }

    @Test(arguments: StoreKind.allCases)
    func messagesRoundTripEveryFieldInAppendOrder(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        // Dates deliberately not in append order: order is by append, not by date.
        let messages = [
            ChatMessage(role: .system, content: "You are helpful.", createdAt: preciseDate(3)),
            ChatMessage(role: .user, content: "What is 2 + 2?", createdAt: preciseDate(1)),
            ChatMessage(
                role: .assistant,
                content: "4",
                thinking: "Simple arithmetic.",
                createdAt: preciseDate(2),
                status: .interrupted,
                errorDescription: "The model ran out of memory.",
                generationID: UUID()
            ),
            ChatMessage(role: .tool, content: "", createdAt: preciseDate(0), status: .cancelled),
        ]

        for message in messages {
            try await harness.store.append(message)
        }

        #expect(try await harness.store.messages() == messages)
    }

    @Test(arguments: StoreKind.allCases)
    func datesRoundTripExactly(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        // Adjacent representable dates: storage that rounds at all would merge them.
        let first = preciseDate()
        let second = Date(timeIntervalSinceReferenceDate: first.timeIntervalSinceReferenceDate.nextUp)
        let now = Date()

        try await harness.store.append(ChatMessage(role: .user, content: "a", createdAt: first))
        try await harness.store.append(ChatMessage(role: .user, content: "b", createdAt: second))
        try await harness.store.append(ChatMessage(role: .user, content: "c", createdAt: now))

        let loaded = try await harness.store.messages().map(\.createdAt)
        #expect(loaded == [first, second, now])
        #expect(loaded[0] < loaded[1])
        #expect(try await harness.store.chat().updatedAt == now)
    }

    @Test(arguments: StoreKind.allCases)
    func appendMovesUpdatedAtForwardOnly(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let created = preciseDate()
        try await harness.store.updateChat(Chat(id: harness.chatID, createdAt: created, updatedAt: created))

        try await harness.store.append(ChatMessage(role: .user, content: "later", createdAt: preciseDate(10)))
        #expect(try await harness.store.chat().updatedAt == preciseDate(10))

        try await harness.store.append(ChatMessage(role: .user, content: "earlier", createdAt: preciseDate(4)))
        let chat = try await harness.store.chat()
        #expect(chat.updatedAt == preciseDate(10))
        #expect(chat.createdAt == created)
    }

    @Test(arguments: StoreKind.allCases)
    func appendingTheSameMessageTwiceIsRejected(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let message = ChatMessage(role: .user, content: "Once", createdAt: preciseDate())
        try await harness.store.append(message)

        await #expect(throws: ChatStoreError.duplicateMessage(message.id)) {
            try await harness.store.append(message)
        }
        #expect(try await harness.store.messages() == [message])
    }

    @Test(arguments: StoreKind.allCases)
    func updateReplacesAMessageInPlace(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        try await harness.store.updateChat(Chat(id: harness.chatID, createdAt: preciseDate(), updatedAt: preciseDate()))
        let question = ChatMessage(role: .user, content: "Question", createdAt: preciseDate(1))
        var answer = ChatMessage(role: .assistant, content: "", createdAt: preciseDate(2))
        let followUp = ChatMessage(role: .user, content: "Follow-up", createdAt: preciseDate(3))
        for message in [question, answer, followUp] {
            try await harness.store.append(message)
        }

        answer.content = "Answer"
        answer.thinking = "Reasoning"
        answer.status = .cancelled
        answer.errorDescription = "Stopped"
        answer.generationID = UUID()
        answer.createdAt = preciseDate(50)
        try await harness.store.update(answer)

        #expect(try await harness.store.messages() == [question, answer, followUp])
        // Replacing a message is not activity that reorders the sidebar.
        #expect(try await harness.store.chat().updatedAt == preciseDate(3))
    }

    @Test(arguments: StoreKind.allCases)
    func updatingAnUnknownMessageIsRejected(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let stored = ChatMessage(role: .user, content: "Stored", createdAt: preciseDate())
        try await harness.store.append(stored)
        let stranger = ChatMessage(role: .user, content: "Never appended")

        await #expect(throws: ChatStoreError.messageNotFound(stranger.id)) {
            try await harness.store.update(stranger)
        }
        #expect(try await harness.store.messages() == [stored])
    }

    @Test(arguments: StoreKind.allCases)
    func removeMessagesDropsTheMessageAndEverythingAfterIt(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let messages = (0..<5).map { index in
            ChatMessage(
                role: index.isMultiple(of: 2) ? .user : .assistant,
                content: "m\(index)",
                createdAt: preciseDate(Double(index))
            )
        }
        for message in messages {
            try await harness.store.append(message)
        }

        try await harness.store.removeMessages(startingAt: messages[3].id)
        #expect(try await harness.store.messages() == Array(messages[..<3]))

        // What is appended next continues from the cut.
        let regenerated = ChatMessage(role: .assistant, content: "again", createdAt: preciseDate(9))
        try await harness.store.append(regenerated)
        #expect(try await harness.store.messages() == Array(messages[..<3]) + [regenerated])

        // A removed message is gone, so it cannot be removed again.
        await #expect(throws: ChatStoreError.messageNotFound(messages[4].id)) {
            try await harness.store.removeMessages(startingAt: messages[4].id)
        }
    }

    @Test(arguments: StoreKind.allCases)
    func removingEveryMessageKeepsTheChatUsable(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        var chat = Chat(id: harness.chatID, title: "Kept title", createdAt: preciseDate(), updatedAt: preciseDate())
        try await harness.store.updateChat(chat)
        let first = ChatMessage(role: .user, content: "First draft", createdAt: preciseDate(1))
        try await harness.store.append(first)
        try await harness.store.append(ChatMessage(role: .assistant, content: "Reply", createdAt: preciseDate(2)))

        try await harness.store.removeMessages(startingAt: first.id)

        #expect(try await harness.store.messages().isEmpty)
        chat.updatedAt = preciseDate(2)
        #expect(try await harness.store.chat() == chat)

        let edited = ChatMessage(role: .user, content: "Edited", createdAt: preciseDate(3))
        try await harness.store.append(edited)
        #expect(try await harness.store.messages() == [edited])
        #expect(try await harness.store.chat().title == "Kept title")
    }

    @Test(arguments: StoreKind.allCases)
    func removingAnUnknownMessageIsRejected(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let stored = ChatMessage(role: .user, content: "Stored", createdAt: preciseDate())
        try await harness.store.append(stored)
        let unknown = UUID()

        await #expect(throws: ChatStoreError.messageNotFound(unknown)) {
            try await harness.store.removeMessages(startingAt: unknown)
        }
        #expect(try await harness.store.messages() == [stored])
    }
}
