import AppCore
import Foundation
import Testing

@Suite struct StopReasonTests {
    /// The `generations.stop_reason` values in docs/spec/analytics.md.
    @Test(arguments: [
        (StopReason.end, "end"),
        (.maxTokens, "max_tokens"),
        (.cancelled, "cancelled"),
        (.error, "error"),
    ])
    func rawValue(reason: StopReason, raw: String) {
        #expect(reason.rawValue == raw)
        #expect(StopReason(rawValue: raw) == reason)
    }

    @Test func hasExactlyFourCases() {
        #expect(StopReason.allCases == [.end, .maxTokens, .cancelled, .error])
    }

    @Test func rejectsTheSwiftCaseName() {
        #expect(StopReason(rawValue: "maxTokens") == nil)
        #expect(throws: DecodingError.self) { try decode([StopReason].self, from: #"["maxTokens"]"#) }
    }

    @Test func codableUsesTheRawValue() throws {
        #expect(try decode([StopReason].self, from: #"["max_tokens","end"]"#) == [.maxTokens, .end])
        #expect(try roundTrip(StopReason.allCases) == StopReason.allCases)
    }
}

@Suite struct GenerationRequestTests {
    let conversationID = UUID(uuidString: "EEEEEEEE-0000-0000-0000-000000000005")!
    let messages = [
        ChatMessage(
            id: UUID(uuidString: "EEEEEEEE-0000-0000-0000-000000000006")!,
            role: .system,
            content: "Be brief.",
            createdAt: Fixture.date
        ),
        ChatMessage(
            id: UUID(uuidString: "EEEEEEEE-0000-0000-0000-000000000007")!,
            role: .user,
            content: "hello",
            createdAt: Fixture.laterDate
        ),
    ]

    @Test func initStoresEveryFieldAndKeepsMessageOrder() {
        let request = GenerationRequest(conversationID: conversationID, messages: messages, settings: Fixture.settings)
        #expect(request.conversationID == conversationID)
        #expect(request.messages == messages)
        #expect(request.messages.map(\.role) == [.system, .user])
        #expect(request.settings == Fixture.settings)
    }

    /// Loading a model the memory check refuses takes an explicit yes on the request.
    @Test func theMemoryCheckIsNotOverriddenUnlessTheRequestSaysSo() {
        var request = GenerationRequest(conversationID: conversationID, messages: messages, settings: Fixture.settings)
        #expect(!request.allowsOversizedModel)

        let overriding = GenerationRequest(
            conversationID: conversationID,
            messages: messages,
            settings: Fixture.settings,
            allowsOversizedModel: true
        )
        #expect(overriding.allowsOversizedModel)
        #expect(overriding != request)
        request.allowsOversizedModel = true
        #expect(overriding == request)
    }

    @Test func equalityComparesConversationMessagesAndSettings() {
        let request = GenerationRequest(conversationID: conversationID, messages: messages, settings: Fixture.settings)
        var otherConversation = request
        otherConversation.conversationID = UUID(uuidString: "EEEEEEEE-0000-0000-0000-000000000008")!
        var reordered = request
        reordered.messages.reverse()
        var otherSettings = request
        otherSettings.settings.temperature = 0

        #expect(Set([request, request, otherConversation, reordered, otherSettings]).count == 4)
    }

    /// A plain chat offers no tools unless the request says so, and two requests that
    /// offer different tools are different requests.
    @Test func aRequestOffersNoToolsUnlessItSaysSo() {
        let plain = GenerationRequest(conversationID: conversationID, messages: messages, settings: Fixture.settings)
        #expect(plain.tools.isEmpty)

        let tool = ToolSpec(name: "read_file", description: "Read a file.", parameters: ["type": "object"])
        let withTools = GenerationRequest(
            conversationID: conversationID,
            messages: messages,
            settings: Fixture.settings,
            tools: [tool]
        )
        #expect(withTools.tools == [tool])
        #expect(!withTools.allowsOversizedModel)
        #expect(withTools != plain)
        var same = plain
        same.tools = [tool]
        #expect(same == withTools)
    }

    /// A response is asked for in a window unless the request says it was the quick-ask
    /// panel. The origin goes into the response's metrics and changes nothing else.
    @Test func aRequestIsAskedFromAWindowUnlessItSaysSo() {
        let plain = GenerationRequest(conversationID: conversationID, messages: messages, settings: Fixture.settings)
        #expect(plain.origin == .window)

        let quick = GenerationRequest(
            conversationID: conversationID,
            messages: messages,
            settings: Fixture.settings,
            origin: .quickAsk
        )
        #expect(quick.origin == .quickAsk)
        #expect(quick != plain)
        var same = plain
        same.origin = .quickAsk
        #expect(same == quick)
    }
}

@Suite struct GenerationEventTests {
    let error = InferenceError.generationFailed(detail: "test")

    @Test func everyKindOfEventIsDistinct() {
        let events: Set<GenerationEvent> = [
            .queued,
            .loading(0.5),
            .contextTrimmed(firstIncludedMessageID: UUID()),
            .started,
            .thinking("a"),
            .text("a"),
            .progress(GenerationProgress(outputTokens: 1, tokensPerSecond: nil)),
            .toolCall(ToolCall(id: "c", name: "read_file")),
            .rejectedToolCall(RejectedToolCall(id: "c", reason: .malformed, toolName: "read_file")),
            .finished(Fixture.metrics),
            .failed(error, nil),
        ]
        #expect(events.count == 11)
    }

    /// A tool call event carries the call as the model made it, and a rejected one says
    /// why and, when known, for which tool.
    @Test func toolCallEventsCarryTheCall() {
        let call = ToolCall(id: "c1", name: "read_file", arguments: ["path": "a.txt"])
        var other = call
        other.arguments = ["path": "b.txt"]
        #expect(GenerationEvent.toolCall(call) == .toolCall(call))
        #expect(GenerationEvent.toolCall(call) != .toolCall(other))

        let rejection = RejectedToolCall(id: "c1", reason: .incomplete, toolName: "read_file")
        #expect(GenerationEvent.rejectedToolCall(rejection) == .rejectedToolCall(rejection))
        #expect(
            GenerationEvent.rejectedToolCall(rejection)
                != .rejectedToolCall(RejectedToolCall(id: "c1", reason: .malformed, toolName: "read_file"))
        )
        guard case .toolCall(let carried) = GenerationEvent.toolCall(call) else {
            Issue.record("expected a tool call event")
            return
        }
        #expect(carried.arguments["path"]?.stringValue == "a.txt")
    }

    /// The trim event says where the model's view of the conversation now begins.
    @Test func contextTrimmedCarriesTheFirstMessageStillIncluded() {
        let id = UUID()
        #expect(
            GenerationEvent.contextTrimmed(firstIncludedMessageID: id) == .contextTrimmed(firstIncludedMessageID: id)
        )
        #expect(
            GenerationEvent.contextTrimmed(firstIncludedMessageID: id)
                != .contextTrimmed(firstIncludedMessageID: UUID())
        )
    }

    /// Thinking and answer text are separate streams even when the text is the same.
    @Test func thinkingAndTextWithTheSamePayloadAreDifferentEvents() {
        #expect(GenerationEvent.thinking("a") != .text("a"))
    }

    @Test func equalityComparesAssociatedValues() {
        #expect(GenerationEvent.loading(0.25) == .loading(0.25))
        #expect(GenerationEvent.loading(0.25) != .loading(0.75))
        #expect(GenerationEvent.text("a") == .text("a"))
        #expect(GenerationEvent.text("a") != .text("b"))
        #expect(GenerationEvent.finished(Fixture.metrics) == .finished(Fixture.metrics))
        #expect(GenerationEvent.finished(Fixture.metrics) != .finished(GenerationMetrics()))
    }

    /// A failure before generation started carries no metrics; one after does.
    @Test func failedCarriesItsErrorAndOptionalMetrics() {
        let early = GenerationEvent.failed(.noChatTemplate, nil)
        let midStream = GenerationEvent.failed(error, Fixture.metrics)

        #expect(early != midStream)
        #expect(midStream != .failed(error, nil))
        #expect(midStream == .failed(error, Fixture.metrics))

        guard case .failed(let carriedError, let carriedMetrics) = midStream else {
            Issue.record("expected a failed event")
            return
        }
        #expect(carriedError == error)
        #expect(carriedMetrics == Fixture.metrics)
    }
}

@Suite struct GenerationProgressTests {
    @Test func initStoresEveryField() {
        let progress = GenerationProgress(outputTokens: 64, tokensPerSecond: 48.2)
        #expect(progress.outputTokens == 64)
        #expect(progress.tokensPerSecond == 48.2)
    }

    @Test func speedIsNilUntilItCanBeComputed() {
        let progress = GenerationProgress(outputTokens: 1, tokensPerSecond: nil)
        #expect(progress.tokensPerSecond == nil)
        #expect(progress != GenerationProgress(outputTokens: 1, tokensPerSecond: 0))
    }
}

@Suite struct GenerationMetricsTests {
    @Test func initStoresEveryField() {
        let metrics = Fixture.metrics
        #expect(metrics.promptTokens == 120)
        #expect(metrics.promptTokensCached == 100)
        #expect(metrics.outputTokens == 512)
        #expect(metrics.loadMs == 2400.5)
        #expect(metrics.ttftMs == 410.25)
        #expect(metrics.promptMs == 380)
        #expect(metrics.generationMs == 10_600)
        #expect(metrics.promptTPS == 52.6)
        #expect(metrics.generationTPS == 48.3)
        #expect(metrics.peakMemoryBytes == 9_876_543_210)
        #expect(metrics.stopReason == .maxTokens)
        #expect(metrics.contextWindow == 8192)
        #expect(metrics.toolsOffered == 6)
        #expect(metrics.toolCalls == 3)
        #expect(metrics.toolCallsRejected == 1)
        #expect(metrics.images == 2)
        #expect(metrics.origin == .quickAsk)
    }

    /// Counts default to zero and every measurement that may be missing defaults to nil
    /// (not zero), so an unmeasured value is never mistaken for a measured one.
    @Test func defaultsAreZeroCountsAndMissingMeasurements() {
        let metrics = GenerationMetrics()
        #expect(metrics.promptTokens == 0)
        #expect(metrics.promptTokensCached == 0)
        #expect(metrics.outputTokens == 0)
        #expect(metrics.loadMs == nil)
        #expect(metrics.ttftMs == nil)
        #expect(metrics.promptMs == nil)
        #expect(metrics.generationMs == 0)
        #expect(metrics.promptTPS == nil)
        #expect(metrics.generationTPS == nil)
        #expect(metrics.peakMemoryBytes == nil)
        #expect(metrics.stopReason == .end)
        #expect(metrics.contextWindow == nil)
        // A plain chat in a window: no tools, no calls, no images.
        #expect(metrics.toolsOffered == 0)
        #expect(metrics.toolCalls == 0)
        #expect(metrics.toolCallsRejected == 0)
        #expect(metrics.images == 0)
        #expect(metrics.origin == .window)
    }

    /// docs/spec/analytics.md: a response to a prompt with images is left out of the
    /// averages of prompt speed and time to first token, and of nothing else.
    @Test(arguments: [(8, 0, true, true), (8, 1, true, false), (7, 0, false, false), (7, 3, false, false)])
    func promptAveragesAlsoLeaveOutImageTurns(outputTokens: Int, images: Int, counts: Bool, countsForPrompt: Bool) {
        let metrics = GenerationMetrics(outputTokens: outputTokens, images: images)
        #expect(metrics.countsTowardAverages == counts)
        #expect(metrics.countsTowardPromptAverages == countsForPrompt)
    }

    /// Tool calls do not take a response out of any average: a response that calls a tool
    /// is measured like any other.
    @Test func toolCallsDoNotChangeWhatCounts() {
        let metrics = GenerationMetrics(outputTokens: 40, toolsOffered: 6, toolCalls: 2, toolCallsRejected: 1)
        #expect(metrics.countsTowardAverages)
        #expect(metrics.countsTowardPromptAverages)
    }

    // MARK: countsTowardAverages

    /// docs/spec/analytics.md: "Responses with fewer than 8 output tokens are stored but
    /// left out of averages".
    @Test func minimumTokensForAveragesIsEight() {
        #expect(GenerationMetrics.minimumTokensForAverages == 8)
    }

    @Test(arguments: [(0, false), (1, false), (7, false), (8, true), (9, true), (512, true)])
    func countsTowardAveragesFromEightOutputTokens(outputTokens: Int, expected: Bool) {
        #expect(GenerationMetrics(outputTokens: outputTokens).countsTowardAverages == expected)
    }

    /// Only output tokens decide. A long prompt does not make a seven-token response count.
    @Test func countsTowardAveragesIgnoresPromptTokens() {
        #expect(!GenerationMetrics(promptTokens: 4000, promptTokensCached: 4000, outputTokens: 7).countsTowardAverages)
        #expect(GenerationMetrics(promptTokens: 0, outputTokens: 8).countsTowardAverages)
    }

    /// docs/spec/analytics.md: "Cancelled responses count, using the tokens produced before
    /// cancelling." The stop reason does not change the rule.
    @Test(arguments: StopReason.allCases)
    func countsTowardAveragesIgnoresTheStopReason(reason: StopReason) {
        #expect(GenerationMetrics(outputTokens: 8, stopReason: reason).countsTowardAverages)
        #expect(!GenerationMetrics(outputTokens: 7, stopReason: reason).countsTowardAverages)
    }

    // MARK: Coding

    @Test func equalityComparesEveryField() {
        var changed = Fixture.metrics
        #expect(changed == Fixture.metrics)
        changed.peakMemoryBytes = nil
        #expect(changed != Fixture.metrics)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        #expect(try roundTrip(Fixture.metrics) == Fixture.metrics)
        #expect(try roundTrip(GenerationMetrics()) == GenerationMetrics())
    }

    @Test func stopReasonEncodesAsTheColumnValue() throws {
        #expect(try jsonObject(Fixture.metrics)["stopReason"] as? String == "max_tokens")
    }

    @Test(arguments: GenerationOrigin.allCases)
    func everyOriginSurvivesCodingAsItsColumnValue(origin: GenerationOrigin) throws {
        let metrics = GenerationMetrics(origin: origin)
        #expect(try roundTrip(metrics).origin == origin)
        #expect(try jsonObject(metrics)["origin"] as? String == origin.rawValue)
    }

    @Test func peakMemorySurvivesCodingBeyondThirtyTwoBits() throws {
        let metrics = GenerationMetrics(peakMemoryBytes: 128 * 1024 * 1024 * 1024)
        #expect(try roundTrip(metrics).peakMemoryBytes == 137_438_953_472)
    }
}

@Suite struct GenerationRecordTests {
    @Test func initStoresEveryField() {
        let record = Fixture.record
        #expect(record.id == UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        #expect(record.createdAt == Fixture.date)
        #expect(record.modelRef == "mlx-community/DeepSeek-Prover-V2-7B-8bit@rev-a")
        #expect(record.engineVersion == "0.0.0-test")
        #expect(record.quantization == "8bit")
        #expect(record.anonymous)
        #expect(record.metrics == Fixture.metrics)
        #expect(record.appVersion == "0.1.0")
    }

    @Test func idAndTimestampDefaultToFreshValues() {
        let before = Date()
        let first = makeRecord()
        let second = makeRecord()
        let after = Date()

        #expect(first.id != second.id)
        #expect(first.createdAt >= before && first.createdAt <= after)
    }

    @Test func quantizationMayBeUnknown() throws {
        let record = makeRecord(quantization: nil)
        #expect(record.quantization == nil)
        #expect(try roundTrip(record) == record)
    }

    /// A record is built from a descriptor's analytics key and quantization label, which is
    /// how `generations.model_ref` and `generations.quantization` get their values.
    @Test func modelColumnsComeFromTheDescriptor() {
        let descriptor = ModelDescriptor(
            ref: Fixture.ref,
            directory: nil,
            format: .mlx,
            availability: .available,
            quantizationBits: 8
        )
        let record = GenerationRecord(
            modelRef: descriptor.ref.analyticsKey,
            engineVersion: "0.0.0-test",
            quantization: descriptor.quantizationLabel,
            anonymous: false,
            metrics: Fixture.metrics,
            appVersion: "0.1.0"
        )
        #expect(record.modelRef == "mlx-community/DeepSeek-Prover-V2-7B-8bit@rev-a")
        #expect(record.quantization == "8bit")
        #expect(!record.modelRef.contains(Fixture.sourceFolder))
    }

    @Test func equalityComparesEveryField() {
        var persisted = Fixture.record
        #expect(persisted == Fixture.record)
        persisted.anonymous = false
        #expect(persisted != Fixture.record)
        #expect(persisted.id == Fixture.record.id)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        #expect(try roundTrip(Fixture.record) == Fixture.record)
    }

    private func makeRecord(quantization: String? = "8bit") -> GenerationRecord {
        GenerationRecord(
            modelRef: Fixture.ref.analyticsKey,
            engineVersion: "0.0.0-test",
            quantization: quantization,
            anonymous: false,
            metrics: GenerationMetrics(),
            appVersion: "0.1.0"
        )
    }
}
