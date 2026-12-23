import AppCore
import Foundation
import Persistence
import Testing

/// Messages that carry tool activity (M3): an assistant message's tool calls and a `.tool`
/// message's result. See docs/spec/privacy-and-storage.md, "Tool calls and results".
enum ToolSamples {
    /// One argument of every kind JSON has, nested, with the numbers plain JSON would change.
    static let everyKind: [String: JSONValue] = [
        "null": .null,
        "yes": true,
        "no": false,
        "int": 3,
        "negative": -42,
        "largest": .int(.max),
        "smallest": .int(.min),
        "fraction": 0.1,
        "pi": .double(.pi),
        "whole_double": .double(2),
        "big_double": .double(1e300),
        "tiny_double": .double(.leastNonzeroMagnitude),
        "huge_double": .double(.greatestFiniteMagnitude),
        "infinity": .double(.infinity),
        "minus_infinity": .double(-.infinity),
        "text": "plain",
        "empty": "",
        "path": "/Users/someone/project/Sources/main.swift",
        "awkward": "quote \" backslash \\ newline \n tab \t slash / émoji 🙂 nul \u{0}",
        "number_as_text": "2.0",
        "list": [1, .double(1), "one", nil, [true, ["deep": [.double(0.5)]]]],
        "object": ["a": ["b": ["c": .double(7)]], "": "empty key", "null": .null, "int": "not a kind"],
        "empty_list": [],
        "empty_object": [:],
    ]

    static func call(_ id: String = "call-1", _ name: String = "read_file", _ arguments: [String: JSONValue] = [:])
        -> ToolCall
    {
        ToolCall(id: id, name: name, arguments: arguments)
    }

    /// A call to an MCP server's tool (M5): the name the model wrote, and which server's
    /// tool that was.
    static func serverCall(
        _ id: String = "call-s",
        serverID: UUID = UUID(),
        serverName: String = "Notes",
        toolName: String = "search",
        toolTitle: String? = "Search notes",
        _ arguments: [String: JSONValue] = ["query": "groceries"]
    ) -> ToolCall {
        ToolCall(
            id: id,
            name: "notes_search",
            arguments: arguments,
            server: ToolCallServer(
                serverID: serverID,
                serverName: serverName,
                toolName: toolName,
                toolTitle: toolTitle
            )
        )
    }

    /// A tool turn as the agent loop saves it: the question, the model's calls, one result
    /// per call (the second denied), and the final answer.
    static func turn() -> [ChatMessage] {
        let calls = [
            call("call-1", "read_file", ["path": "notes.txt", "start_line": 3]),
            call("call-2", "run_command", ["command": "swift build", "timeout_seconds": 600]),
        ]
        return [
            ChatMessage(role: .user, content: "What is in notes.txt?", createdAt: preciseDate(1)),
            ChatMessage(
                role: .assistant,
                content: "Let me look.",
                thinking: "I should read the file.",
                createdAt: preciseDate(2),
                generationID: UUID(),
                toolCalls: calls
            ),
            ChatMessage(
                role: .tool,
                content: "3\tthird line",
                createdAt: preciseDate(3),
                toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: "3\tthird line")
            ),
            ChatMessage(
                role: .tool,
                content: "",
                createdAt: preciseDate(4),
                toolResult: ToolResult(
                    callID: "call-2",
                    toolName: "run_command",
                    content: "The user denied this call.",
                    isError: true,
                    wasDenied: true
                )
            ),
            ChatMessage(role: .assistant, content: "The third line says so.", createdAt: preciseDate(5)),
        ]
    }
}

/// Behavior every `ChatStore` shares for messages with tool activity.
@Suite struct ToolMessageBehaviorTests {
    @Test(arguments: StoreKind.allCases)
    func aToolTurnRoundTripsExactly(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let turn = ToolSamples.turn()

        for message in turn {
            try await harness.store.append(message)
        }

        let loaded = try await harness.store.messages()
        #expect(loaded == turn)
        // Spelled out, since these are the fields the transcript and the model depend on.
        #expect(loaded[1].toolCalls.map(\.id) == ["call-1", "call-2"])
        #expect(loaded[1].toolCalls.map(\.name) == ["read_file", "run_command"])
        #expect(loaded[1].toolCalls[0].arguments == ["path": "notes.txt", "start_line": 3])
        #expect(loaded[1].toolResult == nil)
        #expect(loaded[2].toolResult?.callID == "call-1")
        #expect(loaded[2].toolResult?.isError == false)
        #expect(loaded[2].toolResult?.wasDenied == false)
        #expect(loaded[3].toolResult?.isError == true)
        #expect(loaded[3].toolResult?.wasDenied == true)
        #expect(loaded[3].toolCalls.isEmpty)
        #expect(loaded[0].toolCalls.isEmpty && loaded[0].toolResult == nil)
        #expect(loaded[4].toolCalls.isEmpty && loaded[4].toolResult == nil)
    }

    /// Plain JSON would turn `2.0` into `2` and could not write infinity. A value read back
    /// is the value that was saved, kind included.
    @Test(arguments: StoreKind.allCases)
    func argumentsOfEveryKindRoundTripExactly(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let message = ChatMessage(
            role: .assistant,
            content: "",
            createdAt: preciseDate(),
            toolCalls: [
                ToolSamples.call("every-kind", "write_file", ToolSamples.everyKind),
                ToolSamples.call("no-arguments", "list_files"),
                // The same call twice, an empty id and an unknown tool are all kept as made.
                ToolSamples.call("no-arguments", "list_files"),
                ToolSamples.call("", "no_such_tool", ["": .null]),
            ]
        )

        try await harness.store.append(message)

        let loaded = try #require(try await harness.store.messages().first)
        #expect(loaded == message)
        let arguments = try #require(loaded.toolCalls.first?.arguments)
        #expect(arguments == ToolSamples.everyKind)
        // `==` on the enum already tells `.int(2)` from `.double(2)`; said outright anyway.
        #expect(arguments["whole_double"] == .double(2))
        #expect(arguments["whole_double"] != .int(2))
        #expect(arguments["int"] == .int(3))
        #expect(arguments["number_as_text"] == .string("2.0"))
        #expect(arguments["list"]?.arrayValue?.prefix(2) == [.int(1), .double(1)])
    }

    /// A call to an MCP server's tool keeps which server and which tool it was for (M5),
    /// so a saved chat can show them without asking a server anything.
    @Test(arguments: StoreKind.allCases)
    func aCallsServerRoundTripsExactly(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let serverID = UUID()
        var message = ChatMessage(
            role: .assistant,
            content: "",
            createdAt: preciseDate(),
            toolCalls: [
                ToolSamples.serverCall("with-title", serverID: serverID),
                ToolSamples.serverCall("no-title", serverID: serverID, toolName: "list", toolTitle: nil, [:]),
                // A built-in tool's call beside them has no server.
                ToolSamples.call("built-in", "read_file", ["path": "notes.txt"]),
                ToolSamples.serverCall(
                    "awkward",
                    serverName: "Files (work) \"quoted\" / émoji 🙂",
                    toolName: "read file/émoji 🙂 \\ \"q\"",
                    toolTitle: "",
                    ToolSamples.everyKind
                ),
            ]
        )

        try await harness.store.append(message)

        let loaded = try #require(try await harness.store.messages().first)
        #expect(loaded == message)
        // Spelled out, since these are what the transcript shows for the call.
        #expect(
            loaded.toolCalls[0].server
                == ToolCallServer(
                    serverID: serverID,
                    serverName: "Notes",
                    toolName: "search",
                    toolTitle: "Search notes"
                )
        )
        #expect(loaded.toolCalls[0].name == "notes_search")
        #expect(loaded.toolCalls[1].server?.serverID == serverID)
        #expect(loaded.toolCalls[1].server?.toolName == "list")
        // No title is not an empty title.
        #expect(loaded.toolCalls[1].server?.toolTitle == nil)
        #expect(loaded.toolCalls[3].server?.toolTitle == "")
        #expect(loaded.toolCalls[2].server == nil)
        #expect(loaded.toolCalls[3].server?.serverName == "Files (work) \"quoted\" / émoji 🙂")
        #expect(loaded.toolCalls[3].server?.toolName == "read file/émoji 🙂 \\ \"q\"")

        // Replaced like the rest of the call: by another server, and by none.
        message.toolCalls = [
            ToolSamples.serverCall("with-title", serverName: "Renamed", toolTitle: nil),
            ToolSamples.call("no-title", "list_files"),
        ]
        try await harness.store.update(message)
        #expect(try await harness.store.messages() == [message])
        #expect(try await harness.store.messages().first?.toolCalls.map { $0.server?.serverName } == ["Renamed", nil])
    }

    /// Negative zero equals zero, and not-a-number equals nothing, so `==` cannot check them.
    @Test(arguments: StoreKind.allCases)
    func negativeZeroAndNotANumberAreKept(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let arguments: [String: JSONValue] = ["zero": .double(-0.0), "nan": .double(.nan)]

        try await harness.store.append(
            ChatMessage(role: .assistant, content: "", toolCalls: [ToolSamples.call("odd", "search", arguments)])
        )

        let loaded = try #require(try await harness.store.messages().first?.toolCalls.first?.arguments)
        guard case .double(let zero) = loaded["zero"], case .double(let nan) = loaded["nan"] else {
            Issue.record("the numbers did not come back as doubles")
            return
        }
        #expect(zero == 0 && zero.sign == .minus)
        #expect(nan.isNaN)
    }

    /// The type allows a message to carry both, so a store keeps both.
    @Test(arguments: StoreKind.allCases)
    func aMessageWithBothCallsAndAResultKeepsBoth(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let result = ToolResult(
            callID: "id with \"quotes\" and /slashes/",
            toolName: "edit_file",
            content: "line one\nline two\n\ttabbed \\ émoji 🙂",
            isError: true,
            wasDenied: false
        )
        let message = ChatMessage(
            role: .tool,
            content: "shown text",
            createdAt: preciseDate(),
            toolCalls: [ToolSamples.call("nested", "search", ["regex": "a|b"])],
            toolResult: result
        )

        try await harness.store.append(message)

        #expect(try await harness.store.messages() == [message])
    }

    @Test(arguments: StoreKind.allCases)
    func updateReplacesToolCallsAndResultsInPlace(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        try await harness.store.updateChat(Chat(id: harness.chatID, createdAt: preciseDate(), updatedAt: preciseDate()))
        let question = ChatMessage(role: .user, content: "Do it", createdAt: preciseDate(1))
        // A response is appended empty and filled in as it streams; its calls arrive last.
        var answer = ChatMessage(role: .assistant, content: "", createdAt: preciseDate(2))
        var output = ChatMessage(role: .tool, content: "", createdAt: preciseDate(3))
        for message in [question, answer, output] {
            try await harness.store.append(message)
        }
        #expect(try await harness.store.messages() == [question, answer, output])

        answer.content = "Running it."
        answer.toolCalls = [ToolSamples.call("call-1", "run_command", ["command": "ls"])]
        try await harness.store.update(answer)
        output.toolResult = ToolResult(callID: "call-1", toolName: "run_command", content: "Exit status: 0\n")
        try await harness.store.update(output)
        #expect(try await harness.store.messages() == [question, answer, output])

        // Replaced by other calls and another result, then by none.
        answer.toolCalls = [
            ToolSamples.call("call-2", "list_files"),
            ToolSamples.call("call-3", "read_file", ["path": "a"]),
        ]
        output.toolResult = ToolResult(callID: "call-2", toolName: "list_files", content: "a\n", isError: true)
        try await harness.store.update(answer)
        try await harness.store.update(output)
        #expect(try await harness.store.messages() == [question, answer, output])

        answer.toolCalls = []
        output.toolResult = nil
        try await harness.store.update(answer)
        try await harness.store.update(output)
        #expect(try await harness.store.messages() == [question, answer, output])
        // Filling in a message is not activity that reorders the sidebar.
        #expect(try await harness.store.chat().updatedAt == preciseDate(3))
    }

    /// Regenerate and edit-and-resend cut a tool turn like any other messages.
    @Test(arguments: StoreKind.allCases)
    func removeMessagesCutsAToolTurn(kind: StoreKind) async throws {
        let harness = try await StoreHarness(kind)
        let turn = ToolSamples.turn()
        for message in turn {
            try await harness.store.append(message)
        }

        // From the second result: the calls and the first result stay.
        try await harness.store.removeMessages(startingAt: turn[3].id)
        #expect(try await harness.store.messages() == Array(turn[..<3]))

        // What is appended next continues from the cut.
        let retried = ChatMessage(
            role: .tool,
            content: "",
            createdAt: preciseDate(9),
            toolResult: ToolResult(callID: "call-2", toolName: "run_command", content: "Exit status: 0")
        )
        try await harness.store.append(retried)
        #expect(try await harness.store.messages() == Array(turn[..<3]) + [retried])

        // From the assistant message: its calls go with it.
        try await harness.store.removeMessages(startingAt: turn[1].id)
        #expect(try await harness.store.messages() == [turn[0]])
    }

    /// A tool chat's type and working folder are part of the chat, in every kind of store.
    @Test(arguments: StoreKind.allCases, [SessionType.agent])
    func sessionTypeAndWorkingFolderRoundTrip(kind: StoreKind, sessionType: SessionType) async throws {
        let harness = try await StoreHarness(kind)
        var chat = Chat(
            id: harness.chatID,
            title: "Fix the build",
            createdAt: preciseDate(),
            updatedAt: preciseDate(),
            sessionType: sessionType,
            workingDirectory: "/Users/someone/Projects/My App (v2)/émoji 🙂"
        )

        // Chosen when the chat starts, before its first message.
        try await harness.store.updateChat(chat)
        #expect(try await harness.store.chat() == chat)

        for message in ToolSamples.turn() {
            try await harness.store.append(message)
        }
        chat.updatedAt = preciseDate(5)
        let saved = try await harness.store.chat()
        #expect(saved == chat)
        #expect(saved.sessionType == sessionType)
        #expect(saved.workingDirectory == "/Users/someone/Projects/My App (v2)/émoji 🙂")
    }
}

/// What is specific to the database: the columns, their text, and what search looks at.
@Suite struct ToolMessageStorageTests {
    @Test func toolColumnsHoldTheDocumentedText() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        try await store.append(ChatMessage(role: .user, content: "Hello"))
        try await store.append(
            ChatMessage(
                role: .assistant,
                content: "",
                toolCalls: [
                    ToolSamples.call(
                        "call-1",
                        "read_file",
                        [
                            "path": "/tmp/notes.txt", "start_line": 3, "ratio": .double(2), "half": 0.5,
                            "all": true, "none": nil, "list": ["a", [:]], "limit": .double(.infinity),
                        ]
                    ),
                    ToolSamples.call("call-2", "list_files"),
                ]
            )
        )
        try await store.append(
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(
                    callID: "call-1",
                    toolName: "read_file",
                    content: "a/b \"c\"",
                    isError: true,
                    wasDenied: true
                )
            )
        )

        let rows = try RawDatabase.rows(
            disk.url,
            "SELECT role, tool_calls_json, tool_result_json FROM messages ORDER BY seq"
        )
        #expect(rows.count == 3)
        // A message with no tool activity stores NULL in both columns.
        #expect(rows[0] == ["user", nil, nil])
        // Keys sorted, every value's kind written out, slashes as they are.
        let arguments =
            #"{"all":{"bool":true},"half":{"double":0.5},"limit":{"double":"inf"},"#
            + #""list":{"array":[{"string":"a"},{"object":{}}]},"none":{"null":null},"#
            + #""path":{"string":"/tmp/notes.txt"},"ratio":{"double":2},"start_line":{"int":3}}"#
        let calls =
            #"[{"arguments":"# + arguments + #","id":"call-1","name":"read_file"},"#
            + #"{"arguments":{},"id":"call-2","name":"list_files"}]"#
        #expect(rows[1] == ["assistant", calls, nil])
        let result =
            #"{"call_id":"call-1","content":"a/b \"c\"","is_error":true,"tool_name":"read_file","was_denied":true}"#
        #expect(rows[2] == ["tool", nil, result])
    }

    /// A call to an MCP server's tool stores a `server` object beside the rest (M5). A call
    /// that has none is stored as it always was, to the letter.
    @Test func aCallsServerIsStoredAsTheDocumentedTextAndOnlyWhenThereIsOne() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let serverID = try #require(UUID(uuidString: "A0A1A2A3-A4A5-A6A7-A8A9-AAABACADAEAF"))
        let builtIn = ToolSamples.call("call-3", "read_file", ["path": "/tmp/notes.txt", "start_line": 3])
        try await store.append(
            ChatMessage(
                role: .assistant,
                content: "",
                toolCalls: [
                    ToolSamples.serverCall("call-1", serverID: serverID, serverName: "Notes/work", [:]),
                    ToolSamples.serverCall("call-2", serverID: serverID, toolName: "list", toolTitle: nil, [:]),
                    builtIn,
                ]
            )
        )
        try await store.append(ChatMessage(role: .assistant, content: "", toolCalls: [builtIn]))

        let rows = try RawDatabase.rows(disk.url, "SELECT tool_calls_json FROM messages ORDER BY seq")
        // The form M3 wrote, with no trace of the new key.
        let oldForm =
            #"{"arguments":{"path":{"string":"/tmp/notes.txt"},"start_line":{"int":3}},"#
            + #""id":"call-3","name":"read_file"}"#
        // Keys sorted; the identifier as a UUID string; `title` left out when there is none.
        let withTitle =
            #"{"arguments":{},"id":"call-1","name":"notes_search","server":{"id":"A0A1A2A3-A4A5-A6A7-A8A9-AAABACADAEAF","#
            + #""name":"Notes/work","title":"Search notes","tool":"search"}}"#
        let withoutTitle =
            #"{"arguments":{},"id":"call-2","name":"notes_search","server":{"id":"A0A1A2A3-A4A5-A6A7-A8A9-AAABACADAEAF","#
            + #""name":"Notes","tool":"list"}}"#
        #expect(rows == [["[\(withTitle),\(withoutTitle),\(oldForm)]"], ["[\(oldForm)]"]])
        #expect(rows[1][0]?.contains("server") == false)
    }

    /// A row written before M5 has no `server` key. Its calls read back as they were, with
    /// no server, and saving the message again writes the same text.
    @Test func callsStoredBeforeServersExistedReadBackWithNoServer() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let message = ChatMessage(role: .assistant, content: "Plain", createdAt: preciseDate())
        try await store.append(message)
        let stored =
            #"[{"arguments":{"path":{"string":"notes.txt"},"start_line":{"int":3}},"id":"call-1","name":"read_file"},"#
            + #"{"arguments":{},"id":"call-2","name":"list_files"}]"#
        try RawDatabase.execute(disk.url, "UPDATE messages SET tool_calls_json = '\(stored)'")

        let loaded = try #require(try await store.messages().first)

        var expected = message
        expected.toolCalls = [
            ToolSamples.call("call-1", "read_file", ["path": "notes.txt", "start_line": 3]),
            ToolSamples.call("call-2", "list_files"),
        ]
        #expect(loaded == expected)
        #expect(loaded.toolCalls.map(\.server) == [nil, nil])

        try await store.update(loaded)
        #expect(try RawDatabase.rows(disk.url, "SELECT tool_calls_json FROM messages") == [[stored]])
    }

    /// A `server` that is written out as nothing reads as none too.
    @Test func aStoredNullServerReadsAsNoServer() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        try await store.append(ChatMessage(role: .assistant, content: "Plain"))
        try RawDatabase.execute(
            disk.url,
            #"UPDATE messages SET tool_calls_json = '[{"arguments":{},"id":"call-1","name":"x","server":null}]'"#
        )

        #expect(try await store.messages().first?.toolCalls == [ToolSamples.call("call-1", "x")])
    }

    @Test func aChatsTypeAndFolderAreStoredAsDocumentedAndSurviveReopening() async throws {
        let directory = try TemporaryDirectory()
        let agentID = UUID()
        let toolsID = UUID()
        let turn = ToolSamples.turn()
        do {
            let database = try await AppDatabase.open(at: directory.databaseURL)
            let agent = database.chatLibrary.store(forChatID: agentID)
            try await agent.updateChat(Chat(id: agentID, sessionType: .agent, workingDirectory: "/work/agent"))
            for message in turn {
                try await agent.append(message)
            }
            let tools = database.chatLibrary.store(forChatID: toolsID)
            try await tools.updateChat(Chat(id: toolsID, sessionType: .agent, workingDirectory: "/work/tools"))
            try await tools.append(ChatMessage(role: .user, content: "Hello"))
        }
        #expect(
            try RawDatabase.rows(directory.databaseURL, "SELECT session_type, working_dir FROM chats ORDER BY 2") == [
                ["agent", "/work/agent"], ["agent", "/work/tools"],
            ]
        )

        // A relaunch: the whole tool turn, and the chat it belongs to, read back as saved.
        let reopened = try await AppDatabase.open(at: directory.databaseURL)

        let agent = reopened.chatLibrary.store(forChatID: agentID)
        #expect(try await agent.chat().sessionType == .agent)
        #expect(try await agent.chat().workingDirectory == "/work/agent")
        #expect(try await agent.messages() == turn)
        let tools = reopened.chatLibrary.store(forChatID: toolsID)
        #expect(try await tools.chat().sessionType == .agent)
        #expect(try await tools.chat().workingDirectory == "/work/tools")
    }

    /// Whatever the tool columns hold, a chat is never loaded with tool activity other than
    /// what was saved: text that is not in the stored form fails the load.
    @Test(arguments: [
        "not json",
        #"{"id":"call-1","name":"read_file","arguments":{}}"#,
        #"[{"id":"call-1","name":"read_file"}]"#,
        #"[{"id":"call-1","name":"read_file","arguments":{"path":"plain"}}]"#,
        #"[{"id":"call-1","name":"read_file","arguments":{"path":{"text":"unknown kind"}}}]"#,
        #"[{"id":"call-1","name":"read_file","arguments":{"path":{}}}]"#,
        #"[{"id":"call-1","name":"read_file","arguments":{"path":{"string":"a","int":1}}}]"#,
        #"[{"id":"call-1","name":"read_file","arguments":{"path":{"int":"three"}}}]"#,
        // A `server` that is not in the stored form (M5): not an object, its identifier
        // not a UUID, or a part missing.
        #"[{"id":"call-1","name":"notes_search","arguments":{},"server":"Notes"}]"#,
        #"[{"id":"call-1","name":"notes_search","arguments":{},"server":{"id":"7","name":"Notes","tool":"search"}}]"#,
        #"[{"id":"call-1","name":"notes_search","arguments":{},"server":{"name":"Notes","tool":"search"}}]"#,
        #"[{"id":"call-1","name":"notes_search","arguments":{},"server":{}}]"#,
    ])
    func toolCallsThatAreNotInTheStoredFormFailTheLoad(stored: String) async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let message = ChatMessage(role: .assistant, content: "", toolCalls: [ToolSamples.call()])
        try await store.append(message)
        #expect(try await store.messages() == [message])

        try RawDatabase.execute(
            disk.url,
            "UPDATE messages SET tool_calls_json = '\(stored)'"
        )

        await #expect(throws: DecodingError.self) {
            _ = try await store.messages()
        }
        // Nothing was changed by the failed load, and the chat can still be deleted.
        #expect(try RawDatabase.rows(disk.url, "SELECT tool_calls_json FROM messages") == [[stored]])
        try await disk.database.chatLibrary.deleteChat(try await store.chat().id)
        #expect(try disk.count("messages") == 0)
    }

    @Test(arguments: ["not json", "[]", #"{"call_id":"call-1","tool_name":"read_file","content":"x"}"#])
    func aToolResultThatIsNotInTheStoredFormFailsTheLoad(stored: String) async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        try await store.append(
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: "x")
            )
        )

        try RawDatabase.execute(disk.url, "UPDATE messages SET tool_result_json = '\(stored)'")

        await #expect(throws: DecodingError.self) {
            _ = try await store.messages()
        }
    }

    /// An empty list of calls reads as none, however it came to be stored.
    @Test func anEmptyStoredListReadsAsNoCalls() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        let message = ChatMessage(role: .assistant, content: "Plain")
        try await store.append(message)

        try RawDatabase.execute(disk.url, "UPDATE messages SET tool_calls_json = '[]'")

        #expect(try await store.messages() == [message])
    }

    // MARK: Search

    /// Search looks at what was said, not at what tools were given or returned.
    @Test func searchDoesNotLookAtToolActivity() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        let chatID = UUID()
        let store = library.store(forChatID: chatID)
        try await store.updateChat(Chat(id: chatID, title: "Fix the parser", workingDirectory: "/work/FOLDERNEEDLE"))
        try await store.append(ChatMessage(role: .user, content: "Please fix the USERNEEDLE bug"))
        try await store.append(
            ChatMessage(
                role: .assistant,
                content: "Reading the ASSISTANTNEEDLE file first.",
                thinking: "THINKINGNEEDLE",
                toolCalls: [
                    ToolSamples.call("CALLIDNEEDLE", "TOOLNAMENEEDLE", ["path": "ARGUMENTNEEDLE.swift"]),
                    ToolSamples.serverCall(
                        serverName: "SERVERNAMENEEDLE",
                        toolName: "SERVERTOOLNEEDLE",
                        toolTitle: "TOOLTITLENEEDLE"
                    ),
                ]
            )
        )
        try await store.append(
            ChatMessage(
                role: .tool,
                // The text a `.tool` message shows is the tool's output as well.
                content: "TOOLCONTENTNEEDLE",
                thinking: "TOOLTHINKINGNEEDLE",
                toolResult: ToolResult(callID: "CALLIDNEEDLE", toolName: "TOOLNAMENEEDLE", content: "RESULTNEEDLE")
            )
        )

        for found in ["parser", "USERNEEDLE", "ASSISTANTNEEDLE", "THINKINGNEEDLE", "needle", ""] {
            #expect(try await library.summaries(matching: found).map(\.id) == [chatID], "\(found)")
        }
        let notSearched = [
            "ARGUMENTNEEDLE", "CALLIDNEEDLE", "TOOLNAMENEEDLE", "RESULTNEEDLE", "TOOLCONTENTNEEDLE",
            "TOOLTHINKINGNEEDLE", "FOLDERNEEDLE", "read_file", "call_id", "arguments", "string",
            "SERVERNAMENEEDLE", "SERVERTOOLNEEDLE", "TOOLTITLENEEDLE", "notes_search", "server",
        ]
        for missed in notSearched {
            #expect(try await library.summaries(matching: missed).isEmpty, "\(missed)")
        }
    }

    /// A chat whose only messages are tool messages is still listed; it just cannot be
    /// found by their text.
    @Test func aChatOfOnlyToolMessagesIsListedButNotFoundByTheirText() async throws {
        let library = try AppDatabase.inMemory().chatLibrary
        let chatID = UUID()
        try await library.store(forChatID: chatID).append(ChatMessage(role: .tool, content: "ONLYTOOLNEEDLE"))

        #expect(try await library.summaries(matching: "").map(\.id) == [chatID])
        #expect(try await library.summaries(matching: "ONLYTOOLNEEDLE").isEmpty)
    }
}

/// Deleted tool arguments and results must be gone from the bytes on disk.
@Suite struct DeletedToolActivityTests {
    /// Distinctive text in every part of a tool call and a tool result.
    private static let markers = [
        "TOOL-CALLID-W6R2", "TOOL-NAME-W6R2", "TOOL-ARGKEY-W6R2", "TOOL-ARGUMENT-W6R2", "TOOL-NESTED-W6R2",
        "TOOL-RESULT-W6R2", "TOOL-OUTPUT-W6R2", "TOOL-RESULTNAME-W6R2", "TOOL-FOLDER-W6R2",
        "TOOL-SERVERNAME-W6R2", "TOOL-SERVERTOOL-W6R2", "TOOL-TITLE-W6R2",
    ]

    /// A call to an MCP server's tool, so the server's and the tool's names are deleted
    /// text like the rest.
    private static func calls(_ index: Int? = nil) -> [ToolCall] {
        let suffix = index.map { " \($0)" } ?? ""
        return [
            ToolCall(
                id: "TOOL-CALLID-W6R2" + suffix,
                name: "TOOL-NAME-W6R2",
                arguments: [
                    "path": .string("/tmp/TOOL-ARGUMENT-W6R2" + suffix),
                    "TOOL-ARGKEY-W6R2": ["deep": ["TOOL-NESTED-W6R2"]],
                ],
                server: ToolCallServer(
                    serverID: UUID(),
                    serverName: "TOOL-SERVERNAME-W6R2",
                    toolName: "TOOL-SERVERTOOL-W6R2",
                    toolTitle: "TOOL-TITLE-W6R2"
                )
            )
        ]
    }

    private static func result(_ index: Int? = nil) -> ToolResult {
        ToolResult(
            callID: "TOOL-CALLID-W6R2",
            toolName: "TOOL-RESULTNAME-W6R2",
            content: "TOOL-RESULT-W6R2" + (index.map { " \($0)" } ?? "")
        )
    }

    /// Saves a tool chat carrying every marker, large enough that deleting it frees pages.
    private func saveMarkedChat(in database: AppDatabase) async throws -> UUID {
        let chatID = UUID()
        let store = database.chatLibrary.store(forChatID: chatID)
        try await store.updateChat(
            Chat(id: chatID, sessionType: .agent, workingDirectory: "/tmp/TOOL-FOLDER-W6R2")
        )
        // Each row stays well under a page, so its markers are never split across pages.
        let filler = String(repeating: "lorem ipsum ", count: 30)
        for index in 0..<200 {
            try await store.append(ChatMessage(role: .assistant, content: filler, toolCalls: Self.calls(index)))
            try await store.append(
                ChatMessage(role: .tool, content: "TOOL-OUTPUT-W6R2 \(filler)", toolResult: Self.result(index))
            )
        }
        return chatID
    }

    @Test(arguments: DeletedTextTests.Deletion.allCases)
    func deletedChatsLeaveNoToolActivityInTheDatabaseOrItsSideFiles(deletion: DeletedTextTests.Deletion) async throws {
        let disk = try await DiskDatabase()
        let chatID = try await saveMarkedChat(in: disk.database)
        let survivor = ChatMessage(
            role: .tool,
            content: "",
            toolResult: ToolResult(callID: "kept", toolName: "read_file", content: "SURVIVOR-RESULT-D9F4")
        )
        try await disk.database.chatLibrary.store(forChatID: UUID()).append(survivor)
        // The scan can see tool activity: before deleting, every marker is in the file.
        for marker in Self.markers + ["SURVIVOR-RESULT-D9F4"] {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }
        let sizeBefore = try disk.directory.databaseFileSize()

        switch deletion {
        case .deleteChat: try await disk.database.chatLibrary.deleteChat(chatID)
        case .deleteAllChats: try await disk.database.eraser.deleteAllChats()
        case .deleteEverything: try await disk.database.eraser.deleteEverything()
        }

        for marker in Self.markers + ["W6R2"] {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try disk.directory.databaseFileSize() < sizeBefore / 4)
        let survivors = try disk.directory.filesContaining("SURVIVOR-RESULT-D9F4")
        #expect(survivors == (deletion == .deleteChat ? ["localagent.sqlite"] : []))
    }

    /// Regenerate and edit remove or replace rows without compacting. The old arguments and
    /// results must still be overwritten in the file straight away.
    @Test func removedAndReplacedToolActivityIsOverwrittenWithoutWaitingForCompaction() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.chatLibrary.store(forChatID: UUID())
        try await store.append(ChatMessage(role: .user, content: "Question"))
        var answer = ChatMessage(role: .assistant, content: "", toolCalls: Self.calls())
        try await store.append(answer)
        var output = ChatMessage(role: .tool, content: "", toolResult: Self.result())
        try await store.append(output)
        let removed = ChatMessage(
            role: .tool,
            content: "",
            toolCalls: [ToolSamples.call("x", "search", ["regex": "REMOVED-ARGUMENT-T5B8"])],
            toolResult: ToolResult(callID: "x", toolName: "search", content: "REMOVED-RESULT-T5B8")
        )
        try await store.append(removed)
        let stored = [
            "TOOL-CALLID-W6R2", "TOOL-NAME-W6R2", "TOOL-ARGKEY-W6R2", "TOOL-ARGUMENT-W6R2", "TOOL-NESTED-W6R2",
            "TOOL-RESULT-W6R2", "TOOL-RESULTNAME-W6R2", "REMOVED-ARGUMENT-T5B8", "REMOVED-RESULT-T5B8",
        ]
        for marker in stored {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }

        try await store.removeMessages(startingAt: removed.id)
        answer.toolCalls = [ToolSamples.call("call-9", "list_files")]
        try await store.update(answer)
        output.toolResult = ToolResult(callID: "call-9", toolName: "list_files", content: "Replaced")
        try await store.update(output)

        for marker in stored + ["W6R2", "T5B8"] {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try await store.messages().map(\.toolCalls.count) == [0, 1, 0])
        #expect(try disk.directory.filesContaining("Replaced") == ["localagent.sqlite"])
    }
}
