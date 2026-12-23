import AppCore
import Foundation
import Testing

/// Encodes `value` as JSON and decodes it back.
func roundTrip<T: Codable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
}

/// The top-level JSON object `value` encodes to.
func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
    let data = try JSONEncoder().encode(value)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// Decodes `type` from a JSON literal.
func decode<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

/// Fixed values shared by the suites. Nothing here depends on the clock or on random ids.
enum Fixture {
    static let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
    static let laterDate = Date(timeIntervalSinceReferenceDate: 800_000_060)

    static let sourceFolder = "/Users/test/.cache/huggingface/hub"
    static let repoID = "mlx-community/DeepSeek-Prover-V2-7B-8bit"

    static let ref = ModelRef(sourceFolder: sourceFolder, repoID: repoID, revision: "rev-a")

    /// Every field set to a distinct, non-default value.
    static let settings = GenerationSettings(
        temperature: 0.25,
        topP: 0.5,
        topK: 40,
        repetitionPenalty: 1.1,
        maxTokens: 512,
        contextWindow: 8192,
        seed: 42
    )

    /// Every field set to a distinct value.
    static let overrides = GenerationSettingsOverrides(
        temperature: 0.25,
        topP: 0.5,
        topK: 40,
        repetitionPenalty: 1.1,
        maxTokens: 512,
        contextWindow: 8192,
        seed: 42
    )

    /// Every field set to a distinct, non-default value.
    static let metrics = GenerationMetrics(
        promptTokens: 120,
        promptTokensCached: 100,
        outputTokens: 512,
        loadMs: 2400.5,
        ttftMs: 410.25,
        promptMs: 380,
        generationMs: 10_600,
        promptTPS: 52.6,
        generationTPS: 48.3,
        peakMemoryBytes: 9_876_543_210,
        stopReason: .maxTokens,
        contextWindow: 8192,
        toolsOffered: 6,
        toolCalls: 3,
        toolCallsRejected: 1,
        images: 2,
        origin: .quickAsk
    )

    static let record = GenerationRecord(
        id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        createdAt: date,
        modelRef: ref.analyticsKey,
        engineVersion: "0.0.0-test",
        quantization: "8bit",
        anonymous: true,
        metrics: metrics,
        appVersion: "0.1.0"
    )
}
