import AppCore
import Foundation
import Persistence
import Testing

@Suite struct MetricsStoreTests {
    @Test func recordsRoundTripEveryField() async throws {
        let metrics = try AppDatabase.inMemory().metrics
        let full = sampleRecord(
            createdAt: preciseDate(1),
            anonymous: true,
            toolsOffered: 6,
            toolCalls: 3,
            toolCallsRejected: 1,
            images: 2,
            origin: .quickAsk
        )
        let sparse = GenerationRecord(
            createdAt: preciseDate(2),
            modelRef: "local/NoRevision",
            engineVersion: "0.32.3",
            quantization: nil,
            anonymous: false,
            metrics: GenerationMetrics(),
            appVersion: "0.1.0"
        )

        try await metrics.record(full)
        try await metrics.record(sparse)

        #expect(try await metrics.allRecords() == [full, sparse])
    }

    @Test(arguments: StopReason.allCases)
    func everyStopReasonRoundTrips(stopReason: StopReason) async throws {
        let disk = try await DiskDatabase()
        var record = sampleRecord()
        record.metrics.stopReason = stopReason

        try await disk.database.metrics.record(record)

        #expect(try await disk.database.metrics.allRecords() == [record])
        // The column holds the documented value, not a Swift case name.
        #expect(try RawDatabase.rows(disk.url, "SELECT stop_reason FROM generations") == [[stopReason.rawValue]])
    }

    @Test(arguments: GenerationOrigin.allCases)
    func everyOriginRoundTrips(origin: GenerationOrigin) async throws {
        let disk = try await DiskDatabase()
        let record = sampleRecord(origin: origin)

        try await disk.database.metrics.record(record)

        #expect(try await disk.database.metrics.allRecords() == [record])
        // The column holds one of the documented words.
        #expect(try RawDatabase.rows(disk.url, "SELECT origin FROM generations") == [[origin.rawValue]])
        #expect(["window", "quick_ask", "scheduled_task"].contains(origin.rawValue))
    }

    /// The counts are stored as the whole numbers they are, each in its own column.
    @Test func theCountsAreStoredAsWholeNumbers() async throws {
        let disk = try await DiskDatabase()
        let plain = sampleRecord(createdAt: preciseDate(1))
        let busy = sampleRecord(
            createdAt: preciseDate(2),
            anonymous: true,
            toolsOffered: 14,
            toolCalls: 3,
            toolCallsRejected: 2,
            images: 5,
            origin: .quickAsk
        )

        try await disk.database.metrics.record(plain)
        try await disk.database.metrics.record(busy)

        try await GenerationsTable.expectOnly([plain, busy], in: disk)
        #expect(
            try RawDatabase.rows(
                disk.url,
                """
                SELECT tools_offered, tool_calls, tool_calls_rejected, images, origin, typeof(tools_offered),
                typeof(tool_calls), typeof(tool_calls_rejected), typeof(images) FROM generations ORDER BY created_at
                """
            ) == [
                ["0", "0", "0", "0", "window", "integer", "integer", "integer", "integer"],
                ["14", "3", "2", "5", "quick_ask", "integer", "integer", "integer", "integer"],
            ]
        )
    }

    /// A row whose origin this version does not know is not read as something else: the
    /// read fails, as it does for a stop reason it does not know.
    @Test func anOriginThisVersionDoesNotKnowIsNotGuessedAt() async throws {
        let disk = try await DiskDatabase()
        try await disk.database.metrics.record(sampleRecord())
        try RawDatabase.execute(disk.url, "UPDATE generations SET origin = 'somewhere_else'")

        await #expect(throws: (any Error).self) {
            _ = try await disk.database.metrics.allRecords()
        }
    }

    /// The picker's number is generation speed, which images do not affect, so a response
    /// to a prompt with images counts toward it like any other of eight tokens or more.
    /// The dashboard's median generation speed follows the same rule, with the same
    /// function (`Statistics.median`); see `GenerationAnalyticsTests`.
    @Test func thePickersMedianCountsResponsesToPromptsWithImages() async throws {
        let metrics = try AppDatabase.inMemory().metrics
        let records = [
            sampleRecord(modelRef: "org/sees@r1", outputTokens: 100, generationTPS: 10),
            sampleRecord(modelRef: "org/sees@r1", outputTokens: 100, generationTPS: 30, images: 2),
            sampleRecord(modelRef: "org/sees@r1", outputTokens: 100, generationTPS: 50, images: 1),
            // Too short to count, with or without an image.
            sampleRecord(modelRef: "org/sees@r1", outputTokens: 3, generationTPS: 900, images: 1),
            // Tool calls do not take a response out either.
            sampleRecord(modelRef: "org/calls@r1", outputTokens: 100, generationTPS: 20, toolsOffered: 6, toolCalls: 2),
            sampleRecord(modelRef: "org/calls@r1", outputTokens: 100, generationTPS: 40, origin: .quickAsk),
        ]
        for record in records {
            try await metrics.record(record)
        }

        #expect(try await metrics.medianGenerationSpeeds() == ["org/sees@r1": 30, "org/calls@r1": 30])
    }

    @Test func allRecordsAreOldestFirstWhateverOrderTheyWereWrittenIn() async throws {
        let metrics = try AppDatabase.inMemory().metrics
        let first = sampleRecord(createdAt: preciseDate())
        // The very next representable instant: ordering must not depend on rounding.
        let second = sampleRecord(
            createdAt: Date(timeIntervalSinceReferenceDate: preciseDate().timeIntervalSinceReferenceDate.nextUp)
        )
        let third = sampleRecord(createdAt: Date())

        for record in [third, first, second] {
            try await metrics.record(record)
        }

        #expect(try await metrics.allRecords() == [first, second, third])
    }

    @Test func recordingTheSameRowTwiceFails() async throws {
        let metrics = try AppDatabase.inMemory().metrics
        let record = sampleRecord()
        try await metrics.record(record)

        await #expect(throws: (any Error).self) {
            try await metrics.record(record)
        }
        #expect(try await metrics.allRecords() == [record])
    }

    @Test func mediansAreEmptyWithoutData() async throws {
        let metrics = try AppDatabase.inMemory().metrics

        #expect(try await metrics.medianGenerationSpeeds().isEmpty)
    }

    @Test func medianSpeedsAreGroupedByModelAndSkipNoisyRows() async throws {
        let metrics = try AppDatabase.inMemory().metrics
        let minimum = GenerationMetrics.minimumTokensForAverages
        let records = [
            sampleRecord(modelRef: "org/fast@r1", outputTokens: 100, generationTPS: 80),
            sampleRecord(modelRef: "org/fast@r1", outputTokens: minimum, generationTPS: 100),
            // One slow response: it would drag a mean down to 61, and leaves the median alone.
            sampleRecord(modelRef: "org/fast@r1", outputTokens: 100, generationTPS: 3),
            // Too short to count, however fast.
            sampleRecord(modelRef: "org/fast@r1", outputTokens: minimum - 1, generationTPS: 5000),
            // No rate to count.
            sampleRecord(modelRef: "org/fast@r1", outputTokens: 100, generationTPS: nil),
            // Anonymous responses count like any other. With an even number of responses
            // the median is half-way between the two in the middle.
            sampleRecord(modelRef: "org/slow@r1", anonymous: true, outputTokens: 50, generationTPS: 10),
            sampleRecord(modelRef: "org/slow@r1", outputTokens: 50, generationTPS: 30),
            // A new revision is a different model for analytics.
            sampleRecord(modelRef: "org/slow@r2", outputTokens: 50, generationTPS: 21),
            // Models with nothing that counts are left out.
            sampleRecord(modelRef: "org/short-only@r1", outputTokens: 1, generationTPS: 30),
            sampleRecord(modelRef: "org/no-rate@r1", outputTokens: 100, generationTPS: nil),
        ]
        for record in records {
            try await metrics.record(record)
        }

        #expect(
            try await metrics.medianGenerationSpeeds() == [
                "org/fast@r1": 80,
                "org/slow@r1": 20,
                "org/slow@r2": 21,
            ]
        )
    }

    // MARK: Change notifications

    @Test(.timeLimit(.minutes(1)))
    func recordingAResponseAndDeletingAnalyticsSignalChanges() async throws {
        let database = try AppDatabase.inMemory()
        var changes = database.metrics.changes().makeAsyncIterator()
        var another = database.metrics.changes().makeAsyncIterator()

        // Each step would wait until the time limit if the write did not signal.
        try await database.metrics.record(sampleRecord(anonymous: true))
        await expectSignal(&changes)
        await expectSignal(&another)

        try await database.eraser.deleteAllAnalytics()
        await expectSignal(&changes)

        try await database.eraser.deleteEverything()
        await expectSignal(&changes)
    }

    @Test func aFailedWriteAndChatWritesAndDeletionsAndReadsDoNotSignal() async throws {
        func quietSubscription() async throws -> AsyncStream<Void> {
            let database = try AppDatabase.inMemory()
            let record = sampleRecord()
            try await database.metrics.record(record)

            let stream = database.metrics.changes()
            // The same row again: rejected, so nothing changed.
            try? await database.metrics.record(record)
            // A chat being saved.
            let chatID = UUID()
            let store = database.chatLibrary.store(forChatID: chatID)
            try await store.append(ChatMessage(role: .user, content: "Hello"))
            try await database.chatLibrary.deleteChat(chatID)
            try await database.eraser.deleteAllChats()
            // Reads.
            _ = try await database.metrics.allRecords()
            _ = try await database.metrics.medianGenerationSpeeds()
            return stream
        }

        // The stream ends when the database is released, having delivered nothing.
        #expect(await drain(try await quietSubscription()) == 0)
    }

    @Test func aBurstOfResponsesIsCoalescedForASlowSubscriber() async throws {
        func burst() async throws -> AsyncStream<Void> {
            let metrics = try AppDatabase.inMemory().metrics
            let stream = metrics.changes()
            for _ in 0..<5 {
                try await metrics.record(sampleRecord())
            }
            return stream
        }

        #expect(await drain(try await burst()) == 1)
    }
}
