import AppCore
import Foundation

@testable import AppUI

extension GenerationRecord {
    /// A `generations` row with plausible numbers around the given speed.
    static func sample(
        _ modelRef: String = "org/model@rev",
        at date: Date = Harness.now,
        speed: Double? = 50,
        tokens: Int = 200,
        promptSpeed: Double? = 2000,
        ttft: Double? = 400,
        generationMs: Double? = nil,
        anonymous: Bool = false,
        stopReason: StopReason = .end,
        appVersion: String = "0.1.0",
        id: UUID = UUID(),
        toolsOffered: Int = 0,
        toolCalls: Int = 0,
        toolCallsRejected: Int = 0,
        images: Int = 0,
        origin: GenerationOrigin = .window
    ) -> GenerationRecord {
        GenerationRecord(
            id: id,
            createdAt: date,
            modelRef: modelRef,
            engineVersion: "0.32.3",
            quantization: "8bit",
            anonymous: anonymous,
            metrics: GenerationMetrics(
                promptTokens: 900,
                promptTokensCached: 300,
                outputTokens: tokens,
                loadMs: nil,
                ttftMs: ttft,
                promptMs: 300,
                generationMs: generationMs ?? speed.map { Double(tokens) / $0 * 1000 } ?? 0,
                promptTPS: promptSpeed,
                generationTPS: speed,
                peakMemoryBytes: 7_500_000_000,
                stopReason: stopReason,
                contextWindow: 8192,
                toolsOffered: toolsOffered,
                toolCalls: toolCalls,
                toolCallsRejected: toolCallsRejected,
                images: images,
                origin: origin
            ),
            appVersion: appVersion
        )
    }
}

/// Made-up analytics for rendering the dashboard: several models used over some weeks.
/// The numbers come from a fixed sequence, so every run draws the same picture.
enum AnalyticsSamples {
    struct Model {
        var ref: String
        var speed: Double
        var responses: Int
    }

    /// Names chosen to stress the layout: two organizations with the same repository name,
    /// two revisions of one repository, and one very long name.
    static let models = [
        Model(ref: "mlx-community/DeepSeek-Prover-V2-7B-8bit@1a2b3c4d5e6f7a8b", speed: 49, responses: 260),
        Model(ref: "mlx-community/Qwen3-4B-Instruct-4bit@9f8e7d6c5b4a3210", speed: 96, responses: 140),
        Model(ref: "lmstudio-community/Qwen3-4B-Instruct-4bit@0011223344556677", speed: 91, responses: 35),
        Model(ref: "mlx-community/gemma-3-27b-it-qat-4bit@aa11bb22cc33dd44", speed: 21, responses: 80),
        Model(ref: "mlx-community/Llama-3.3-70B-Instruct-4bit@1111111aaaaaaa", speed: 9.2, responses: 24),
        Model(ref: "mlx-community/Llama-3.3-70B-Instruct-4bit@2222222bbbbbbb", speed: 10.4, responses: 18),
        Model(
            ref: "mlx-community/Qwen3-4B-Instruct-2507-4bit@cafe0123",
            speed: 27,
            responses: 40
        ),
        Model(ref: "mlx-community/Phi-4-mini-instruct-8bit@5555aaaa", speed: 118, responses: 60),
        Model(ref: "mlx-community/SmolLM3-3B-4bit@6666bbbb", speed: 142, responses: 22),
        Model(ref: "mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit@7777cccc", speed: 64, responses: 48),
        Model(ref: "mlx-community/Devstral-Small-2507-6bit@8888dddd", speed: 31, responses: 30),
        Model(ref: "mlx-community/granite-4.0-h-tiny-8bit@9999eeee", speed: 77, responses: 12),
        Model(ref: "local/experiment", speed: 55, responses: 6),
    ]

    /// Rows for the first `modelCount` models, spread over the `days` before `Harness.now`.
    /// Half-way through, the app version changes and every model gets a tenth slower, which
    /// is the kind of regression the speed-over-time chart is for.
    static func records(modelCount: Int = models.count, days: Double = 42) -> [GenerationRecord] {
        var random = Sequence(seed: 0x5EED)
        var records: [GenerationRecord] = []
        for model in models.prefix(modelCount) {
            for _ in 0..<model.responses {
                let age = random.unit() * days * 86_400
                let updated = age < days * 86_400 / 2
                let noise = 1 + (random.unit() - 0.5) * 0.16
                // Now and then something else was using the machine.
                let dip = random.unit() < 0.04 ? 0.55 : 1
                let short = random.unit() < 0.05
                records.append(
                    .sample(
                        model.ref,
                        at: Harness.now.addingTimeInterval(-age),
                        speed: model.speed * noise * dip * (updated ? 0.9 : 1),
                        tokens: short ? 3 : 40 + Int(random.unit() * 900),
                        promptSpeed: model.speed * 40 * noise,
                        ttft: 9000 / model.speed * noise,
                        anonymous: random.unit() < 0.2,
                        stopReason: random.unit() < 0.1 ? .cancelled : .end,
                        appVersion: updated ? "0.2.0" : "0.1.0",
                        id: random.uuid()
                    )
                )
            }
        }
        return records.sorted { $0.createdAt < $1.createdAt }
    }

    /// The same rows as someone would have them who also uses tools, images and the
    /// quick-ask panel: the first model is used as an agent and writes a bad call now and
    /// then, the second is shown images, which it reads slowly, and one response in six
    /// was asked from the panel. The other models have neither tools nor images.
    static func recordsWithToolsImagesAndQuickAsk(modelCount: Int = 5) -> [GenerationRecord] {
        var random = Sequence(seed: 0xC0FFEE)
        let agent = models[0].ref
        let vision = models[1].ref
        return records(modelCount: modelCount).map { record in
            var record = record
            if record.modelRef == agent, random.unit() < 0.7 {
                record.metrics.toolsOffered = 6
                record.metrics.toolCalls = Int(random.unit() * 4)
                record.metrics.toolCallsRejected = random.unit() < 0.12 ? 1 : 0
            }
            if record.modelRef == vision, random.unit() < 0.3 {
                record.metrics.images = 1 + Int(random.unit() * 2)
                record.metrics.promptTPS = record.metrics.promptTPS.map { $0 / 25 }
                record.metrics.ttftMs = record.metrics.ttftMs.map { $0 * 40 }
            }
            if random.unit() < 1.0 / 6 {
                record.metrics.origin = .quickAsk
            }
            return record
        }
    }

    /// Tool calls to go with the rows above: an agent that mostly reads and searches, runs
    /// commands that take a while and sometimes fail, is denied now and then, and uses the
    /// tools of MCP servers.
    static func toolRuns(days: Double = 42) -> [ToolRunRecord] {
        var random = Sequence(seed: 0x7001)
        let kinds: [(kind: ToolRunKind, calls: Int, typical: Double, modifies: Bool)] = [
            (.readFile, 180, 4, false), (.search, 90, 220, false), (.listFiles, 60, 6, false),
            (.editFile, 70, 9, true), (.writeFile, 25, 7, true), (.runCommand, 55, 14_000, true),
            (.mcp, 40, 900, true), (.unknown, 4, 0, false),
        ]
        var runs: [ToolRunRecord] = []
        for entry in kinds {
            for _ in 0..<entry.calls {
                let chance = random.unit()
                let outcome: ToolRunOutcome =
                    if entry.kind == .unknown || chance < 0.04 {
                        .malformed
                    } else if entry.modifies, chance < 0.14 {
                        .denied
                    } else if chance < 0.24 {
                        .error
                    } else {
                        .done
                    }
                let ran = outcome == .done || outcome == .error
                runs.append(
                    ToolRunRecord(
                        id: random.uuid(),
                        createdAt: Harness.now.addingTimeInterval(-random.unit() * days * 86_400),
                        run: ToolRun(
                            kind: entry.kind,
                            outcome: outcome,
                            durationMs: ran ? entry.typical * (0.4 + random.unit() * 2) : nil
                        ),
                        anonymous: random.unit() < 0.2,
                        appVersion: "0.2.0"
                    )
                )
            }
        }
        return runs.sorted { $0.createdAt < $1.createdAt }
    }

    /// A small fixed pseudo-random sequence (SplitMix64).
    struct Sequence {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }

        /// A number in 0..<1.
        mutating func unit() -> Double {
            Double(next() >> 11) / Double(1 << 53)
        }

        mutating func uuid() -> UUID {
            let high = next()
            let low = next()
            return withUnsafeBytes(of: (high, low)) { bytes in
                UUID(uuid: bytes.load(as: uuid_t.self))
            }
        }
    }
}
