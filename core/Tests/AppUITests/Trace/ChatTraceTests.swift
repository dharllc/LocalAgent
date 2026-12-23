import AppCore
import Foundation
import Persistence
import Testing

@testable import AppUI

/// A saved chat as a trace: the `localagent-trace` format of docs/spec/trace-export.md,
/// "The format". Every chat here is made up for the test.
@Suite("Trace format", .hangBackstop)
struct ChatTraceTests {
    static let start = Date(timeIntervalSince1970: 1_797_000_000)
    static let context = TraceContext(
        exportedAt: Date(timeIntervalSince1970: 1_797_100_000.25),
        appVersion: "1.2.3",
        isWorking: false
    )

    static func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    static func record(_ id: UUID, model: String = "mlx-community/Example-7B-4bit@abc123") -> GenerationRecord {
        GenerationRecord(
            id: id,
            createdAt: at(100),
            modelRef: model,
            engineVersion: "0.30.1",
            quantization: "4bit",
            anonymous: false,
            metrics: GenerationMetrics(
                promptTokens: 5_120,
                promptTokensCached: 4_800,
                outputTokens: 212,
                loadMs: 2_100.5,
                ttftMs: 420.25,
                promptMs: 380.5,
                generationMs: 4_100.75,
                promptTPS: 841.5,
                generationTPS: 51.75,
                peakMemoryBytes: 21_474_836_480,
                stopReason: .end,
                contextWindow: 32_768,
                toolsOffered: 9,
                toolCalls: 1,
                toolCallsRejected: 0,
                images: 1
            ),
            appVersion: "1.2.0"
        )
    }

    /// An agent run: a question with a text file and an image, a call to a built-in tool
    /// and its result, a call to a server's tool that failed, a refused call, and the
    /// answer, whose metrics were deleted.
    struct AgentRun {
        let chat: Chat
        let messages: [ChatMessage]
        let generations: [UUID: GenerationRecord]
        var source: ChatTraceSource { ChatTraceSource(chat: chat, messages: messages, generations: generations) }

        static let thinking = "REASONING-7Q: read the parser before changing it"
        static let picture = Data((0..<64).map { UInt8($0) })

        init(contextStart: Int? = 3) {
            let (first, second) = (UUID(), UUID())
            let image = Attachment(
                kind: .image,
                fileName: "screen.png",
                data: Self.picture,
                mediaType: "image/png",
                byteCount: 64
            )
            let notes = Attachment(
                kind: .text,
                fileName: "notes.txt",
                text: "see /Users/tester/app/notes",
                byteCount: 27
            )
            let made = Attachment(
                kind: .image,
                fileName: "image.png",
                data: Self.picture,
                mediaType: "image/png",
                byteCount: 64,
                isHidden: true
            )
            let messages = [
                ChatMessage(
                    role: .user,
                    content: "Fix the parser. My key is OPENAI_API_KEY=" + "abcdef123456",
                    createdAt: ChatTraceTests.at(1),
                    attachments: [notes, image]
                ),
                ChatMessage(
                    role: .assistant,
                    content: "Reading it first.",
                    thinking: Self.thinking,
                    createdAt: ChatTraceTests.at(2),
                    generationID: first,
                    toolCalls: [
                        ToolCall(
                            id: "call-1",
                            name: "read_file",
                            arguments: ["path": "/Users/tester/app/Parser.swift", "limit": 40]
                        )
                    ]
                ),
                ChatMessage(
                    role: .tool,
                    content: "1\timport Foundation",
                    createdAt: ChatTraceTests.at(3),
                    toolResult: ToolResult(
                        callID: "call-1",
                        toolName: "read_file",
                        content: "1\timport Foundation",
                        durationMs: 41.5
                    )
                ),
                ChatMessage(
                    role: .assistant,
                    content: "",
                    createdAt: ChatTraceTests.at(4),
                    generationID: second,
                    toolCalls: [
                        ToolCall(
                            id: "call-2",
                            name: "notes__search",
                            arguments: ["query": "parser"],
                            server: ToolCallServer(
                                serverID: UUID(),
                                serverName: "Notes",
                                toolName: "search",
                                toolTitle: "Search notes"
                            )
                        ),
                        ToolCall(id: "call-3", name: "generate_image"),
                    ]
                ),
                ChatMessage(
                    role: .tool,
                    content: "The server did not answer.",
                    createdAt: ChatTraceTests.at(5),
                    toolResult: ToolResult(
                        callID: "call-2",
                        toolName: "notes__search",
                        content: "The server did not answer.",
                        isError: true
                    )
                ),
                ChatMessage(
                    role: .tool,
                    content: "",
                    createdAt: ChatTraceTests.at(6),
                    toolResult: ToolResult(
                        callID: "call-3",
                        toolName: "generate_image",
                        content: "One image was made.",
                        durationMs: 9_000,
                        attachments: [made]
                    )
                ),
                ChatMessage(
                    role: .assistant,
                    content: "The parser is fixed.",
                    createdAt: ChatTraceTests.at(7),
                    generationID: UUID()
                ),
            ]
            var settings = GenerationSettingsOverrides(temperature: 0.6, topK: 40, seed: UInt64.max)
            settings.maxTokens = .off
            chat = Chat(
                title: "Parser fix",
                createdAt: ChatTraceTests.at(0),
                updatedAt: ChatTraceTests.at(7),
                sessionType: .agent,
                modelRef: ModelRef(
                    sourceFolder: "/Users/tester/models",
                    repoID: "mlx-community/Example-7B-4bit",
                    revision: "abc123"
                ),
                systemPrompt: "Be brief. token: " + "zyxwvu987654",
                settings: settings,
                workingDirectory: "/Users/tester/app",
                contextStartMessageID: contextStart.map { messages[$0].id },
                servers: [ChatServer(id: UUID(), name: "Notes")]
            )
            self.messages = messages
            generations = [first: ChatTraceTests.record(first), second: ChatTraceTests.record(second)]
        }
    }

    /// The trace's lines, each read back as JSON.
    struct Lines {
        let text: String
        let values: [JSONValue]

        init(_ trace: ChatTrace) throws {
            text = String(decoding: trace.data, as: UTF8.self)
            #expect(text.hasSuffix("\n"))
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
            values = try lines.map { try #require(JSONValue(jsonString: String($0)), "\($0)") }
        }

        var header: JSONValue { values[0] }
        var messages: ArraySlice<JSONValue> { values.dropFirst().dropLast() }
        var end: JSONValue { values[values.count - 1] }
    }

    @Test("A trace is a header, one line per message in order, and an end line that counts them")
    func shape() throws {
        let run = AgentRun()
        let trace = ChatTrace(source: run.source, context: Self.context)
        let lines = try Lines(trace)

        #expect(lines.values.count == run.messages.count + 2)
        #expect(lines.header["type"] == "header")
        #expect(lines.header["format"] == "localagent-trace")
        #expect(lines.header["version"] == 2)
        #expect(lines.messages.map { $0["type"] } == Array(repeating: "message", count: 7))
        #expect(lines.messages.map { $0["ref"] } == ["m1", "m2", "m3", "m4", "m5", "m6", "m7"])
        #expect(
            lines.messages.map { $0["role"] } == [
                "user", "assistant", "tool", "assistant", "tool", "tool", "assistant",
            ]
        )
        #expect(lines.text.hasSuffix(#"{"type":"end","messages":7}"# + "\n"))
        #expect(trace.messageCount == 7)
        // Keys are written in a fixed order.
        #expect(
            lines.text.hasPrefix(
                #"{"type":"header","format":"localagent-trace","version":2,"exportedAt":"2026-12-12T18:26:40.250Z","app":{"name":"LocalAgent","version":"1.2.3"},"chat":{"title":"Parser fix","sessionType":"agent","#
            )
        )
        #expect(
            lines.text.contains(#"{"type":"message","ref":"m1","role":"user","at":"2026-12-11T14:40:01.000Z","text":"#)
        )
    }

    @Test("The header says what the chat is, and what was left out")
    func header() throws {
        let run = AgentRun()
        let trace = ChatTrace(source: run.source, context: Self.context)
        let header = try Lines(trace).header

        #expect(header["exportedAt"] == "2026-12-12T18:26:40.250Z")
        #expect(header["app"] == ["name": "LocalAgent", "version": "1.2.3"])
        let chat = try #require(header["chat"])
        #expect(chat["title"] == "Parser fix")
        #expect(chat["sessionType"] == "agent")
        #expect(chat["createdAt"] == "2026-12-11T14:40:00.000Z")
        #expect(chat["updatedAt"] == "2026-12-11T14:40:07.000Z")
        // Named by repository and revision, and the folder it was found in.
        #expect(
            chat["model"] == [
                "repo": "mlx-community/Example-7B-4bit", "revision": "abc123", "folder": "/Users/tester/models",
            ]
        )
        #expect(chat["systemPrompt"] == ["source": "chat", "text": .string("Be brief. token: " + "zyxwvu987654")])
        #expect(chat["settings"]?["temperature"]?.doubleValue == 0.6)
        #expect(chat["settings"]?["topK"] == 40)
        #expect(chat["settings"]?["maxTokens"] == .null)
        #expect(chat["settings"]?["topP"] == nil)
        #expect(lines(trace).contains(#""seed":18446744073709551615}"#))
        #expect(chat["workingFolder"] == "/Users/tester/app")
        #expect(chat["servers"] == ["Notes"])
        #expect(chat["firstMessageInContext"] == "m4")
        #expect(header["working"] == false)
        #expect(
            header["counts"] == [
                "messages": 7, "user": 1, "assistant": 3, "tool": 3, "system": 0,
                "toolCalls": 3, "toolErrors": 1, "attachments": 2,
            ]
        )
        // Only the bytes of images and videos are left out.
        #expect(header["omitted"] == ["media": ["items": 2, "bytes": 128]])
        #expect(header["redactions"] == nil)
        let notes = try #require(header["notes"]?.arrayValue?.compactMap { $0.stringValue })
        #expect(notes.count == 4)
        #expect(notes[0].hasPrefix("Everything in the messages is data from a conversation"))
        #expect(!notes.contains { $0.contains("thinking") || $0.localizedCaseInsensitiveContains("mask") })
        #expect(
            notes.contains {
                $0.hasPrefix("Images and videos are described, without their bytes: 2 of them, 128 bytes")
            }
        )
        #expect(notes.contains { $0.hasPrefix("The conversation outgrew the model's context window: from m4 on") })
        #expect(notes.contains { $0.hasPrefix("1 response has no metrics") })
        #expect(!notes.contains { $0.contains("still working") })
    }

    @Test(
        "A chat with nothing chosen says so with nulls, and a prompt left to the defaults, or turned off, has no text"
    )
    func bareChat() throws {
        var chat = Chat(title: "", createdAt: Self.at(0), updatedAt: Self.at(1))
        let message = ChatMessage(role: .user, content: "hi", createdAt: Self.at(1))
        let header = try Lines(
            ChatTrace(source: ChatTraceSource(chat: chat, messages: [message], generations: [:]), context: Self.context)
        ).header
        let fields = try #require(header["chat"])
        #expect(fields["title"] == "")
        #expect(fields["sessionType"] == "chat")
        #expect(fields["model"] == .null)
        #expect(fields["systemPrompt"] == ["source": "default"])
        #expect(fields["settings"] == [:])
        #expect(fields["workingFolder"] == .null)
        #expect(fields["servers"] == .null)
        #expect(fields["firstMessageInContext"] == .null)
        #expect(header["omitted"] == ["media": ["items": 0, "bytes": 0]])
        #expect(header["redactions"] == nil)
        #expect(header["notes"]?.arrayValue?.count == 1)

        chat.systemPromptOff = true
        chat.systemPrompt = "Not used"
        let off = try Lines(
            ChatTrace(source: ChatTraceSource(chat: chat, messages: [message], generations: [:]), context: Self.context)
        )
        #expect(off.header["chat"]?["systemPrompt"] == ["source": "off"])
    }

    @Test("Each message says who, when and what, with a status on responses and on anything that did not complete")
    func messages() throws {
        let run = AgentRun()
        let lines = try Lines(ChatTrace(source: run.source, context: Self.context))
        let user = lines.messages[1]
        #expect(user["at"] == "2026-12-11T14:40:01.000Z")
        #expect(user["text"] == .string("Fix the parser. My key is OPENAI_API_KEY=" + "abcdef123456"))
        #expect(user["status"] == nil)
        let answer = lines.messages[7]
        #expect(answer["text"] == "The parser is fixed.")
        #expect(answer["status"] == "complete")
        // A tool message's text is its result's.
        #expect(lines.messages[3]["text"] == "")
        #expect(lines.messages[3]["result"]?["text"] == "1\timport Foundation")
    }

    @Test("Statuses and errors: a stopped response, a failed one, and a message that is not a response")
    func statuses() throws {
        let chat = Chat(createdAt: Self.at(0), updatedAt: Self.at(3))
        let messages = [
            ChatMessage(role: .user, content: "go", createdAt: Self.at(1), status: .cancelled),
            ChatMessage(role: .assistant, content: "Part", createdAt: Self.at(2), status: .cancelled),
            ChatMessage(
                role: .assistant,
                content: "Half",
                createdAt: Self.at(3),
                status: .interrupted,
                errorDescription: "The model ran out of memory."
            ),
            ChatMessage(
                role: .assistant,
                content: "x",
                createdAt: Self.at(4),
                status: .interrupted,
                errorDescription: ""
            ),
            ChatMessage(role: .system, content: "You are terse.", createdAt: Self.at(0)),
        ]
        let lines = try Lines(
            ChatTrace(source: ChatTraceSource(chat: chat, messages: messages, generations: [:]), context: Self.context)
        )
        #expect(lines.messages.map { $0["status"] } == ["cancelled", "cancelled", "interrupted", "interrupted", nil])
        #expect(lines.messages.map { $0["error"] } == [nil, nil, "The model ran out of memory.", nil, nil])
        #expect(lines.header["counts"]?["system"] == 1)
    }

    @Test("Calls and results are linked by reference; a result with no call before it has none")
    func callsAndResults() throws {
        let run = AgentRun()
        let lines = try Lines(ChatTrace(source: run.source, context: Self.context))
        let calling = lines.messages[2]
        #expect(
            calling["toolCalls"] == [
                [
                    "ref": "m2.c1", "id": "call-1", "name": "read_file",
                    "arguments": ["limit": 40, "path": "/Users/tester/app/Parser.swift"],
                ]
            ]
        )
        #expect(
            lines.messages[3]["result"] == [
                "callRef": "m2.c1", "callID": "call-1", "tool": "read_file", "outcome": "succeeded",
                "isError": false, "wasDenied": false, "durationMs": .double(41.5), "text": "1\timport Foundation",
            ]
        )
        let serverCall = try #require(lines.messages[4]["toolCalls"]?[0])
        #expect(serverCall["ref"] == "m4.c1")
        #expect(serverCall["server"] == ["name": "Notes", "tool": "search", "title": "Search notes"])
        #expect(
            lines.messages[4]["toolCalls"]?[1] == [
                "ref": "m4.c2", "id": "call-3", "name": "generate_image", "arguments": [:],
            ]
        )
        #expect(lines.messages[5]["result"]?["callRef"] == "m4.c1")
        #expect(lines.messages[5]["result"]?["outcome"] == "failed")
        #expect(lines.messages[5]["result"]?["durationMs"] == nil)
        #expect(lines.messages[6]["result"]?["callRef"] == "m4.c2")

        // A result whose call is not in the trace, and an identifier used twice: a result
        // answers the last call before it.
        let chat = Chat(createdAt: Self.at(0), updatedAt: Self.at(5))
        let call = { ToolCall(id: "same", name: "list_files") }
        let messages = [
            ChatMessage(
                role: .tool,
                content: "",
                createdAt: Self.at(1),
                toolResult: ToolResult(callID: "gone", toolName: "x", content: "")
            ),
            ChatMessage(role: .assistant, content: "", createdAt: Self.at(2), toolCalls: [call()]),
            ChatMessage(
                role: .tool,
                content: "",
                createdAt: Self.at(3),
                toolResult: ToolResult(callID: "same", toolName: "list_files", content: "a")
            ),
            ChatMessage(role: .assistant, content: "", createdAt: Self.at(4), toolCalls: [call()]),
            ChatMessage(
                role: .tool,
                content: "",
                createdAt: Self.at(5),
                toolResult: ToolResult(
                    callID: "same",
                    toolName: "list_files",
                    content: "",
                    isError: true,
                    wasDenied: true
                )
            ),
        ]
        let linked = try Lines(
            ChatTrace(source: ChatTraceSource(chat: chat, messages: messages, generations: [:]), context: Self.context)
        )
        #expect(linked.messages.map { $0["result"]?["callRef"] } == [.null, nil, "m2.c1", nil, "m4.c1"])
        #expect(linked.messages[5]["result"]?["outcome"] == "denied")
        #expect(linked.messages[5]["result"]?["wasDenied"] == true)
    }

    @Test("A response's numbers come from its own row, and a response whose row is gone has null")
    func generations() throws {
        let run = AgentRun()
        let lines = try Lines(ChatTrace(source: run.source, context: Self.context))
        let generation = try #require(lines.messages[2]["generation"])
        #expect(generation["model"] == "mlx-community/Example-7B-4bit@abc123")
        #expect(generation["engine"] == "0.30.1")
        #expect(generation["quantization"] == "4bit")
        #expect(generation["appVersion"] == "1.2.0")
        #expect(generation["at"] == "2026-12-11T14:41:40.000Z")
        #expect(generation["promptTokens"] == 5_120)
        #expect(generation["cachedPromptTokens"] == 4_800)
        #expect(generation["outputTokens"] == 212)
        #expect(generation["loadMs"]?.doubleValue == 2_100.5)
        #expect(generation["ttftMs"]?.doubleValue == 420.25)
        #expect(generation["promptMs"]?.doubleValue == 380.5)
        #expect(generation["generationMs"]?.doubleValue == 4_100.75)
        #expect(generation["promptTokensPerSecond"]?.doubleValue == 841.5)
        #expect(generation["tokensPerSecond"]?.doubleValue == 51.75)
        #expect(generation["peakMemoryBytes"] == 21_474_836_480)
        #expect(generation["stopReason"] == "end")
        #expect(generation["contextWindow"] == 32_768)
        #expect(generation["toolsOffered"] == 9)
        #expect(generation["toolCalls"] == 1)
        #expect(generation["rejectedToolCalls"] == 0)
        #expect(generation["images"] == 1)
        // Deleted with the analytics.
        #expect(lines.messages[7]["generation"] == .null)
        // A user's message has no response.
        #expect(lines.messages[1]["generation"] == nil)

        // A row with nothing measured but what every response has.
        let id = UUID()
        let sparse = GenerationRecord(
            id: id,
            createdAt: Self.at(1),
            modelRef: "org/model",
            engineVersion: "1",
            quantization: nil,
            anonymous: false,
            metrics: GenerationMetrics(generationMs: .infinity),
            appVersion: "1"
        )
        let chat = Chat(createdAt: Self.at(0), updatedAt: Self.at(1))
        let messages = [
            ChatMessage(role: .assistant, content: "a", createdAt: Self.at(1), generationID: id),
            ChatMessage(role: .assistant, content: "b", createdAt: Self.at(2)),
            ChatMessage(role: .assistant, content: "c", createdAt: Self.at(3), generationID: UUID()),
        ]
        let sparseLines = try Lines(
            ChatTrace(
                source: ChatTraceSource(chat: chat, messages: messages, generations: [id: sparse]),
                context: Self.context
            )
        )
        let written = try #require(sparseLines.messages[1]["generation"]?.objectValue)
        #expect(
            Set(written.keys) == [
                "model", "engine", "appVersion", "at", "promptTokens", "cachedPromptTokens", "outputTokens",
                "generationMs", "stopReason", "toolsOffered", "toolCalls", "rejectedToolCalls", "images",
            ]
        )
        // JSON has no infinity.
        #expect(written["generationMs"] == .null)
        #expect(sparseLines.messages[2]["generation"] == .null)
        let notes = try #require(sparseLines.header["notes"]?.arrayValue?.compactMap { $0.stringValue })
        #expect(notes.contains { $0.hasPrefix("2 responses have no metrics") })
    }

    @Test("Thinking is in the trace whole; the bytes of images and videos are left out, and described")
    func leftOut() throws {
        let run = AgentRun()
        let lines = try Lines(ChatTrace(source: run.source, context: Self.context))
        #expect(lines.messages[2]["thinking"] == .string(AgentRun.thinking))
        #expect(lines.messages[1]["thinking"] == nil)
        #expect(!lines.text.contains(AgentRun.picture.base64EncodedString()))
        #expect(
            lines.messages[1]["attachments"] == [
                [
                    "ref": "m1.a1", "kind": "text", "name": "notes.txt", "bytes": 27,
                    "text": "see /Users/tester/app/notes",
                ],
                [
                    "ref": "m1.a2", "kind": "image", "name": "screen.png", "bytes": 64, "mediaType": "image/png",
                    "omitted": "binary",
                ],
            ]
        )
        #expect(
            lines.messages[6]["result"]?["media"] == [
                [
                    "ref": "m6.a1", "kind": "image", "name": "image.png", "bytes": 64, "mediaType": "image/png",
                    "omitted": "binary", "hidden": true,
                ]
            ]
        )
        // A video, and a made attachment that is text, which no tool makes today.
        let chat = Chat(createdAt: Self.at(0), updatedAt: Self.at(1))
        let video = Attachment(kind: .video, fileName: "clip.mp4", data: Data(count: 10), byteCount: 10)
        let text = Attachment(kind: .text, fileName: "log.txt", text: "done", byteCount: 4)
        let message = ChatMessage(
            role: .tool,
            content: "",
            createdAt: Self.at(1),
            toolResult: ToolResult(
                callID: "v",
                toolName: "generate_video",
                content: "made",
                attachments: [video, text]
            )
        )
        let made = try Lines(
            ChatTrace(source: ChatTraceSource(chat: chat, messages: [message], generations: [:]), context: Self.context)
        )
        #expect(
            made.messages[1]["result"]?["media"] == [
                [
                    "ref": "m1.a1", "kind": "video", "name": "clip.mp4", "bytes": 10, "omitted": "binary",
                    "hidden": false,
                ],
                ["ref": "m1.a2", "kind": "text", "name": "log.txt", "bytes": 4, "text": "done", "hidden": false],
            ]
        )
    }

    @Test("Nothing is masked or shortened: keys, tokens, passwords and paths are written as they were saved")
    func raw() throws {
        // Made of parts, so that no whole key is written in this file.
        let key = ["sk", "proj", "A1b2C3d4E5f6G7h8I9j0K1l2"].joined(separator: "-")
        let token = ["ghp", "abcdefghijklmnopqrstuvwxyz0123456789"].joined(separator: "_")
        let address = "postgres://admin:" + "hunter2hunter2" + "@db.internal:5432/app"
        let header = "Authorization: Bearer " + "abcdefghijklmnop.qrstuvwxyz"
        let block = "-----BEGIN " + "PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n-----END " + "PRIVATE KEY-----"
        let secrets = [key, token, address, header, block, "OPENAI_API_KEY=" + key, "/Users/tester/.ssh/id_ed25519"]
            .joined(separator: "\n")
        let chat = Chat(
            title: "Deploy with " + key,
            createdAt: Self.at(0),
            updatedAt: Self.at(3),
            systemPrompt: secrets,
            workingDirectory: "/Users/tester/app"
        )
        let messages = [
            ChatMessage(
                role: .user,
                content: secrets,
                createdAt: Self.at(1),
                attachments: [Attachment(kind: .text, fileName: ".env", text: secrets, byteCount: secrets.utf8.count)]
            ),
            ChatMessage(
                role: .assistant,
                content: secrets,
                thinking: secrets,
                createdAt: Self.at(2),
                status: .interrupted,
                errorDescription: secrets,
                toolCalls: [
                    ToolCall(
                        id: "call-1",
                        name: "run_command",
                        arguments: ["command": .string(secrets), "token": .string(token)]
                    )
                ]
            ),
            ChatMessage(
                role: .tool,
                content: "",
                createdAt: Self.at(3),
                toolResult: ToolResult(callID: "call-1", toolName: "run_command", content: secrets)
            ),
        ]
        let lines = try Lines(
            ChatTrace(source: ChatTraceSource(chat: chat, messages: messages, generations: [:]), context: Self.context)
        )

        #expect(lines.header["chat"]?["title"] == .string("Deploy with " + key))
        #expect(lines.header["chat"]?["systemPrompt"] == ["source": "chat", "text": .string(secrets)])
        #expect(lines.header["chat"]?["workingFolder"] == "/Users/tester/app")
        #expect(lines.messages[1]["text"] == .string(secrets))
        #expect(lines.messages[1]["attachments"]?[0]?["text"] == .string(secrets))
        #expect(lines.messages[2]["text"] == .string(secrets))
        #expect(lines.messages[2]["thinking"] == .string(secrets))
        #expect(lines.messages[2]["error"] == .string(secrets))
        #expect(
            lines.messages[2]["toolCalls"]?[0]?["arguments"]
                == .object(["command": .string(secrets), "token": .string(token)])
        )
        #expect(lines.messages[3]["result"]?["text"] == .string(secrets))
        #expect(!lines.text.contains("REDACTED"))
        #expect(!lines.text.contains("~/"))
    }

    @Test("The first message still sent after a trim is marked, and a marker on no message is left out")
    func contextMarker() throws {
        let lines = try Lines(ChatTrace(source: AgentRun(contextStart: 3).source, context: Self.context))
        #expect(lines.messages.map { $0["firstInContext"] } == [nil, nil, nil, true, nil, nil, nil])

        var run = AgentRun(contextStart: nil)
        let untrimmed = try Lines(ChatTrace(source: run.source, context: Self.context))
        #expect(untrimmed.messages.allSatisfy { $0["firstInContext"] == nil })
        #expect(untrimmed.header["chat"]?["firstMessageInContext"] == .null)

        // A marker naming a message that is no longer saved.
        run = AgentRun(contextStart: nil)
        var source = run.source
        source.chat.contextStartMessageID = UUID()
        #expect(
            try Lines(ChatTrace(source: source, context: Self.context)).header["chat"]?["firstMessageInContext"]
                == .null
        )
    }

    @Test("A chat that was working says so")
    func working() throws {
        var context = Self.context
        context.isWorking = true
        let lines = try Lines(ChatTrace(source: AgentRun().source, context: context))
        #expect(lines.header["working"] == true)
        let notes = try #require(lines.header["notes"]?.arrayValue?.compactMap { $0.stringValue })
        #expect(notes.last?.hasPrefix("The chat was still working when this trace was made") == true)
    }

    @Test("Every line is one line of valid JSON, whatever the text holds")
    func escaping() throws {
        let separators = "\u{2028}\u{2029}"
        let awkward =
            "quote \" backslash \\ slash / tab \t cr \r nul \u{0} bell \u{7} esc \u{1B} unit \u{1F} "
            + "lines\nbreak \(separators) dash — arrow → ellipsis … emoji 🧪 accents café"
        let chat = Chat(title: awkward, createdAt: Self.at(0), updatedAt: Self.at(1))
        let message = ChatMessage(
            role: .assistant,
            content: awkward,
            createdAt: Self.at(1),
            toolCalls: [ToolCall(id: awkward, name: "x", arguments: [awkward: .string(awkward)])]
        )
        let trace = ChatTrace(
            source: ChatTraceSource(chat: chat, messages: [message], generations: [:]),
            context: Self.context
        )
        let lines = try Lines(trace)
        #expect(lines.values.count == 3)
        #expect(lines.header["chat"]?["title"] == .string(awkward))
        #expect(lines.messages[1]["text"] == .string(awkward))
        #expect(lines.messages[1]["toolCalls"]?[0]?["arguments"] == .object([awkward: .string(awkward)]))
        // The two line separators are escaped, and the dash, arrow and ellipsis that share
        // their first byte are not.
        let escape = #"\"# + "u"
        #expect(lines.text.contains(escape + "2028" + escape + "2029"))
        #expect(lines.text.contains(escape + "0000"))
        #expect(lines.text.contains(escape + "001b"))
        #expect(lines.text.contains("— arrow → ellipsis … emoji 🧪 accents café"))
        #expect(!lines.text.contains(separators))
    }

    @Test("A run of thousands of messages is whole, in order, every line valid JSON")
    func longRun() throws {
        let chat = Chat(title: "Long run", createdAt: Self.at(0), updatedAt: Self.at(20_000), sessionType: .agent)
        var messages = [ChatMessage(role: .user, content: "Work through every file.", createdAt: Self.at(0))]
        var generations: [UUID: GenerationRecord] = [:]
        for step in 1...2_500 {
            let id = UUID()
            generations[id] = Self.record(id)
            messages.append(
                ChatMessage(
                    role: .assistant,
                    content: "Step \(step).",
                    thinking: "t",
                    createdAt: Self.at(Double(step) * 2),
                    generationID: id,
                    toolCalls: [
                        ToolCall(
                            id: "call-\(step)",
                            name: "read_file",
                            arguments: ["path": .string("file\(step).swift")]
                        )
                    ]
                )
            )
            messages.append(
                ChatMessage(
                    role: .tool,
                    content: "",
                    createdAt: Self.at(Double(step) * 2 + 1),
                    toolResult: ToolResult(
                        callID: "call-\(step)",
                        toolName: "read_file",
                        content: String(repeating: "let value = \(step)\n", count: 40),
                        isError: step.isMultiple(of: 50),
                        durationMs: 12
                    )
                )
            )
        }
        let trace = ChatTrace(
            source: ChatTraceSource(chat: chat, messages: messages, generations: generations),
            context: Self.context
        )
        let lines = try Lines(trace)

        #expect(lines.values.count == 5_003)
        #expect(lines.end == ["type": "end", "messages": 5_001])
        #expect(lines.messages.last?["ref"] == "m5001")
        #expect(lines.messages.last?["result"]?["callRef"] == "m5000.c1")
        #expect(lines.header["counts"]?["toolCalls"] == 2_500)
        #expect(lines.header["counts"]?["toolErrors"] == 50)
        #expect(lines.header["omitted"] == ["media": ["items": 0, "bytes": 0]])
        #expect(lines.messages.filter { $0["thinking"] == "t" }.count == 2_500)
        #expect(trace.data.count > 2_000_000)
    }
}

// MARK: - Reading a trace back

extension JSONValue {
    fileprivate subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    fileprivate subscript(index: Int) -> JSONValue? {
        guard let array = arrayValue, array.indices.contains(index) else { return nil }
        return array[index]
    }
}

/// The trace as text, for what is easier to check in the text than in the values.
private func lines(_ trace: ChatTrace) -> String {
    String(decoding: trace.data, as: UTF8.self)
}
