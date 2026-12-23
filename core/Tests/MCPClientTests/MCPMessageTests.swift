import AppCore
import Foundation
import Testing

@testable import MCPClient

@Suite("Messages")
struct MCPMessageTests {
    static let serverID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    // MARK: Reading

    @Test("A line is read as a response, a request or a notification")
    func readsTheThreeKinds() {
        #expect(
            IncomingMessage(line: #"{"jsonrpc":"2.0","id":7,"result":{"tools":[]}}"#)
                == .response(id: 7, outcome: .result(["tools": []]))
        )
        #expect(
            IncomingMessage(line: #"{"jsonrpc":"2.0","id":8,"error":{"code":-32602,"message":"No","data":{"a":1}}}"#)
                == .response(id: 8, outcome: .error(code: -32602, message: "No", data: ["a": 1]))
        )
        #expect(
            IncomingMessage(line: #"{"jsonrpc":"2.0","id":"srv-1","method":"ping"}"#)
                == .request(id: "srv-1", method: "ping")
        )
        #expect(
            IncomingMessage(line: #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#)
                == .notification(method: "notifications/tools/list_changed")
        )
    }

    @Test("An error without a code or a message still reads as an error")
    func readsABareError() {
        #expect(
            IncomingMessage(line: #"{"id":1,"error":{}}"#)
                == .response(id: 1, outcome: .error(code: 0, message: "", data: nil))
        )
    }

    @Test("A response with neither an error nor an object as its result is malformed")
    func readsAMalformedResponse() {
        #expect(IncomingMessage(line: #"{"id":1,"result":"text"}"#) == .response(id: 1, outcome: .malformed))
        #expect(IncomingMessage(line: #"{"id":1}"#) == .response(id: 1, outcome: .malformed))
    }

    @Test(
        "A line that is not a message is not read at all",
        arguments: [
            "", "not json", "[1,2]", #"[{"jsonrpc":"2.0","id":1,"result":{}}]"#, "42", "{}",
            // An answer to an identifier the client never uses.
            #"{"jsonrpc":"2.0","id":"abc","result":{}}"#, #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700}}"#,
        ]
    )
    func ignoresWhatIsNotAMessage(line: String) {
        #expect(IncomingMessage(line: line) == nil)
    }

    // MARK: Writing

    @Test("A request, a notification, an empty result and an error are written as one line each")
    func writesMessages() throws {
        let request = OutgoingMessage.request(id: 3, method: "tools/call", params: ["name": "a\nb"])
        #expect(!request.contains("\n"))
        #expect(
            JSONValue(jsonString: request) == [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "a\nb"],
            ]
        )
        #expect(
            JSONValue(jsonString: OutgoingMessage.notification(method: "notifications/initialized"))
                == ["jsonrpc": "2.0", "method": "notifications/initialized"]
        )
        #expect(
            JSONValue(jsonString: OutgoingMessage.notification(method: "n", params: ["requestId": 4]))
                == ["jsonrpc": "2.0", "method": "n", "params": ["requestId": 4]]
        )
        #expect(
            JSONValue(jsonString: OutgoingMessage.emptyResult(id: "p1")) == [
                "jsonrpc": "2.0", "id": "p1", "result": [:],
            ]
        )
        #expect(
            JSONValue(jsonString: OutgoingMessage.error(id: 9, code: -32601, message: "Method not found")) == [
                "jsonrpc": "2.0", "id": 9, "error": ["code": -32601, "message": "Method not found"],
            ]
        )
    }

    @Test("The modern era's request metadata names the revision, no capabilities, and the client")
    func writesRequestMetadata() {
        #expect(
            OutgoingMessage.requestMetadata(version: "2026-07-28", client: testClient) == [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": [:],
                "io.modelcontextprotocol/clientInfo": ["name": "LocalAgent Tests", "version": "1.2.3"],
            ]
        )
    }

    // MARK: Tool lists

    @Test("A tool is read with its title, description, schema and hints")
    func readsATool() throws {
        let tools = try ToolPayload.tools(
            in: [
                "tools": [
                    [
                        "name": "write", "title": "Write a file", "description": "Writes.",
                        "inputSchema": ["type": "object", "required": ["path"]],
                        "outputSchema": ["type": "object"],
                        "annotations": [
                            "title": "Ignored", "readOnlyHint": false, "destructiveHint": true,
                            "idempotentHint": false, "openWorldHint": true,
                        ],
                        "icons": [["src": "data:,"]],
                    ]
                ]
            ],
            serverID: Self.serverID
        )
        #expect(
            tools == [
                MCPToolDescriptor(
                    serverID: Self.serverID,
                    name: "write",
                    title: "Write a file",
                    description: "Writes.",
                    inputSchema: ["type": "object", "required": ["path"]],
                    readOnlyHint: false,
                    destructiveHint: true,
                    idempotentHint: false,
                    openWorldHint: true
                )
            ]
        )
    }

    @Test("A tool that says little gets defaults; one without a name is left out")
    func readsSparseTools() throws {
        let tools = try ToolPayload.tools(
            in: [
                "tools": [
                    ["name": "bare"],
                    ["name": "titled", "annotations": ["title": "From annotations"]],
                    ["description": "No name"], ["name": ""], "not an object",
                ]
            ],
            serverID: Self.serverID
        )
        #expect(
            tools == [
                MCPToolDescriptor(serverID: Self.serverID, name: "bare"),
                MCPToolDescriptor(serverID: Self.serverID, name: "titled", title: "From annotations"),
            ]
        )
    }

    @Test("A tool list without its tools is refused")
    func refusesAListWithoutTools() {
        #expect(throws: MCPError.invalidResponse(detail: "the tool list held no tools")) {
            try ToolPayload.tools(in: ["nextCursor": "x"], serverID: Self.serverID)
        }
    }

    @Test("Freshness is the server's ttlMs; absent, negative and fractional all mean none")
    func readsFreshness() {
        #expect(ToolPayload.freshness(of: ["ttlMs": 300_000]) == .seconds(300))
        #expect(ToolPayload.freshness(of: ["ttlMs": 0]) == .zero)
        #expect(ToolPayload.freshness(of: [:]) == .zero)
        #expect(ToolPayload.freshness(of: ["ttlMs": -5]) == .zero)
        #expect(ToolPayload.freshness(of: ["ttlMs": 1.5]) == .zero)
        #expect(ToolPayload.freshness(of: ["ttlMs": "soon"]) == .zero)
    }

    // MARK: Tool results

    @Test("Text blocks are joined by line breaks")
    func flattensText() {
        let result = ToolPayload.flatten([
            "content": [["type": "text", "text": "one"], ["type": "text", "text": "two\nthree"]]
        ])
        #expect(result == MCPToolCallResult(text: "one\ntwo\nthree"))
    }

    @Test("Every kind of content has its place in the text, and what is not text is counted")
    func flattensEveryKind() {
        let result = ToolPayload.flatten([
            "content": [
                ["type": "text", "text": "Here:"],
                ["type": "image", "data": "aGk=", "mimeType": "image/png"],
                ["type": "audio", "data": "aGk=", "mimeType": "audio/wav"],
                ["type": "resource_link", "uri": "file:///a/main.rs", "name": "main.rs", "title": "The entry point"],
                ["type": "resource_link", "uri": "file:///a/lib.rs", "name": "lib.rs"],
                ["type": "resource", "resource": ["uri": "file:///a/notes.txt", "text": "line 1\nline 2"]],
                ["type": "resource", "resource": ["uri": "file:///a/data.bin", "blob": "AAAA", "mimeType": "x/y"]],
                ["type": "hologram"],
            ],
            // Not used: there is a text block.
            "structuredContent": ["ignored": true],
        ])
        #expect(
            result.text == """
                Here:
                [The tool returned an image (image/png). It is not shown.]
                [The tool returned audio (audio/wav). It is not included.]
                [Link to The entry point: file:///a/main.rs]
                [Link to lib.rs: file:///a/lib.rs]
                [Resource: file:///a/notes.txt]
                line 1
                line 2
                [The tool returned a binary resource, file:///a/data.bin (x/y). It is not included.]
                [The tool returned content of a kind this app does not know. It is not included.]
                """
        )
        #expect(!result.isError)
        #expect(result.imageCount == 1)
        #expect(result.audioCount == 1)
        #expect(result.resourceLinkCount == 2)
        #expect(result.binaryResourceCount == 1)
        #expect(result.unknownContentCount == 1)
    }

    @Test("Content that leaves out what it should say is still described")
    func flattensIncompleteContent() {
        let result = ToolPayload.flatten([
            "content": [
                ["type": "text"], ["type": "image"], ["type": "audio"], ["type": "resource_link"],
                ["type": "resource"], "not an object",
            ],
            "isError": true,
        ])
        #expect(
            result.text == """

                [The tool returned an image (unknown type). It is not shown.]
                [The tool returned audio (unknown type). It is not included.]
                [Link to resource: no address given]
                [The tool returned a binary resource, no address given (unknown type). It is not included.]
                [The tool returned content of a kind this app does not know. It is not included.]
                """
        )
        #expect(result.isError)
    }

    @Test("Structured content is the text when there is no text block")
    func flattensStructuredContent() {
        #expect(
            ToolPayload.flatten(["content": [], "structuredContent": ["b": 2, "a": [1, "x"]]])
                == MCPToolCallResult(text: #"{"a":[1,"x"],"b":2}"#)
        )
        // Any JSON value, as of 2026-07-28. Beside an image, it follows the note.
        let result = ToolPayload.flatten([
            "content": [["type": "image", "mimeType": "image/png"]], "structuredContent": [1, 2],
        ])
        #expect(result.text == "[The tool returned an image (image/png). It is not shown.]\n[1,2]")
    }

    @Test("A result with nothing in it says so")
    func flattensNothing() {
        let empty = MCPToolCallResult(text: "[The tool returned no content.]")
        #expect(ToolPayload.flatten([:]) == empty)
        #expect(ToolPayload.flatten(["content": [], "structuredContent": nil]) == empty)
        #expect(ToolPayload.flatten(["content": [["type": "text", "text": ""]]]) == empty)
        #expect(
            ToolPayload.flatten(["isError": true])
                == MCPToolCallResult(text: "[The tool returned no content.]", isError: true)
        )
    }

    // MARK: Lines

    @Test("Bytes are split into lines, however they arrive")
    func splitsLines() {
        var buffer = LineBuffer(limit: 100)
        #expect(buffer.append(Array("one\ntw".utf8)) == [.line("one")])
        #expect(buffer.append(Array("o\r\n\n\r\nthree".utf8)) == [.line("two")])
        #expect(buffer.append(Array("\n".utf8)) == [.line("three")])
        // Bytes that are not UTF-8 are replaced, not refused.
        #expect(buffer.append([0xFF, 0x61, 0x0A]) == [.line("\u{FFFD}a")])
    }

    @Test("A line over the limit is dropped whole, and the next one is read")
    func dropsAnOversizedLine() {
        var buffer = LineBuffer(limit: 5)
        #expect(buffer.append(Array("12345\n".utf8)) == [.line("12345")])
        #expect(buffer.append(Array("123456".utf8)) == [.oversizedLine])
        #expect(buffer.append(Array("789 and more".utf8)) == [])
        #expect(buffer.append(Array(" still\nok\n".utf8)) == [.line("ok")])
    }

    @Test("The tail keeps the end")
    func keepsTheTail() {
        var tail = TailBuffer(limit: 6)
        #expect(tail.text.isEmpty)
        tail.append(Array("abc".utf8))
        #expect(tail.text == "abc")
        tail.append(Array("defgh".utf8))
        #expect(tail.text == "cdefgh")
    }

    // MARK: Errors, limits, clock

    @Test("Every error has a sentence for the user and the model")
    func errorMessages() {
        let messages: [(MCPError, String)] = [
            (
                .launchFailed(reason: "No such file or directory"),
                "The server could not be started: No such file or directory."
            ),
            (.serverExited, "The server's process ended unexpectedly."),
            (.startupTimedOut, "The server did not answer in time after it was started."),
            (.handshakeRefused(message: "Go away"), "The server refused the connection: Go away"),
            (
                .unsupportedProtocolVersion(serverSupports: ["2027-01-01", "2027-06-01"]),
                "The server speaks protocol versions this app does not support: 2027-01-01, 2027-06-01."
            ),
            (
                .unsupportedProtocolVersion(serverSupports: []),
                "The server speaks no version of the protocol that this app supports."
            ),
            (.missingClientCapability, "The server needs a feature of the client that this app does not provide."),
            (.timedOut, "The server did not answer within the time limit."),
            (.cancelled, "The request was cancelled."),
            (
                .cancelledAfterSending,
                "The request was cancelled after it was sent. The server was told, and may have acted on it all the same."
            ),
            (
                .serverError(code: -32602, message: "Unknown tool: x"),
                "The server reported an error (-32602): Unknown tool: x"
            ),
            (
                .invalidResponse(detail: "the tool list did not end"),
                "The server sent an answer the app could not use: the tool list did not end."
            ),
            (.responseTooLarge(limitBytes: 8_388_608), "The server sent an answer larger than the app reads (8 MB)."),
            (.inputRequired, "The server asked for input this app does not provide, so the call was not completed."),
            (.notRunning, "The server is not running."),
            (.serverStopped, "The server was stopped."),
            (.shutDown, "The app is quitting, so its servers are stopped and none is started."),
            (.serverChanged, "The server was set up differently after this call was made, so the call was not sent."),
            (.unknownServer, "This server is not configured."),
            (.serverDisabled, "This server is switched off."),
            (.toolDisabled(name: "delete"), "The tool delete is switched off."),
        ]
        for (error, message) in messages { #expect(error.message == message) }
        #expect(
            MCPToolCallResult(failure: .timedOut) == MCPToolCallResult(text: MCPError.timedOut.message, isError: true)
        )
    }

    @Test("Only a failure that wrote nothing is known not to have reached the server")
    func mayHaveReachedServer() {
        let wroteNothing: [MCPError] = [
            .cancelled, .notRunning, .shutDown, .serverChanged, .unknownServer, .serverDisabled,
            .toolDisabled(name: "delete"),
            .launchFailed(reason: "No such file or directory"),
        ]
        for error in wroteNothing { #expect(!error.mayHaveReachedServer, "\(error)") }
        let mayHave: [MCPError] = [
            .cancelledAfterSending, .timedOut, .serverExited, .serverStopped, .serverError(code: -32603, message: "x"),
            .invalidResponse(detail: "x"), .responseTooLarge(limitBytes: 1), .inputRequired, .startupTimedOut,
            .handshakeRefused(message: "x"), .unsupportedProtocolVersion(serverSupports: []), .missingClientCapability,
        ]
        for error in mayHave { #expect(error.mayHaveReachedServer, "\(error)") }
    }

    @Test("The limits are the ones in the specification")
    func defaultLimits() {
        let limits = MCPLimits()
        #expect(limits.maxLineBytes == 8_388_608)
        #expect(limits.errorOutputTailBytes == 8_192)
        #expect(limits.probeWait == .seconds(2))
        #expect(limits.startupLimit == .seconds(60))
        #expect(limits.listTimeout == .seconds(30))
        #expect(limits.callTimeout == .seconds(120))
        #expect(limits.maxToolListPages == 100)
        #expect(limits.maxErrorMessageCharacters == 2_000)
        #expect(limits.exitGrace == .seconds(2))
        #expect(limits.terminateGrace == .seconds(2))
        #expect(limits.statisticsSampleCount == 1_000)
        #expect(MCPProtocolVersions.supported.modern == ["2026-07-28"])
        #expect(MCPProtocolVersions.supported.legacy == ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"])
    }

    @Test("The clock reports time since it was made, and sleeps on the clock it was given")
    func clock() async throws {
        let manual = ManualClock()
        manual.advance(by: .seconds(5))
        let clock = MCPClock(manual)
        #expect(clock.now() == .zero)
        manual.advance(by: .seconds(3))
        #expect(clock.now() == .seconds(3))

        let sleeping = Task { try await clock.sleep(.seconds(10)) }
        try await manual.waitForSleepers(1)
        #expect(manual.remaining == [.seconds(10)])
        manual.advance(by: .seconds(10))
        try await sleeping.value

        // The real one moves by itself.
        let real = MCPClock.continuous
        let before = real.now()
        try await real.sleep(.milliseconds(1))
        #expect(real.now() > before)
    }
}
