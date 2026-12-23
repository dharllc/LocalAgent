import AppCore
import Foundation

/// `GenerationSettings` translated into the values `mlx-swift-lm`'s `GenerateParameters`
/// takes, with the library's conventions for "off" applied. Kept free of MLX so the mapping
/// can be tested without a model; `MLXEngine` copies these fields across unchanged.
struct SamplingPlan: Hashable, Sendable {
    /// 0 means greedy decoding.
    var temperature: Float
    /// 1 means off.
    var topP: Float
    /// 0 means off.
    var topK: Int
    /// `nil` means off.
    var repetitionPenalty: Float?
    /// `nil` means no limit.
    var maxTokens: Int?
    /// Size limit for the key-value cache, in tokens. `nil` means no limit.
    var maxKVSize: Int?
    /// `nil` means random.
    var seed: UInt64?

    /// - Parameters:
    ///   - settings: The resolved settings for this generation.
    ///   - modelContextLength: The model's stated maximum context, when known.
    init(settings: GenerationSettings, modelContextLength: Int?) {
        temperature = Float(max(0, settings.temperature))
        topP = settings.topP > 0 && settings.topP < 1 ? Float(settings.topP) : 1
        topK = max(0, settings.topK ?? 0)
        // A penalty of exactly 1 changes nothing, so it is treated as off.
        repetitionPenalty = settings.repetitionPenalty.flatMap { $0 > 0 && $0 != 1 ? Float($0) : nil }
        maxTokens = settings.maxTokens.flatMap { $0 > 0 ? $0 : nil }
        // The library bounds context with a rotating key-value cache that overwrites the
        // oldest entries. That is only wanted when the user lowered the context window to
        // save memory, not when the setting merely restates the model's own maximum.
        maxKVSize = settings.contextWindow.flatMap { window in
            window > 0 && window < (modelContextLength ?? .max) ? window : nil
        }
        seed = settings.seed
    }
}

extension EngineSummary {
    /// Builds a summary from the numbers `mlx-swift-lm` reports when a response ends.
    ///
    /// The library counts the prompt tokens it processed and the tokens it took from the
    /// prompt cache separately; `promptTokens` here is the whole prompt, the two added up.
    ///
    /// - Parameters:
    ///   - processedPromptTokens: Prompt tokens the model actually processed this turn.
    ///   - cachedPromptTokens: Prompt tokens reused from the conversation's prompt cache.
    ///   - hitTokenLimit: The response stopped at the token limit.
    ///   - cancelled: The response was cancelled.
    init(
        processedPromptTokens: Int,
        cachedPromptTokens: Int,
        generatedTokens: Int,
        promptSeconds: Double,
        generationSeconds: Double,
        hitTokenLimit: Bool,
        cancelled: Bool
    ) {
        self.init(
            promptTokens: processedPromptTokens + cachedPromptTokens,
            promptTokensCached: cachedPromptTokens,
            outputTokens: generatedTokens,
            promptSeconds: promptSeconds,
            generationSeconds: generationSeconds,
            stopReason: cancelled ? .cancelled : hitTokenLimit ? .maxTokens : .end
        )
    }
}
