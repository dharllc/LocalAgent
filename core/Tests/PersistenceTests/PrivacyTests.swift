import AppCore
import Foundation
import Persistence
import Testing

/// The tests docs/spec/privacy-and-storage.md requires ("Tests that must exist"), at the
/// level of this module. They read the database file directly, not through the module.
@Suite struct PrivacyTests {
    @Test func anAnonymousExchangeLeavesNothingAboutTheConversationOnDisk() async throws {
        let disk = try await DiskDatabase()
        // A persisted chat in the same database, so the baseline is not an empty file and
        // the byte scan is shown to find text that really is stored.
        try await disk.database.chatLibrary.store(forChatID: UUID()).append(
            ChatMessage(role: .user, content: "PERSISTED-CONTROL-H2V6")
        )
        #expect(try disk.directory.filesContaining("PERSISTED-CONTROL-H2V6") == ["localagent.sqlite"])
        #expect(try disk.count("chats") == 1)
        #expect(try disk.count("messages") == 1)
        #expect(try disk.count("generations") == 0)

        // The anonymous exchange: a configured chat, a question, a streamed answer, and
        // the one thing allowed to reach disk, a metrics row.
        let record = sampleRecord(anonymous: true)
        let chat = Chat(
            title: "ANON-TITLE-R5N8",
            modelRef: ModelRef(sourceFolder: "/models", repoID: "mlx-community/Example-7B-8bit", revision: "abc123"),
            systemPrompt: "ANON-PROMPT-R5N8",
            workingDirectory: "/tmp/ANON-FOLDER-R5N8"
        )
        let store = InMemoryChatStore(chat: chat)
        try await store.updateChat(chat)
        let question = ChatMessage(role: .user, content: "ANON-QUESTION-R5N8")
        try await store.append(question)
        var answer = ChatMessage(role: .assistant, content: "ANON-PARTIAL-R5N8")
        try await store.append(answer)
        answer.content = "ANON-ANSWER-R5N8"
        answer.thinking = "ANON-THINKING-R5N8"
        answer.status = .interrupted
        answer.errorDescription = "ANON-ERROR-R5N8"
        answer.generationID = record.id
        answer.metrics = record.metrics
        try await store.update(answer)
        try await disk.database.metrics.record(record)
        #expect(store.privacyMode == .anonymous)
        // The in-memory store holds the whole exchange, metrics included, as given.
        #expect(await store.messages() == [question, answer])

        // No new rows in `chats` or `messages`; exactly one new metrics row.
        #expect(try disk.count("chats") == 1)
        #expect(try disk.count("messages") == 1)
        #expect(try disk.count("generations") == 1)
        #expect(
            try RawDatabase.rows(disk.url, "SELECT anonymous, model_ref FROM generations") == [
                ["1", "mlx-community/Example-7B-8bit@abc123"]
            ]
        )
        // The row is the documented values and nothing else. A plain chat in a window:
        // no tools, no calls, no images.
        try await GenerationsTable.expectOnly([record], in: disk)
        #expect(
            try RawDatabase.rows(
                disk.url,
                "SELECT tools_offered, tool_calls, tool_calls_rejected, images, origin FROM generations"
            ) == [["0", "0", "0", "0", "window"]]
        )
        // No message points at the anonymous response's metrics row.
        #expect(
            try RawDatabase.rows(disk.url, "SELECT COUNT(*) FROM messages WHERE generation_id IS NOT NULL") == [["0"]]
        )
        // None of the text is in the bytes of the database or of any file beside it.
        let markers = [
            "ANON-TITLE-R5N8", "ANON-PROMPT-R5N8", "ANON-FOLDER-R5N8", "ANON-QUESTION-R5N8", "ANON-PARTIAL-R5N8",
            "ANON-ANSWER-R5N8", "ANON-THINKING-R5N8", "ANON-ERROR-R5N8", "R5N8",
        ]
        for marker in markers {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        #expect(try disk.directory.filesContaining("PERSISTED-CONTROL-H2V6") == ["localagent.sqlite"])
    }

    @Test func theGenerationsTableHasExactlyTheDocumentedColumnsAndNoChatReference() async throws {
        let disk = try await DiskDatabase()
        try await disk.database.metrics.record(sampleRecord(anonymous: true))

        // The column table in docs/spec/analytics.md, in order. Adding a column means
        // changing the spec and this list together, and it must not refer to a chat or
        // hold its text. The last five are the counts and the origin, added by
        // `generations-counts-and-origin`; before that the table had the first nineteen.
        #expect(
            try RawDatabase.columns(disk.url, table: "generations") == [
                "id", "created_at", "model_ref", "engine_version", "quantization", "anonymous", "prompt_tokens",
                "prompt_tokens_cached", "output_tokens", "load_ms", "ttft_ms", "prompt_ms", "generation_ms",
                "prompt_tps",
                "generation_tps", "peak_memory_bytes", "stop_reason", "context_window", "app_version",
                "tools_offered", "tool_calls", "tool_calls_rejected", "images", "origin",
            ]
        )
        #expect(try RawDatabase.columns(disk.url, table: "generations") == GenerationsTable.columns)
        // No foreign key from it, and none to it from any table.
        #expect(try RawDatabase.foreignKeyTargets(disk.url, table: "generations").isEmpty)
        let tables = try RawDatabase.rows(disk.url, "SELECT name FROM sqlite_master WHERE type = 'table'")
            .map { try #require($0[0]) }
        for table in tables {
            #expect(try !RawDatabase.foreignKeyTargets(disk.url, table: table).contains("generations"), "\(table)")
        }
    }

    /// M3 added tool calls, tool results and folder permissions to the database, M5 MCP
    /// servers and their tools' permissions, and M6 attachments. None of it may reach the
    /// metrics table, which anonymous chats write to. What the table does have about tools and images is how
    /// many: four counts, and one fixed word for where a response was asked for.
    @Test func theGenerationsTableKnowsNothingOfChatsToolsFoldersOrServers() async throws {
        let disk = try await DiskDatabase()

        let columns = try RawDatabase.columns(disk.url, table: "generations")
        #expect(columns.count == 24)
        // No column is named after a conversation, or after anything a tool call is made of
        // besides the fact that there was one: no name, server, argument or result, and no
        // file, folder or path.
        let forbidden = [
            "chat", "message", "conversation", "result", "argument", "name", "server", "mcp", "folder", "dir",
            "path", "content", "title", "attachment", "file", "media", "blob", "json", "command", "environment",
            "permission",
        ]
        for word in forbidden {
            #expect(!columns.contains { $0.contains(word) }, "a generations column mentions \(word)")
        }
        // The columns that do mention tools or images are exactly the four counts.
        let about = columns.filter { column in
            ["tool", "call", "image"].contains { column.contains($0) }
        }
        #expect(about == ["tools_offered", "tool_calls", "tool_calls_rejected", "images"])

        // Every column as it is declared: its type, whether it may be empty, its default.
        // The counts are integers that default to 0 and the origin is text that defaults
        // to `window`, which is what a row written before they existed reads as.
        let declared = try RawDatabase.rows(
            disk.url,
            "SELECT name, type, \"notnull\", dflt_value FROM pragma_table_info('generations')"
        )
        #expect(
            declared == [
                ["id", "BLOB", "1", nil], ["created_at", "DOUBLE", "1", nil], ["model_ref", "TEXT", "1", nil],
                ["engine_version", "TEXT", "1", nil], ["quantization", "TEXT", "0", nil],
                ["anonymous", "BOOLEAN", "1", nil], ["prompt_tokens", "INTEGER", "1", nil],
                ["prompt_tokens_cached", "INTEGER", "1", nil], ["output_tokens", "INTEGER", "1", nil],
                ["load_ms", "DOUBLE", "0", nil], ["ttft_ms", "DOUBLE", "0", nil], ["prompt_ms", "DOUBLE", "0", nil],
                ["generation_ms", "DOUBLE", "1", nil], ["prompt_tps", "DOUBLE", "0", nil],
                ["generation_tps", "DOUBLE", "0", nil], ["peak_memory_bytes", "INTEGER", "0", nil],
                ["stop_reason", "TEXT", "1", nil], ["context_window", "INTEGER", "0", nil],
                ["app_version", "TEXT", "1", nil], ["tools_offered", "INTEGER", "1", "0"],
                ["tool_calls", "INTEGER", "1", "0"], ["tool_calls_rejected", "INTEGER", "1", "0"],
                ["images", "INTEGER", "1", "0"], ["origin", "TEXT", "1", "'window'"],
            ]
        )
        // The only columns that can hold text are the model, the versions, the quantization
        // and the two fixed words. None of the columns about tools or images is one.
        let textual = declared.filter { $0[1] == "TEXT" }.compactMap { $0[0] }
        #expect(Set(textual) == GenerationsTable.textColumns)
        #expect(Set(textual).isDisjoint(with: about))

        // The table as M1 created it with the five columns added, to the letter: that one
        // migration is the only thing that has touched it since.
        let created = try #require(
            try RawDatabase.rows(disk.url, "SELECT sql FROM sqlite_master WHERE name = 'generations'").first?.first
                ?? nil
        )
        let added =
            #", "tools_offered" INTEGER NOT NULL DEFAULT 0, "tool_calls" INTEGER NOT NULL DEFAULT 0, "#
            + #""tool_calls_rejected" INTEGER NOT NULL DEFAULT 0, "images" INTEGER NOT NULL DEFAULT 0, "#
            + #""origin" TEXT NOT NULL DEFAULT 'window')"#
        #expect(created.hasSuffix(added))
        #expect(ChatSettingsStorageTests.m1Database.contains(created.dropLast(added.count) + ");"))
        // Its only indexes are the two on the model and the time (and the primary key's).
        #expect(
            try RawDatabase.rows(disk.url, "SELECT name FROM pragma_index_list('generations') ORDER BY name") == [
                ["generations_on_created_at"], ["generations_on_model_ref"], ["sqlite_autoindex_generations_1"],
            ]
        )
        // No trigger or view anywhere could copy something into it.
        #expect(
            try RawDatabase.rows(disk.url, "SELECT name FROM sqlite_master WHERE type IN ('trigger', 'view')").isEmpty
        )
    }

    /// Foreign keys tie a chat's own parts to the chat and nothing else: a message to its
    /// chat, and (M6) an attachment to its message. Each deletes the part with its owner.
    @Test func foreignKeysRunOnlyFromAChatsPartsToTheChat() async throws {
        let disk = try await DiskDatabase()

        let tables = try RawDatabase.rows(disk.url, "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
            .map { try #require($0[0]) }
        #expect(
            tables == [
                "chats", "folder_permissions", "generations", "grdb_migrations", "mcp_tool_permissions",
                "message_attachments", "messages", "model_settings", "tool_runs",
            ]
        )
        // In particular `generations` has no foreign key and nothing has one to it: deleting
        // analytics cannot cascade into messages, and a metrics row cannot be traced by
        // constraint. And a folder permission is tied to no chat, nor a chat to a permission.
        // The same goes for an MCP server (M5) and for a tool's permission, which is not
        // tied to its server by constraint either.
        let expected = ["messages": ["chats"], "message_attachments": ["messages"]]
        for table in tables {
            let targets = try RawDatabase.foreignKeyTargets(disk.url, table: table)
            #expect(targets == expected[table, default: []], "\(table)")
        }
        #expect(
            try RawDatabase.rows(
                disk.url,
                """
                SELECT m.name, f."table", f.on_delete FROM sqlite_master m, pragma_foreign_key_list(m.name) f
                WHERE m.type = 'table' ORDER BY m.name
                """
            ) == [["message_attachments", "messages", "CASCADE"], ["messages", "chats", "CASCADE"]]
        )
    }

    /// The settings tables are not conversations (M2, M3, M5): none of them has a column
    /// that could refer to a chat or a message, so nothing in them can be traced to one.
    @Test func noSettingsTableRefersToAChat() async throws {
        let disk = try await DiskDatabase()

        let expected = [
            "model_settings": ["model_key", "settings_json"],
            "folder_permissions": ["working_dir", "mode"],
            "mcp_tool_permissions": ["server_id", "tool_name", "mode"],
        ]
        for (table, columns) in expected {
            #expect(try RawDatabase.columns(disk.url, table: table) == columns, "\(table)")
            for word in ["chat", "message", "generation"] {
                #expect(!columns.contains { $0.contains(word) }, "a \(table) column mentions \(word)")
            }
            #expect(try RawDatabase.foreignKeyTargets(disk.url, table: table).isEmpty, "\(table)")
        }
        // And nothing refers to them by constraint: no foreign key anywhere points at one.
        let targets = try RawDatabase.rows(
            disk.url,
            """
            SELECT f."table" FROM sqlite_master AS m, pragma_foreign_key_list(m.name) AS f
            WHERE m.type = 'table'
            """
        ).map { try #require($0[0]) }
        #expect(!targets.isEmpty)
        #expect(targets.allSatisfy { expected[$0] == nil })
    }

    /// An anonymous tool session: the calls the model made, what the tools returned, the
    /// working folder, and "always allow" given in the chat. None of it may reach the disk.
    @Test func anAnonymousToolSessionLeavesNothingOnDisk() async throws {
        let disk = try await DiskDatabase()
        // A persisted tool chat and a saved permission in the same database, so the byte
        // scan is shown to find tool activity and folder paths that really are stored.
        let controlID = UUID()
        let control = disk.database.chatLibrary.store(forChatID: controlID)
        try await control.updateChat(
            Chat(id: controlID, sessionType: .agent, workingDirectory: "/work/CONTROL-FOLDER-N6Y1")
        )
        try await control.append(
            ChatMessage(
                role: .assistant,
                content: "",
                toolCalls: [
                    ToolCall(
                        id: "CONTROL-CALLID-N6Y1",
                        name: "write_file",
                        arguments: ["path": "CONTROL-ARGUMENT-N6Y1.txt", "content": ["CONTROL-NESTED-N6Y1"]]
                    )
                ]
            )
        )
        try await control.append(
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(
                    callID: "CONTROL-CALLID-N6Y1",
                    toolName: "write_file",
                    content: "CONTROL-RESULT-N6Y1"
                )
            )
        )
        try await disk.database.permissions.setPermissionMode(
            .alwaysAllow,
            forWorkingFolder: "/work/CONTROL-GRANTED-N6Y1"
        )
        let controls = [
            "CONTROL-FOLDER-N6Y1", "CONTROL-CALLID-N6Y1", "CONTROL-ARGUMENT-N6Y1", "CONTROL-NESTED-N6Y1",
            "CONTROL-RESULT-N6Y1", "CONTROL-GRANTED-N6Y1",
        ]
        for marker in controls {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }
        let before = try ["chats", "messages", "folder_permissions", "generations"].map(disk.count)
        #expect(before == [1, 2, 1, 0])

        // The anonymous session, in a folder a persisted chat has not granted and in the
        // one it has. Its store is the in-memory one, which is all it is given: there is
        // no call here that could save its "always allow", because an anonymous session
        // keeps that in memory and never uses the database's permission store.
        let folder = "/work/ANON-FOLDER-T3M8"
        let chat = Chat(title: "ANON-TITLE-T3M8", sessionType: .agent, workingDirectory: folder)
        let store = InMemoryChatStore(chat: chat)
        let calls = [
            ToolCall(
                id: "ANON-CALLID-T3M8",
                name: "ANON-TOOLNAME-T3M8",
                arguments: [
                    "path": "ANON-ARGUMENT-T3M8/secret.txt",
                    "ANON-ARGKEY-T3M8": ["deep": ["ANON-NESTED-T3M8", 7, .double(0.5)]],
                    "command": .string("cat \(folder)/ANON-COMMAND-T3M8"),
                ]
            ),
            ToolCall(id: "ANON-SECOND-T3M8", name: "run_command", arguments: ["command": "rm -rf ANON-DENIED-T3M8"]),
            // A tool of an MCP server: the server's name, the tool's own name and its title.
            ToolCall(
                id: "ANON-THIRD-T3M8",
                name: "ANON-SERVER-T3M8__ANON-SERVERTOOL-T3M8",
                arguments: ["query": "ANON-QUERY-T3M8"],
                server: ToolCallServer(
                    serverID: UUID(),
                    serverName: "ANON-SERVER-T3M8",
                    toolName: "ANON-SERVERTOOL-T3M8",
                    toolTitle: "ANON-TOOLTITLE-T3M8"
                )
            ),
        ]
        // The response's metrics say that it was offered six tools, made two calls and
        // wrote one the engine refused. Counts are all a row may say about tools.
        let record = sampleRecord(anonymous: true, toolsOffered: 6, toolCalls: 2, toolCallsRejected: 1)
        let exchange = [
            ChatMessage(role: .user, content: "ANON-QUESTION-T3M8"),
            ChatMessage(
                role: .assistant,
                content: "ANON-ANSWER-T3M8",
                thinking: "ANON-THINKING-T3M8",
                generationID: record.id,
                metrics: record.metrics,
                toolCalls: calls
            ),
            ChatMessage(
                role: .tool,
                content: "ANON-TOOLTEXT-T3M8",
                toolResult: ToolResult(
                    callID: "ANON-CALLID-T3M8",
                    toolName: "ANON-TOOLNAME-T3M8",
                    content: "ANON-RESULT-T3M8 the contents of a private file"
                )
            ),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(
                    callID: "ANON-SECOND-T3M8",
                    toolName: "run_command",
                    content: "ANON-DENIAL-T3M8",
                    isError: true,
                    wasDenied: true
                )
            ),
        ]
        for message in exchange {
            try await store.append(message)
        }
        // A result filled in after the fact, a cut, and a chat that changes folder: every
        // way the store is written to.
        var replaced = exchange[3]
        replaced.toolResult?.content = "ANON-REPLACED-T3M8"
        try await store.update(replaced)
        try await store.removeMessages(startingAt: replaced.id)
        try await store.append(replaced)
        var moved = chat
        moved.workingDirectory = "/work/CONTROL-GRANTED-N6Y1/ANON-SUBFOLDER-T3M8"
        try await store.updateChat(moved)
        // The one thing allowed to reach disk: the response's row, and a row for each of
        // its tool calls that says what kind of tool it was, how the call ended and how
        // long the tool ran. The kind is all that is taken from a call.
        try await disk.database.metrics.record(record)
        let runs = [
            ToolRunRecord(
                createdAt: preciseDate(1),
                run: ToolRun(kind: ToolRunKind(calls[0]), outcome: .malformed),
                anonymous: true,
                appVersion: "0.1.0"
            ),
            ToolRunRecord(
                createdAt: preciseDate(2),
                run: ToolRun(kind: ToolRunKind(calls[1]), outcome: .denied),
                anonymous: true,
                appVersion: "0.1.0"
            ),
            ToolRunRecord(
                createdAt: preciseDate(3),
                run: ToolRun(kind: ToolRunKind(calls[2]), outcome: .done, durationMs: 812.5),
                anonymous: true,
                appVersion: "0.1.0"
            ),
        ]
        for run in runs {
            try await disk.database.metrics.record(run)
        }

        // The in-memory store holds all of it, exactly as given.
        #expect(await store.messages() == Array(exchange[..<3]) + [replaced])
        #expect(await store.chat().workingDirectory == "/work/CONTROL-GRANTED-N6Y1/ANON-SUBFOLDER-T3M8")

        // No new rows anywhere but the one metrics row, which no message points at.
        let after = try ["chats", "messages", "folder_permissions", "generations"].map(disk.count)
        #expect(after == [1, 2, 1, 1])
        #expect(
            try RawDatabase.rows(disk.url, "SELECT working_dir FROM folder_permissions") == [
                ["/work/CONTROL-GRANTED-N6Y1"]
            ]
        )
        #expect(try await disk.database.permissions.permissionMode(forWorkingFolder: folder) == .ask)
        #expect(
            try RawDatabase.rows(disk.url, "SELECT COUNT(*) FROM messages WHERE generation_id IS NOT NULL") == [["0"]]
        )
        // The metrics row is the documented values and nothing else: the three counts say
        // how many, and are whole numbers.
        try await GenerationsTable.expectOnly([record], in: disk)
        #expect(
            try RawDatabase.rows(
                disk.url,
                "SELECT tools_offered, tool_calls, tool_calls_rejected, images, origin FROM generations"
            ) == [["6", "2", "1", "0", "window"]]
        )
        // The tool calls' rows: a made-up tool is `unknown`, a built-in tool is its own
        // name, and a server's tool is `mcp`, whichever server and whichever tool.
        #expect(try await disk.database.metrics.allToolRuns() == runs)
        #expect(
            try RawDatabase.rows(
                disk.url,
                "SELECT kind, outcome, duration_ms, anonymous, app_version FROM tool_runs ORDER BY created_at"
            ) == [
                ["unknown", "malformed", nil, "1", "0.1.0"],
                ["run_command", "denied", nil, "1", "0.1.0"],
                ["mcp", "done", "812.5", "1", "0.1.0"],
            ]
        )
        #expect(try RawDatabase.columns(disk.url, table: "tool_runs").count == 7)
        // None of the tool names, arguments, results or folder paths is in the bytes of
        // the database or of any file beside it: not the name the model made up, and not
        // the server's name, its tool's name or its tool's title.
        let markers = [
            "ANON-FOLDER-T3M8", "ANON-TITLE-T3M8", "ANON-CALLID-T3M8", "ANON-TOOLNAME-T3M8", "ANON-ARGUMENT-T3M8",
            "ANON-ARGKEY-T3M8", "ANON-NESTED-T3M8", "ANON-COMMAND-T3M8", "ANON-SECOND-T3M8", "ANON-DENIED-T3M8",
            "ANON-QUESTION-T3M8", "ANON-ANSWER-T3M8", "ANON-THINKING-T3M8", "ANON-TOOLTEXT-T3M8", "ANON-RESULT-T3M8",
            "ANON-DENIAL-T3M8", "ANON-REPLACED-T3M8", "ANON-SUBFOLDER-T3M8", "ANON-SERVER-T3M8",
            "ANON-SERVERTOOL-T3M8", "ANON-TOOLTITLE-T3M8", "ANON-QUERY-T3M8", "T3M8",
        ]
        for marker in markers {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(try disk.directory.fileNames() == ["localagent.sqlite"])
        for marker in controls {
            #expect(try disk.directory.filesContaining(marker) == ["localagent.sqlite"], "\(marker)")
        }
    }

    /// An anonymous chat that uses MCP servers (M5): which servers are switched on in it,
    /// and for each call which server's tool it was for. It reads the saved servers like
    /// any other chat and writes nothing about itself: no chat, no message, no server row
    /// and no tool permission.
    @Test func anAnonymousChatsServersAndTheirCallsLeaveNothingOnDisk() async throws {
        let disk = try await DiskDatabase()
        // A saved server, a tool of it set to "always allow", and a persisted chat that
        // used it, so the byte scan is shown to find all of that when it is stored.
        let server = MCPServerConfiguration(
            name: "CONTROL-SERVERNAME-E5G2",
            command: "CONTROL-COMMAND-E5G2",
            environment: ["API_KEY": "CONTROL-SECRET-E5G2"]
        )
        let servers = ServerFileStore(
            fileURL: disk.url.deletingLastPathComponent().appending(path: "mcp.json"),
            permissions: disk.database.toolPermissions
        )
        try await servers.saveServer(server)
        try await disk.database.toolPermissions.setPermissionMode(
            .alwaysAllow,
            forTool: MCPToolDescriptor.ID(serverID: server.id, name: "CONTROL-PERMITTED-E5G2")
        )
        let controlID = UUID()
        let control = disk.database.chatLibrary.store(forChatID: controlID)
        try await control.updateChat(
            Chat(
                id: controlID,
                sessionType: .agent,
                servers: [ChatServer(id: server.id, name: "CONTROL-CHATSERVER-E5G2")]
            )
        )
        try await control.append(
            ChatMessage(
                role: .assistant,
                content: "",
                toolCalls: [
                    ToolSamples.serverCall(
                        serverID: server.id,
                        serverName: "CONTROL-CALLSERVER-E5G2",
                        toolName: "CONTROL-CALLTOOL-E5G2",
                        toolTitle: "CONTROL-CALLTITLE-E5G2"
                    )
                ]
            )
        )
        let controls = [
            "CONTROL-SERVERNAME-E5G2", "CONTROL-COMMAND-E5G2", "CONTROL-SECRET-E5G2", "CONTROL-PERMITTED-E5G2",
            "CONTROL-CHATSERVER-E5G2", "CONTROL-CALLSERVER-E5G2", "CONTROL-CALLTOOL-E5G2", "CONTROL-CALLTITLE-E5G2",
        ]
        for marker in controls {
            // In the database, or for the server itself in the servers file beside it.
            #expect(try !disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        let tables = ["chats", "messages", "mcp_tool_permissions", "generations"]
        #expect(try tables.map(disk.count) == [1, 1, 1, 0])

        // The anonymous chat, with the saved server switched on under the name it had
        // then. Its store is the in-memory one, which is all it is given. There is no call
        // here that could save its "always allow": an anonymous session keeps that in
        // memory and never uses the database's store.
        let chat = Chat(
            title: "ANON-TITLE-U7P4",
            sessionType: .agent,
            servers: [ChatServer(id: server.id, name: "ANON-CHATSERVER-U7P4")]
        )
        let store = InMemoryChatStore(chat: chat)
        let anonymousTool = MCPToolDescriptor.ID(serverID: server.id, name: "ANON-CALLTOOL-U7P4")
        var answer = ChatMessage(
            role: .assistant,
            content: "ANON-ANSWER-U7P4",
            toolCalls: [
                ToolSamples.serverCall(
                    "ANON-CALLID-U7P4",
                    serverID: server.id,
                    serverName: "ANON-CALLSERVER-U7P4",
                    toolName: anonymousTool.name,
                    toolTitle: "ANON-CALLTITLE-U7P4",
                    ["query": "ANON-ARGUMENT-U7P4"]
                )
            ]
        )
        try await store.append(ChatMessage(role: .user, content: "ANON-QUESTION-U7P4"))
        try await store.append(answer)
        answer.toolCalls[0].server?.toolTitle = "ANON-RETITLED-U7P4"
        try await store.update(answer)
        var changed = chat
        changed.servers = [
            ChatServer(id: server.id, name: "ANON-CHATSERVER-U7P4"), ChatServer(id: UUID(), name: "ANON-SECOND-U7P4"),
        ]
        try await store.updateChat(changed)

        // The in-memory store holds it, exactly as given.
        #expect(await store.chat() == changed)
        #expect(await store.messages().last == answer)

        // No new rows anywhere, and the saved server and its permissions are as they were.
        #expect(try tables.map(disk.count) == [1, 1, 1, 0])
        #expect(await servers.servers() == [server])
        #expect(try await disk.database.toolPermissions.permissionMode(forTool: anonymousTool) == .ask)
        #expect(
            try await disk.database.toolPermissions.toolsWithAlwaysAllow().map(\.name) == ["CONTROL-PERMITTED-E5G2"]
        )
        let markers = [
            "ANON-TITLE-U7P4", "ANON-CHATSERVER-U7P4", "ANON-CALLTOOL-U7P4", "ANON-ANSWER-U7P4", "ANON-CALLID-U7P4",
            "ANON-CALLSERVER-U7P4", "ANON-CALLTITLE-U7P4", "ANON-ARGUMENT-U7P4", "ANON-QUESTION-U7P4",
            "ANON-RETITLED-U7P4", "ANON-SECOND-U7P4", "U7P4",
        ]
        for marker in markers {
            #expect(try disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
        // The database, and the servers file the control wrote.
        #expect(try disk.directory.fileNames().sorted() == ["localagent.sqlite", "mcp.json"])
        for marker in controls {
            #expect(try !disk.directory.filesContaining(marker).isEmpty, "\(marker)")
        }
    }

    @Test func theInMemoryStoreCannotReachADatabaseOrAFile() throws {
        let sourceURL = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Persistence/InMemoryChatStore.swift", directoryHint: .notDirectory)
        let code = try String(contentsOf: sourceURL, encoding: .utf8)
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        #expect(code.contains { $0.hasPrefix("public actor InMemoryChatStore") })

        // Its imports give it AppCore's plain value types and the UUID type, and nothing
        // else: no database module, and not the part of Foundation that does I/O.
        let imports = code.filter { $0.split(separator: " ").contains("import") }
        #expect(imports == ["import AppCore", "import struct Foundation.UUID"])

        // Crude, but it pins the invariant against a later edit.
        let forbidden = [
            "GRDB", "Database", "SQLite", "FileManager", "FileHandle", "URL", "Data", "write", "UserDefaults", "Logger",
            "print", "NSLog", "Persist",
        ]
        for word in forbidden {
            #expect(!code.contains { $0.contains(word) }, "InMemoryChatStore.swift mentions \(word)")
        }
    }
}
