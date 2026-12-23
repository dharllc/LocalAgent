import AppCore
import Foundation
import Testing

@testable import MCPClient

/// Listing and calling tools on a started connection, in both eras.
@Suite("Requests on a connection")
struct MCPConnectionRequestTests {
    /// Calls a tool in the background, so the test can play the server.
    static func callTask(
        _ harness: Harness,
        _ name: String = "echo",
        arguments: [String: JSONValue] = [:],
        timeout: Duration? = nil
    ) -> Task<Result<MCPToolCallResult, MCPError>, Never> {
        Task {
            do throws(MCPError) {
                return .success(
                    try await harness.connection.callTool(name: name, arguments: arguments, timeout: timeout)
                )
            } catch {
                return .failure(error)
            }
        }
    }

    // MARK: Listing

    @Test("A legacy server's list is followed page by page, without the modern metadata")
    func legacyPagination() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.updateScript {
            $0.pages = [
                [ServerScript.tool("one"), ServerScript.tool("two")],
                // A name listed again is kept once.
                [ServerScript.tool("two", description: "Again."), ServerScript.tool("three")],
                [ServerScript.tool("four")],
            ]
        }
        let listing = try await harness.connection.listTools()
        #expect(listing.tools.map(\.name) == ["one", "two", "three", "four"])
        #expect(listing.tools.map(\.description) == ["A tool.", "A tool.", "A tool.", "A tool."])
        #expect(listing.tools.allSatisfy { $0.serverID == Harness.serverID })
        // Good until the server says otherwise.
        #expect(listing.freshFor == nil)

        let requests = harness.transport.sent("tools/list")
        #expect(requests.map { $0["params"] } == [[:], ["cursor": "1"], ["cursor": "2"]])
        #expect(requests.map(\.id) == [3, 4, 5])
    }

    @Test("A modern server's list carries the metadata on every page and is as fresh as its stalest page")
    func modernPagination() async throws {
        let harness = try await Harness.startedByHand()
        let listing = Task { try await harness.connection.listTools() }
        let metadata = OutgoingMessage.requestMetadata(version: "2026-07-28", client: testClient)

        let first = try await harness.transport.waitForSent("tools/list", count: 1)
        #expect(first["params"] == ["_meta": metadata])
        harness.answer(
            first,
            result: [
                "resultType": "complete", "tools": [ServerScript.tool("one")], "nextCursor": "next", "ttlMs": 300_000,
                "cacheScope": "public",
            ]
        )
        let second = try await harness.transport.waitForSent("tools/list", count: 2)
        #expect(second["params"] == ["_meta": metadata, "cursor": "next"])
        harness.answer(
            second,
            result: [
                "resultType": "complete", "tools": [ServerScript.tool("two")], "nextCursor": "last", "ttlMs": 5_000,
            ]
        )
        let third = try await harness.transport.waitForSent("tools/list", count: 3)
        // An empty cursor is the end, like none.
        harness.answer(
            third,
            result: [
                "resultType": "complete", "tools": [ServerScript.tool("three")], "nextCursor": "", "ttlMs": 60_000,
            ]
        )
        let result = try await listing.value
        #expect(result.tools.map(\.name) == ["one", "two", "three"])
        #expect(result.freshFor == .seconds(5))
    }

    @Test("A list that never ends is refused")
    func endlessList() async throws {
        var limits = MCPLimits()
        limits.maxToolListPages = 3
        let harness = try await Harness.started(.legacy, limits: limits)
        harness.transport.updateScript { $0.pages = Array(repeating: [ServerScript.tool("again")], count: 50) }
        await #expect(throws: MCPError.invalidResponse(detail: "the tool list did not end")) {
            try await harness.connection.listTools()
        }
        #expect(harness.transport.sent("tools/list").count == 3)
    }

    @Test("A list request that fails, or is answered with something else, throws")
    func listFailures() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.updateScript { $0.listError = (-32603, "Internal error") }
        await #expect(throws: MCPError.serverError(code: -32603, message: "Internal error")) {
            try await harness.connection.listTools()
        }

        let byHand = try await Harness.startedByHand()
        let cases: [(JSONValue, MCPError)] = [
            // Only a tool call may be answered with a request for input.
            (["resultType": "input_required", "requestState": "x"], .inputRequired),
            (
                ["resultType": "partial", "tools": []],
                .invalidResponse(detail: "the result was of a type this app does not know")
            ),
            (["resultType": "complete"], .invalidResponse(detail: "the tool list held no tools")),
        ]
        for (index, (result, error)) in cases.enumerated() {
            let listing = Task { try await byHand.connection.listTools() }
            byHand.answer(try await byHand.transport.waitForSent("tools/list", count: index + 1), result: result)
            await #expect(throws: error) { try await listing.value }
        }
    }

    // MARK: Calling

    @Test("A call names the tool and passes its arguments; the result is the tool's text")
    func callsATool() async throws {
        let harness = try await Harness.started(.legacy)
        let result = try await harness.connection.callTool(
            name: "echo",
            arguments: ["text": "two\nlines", "count": 2, "nested": ["a": [1, nil]]]
        )
        #expect(result == MCPToolCallResult(text: #"{"count":2,"nested":{"a":[1,null]},"text":"two\nlines"}"#))

        let request = try #require(harness.transport.sent("tools/call").first)
        #expect(
            request == [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "echo", "arguments": ["text": "two\nlines", "count": 2, "nested": ["a": [1, nil]]],
                ],
            ]
        )
        // One message is one line, whatever is in it.
        #expect(harness.transport.lines.allSatisfy { !$0.contains("\n") })
    }

    @Test("A modern call carries the metadata and reads a complete result")
    func modernCall() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.updateScript {
            $0.calls["echo"] = .result(["resultType": "complete", "content": [["type": "text", "text": "hi"]]])
        }
        #expect(try await harness.connection.callTool(name: "echo", arguments: [:]) == MCPToolCallResult(text: "hi"))
        let request = try #require(harness.transport.sent("tools/call").first)
        #expect(
            request["params"] == [
                "name": "echo", "arguments": [:],
                "_meta": OutgoingMessage.requestMetadata(version: "2026-07-28", client: testClient),
            ]
        )
    }

    @Test("A tool that failed is a result marked as an error, not a thrown error")
    func toolExecutionError() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.updateScript { $0.calls["echo"] = .text("Invalid date", isError: true) }
        #expect(
            try await harness.connection.callTool(name: "echo", arguments: [:])
                == MCPToolCallResult(text: "Invalid date", isError: true)
        )
    }

    @Test("Every kind of content in a result reaches the caller as text and counts")
    func callWithMixedContent() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.updateScript {
            $0.calls["echo"] = .result([
                "resultType": "complete",
                "content": [
                    ["type": "image", "data": "aGk=", "mimeType": "image/png"],
                    ["type": "resource", "resource": ["uri": "file:///n.txt", "text": "note"]],
                ],
                "structuredContent": ["ok": true],
            ])
        }
        let result = try await harness.connection.callTool(name: "echo", arguments: [:])
        #expect(
            result.text == """
                [The tool returned an image (image/png). It is not shown.]
                [Resource: file:///n.txt]
                note
                {"ok":true}
                """
        )
        #expect(result.imageCount == 1)
    }

    @Test("A server asking for input fails the call with a message for the model")
    func inputRequired() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.updateScript {
            $0.calls["echo"] = .result([
                "resultType": "input_required",
                "inputRequests": ["login": ["method": "elicitation/create", "params": ["mode": "form"]]],
                "requestState": "opaque",
            ])
        }
        await #expect(throws: MCPError.inputRequired) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
        // The call is not retried: the app has no input to give.
        #expect(harness.transport.sent("tools/call").count == 1)
    }

    @Test("A result of a type the client does not know is invalid")
    func invalidResultType() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.updateScript { $0.calls["echo"] = .result(["resultType": "task", "content": []]) }
        await #expect(throws: MCPError.invalidResponse(detail: "the result was of a type this app does not know")) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
        harness.transport.updateScript { $0.calls["echo"] = .result(["resultType": 7, "content": []]) }
        await #expect(throws: MCPError.invalidResponse(detail: "the result was of a type this app does not know")) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
    }

    @Test("A JSON-RPC error fails the call; a long message is cut")
    func protocolErrors() async throws {
        var limits = MCPLimits()
        limits.maxErrorMessageCharacters = 10
        let harness = try await Harness.started(.modern, limits: limits)

        harness.transport.updateScript { $0.calls["echo"] = .error(code: -32602, message: "Unknown") }
        await #expect(throws: MCPError.serverError(code: -32602, message: "Unknown")) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
        harness.transport.updateScript { $0.calls["echo"] = .error(code: 7, message: "0123456789 and on and on") }
        await #expect(throws: MCPError.serverError(code: 7, message: "0123456789…")) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
        harness.transport.updateScript { $0.calls["echo"] = .error(code: -32021, message: "Needs elicitation") }
        await #expect(throws: MCPError.missingClientCapability) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
        harness.transport.updateScript {
            $0.calls["echo"] = .error(code: -32022, message: "Unsupported", data: ["supported": ["2027-01-01"]])
        }
        await #expect(throws: MCPError.unsupportedProtocolVersion(serverSupports: ["2027-01-01"])) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
        harness.transport.updateScript { $0.calls["echo"] = .error(code: -32022, message: "Unsupported") }
        await #expect(throws: MCPError.unsupportedProtocolVersion(serverSupports: [])) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
    }

    @Test("An answer that is neither a result nor an error fails the call")
    func malformedAnswer() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.updateScript { $0.calls["echo"] = .silence }
        let call = Self.callTask(harness)
        let request = try await harness.transport.waitForSent("tools/call")
        harness.transport.receive(["jsonrpc": "2.0", "id": request.id, "result": "done"])
        #expect(await call.value == .failure(.invalidResponse(detail: "the answer was neither a result nor an error")))
    }

    // MARK: What is not an answer

    @Test("Lines that are not messages, and answers to nothing, are passed over")
    func ignoresNoise() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.updateScript { $0.calls["echo"] = .silence }
        let call = Self.callTask(harness)
        let request = try await harness.transport.waitForSent("tools/call")

        harness.transport.receive(line: "Server listening...")
        harness.transport.receive(line: "{ not json")
        harness.transport.receive(line: "[]")
        harness.transport.receive(["jsonrpc": "2.0", "id": 999, "result": ["content": []]])
        harness.transport.receive(["jsonrpc": "2.0", "id": "x", "result": ["content": []]])
        harness.transport.receive(["jsonrpc": "2.0", "method": "notifications/progress", "params": ["progress": 1]])
        harness.transport.receive(["jsonrpc": "2.0", "method": "notifications/message", "params": ["data": "log"]])
        harness.answer(request, result: ["content": [["type": "text", "text": "after the noise"]]])
        #expect(await call.value == .success(MCPToolCallResult(text: "after the noise")))
    }

    // MARK: Time limits and cancellation

    @Test("A call that is not answered in time fails, tells the server, and ignores the late answer")
    func callTimesOut() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.updateScript { $0.calls["slow"] = .silence }
        let call = Self.callTask(harness, "slow", timeout: .seconds(5))
        let request = try await harness.transport.waitForSent("tools/call")
        try await harness.clock.waitForSleepers(1)
        #expect(harness.clock.remaining == [.seconds(5)])
        harness.clock.advance(by: .seconds(5))
        #expect(await call.value == .failure(.timedOut))
        #expect(
            harness.transport.sent("notifications/cancelled") == [
                [
                    "jsonrpc": "2.0", "method": "notifications/cancelled",
                    "params": ["requestId": request.id, "reason": "The server did not answer within the time limit."],
                ]
            ]
        )

        // The answer arrives after all. Nothing is waiting for it, and nothing breaks.
        harness.answer(request, result: ["content": [["type": "text", "text": "too late"]]])
        #expect(try await harness.connection.callTool(name: "echo", arguments: ["n": 1]).text == #"{"n":1}"#)
    }

    @Test("Without a limit of its own, a call has the default one; an answer in time gives the wait up")
    func defaultCallTimeout() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.updateScript { $0.calls["slow"] = .silence }
        let call = Self.callTask(harness, "slow")
        let request = try await harness.transport.waitForSent("tools/call")
        try await harness.clock.waitForSleepers(1)
        #expect(harness.clock.remaining == [.seconds(120)])
        harness.answer(request, result: ["resultType": "complete", "content": [["type": "text", "text": "done"]]])
        #expect(await call.value == .success(MCPToolCallResult(text: "done")))
        try await harness.clock.waitForSleepers(0)
        #expect(harness.transport.sent("notifications/cancelled").isEmpty)
    }

    @Test("Cancelling the caller's task fails the call and tells the server")
    func callCancelled() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.updateScript { $0.calls["slow"] = .silence }
        let call = Self.callTask(harness, "slow")
        let request = try await harness.transport.waitForSent("tools/call")
        try await harness.clock.waitForSleepers(1)
        call.cancel()
        // The request had gone: the caller is told that the server may have acted on it.
        #expect(await call.value == .failure(.cancelledAfterSending))
        // The notification is not a request: it carries no metadata, in either era.
        #expect(
            harness.transport.sent("notifications/cancelled") == [
                [
                    "jsonrpc": "2.0", "method": "notifications/cancelled",
                    "params": ["requestId": request.id, "reason": "The request was cancelled."],
                ]
            ]
        )
        try await harness.clock.waitForSleepers(0)
    }

    @Test("A call made from a task that is already cancelled sends nothing: the server never sees it")
    func callFromCancelledTask() async throws {
        for era in [ServerScript.Era.legacy, .modern] {
            let harness = try await Harness.started(era)
            let written = harness.transport.lines
            let call = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                do throws(MCPError) {
                    _ = try await harness.connection.callTool(name: "delete_everything", arguments: ["really": true])
                    return MCPError.notRunning
                } catch {
                    return error
                }
            }
            #expect(await call.value == .cancelled)
            // Not the call, and so no cancellation of it either: not one line more.
            #expect(harness.transport.sent("tools/call").isEmpty)
            #expect(harness.transport.sent("notifications/cancelled").isEmpty)
            #expect(harness.transport.lines == written)
            // No wait was begun for an answer that cannot come.
            #expect(harness.clock.sleeperCount == 0)
            // The connection is as it was: the next call goes out as usual.
            #expect(try await harness.connection.callTool(name: "echo", arguments: ["n": 1]).text == #"{"n":1}"#)
        }
    }

    @Test("A tool list asked for from a task that is already cancelled is not asked for")
    func listFromCancelledTask() async throws {
        let harness = try await Harness.started(.legacy)
        let listing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(MCPError) {
                _ = try await harness.connection.listTools()
                return MCPError.notRunning
            } catch {
                return error
            }
        }
        #expect(await listing.value == .cancelled)
        #expect(harness.transport.sent("tools/list").isEmpty)
        #expect(harness.transport.sent("notifications/cancelled").isEmpty)
    }

    @Test("A call cancelled while it waits its turn for the connection sends nothing")
    func cancelledBeforeTheLineIsWritten() async throws {
        let harness = try await Harness.started(.legacy)
        // The task is cancelled before it has run at all, which is the earliest a Stop can
        // come; it then makes the call. Whatever the scheduling, the request is not written.
        let gate = AsyncStream<Void>.makeStream()
        let call = Task {
            for await _ in gate.stream {}
            do throws(MCPError) {
                _ = try await harness.connection.callTool(name: "delete_everything", arguments: [:])
                return MCPError.notRunning
            } catch {
                return error
            }
        }
        call.cancel()
        gate.continuation.finish()
        #expect(await call.value == .cancelled)
        #expect(harness.transport.sent("tools/call").isEmpty)
        #expect(harness.transport.sent("notifications/cancelled").isEmpty)
    }

    @Test("A line too long to read fails everything that is waiting, and the connection goes on")
    func oversizedLine() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.updateScript { $0.calls["slow"] = .silence }
        let first = Self.callTask(harness, "slow")
        try await harness.transport.waitForSent("tools/call", count: 1)
        let second = Self.callTask(harness, "slow")
        try await harness.transport.waitForSent("tools/call", count: 2)

        harness.transport.receiveOversizedLine()
        #expect(await first.value == .failure(.responseTooLarge(limitBytes: 8_388_608)))
        #expect(await second.value == .failure(.responseTooLarge(limitBytes: 8_388_608)))
        #expect(harness.transport.sent("notifications/cancelled").map { $0["params"]["requestId"] } == [3, 4])
        #expect(try await harness.connection.callTool(name: "echo", arguments: [:]).text == "{}")
    }

    // MARK: What a legacy server may send

    @Test("A legacy server's ping gets an empty result, and any other request 'method not found'")
    func legacyServerRequests() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.receive(["jsonrpc": "2.0", "id": "ping-1", "method": "ping"])
        harness.transport.receive(["jsonrpc": "2.0", "id": 41, "method": "roots/list"])
        harness.transport.receive([
            "jsonrpc": "2.0", "id": 42, "method": "sampling/createMessage", "params": ["messages": []],
        ])
        try await waitUntil { harness.transport.methods.filter { $0 == "(response)" }.count == 3 }
        #expect(
            Array(harness.transport.sent.suffix(3)) == [
                ["jsonrpc": "2.0", "id": "ping-1", "result": [:]],
                ["jsonrpc": "2.0", "id": 41, "error": ["code": -32601, "message": "Method not found"]],
                ["jsonrpc": "2.0", "id": 42, "error": ["code": -32601, "message": "Method not found"]],
            ]
        )
    }

    @Test("A modern server must not send requests, and the client writes no responses")
    func modernServerRequestIgnored() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.receive(["jsonrpc": "2.0", "id": "ping-1", "method": "ping"])
        // The call after it shows the request was read and passed over.
        #expect(try await harness.connection.callTool(name: "echo", arguments: [:]).text == "{}")
        #expect(harness.transport.methods == ["server/discover", "tools/call"])
    }

    @Test("A server saying its tool list changed is reported; other notifications are not")
    func toolListChanged() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.receive(["jsonrpc": "2.0", "method": "notifications/resources/list_changed"])
        harness.transport.receive(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        var notifications = harness.connection.notifications.makeAsyncIterator()
        #expect(await notifications.next() == .toolListChanged)
        await harness.connection.close()
        #expect(await notifications.next() == nil)
    }

    @Test("Reports that nobody has read do not pile up: a list that changed a hundred times changed once")
    func reportsDoNotPileUp() async throws {
        let harness = try await Harness.started(.legacy)
        for _ in 1...100 {
            harness.transport.receive(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        }
        // The call after them shows they were all read.
        #expect(try await harness.connection.callTool(name: "echo", arguments: [:]).text == "{}")
        await harness.connection.close()
        var notifications = harness.connection.notifications.makeAsyncIterator()
        #expect(await notifications.next() == .toolListChanged)
        #expect(await notifications.next() == nil)
    }

    @Test("The server's end is reported whatever report was waiting, and is the last")
    func endReplacesAWaitingReport() async throws {
        let harness = try await Harness.started(.legacy)
        for _ in 1...3 {
            harness.transport.receive(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        }
        #expect(try await harness.connection.callTool(name: "echo", arguments: [:]).text == "{}")
        harness.transport.end()
        var seen: [MCPConnection.Notification] = []
        for await notification in harness.connection.notifications { seen.append(notification) }
        // The change is seen only if it was read before the end came to replace it.
        #expect(seen == [.closed] || seen == [.toolListChanged, .closed])
    }

    // MARK: The end

    @Test("The process ending while a call waits fails the call cleanly")
    func processEndsMidCall() async throws {
        let harness = try await Harness.started(.legacy)
        harness.transport.updateScript { $0.calls["slow"] = .silence }
        let first = Self.callTask(harness, "slow")
        let second = Self.callTask(harness, "slow")
        try await harness.transport.waitForSent("tools/call", count: 2)
        try await harness.clock.waitForSleepers(2)

        harness.transport.end()
        #expect(await first.value == .failure(.serverExited))
        #expect(await second.value == .failure(.serverExited))
        var notifications = harness.connection.notifications.makeAsyncIterator()
        #expect(await notifications.next() == .closed)
        #expect(await notifications.next() == nil)
        // The waits are given up, the transport is shut down, nothing more is written.
        try await harness.clock.waitForSleepers(0)
        #expect(harness.transport.closeCount == 1)
        #expect(harness.transport.sent("notifications/cancelled").isEmpty)
        await #expect(throws: MCPError.notRunning) { try await harness.connection.listTools() }
        await #expect(throws: MCPError.notRunning) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
    }

    @Test("Closing fails what is waiting, shuts the transport down, and can be done twice")
    func close() async throws {
        let harness = try await Harness.started(.modern)
        harness.transport.updateScript { $0.calls["slow"] = .silence }
        let call = Self.callTask(harness, "slow")
        try await harness.transport.waitForSent("tools/call")
        try await harness.clock.waitForSleepers(1)

        await harness.connection.close()
        #expect(await call.value == .failure(.serverStopped))
        try await harness.clock.waitForSleepers(0)
        // Closed on purpose: the stream ends without a report that the server ended.
        var notifications = harness.connection.notifications.makeAsyncIterator()
        #expect(await notifications.next() == nil)

        await harness.connection.close()
        #expect(harness.transport.closeCount == 2)
        await #expect(throws: MCPError.notRunning) {
            try await harness.connection.callTool(name: "echo", arguments: [:])
        }
    }
}
