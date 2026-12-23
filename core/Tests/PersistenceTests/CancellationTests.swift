import AppCore
import Foundation
import Persistence
import Testing

/// Stopping a response cancels its task, and the partial answer and its metrics are saved
/// from that same task. A save or delete that was asked for must still happen.
@Suite(.timeLimit(.minutes(1))) struct CancellationTests {
    /// Runs `operation` in a task that is already cancelled when it starts.
    private func inCancelledTask(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(Task.isCancelled)
            try await operation()
        }.value
    }

    @Test(arguments: StoreKind.allCases)
    func aChatStoreWorksTheSameFromACancelledTask(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let store = harness.store
        let chat = Chat(id: harness.chatID, title: "Saved anyway", createdAt: preciseDate(), updatedAt: preciseDate(3))
        let question = ChatMessage(role: .user, content: "Question", createdAt: preciseDate(1))
        let partial = ChatMessage(role: .assistant, content: "", createdAt: preciseDate(2))
        let stopped = ChatMessage(
            id: partial.id,
            role: .assistant,
            content: "Partial ans",
            createdAt: preciseDate(2),
            status: .cancelled
        )
        let discarded = ChatMessage(role: .user, content: "Discarded", createdAt: preciseDate(3))
        let expected = [question, stopped]

        try await inCancelledTask {
            try await store.append(question)
            try await store.append(partial)
            try await store.append(discarded)
            try await store.updateChat(chat)
            try await store.update(stopped)
            try await store.removeMessages(startingAt: discarded.id)
            #expect(try await store.messages() == expected)
            #expect(try await store.chat() == chat)
        }

        #expect(try await store.messages() == expected)
        #expect(try await store.chat() == chat)
    }

    @Test func metricsAreRecordedFromACancelledTask() async throws {
        let metrics = try AppDatabase.inMemory().metrics
        let record = sampleRecord()

        try await inCancelledTask {
            try await metrics.record(record)
        }

        #expect(try await metrics.allRecords() == [record])
    }

    @Test func deletionsRunToCompletionIncludingCompactionFromACancelledTask() async throws {
        let disk = try await DiskDatabase()
        let database = disk.database
        let chatID = UUID()
        let store = database.chatLibrary.store(forChatID: chatID)
        let filler = String(repeating: "lorem ipsum ", count: 50)
        for index in 0..<300 {
            try await store.append(ChatMessage(role: .user, content: "CANCELLED-DELETE-B9D4 \(index) \(filler)"))
        }
        try await database.chatLibrary.store(forChatID: UUID()).append(ChatMessage(role: .user, content: "Other chat"))
        try await database.metrics.record(sampleRecord())
        let sizeBefore = try disk.directory.databaseFileSize()

        try await inCancelledTask {
            try await database.chatLibrary.deleteChat(chatID)
        }
        #expect(try ["chats", "messages", "generations"].map(disk.count) == [1, 1, 1])
        #expect(try disk.directory.filesContaining("CANCELLED-DELETE-B9D4").isEmpty)
        #expect(try disk.directory.databaseFileSize() < sizeBefore / 3)

        try await inCancelledTask {
            try await database.eraser.deleteAllChats()
        }
        #expect(try ["chats", "messages", "generations"].map(disk.count) == [0, 0, 1])

        try await inCancelledTask {
            try await database.eraser.deleteAllAnalytics()
        }
        #expect(try ["chats", "messages", "generations"].map(disk.count) == [0, 0, 0])

        try await database.metrics.record(sampleRecord())
        try await inCancelledTask {
            try await database.eraser.deleteEverything()
        }
        #expect(try ["chats", "messages", "generations"].map(disk.count) == [0, 0, 0])
    }

    /// List queries are the exception: a cancelled caller no longer wants the result.
    @Test func listQueriesStopWhenTheirTaskIsCancelled() async throws {
        let database = try AppDatabase.inMemory()

        await #expect(throws: CancellationError.self) {
            try await inCancelledTask {
                _ = try await database.chatLibrary.summaries(matching: "")
            }
        }
        await #expect(throws: CancellationError.self) {
            try await inCancelledTask {
                _ = try await database.metrics.allRecords()
            }
        }
        await #expect(throws: CancellationError.self) {
            try await inCancelledTask {
                _ = try await database.metrics.medianGenerationSpeeds()
            }
        }
    }
}
