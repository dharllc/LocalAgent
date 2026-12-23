import AppCore
import Foundation
import Persistence
import Testing

/// The `tool_runs` table: one content-free row per tool call, in both privacy modes, and a
/// tool result's duration in `messages.tool_result_json`. See docs/spec/analytics.md,
/// "Tools", and docs/spec/privacy-and-storage.md.
@Suite(.timeLimit(.minutes(1)))
struct ToolRunStoreTests {
    static func run(
        _ kind: ToolRunKind = .readFile,
        _ outcome: ToolRunOutcome = .done,
        ms: Double? = 41.5,
        at offset: Double = 0,
        anonymous: Bool = false
    ) -> ToolRunRecord {
        ToolRunRecord(
            createdAt: preciseDate(offset),
            run: ToolRun(kind: kind, outcome: outcome, durationMs: ms),
            anonymous: anonymous,
            appVersion: "0.1.0"
        )
    }

    // MARK: The table

    /// The column table in docs/spec/analytics.md, "Tools". Adding a column means changing
    /// the spec and this test together, and it must not name a tool of a server, a server,
    /// a file or a chat, or hold text from a conversation.
    @Test func theTableHasExactlyTheDocumentedColumnsAndNoReferenceToAnything() async throws {
        let disk = try await DiskDatabase()
        try await disk.database.metrics.record(Self.run())

        let declared = try RawDatabase.rows(
            disk.url,
            "SELECT name, type, \"notnull\", dflt_value FROM pragma_table_info('tool_runs')"
        )
        #expect(
            declared == [
                ["id", "BLOB", "1", nil], ["created_at", "DOUBLE", "1", nil], ["kind", "TEXT", "1", nil],
                ["duration_ms", "DOUBLE", "0", nil], ["outcome", "TEXT", "1", nil],
                ["anonymous", "BOOLEAN", "1", nil], ["app_version", "TEXT", "1", nil],
            ]
        )
        // To the letter.
        #expect(
            try RawDatabase.rows(disk.url, "SELECT sql FROM sqlite_master WHERE name = 'tool_runs'") == [
                [
                    """
                    CREATE TABLE "tool_runs" ("id" BLOB PRIMARY KEY NOT NULL, "created_at" DOUBLE NOT NULL, \
                    "kind" TEXT NOT NULL, "duration_ms" DOUBLE, "outcome" TEXT NOT NULL, \
                    "anonymous" BOOLEAN NOT NULL, "app_version" TEXT NOT NULL) WITHOUT ROWID
                    """
                ]
            ]
        )
        // No column is named after a conversation, or after what a tool call is made of.
        let columns = declared.compactMap { $0[0] }
        let forbidden = [
            "chat", "message", "generation", "conversation", "name", "server", "mcp", "tool", "argument", "result",
            "content", "text", "path", "file", "folder", "dir", "command", "json", "model",
        ]
        for word in forbidden {
            #expect(!columns.contains { $0.contains(word) }, "a tool_runs column mentions \(word)")
        }
        // No foreign key from it, and none to it from any table: a row cannot be traced to
        // a chat, a message or a response by a constraint, and deleting chats cannot reach it.
        #expect(try RawDatabase.foreignKeyTargets(disk.url, table: "tool_runs").isEmpty)
        let tables = try RawDatabase.rows(disk.url, "SELECT name FROM sqlite_master WHERE type = 'table'")
            .compactMap { $0[0] }
        #expect(tables.contains("tool_runs"))
        for table in tables {
            #expect(try !RawDatabase.foreignKeyTargets(disk.url, table: table).contains("tool_runs"), "\(table)")
        }
        // No index of its own, no trigger and no view.
        #expect(
            try RawDatabase.rows(
                disk.url,
                "SELECT name FROM sqlite_master WHERE tbl_name = 'tool_runs' AND type != 'table' AND sql IS NOT NULL"
            ).isEmpty
        )
        #expect(
            try RawDatabase.rows(disk.url, "SELECT name FROM sqlite_master WHERE type IN ('trigger', 'view')").isEmpty
        )
    }

    // MARK: Rows

    @Test func rowsRoundTripEveryKindAndOutcomeOldestFirst() async throws {
        let disk = try await DiskDatabase()
        var written: [ToolRunRecord] = []
        var offset = 0.0
        for kind in ToolRunKind.allCases {
            for outcome in ToolRunOutcome.allCases {
                offset += 1
                // A call that did not run has no duration.
                let ran = outcome == .done || outcome == .error
                written.append(
                    Self.run(kind, outcome, ms: ran ? offset * 1.25 : nil, at: offset, anonymous: Int(offset) % 2 == 0)
                )
            }
        }
        for record in written.reversed() {
            try await disk.database.metrics.record(record)
        }

        #expect(try await disk.database.metrics.allToolRuns() == written)
        // The columns hold the documented words, not Swift case names.
        #expect(
            try RawDatabase.rows(disk.url, "SELECT kind FROM tool_runs GROUP BY kind ORDER BY MIN(created_at)")
                .compactMap { $0[0] }
                == [
                    "list_files", "read_file", "search", "write_file", "edit_file", "run_command", "use_skill",
                    "save_skill", "remove_skill", "generate_image", "generate_video", "mcp", "unknown",
                ]
        )
        #expect(
            Set(try RawDatabase.rows(disk.url, "SELECT DISTINCT outcome FROM tool_runs").compactMap { $0[0] })
                == ["done", "error", "denied", "stopped", "malformed"]
        )
        // A value is text only in the three columns that hold fixed words and the version.
        let kinds = try RawDatabase.rows(
            disk.url,
            "SELECT DISTINCT typeof(id), typeof(created_at), typeof(kind), typeof(outcome), typeof(anonymous), "
                + "typeof(app_version) FROM tool_runs"
        )
        #expect(kinds == [["blob", "real", "text", "text", "integer", "text"]])
        #expect(
            Set(
                try RawDatabase.rows(disk.url, "SELECT DISTINCT typeof(duration_ms) FROM tool_runs").compactMap {
                    $0[0]
                }
            )
                == ["real", "null"]
        )
    }

    @Test func recordingTheSameRowTwiceFailsAndAnUnknownWordIsNotGuessedAt() async throws {
        let disk = try await DiskDatabase()
        let record = Self.run()
        try await disk.database.metrics.record(record)
        await #expect(throws: (any Error).self) {
            try await disk.database.metrics.record(record)
        }
        #expect(try await disk.database.metrics.allToolRuns() == [record])

        // A kind this version does not know is not read as another.
        try RawDatabase.execute(disk.url, "UPDATE tool_runs SET kind = 'some_other_tool'")
        await #expect(throws: (any Error).self) {
            _ = try await disk.database.metrics.allToolRuns()
        }
    }

    // MARK: Signals and deletion

    @Test func recordingAToolCallSignalsTheMetricsReader() async throws {
        let database = try AppDatabase.inMemory()
        var changes = database.metrics.changes().makeAsyncIterator()

        try await database.metrics.record(Self.run())
        await expectSignal(&changes)

        // The picker's medians know nothing of tool calls.
        #expect(try await database.metrics.medianGenerationSpeeds().isEmpty)
        #expect(try await database.metrics.allRecords().isEmpty)
    }

    /// Tool calls' rows are analytics: the two commands that delete analytics remove them,
    /// and deleting chats leaves them, as it leaves the responses' rows.
    @Test func theRowsAreDeletedWithAnalyticsAndNotWithChats() async throws {
        let disk = try await DiskDatabase()
        let database = disk.database
        let chatID = UUID()
        func fill() async throws {
            try await database.chatLibrary.store(forChatID: chatID).append(ChatMessage(role: .user, content: "Hello"))
            try await database.metrics.record(sampleRecord())
            try await database.metrics.record(Self.run(.runCommand, .error))
            try await database.metrics.record(Self.run(.mcp, .denied, ms: nil, at: 1, anonymous: true))
        }
        func counts() throws -> [Int] {
            try ["chats", "generations", "tool_runs"].map(disk.count)
        }

        try await fill()
        #expect(try counts() == [1, 1, 2])
        try await database.chatLibrary.deleteChat(chatID)
        #expect(try counts() == [0, 1, 2])
        try await database.chatLibrary.store(forChatID: chatID).append(ChatMessage(role: .user, content: "Hello"))
        try await database.eraser.deleteAllChats()
        #expect(try counts() == [0, 1, 2])
        #expect(try await database.metrics.allToolRuns().count == 2)

        var changes = database.metrics.changes().makeAsyncIterator()
        try await database.eraser.deleteAllAnalytics()
        await expectSignal(&changes)
        #expect(try counts() == [0, 0, 0])
        #expect(try await database.metrics.allToolRuns().isEmpty)

        try await fill()
        try await database.eraser.deleteEverything()
        #expect(try counts() == [0, 0, 0])
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
    }

    // MARK: A result's duration

    /// How long a tool ran is saved with its result, under `duration_ms`. A result with no
    /// duration is stored as results always were, to the letter.
    @Test func aResultsDurationIsStoredAsTheDocumentedTextAndOnlyWhenThereIsOne() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        let timed = ChatMessage(
            role: .tool,
            content: "",
            createdAt: preciseDate(1),
            toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: "3\tthird line", durationMs: 41.5)
        )
        let untimed = ChatMessage(
            role: .tool,
            content: "",
            createdAt: preciseDate(2),
            toolResult: ToolResult(
                callID: "call-2",
                toolName: "write_file",
                content: "denied",
                isError: true,
                wasDenied: true
            )
        )
        // A duration that plain JSON would lose digits of, or write as a whole number.
        let awkward = ChatMessage(
            role: .tool,
            content: "",
            createdAt: preciseDate(3),
            toolResult: ToolResult(callID: "call-3", toolName: "search", content: "", durationMs: 1_234_567.000_000_1)
        )
        let whole = ChatMessage(
            role: .tool,
            content: "",
            createdAt: preciseDate(4),
            toolResult: ToolResult(callID: "call-4", toolName: "search", content: "", durationMs: 0)
        )
        for message in [timed, untimed, awkward, whole] {
            try await store.append(message)
        }

        let rows = try RawDatabase.rows(disk.url, "SELECT tool_result_json FROM messages ORDER BY seq")
        #expect(
            rows[0] == [
                #"{"call_id":"call-1","content":"3\tthird line","duration_ms":41.5,"is_error":false,"#
                    + #""tool_name":"read_file","was_denied":false}"#
            ]
        )
        #expect(
            rows[1] == [
                #"{"call_id":"call-2","content":"denied","is_error":true,"tool_name":"write_file","was_denied":true}"#
            ]
        )
        // What is read back is exactly what was saved, in a new connection too.
        #expect(try await store.messages() == [timed, untimed, awkward, whole])
        let reopened = try await AppDatabase.open(at: disk.url)
        #expect(try await reopened.chatLibrary.store(forChatID: chatID).messages() == [timed, untimed, awkward, whole])
    }

    /// A result saved before calls were timed has no `duration_ms`, and reads back with none.
    @Test func aResultSavedBeforeCallsWereTimedReadsBackWithNoDuration() async throws {
        let disk = try await DiskDatabase()
        let chatID = UUID()
        let store = disk.database.chatLibrary.store(forChatID: chatID)
        try await store.append(
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: "x", durationMs: 9)
            )
        )
        // The text M3 wrote for a result.
        let old =
            #"{"call_id":"call-1","content":"3\tthird line","is_error":false,"tool_name":"read_file","was_denied":false}"#
        try RawDatabase.execute(disk.url, "UPDATE messages SET tool_result_json = '\(old)'")

        let result = try #require(try await store.messages().first?.toolResult)
        #expect(result == ToolResult(callID: "call-1", toolName: "read_file", content: "3\tthird line"))
        #expect(result.durationMs == nil)
        // An explicit null reads the same.
        let null = old.replacingOccurrences(of: #""is_error""#, with: #""duration_ms":null,"is_error""#)
        try RawDatabase.execute(disk.url, "UPDATE messages SET tool_result_json = '\(null)'")
        #expect(try await store.messages().first?.toolResult?.durationMs == nil)
    }

    /// The in-memory store keeps a result's duration as it keeps the rest of the result.
    @Test func anAnonymousChatsResultKeepsItsDurationInMemory() async throws {
        let store = InMemoryChatStore(chat: Chat())
        let message = ChatMessage(
            role: .tool,
            content: "",
            toolResult: ToolResult(callID: "call-1", toolName: "run_command", content: "ok", durationMs: 12_345.5)
        )
        try await store.append(message)
        #expect(await store.messages() == [message])
    }
}
