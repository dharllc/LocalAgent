import AppCore
import Foundation

/// Measures one response. Definitions are in docs/spec/analytics.md.
///
/// The service owns the measuring so the numbers mean the same thing whatever the engine
/// library reports: it counts tokens from the chunks it receives and times them with its own
/// clock. That also means a cancelled response, which may never get the engine's summary,
/// still has metrics. The summary supplies only what the service cannot see: how many
/// prompt tokens there were, how many came from the prompt cache, and how long the prompt took.
struct GenerationMeter: Sendable {
    /// How often a live progress value is produced while streaming.
    static let progressInterval = Duration.milliseconds(250)

    /// What is known about a response from its request alone: counts and where it was asked
    /// for. Numbers and one fixed word; nothing here names a tool or a file.
    struct RequestCounts: Hashable, Sendable {
        /// How many tool definitions the request offers.
        var toolsOffered = 0
        /// How many images the request shows the model.
        var images = 0
        var origin = GenerationOrigin.window
    }

    private let startedAt: Duration
    private let loadMs: Double?
    private let contextWindow: Int?
    private let counts: RequestCounts
    private var firstChunkAt: Duration?
    private var lastChunkAt: Duration?
    private var lastProgressAt: Duration?
    private var outputTokens = 0
    private var toolCalls = 0
    private var toolCallsRejected = 0
    private var summary: EngineSummary?

    /// - Parameters:
    ///   - startedAt: When the request was handed to the engine. Time to first token runs from here.
    ///   - loadMs: Model load time, if this response triggered a load.
    ///   - contextWindow: Context size in effect.
    ///   - counts: What the request says about the response.
    init(startedAt: Duration, loadMs: Double?, contextWindow: Int?, counts: RequestCounts = RequestCounts()) {
        self.startedAt = startedAt
        self.loadMs = loadMs
        self.contextWindow = contextWindow
        self.counts = counts
    }

    /// The engine's own stop reason, once its summary has arrived.
    var engineStopReason: StopReason? { summary?.stopReason }

    /// The engine's own token counts for the prompt and the response, once its summary has
    /// arrived.
    var engineTokens: (prompt: Int, output: Int)? {
        summary.map { ($0.promptTokens, $0.outputTokens) }
    }

    /// Counts a chunk that arrived at `now`. Returns a progress value when one is due: on
    /// the first chunk, then at most once per `progressInterval`.
    mutating func recordChunk(tokens: Int, at now: Duration) -> GenerationProgress? {
        let first = firstChunkAt ?? now
        firstChunkAt = first
        lastChunkAt = now
        outputTokens += max(0, tokens)
        if let last = lastProgressAt, now - last < Self.progressInterval { return nil }
        lastProgressAt = now
        return GenerationProgress(
            outputTokens: outputTokens,
            tokensPerSecond: Self.rate(outputTokens, per: (now - first).inSeconds)
        )
    }

    /// Counts a tool call the engine accepted. Only that there was one is kept.
    mutating func recordToolCall() {
        toolCalls += 1
    }

    /// Counts a tool call the engine refused. Only that there was one is kept.
    mutating func recordRejectedToolCall() {
        toolCallsRejected += 1
    }

    mutating func recordSummary(_ summary: EngineSummary) {
        self.summary = summary
    }

    func metrics(stopReason: StopReason, peakMemoryBytes: Int64?) -> GenerationMetrics {
        let generation = zip2(firstChunkAt, lastChunkAt).map { $1 - $0 } ?? .zero
        let processed = summary.map { max(0, $0.promptTokens - $0.promptTokensCached) }
        return GenerationMetrics(
            promptTokens: summary?.promptTokens ?? 0,
            promptTokensCached: summary?.promptTokensCached ?? 0,
            outputTokens: outputTokens,
            loadMs: loadMs,
            ttftMs: firstChunkAt.map { ($0 - startedAt).inMilliseconds },
            promptMs: summary.map { $0.promptSeconds * 1000 },
            generationMs: generation.inMilliseconds,
            promptTPS: zip2(processed, summary?.promptSeconds).flatMap { Self.rate($0, per: $1) },
            generationTPS: Self.rate(outputTokens, per: generation.inSeconds),
            peakMemoryBytes: peakMemoryBytes,
            stopReason: stopReason,
            contextWindow: contextWindow,
            toolsOffered: counts.toolsOffered,
            toolCalls: toolCalls,
            toolCallsRejected: toolCallsRejected,
            images: counts.images,
            origin: counts.origin
        )
    }

    /// `count ÷ seconds`, or nil when no time has passed and a rate means nothing.
    static func rate(_ count: Int, per seconds: Double) -> Double? {
        seconds > 0 ? Double(count) / seconds : nil
    }
}

/// Both values, or nil if either is missing.
private func zip2<A, B>(_ first: A?, _ second: B?) -> (A, B)? {
    first.flatMap { value in second.map { (value, $0) } }
}
