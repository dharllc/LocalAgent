import AppCore
import Foundation
import Testing

@testable import Inference

/// The counts a response's metrics carry beside its timings: tools offered, tool calls made
/// and refused, images in the prompt, and where it was asked for. They are made by the
/// real `InferenceService`, here over the scripted engine. See docs/spec/analytics.md,
/// "The counts and the origin".
///
/// The counts say how many and nothing else, so each test also checks that what the
/// service hands on has no room for more: `GenerationMetrics` is numbers and fixed words.
@Suite struct GenerationCountsTests {
    static let read = ToolSpec(name: "read_file", description: "Read a file.", parameters: ["type": "object"])
    static let write = ToolSpec(name: "write_file", description: "Write a file.", parameters: ["type": "object"])
    static let call = ToolCall(id: "call-1", name: "read_file", arguments: ["path": "SECRET-PATH-Q4W9.txt"])
    static let secondCall = ToolCall(id: "call-2", name: "write_file", arguments: ["path": "b.txt"])
    static let refused = RejectedToolCall(id: "r1", reason: .malformed, toolName: "read_file")

    let clock = TestClock()
    /// A model that can use tools and takes images.
    let model = Fixture.model(supportsTools: true, supportsImages: true)
    /// One that can use tools and does not take images.
    let textModel = Fixture.model("org/text-only", supportsTools: true)

    func makeService(_ engine: ScriptedEngine) -> InferenceService {
        InferenceService(engine: engine, idleUnloadInterval: nil, clock: clock)
    }

    func request(
        _ messages: [ChatMessage] = [ChatMessage(role: .user, content: "Hi")],
        tools: [ToolSpec] = [],
        origin: GenerationOrigin = .window
    ) -> GenerationRequest {
        GenerationRequest(
            conversationID: UUID(),
            messages: messages,
            settings: GenerationSettings(),
            tools: tools,
            origin: origin
        )
    }

    func image(_ name: String = "photo.png") -> Attachment {
        Attachment(kind: .image, fileName: name, data: Data([1, 2, 3]), mediaType: "image/png", byteCount: 3)
    }

    func words(_ count: Int) -> String {
        Array(repeating: "word", count: count).joined(separator: " ")
    }

    /// An engine that holds its first response just before `chunk` until the gate is opened.
    func gatedEngine(_ response: ScriptedEngine.Response, chunk: Int) async -> (ScriptedEngine, ScriptedEngine.Gate) {
        let engine = ScriptedEngine(responses: [response])
        let gate = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0, step.chunk == chunk { await gate.wait() }
        }
        return (engine, gate)
    }

    // MARK: - A plain chat

    @Test func aPlainChatInAWindowCountsNothing() async throws {
        let engine = ScriptedEngine(responses: [.reply("Hel", "lo", promptTokens: 10)])

        let events = await allEvents(makeService(engine).generate(request(), using: model))

        let metrics = try #require(events.last?.metrics)
        #expect(metrics.toolsOffered == 0)
        #expect(metrics.toolCalls == 0)
        #expect(metrics.toolCallsRejected == 0)
        #expect(metrics.images == 0)
        #expect(metrics.origin == .window)
        // The rest of the measurement is what it was.
        #expect(metrics.outputTokens == 2)
        #expect(metrics.promptTokens == 10)
        #expect(metrics.stopReason == .end)
    }

    // MARK: - A tool chat

    @Test func aToolChatCountsWhatWasOfferedCalledAndRefused() async throws {
        let engine = ScriptedEngine(responses: [
            .complete(
                [
                    .init("Let me look."),
                    .init("", tokens: 9), .toolCall(Self.call),
                    .init("", tokens: 7), .rejectedToolCall(Self.refused),
                    .init("", tokens: 9), .toolCall(Self.secondCall),
                ],
                promptTokens: 80
            )
        ])

        let events = await allEvents(
            makeService(engine).generate(request(tools: [Self.read, Self.write]), using: model)
        )

        let metrics = try #require(events.last?.metrics)
        #expect(metrics.toolsOffered == 2)
        #expect(metrics.toolCalls == 2)
        #expect(metrics.toolCallsRejected == 1)
        #expect(metrics.images == 0)
        #expect(metrics.origin == .window)
        #expect(metrics.outputTokens == 26, "A call's tokens are output tokens, as before")
        // The calls themselves went to the caller as events, and only there. The metrics
        // have no field that could hold a tool's name or an argument, and do not.
        #expect(events.contains(.toolCall(Self.call)))
        #expect(events.contains(.rejectedToolCall(Self.refused)))
        let described = String(describing: metrics)
        for secret in ["read_file", "write_file", "SECRET-PATH-Q4W9", "call-1", "malformed"] {
            #expect(!described.contains(secret), "\(secret)")
        }
    }

    /// Tools were offered and the model answered in words: the offer is still counted.
    @Test func toolsThatWereOfferedAndNotCalledAreStillCounted() async throws {
        let engine = ScriptedEngine(responses: [.reply("No tool needed.", promptTokens: 60)])

        let events = await allEvents(
            makeService(engine).generate(request(tools: [Self.read, Self.write]), using: model)
        )

        let metrics = try #require(events.last?.metrics)
        #expect(metrics.toolsOffered == 2)
        #expect(metrics.toolCalls == 0)
        #expect(metrics.toolCallsRejected == 0)
    }

    /// Each response of a tool loop is a row of its own, with its own counts.
    @Test func eachResponseCountsItsOwnCalls() async throws {
        let engine = ScriptedEngine(responses: [
            .calling(Self.call, Self.secondCall, saying: "Looking."),
            .reply("Done."),
        ])
        let service = makeService(engine)
        let question = ChatMessage(role: .user, content: "What is in a.txt?")
        var asked = request([question], tools: [Self.read])

        let first = try #require(await allEvents(service.generate(asked, using: model)).last?.metrics)
        asked.messages += [
            ChatMessage(role: .assistant, content: "Looking.", toolCalls: [Self.call, Self.secondCall]),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: "text")
            ),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "call-2", toolName: "write_file", content: "ok")
            ),
        ]
        let second = try #require(await allEvents(service.generate(asked, using: model)).last?.metrics)

        let counts = [first, second].map { [$0.toolsOffered, $0.toolCalls, $0.toolCallsRejected] }
        #expect(counts == [[1, 2, 0], [1, 0, 0]])
    }

    // MARK: - Images

    @Test func imagesAreCountedOnEveryMessageOfTheRequest() async throws {
        let engine = ScriptedEngine(responses: [.reply("A cat and two dogs.", promptTokens: 900)])
        let text = Attachment(kind: .text, fileName: "notes.txt", text: "some notes", byteCount: 10)
        let pdf = Attachment(kind: .pdf, fileName: "paper.pdf", text: "a paper", byteCount: 7)
        let messages = [
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "What is this?", attachments: [image("SECRET-NAME-Q4W9.png"), text]),
            ChatMessage(role: .assistant, content: "A cat."),
            ChatMessage(role: .user, content: "And these?", attachments: [pdf, image("b.png"), image("c.heic")]),
        ]

        let events = await allEvents(makeService(engine).generate(request(messages), using: model))

        // Three images: one from earlier in the conversation, which is in this prompt too,
        // and two with the message being answered. Text files and PDFs are not images.
        let metrics = try #require(events.last?.metrics)
        #expect(metrics.images == 3)
        #expect(metrics.toolsOffered == 0)
        #expect(!String(describing: metrics).contains("SECRET-NAME-Q4W9"))
    }

    @Test func aRequestWithOnlyTextAttachmentsHasNoImages() async throws {
        let engine = ScriptedEngine(responses: [.reply("Read.", promptTokens: 40)])
        let text = Attachment(kind: .text, fileName: "notes.txt", text: "some notes", byteCount: 10)
        let messages = [ChatMessage(role: .user, content: "Read this.", attachments: [text])]

        let events = await allEvents(makeService(engine).generate(request(messages), using: model))

        #expect(events.last?.metrics?.images == 0)
    }

    /// The count is of what the model is shown. A model that does not take images is not
    /// sent the ones on earlier messages, so its rows have none, and it refuses a message
    /// that asks about one before anything is measured.
    @Test func aModelThatDoesNotTakeImagesIsShownNone() async throws {
        let engine = ScriptedEngine(responses: [.reply("In words, then.", promptTokens: 40)])
        let service = makeService(engine)
        let earlier = [
            ChatMessage(role: .user, content: "What is this?", attachments: [image("a.png"), image("b.png")]),
            ChatMessage(role: .assistant, content: "Two pictures."),
            ChatMessage(role: .user, content: "Say it in words."),
        ]

        let events = await allEvents(service.generate(request(earlier), using: textModel))

        let metrics = try #require(events.last?.metrics)
        #expect(metrics.images == 0)
        #expect(await engine.requests.first?.imageCount == 0, "The engine was not handed them either")
        // The same conversation, to the model that takes images: both are in the prompt.
        await engine.enqueue(.reply("Two pictures still.", promptTokens: 170))
        let seen = await allEvents(service.generate(request(earlier), using: model))
        #expect(seen.last?.metrics?.images == 2)

        // Asked about an image, the text model refuses, and there is nothing to record.
        let asking = request([ChatMessage(role: .user, content: "And this?", attachments: [image()])])
        let refused = await allEvents(service.generate(asking, using: textModel))
        #expect(refused == [.failed(.imagesNotSupported, nil)])
    }

    /// The count is of the prompt the model is shown. An image in an exchange that was
    /// dropped to fit the context window is not in it.
    @Test func imagesInTrimmedMessagesAreNotCounted() async throws {
        let engine = ScriptedEngine(responses: [.reply("Only the last.", promptTokens: 1600)])
        let latest = ChatMessage(role: .user, content: words(1600), attachments: [image("kept.png")])
        let messages = [
            ChatMessage(role: .user, content: words(1600), attachments: [image("a.png"), image("b.png")]),
            ChatMessage(role: .assistant, content: "Two pictures."),
            latest,
        ]

        let events = await allEvents(makeService(engine).generate(request(messages), using: model))

        #expect(events.contains(.contextTrimmed(firstIncludedMessageID: latest.id)))
        #expect(await engine.requests.first?.messages == [latest])
        #expect(events.last?.metrics?.images == 1)
    }

    // MARK: - Responses that did not end normally

    @Test func aStoppedResponseKeepsTheCountsMadeUntilThen() async throws {
        let response = ScriptedEngine.Response.complete([
            .init("Let me look."),
            .init("", tokens: 9), .toolCall(Self.call),
            .init("", tokens: 7), .rejectedToolCall(Self.refused),
            .init("more"),
            .init("", tokens: 9), .toolCall(Self.secondCall),
        ])
        let (engine, gate) = await gatedEngine(response, chunk: 6)
        let service = makeService(engine)
        let asked = request(
            [ChatMessage(role: .user, content: "Look.", attachments: [image()])],
            tools: [Self.read, Self.write],
            origin: .quickAsk
        )

        var iterator = service.generate(asked, using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .text("more") })
        await service.cancelGeneration(conversationID: asked.conversationID)
        let rest = await remainingEvents(from: &iterator)
        gate.open()

        let metrics = try #require(rest.last?.metrics)
        #expect(metrics.stopReason == .cancelled)
        #expect(metrics.toolsOffered == 2)
        #expect(metrics.toolCalls == 1, "The call made before the stop; the one after it never happened")
        #expect(metrics.toolCallsRejected == 1)
        #expect(metrics.images == 1)
        #expect(metrics.origin == .quickAsk)
        #expect(metrics.outputTokens == 18)
    }

    @Test func aFailedResponseKeepsTheCountsMadeUntilThen() async throws {
        let engine = ScriptedEngine(responses: [
            ScriptedEngine.Response(
                chunks: [
                    .init("Trying."),
                    .init("", tokens: 7), .rejectedToolCall(Self.refused),
                    .init("", tokens: 9), .toolCall(Self.call),
                ],
                failure: Boom()
            )
        ])
        let asked = request(
            [ChatMessage(role: .user, content: "Look.", attachments: [image(), image()])],
            tools: [Self.read]
        )

        let events = await allEvents(makeService(engine).generate(asked, using: model))

        let metrics = try #require(events.last?.metrics)
        #expect(events.last == .failed(.generationFailed(detail: "InferenceTests.Boom"), metrics))
        #expect(metrics.stopReason == .error)
        #expect(metrics.toolsOffered == 1)
        #expect(metrics.toolCalls == 1)
        #expect(metrics.toolCallsRejected == 1)
        #expect(metrics.images == 2)
        #expect(metrics.origin == .window)
    }

    /// A response that was stopped before it started measured nothing. What its request
    /// says is still in its metrics, so they never contradict the request.
    @Test func aResponseStoppedBeforeItStartedKeepsWhatItsRequestSays() async throws {
        // Stopped while waiting behind another response.
        let (engine, gate) = await gatedEngine(.reply("one"), chunk: 0)
        let service = makeService(engine)
        var first = service.generate(request(), using: model).makeAsyncIterator()
        _ = await events(from: &first, through: { $0 == .started })
        let waiting = request(
            [ChatMessage(role: .user, content: "Hi", attachments: [image()])],
            tools: [Self.read],
            origin: .quickAsk
        )
        var second = service.generate(waiting, using: model).makeAsyncIterator()
        #expect(await second.next() == .queued)
        await service.cancelGeneration(conversationID: waiting.conversationID)
        let ended = await remainingEvents(from: &second)
        gate.open()
        _ = await remainingEvents(from: &first)

        let expected = GenerationMetrics(stopReason: .cancelled, toolsOffered: 1, images: 1, origin: .quickAsk)
        #expect(ended == [.finished(expected)])

        // Stopped while its model was loading.
        let loading = ScriptedEngine(responses: [.reply("never")])
        let loadGate = ScriptedEngine.Gate()
        await loading.setLoadHook { await loadGate.wait() }
        let other = makeService(loading)
        let asked = request(tools: [Self.read, Self.write], origin: .quickAsk)
        var iterator = other.generate(asked, using: model).makeAsyncIterator()
        _ = await events(from: &iterator, through: { $0 == .loading(1) })
        await other.cancelGeneration(conversationID: asked.conversationID)
        loadGate.open()
        let rest = await remainingEvents(from: &iterator)

        let metrics = try #require(rest.last?.metrics)
        #expect(metrics.stopReason == .cancelled)
        #expect(metrics.toolsOffered == 2)
        #expect(metrics.toolCalls == 0)
        #expect(metrics.images == 0)
        #expect(metrics.origin == .quickAsk)
        #expect(await loading.requests.isEmpty)
    }

    // MARK: - Where it was asked for

    @Test(arguments: GenerationOrigin.allCases)
    func theOriginOfTheRequestIsTheOriginOfTheResponse(origin: GenerationOrigin) async throws {
        let engine = ScriptedEngine(responses: [.reply("Hello", promptTokens: 5)])

        let events = await allEvents(makeService(engine).generate(request(origin: origin), using: model))

        #expect(events.last?.metrics?.origin == origin)
        // The engine is handed the request as it was asked; the origin changes nothing else.
        #expect(await engine.requests.first?.origin == origin)
    }

    // MARK: - The meter

    @Test func aMeterWithNoCountsReportsAPlainResponse() {
        var meter = GenerationMeter(startedAt: .zero, loadMs: nil, contextWindow: nil)
        _ = meter.recordChunk(tokens: 3, at: .seconds(1))

        let metrics = meter.metrics(stopReason: .end, peakMemoryBytes: nil)

        #expect(metrics.toolsOffered == 0)
        #expect(metrics.toolCalls == 0)
        #expect(metrics.toolCallsRejected == 0)
        #expect(metrics.images == 0)
        #expect(metrics.origin == .window)
        #expect(GenerationMeter.RequestCounts() == GenerationMeter.RequestCounts(toolsOffered: 0, images: 0))
    }

    @Test func aMeterCountsEachCallOnce() {
        let counts = GenerationMeter.RequestCounts(toolsOffered: 4, images: 2, origin: .quickAsk)
        var meter = GenerationMeter(startedAt: .zero, loadMs: nil, contextWindow: 4096, counts: counts)
        meter.recordToolCall()
        meter.recordRejectedToolCall()
        meter.recordToolCall()
        meter.recordToolCall()

        let metrics = meter.metrics(stopReason: .end, peakMemoryBytes: nil)

        #expect(metrics.toolsOffered == 4)
        #expect(metrics.toolCalls == 3)
        #expect(metrics.toolCallsRejected == 1)
        #expect(metrics.images == 2)
        #expect(metrics.origin == .quickAsk)
    }
}
