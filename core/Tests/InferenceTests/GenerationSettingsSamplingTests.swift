import AppCore
import Testing

@testable import Inference

/// The last step of a generation setting's way to the library: resolved layers into the
/// values `MLXEngine` hands to `GenerateParameters`. See docs/spec/inference.md,
/// "Generation settings".
@Suite struct GenerationSettingsSamplingTests {
    /// Temperature 0 means greedy decoding end to end: a chat that sets 0 over a model that
    /// recommends sampling resolves to exactly 0, and the plan passes exactly 0 on, which is
    /// the value the library answers with its arg-max sampler.
    @Test func aTemperatureOfZeroSetInAChatReachesTheLibraryAsZero() {
        let layers = GenerationSettingsLayers(
            userDefaults: GenerationSettingsOverrides(temperature: 0.3),
            modelDefaults: GenerationSettingsOverrides(temperature: 0.6, topP: 0.9, topK: 20),
            perModel: GenerationSettingsOverrides(temperature: 1.2),
            perChat: GenerationSettingsOverrides(temperature: 0)
        )
        let settings = layers.resolved()
        #expect(settings.temperature == 0)
        #expect(layers.source(of: .temperature) == .perChat)

        let plan = SamplingPlan(settings: settings, modelContextLength: 8192)
        #expect(plan.temperature == 0)
    }

    /// Settings a layer turned off reach the library as off, whatever an earlier layer set.
    @Test func settingsTurnedOffByALaterLayerAreOffInThePlan() {
        var chat = GenerationSettingsOverrides()
        chat.repetitionPenalty = .off
        chat.maxTokens = .off
        chat.contextWindow = .off
        chat.seed = .off
        chat.topK = .off
        let layers = GenerationSettingsLayers(
            userDefaults: GenerationSettingsOverrides(maxTokens: 2000, contextWindow: 2048, seed: 7),
            modelDefaults: GenerationSettingsOverrides(topK: 20, repetitionPenalty: 1.1),
            perChat: chat
        )

        let plan = SamplingPlan(settings: layers.resolved(), modelContextLength: 8192)

        #expect(plan.repetitionPenalty == nil)
        #expect(plan.maxTokens == nil)
        #expect(plan.maxKVSize == nil)
        #expect(plan.seed == nil)
        #expect(plan.topK == 0)

        // Without the chat's say, the earlier layers' values go through.
        let inherited = SamplingPlan(settings: layers.resolved(through: .perModel), modelContextLength: 8192)
        #expect(inherited.repetitionPenalty == 1.1)
        #expect(inherited.maxTokens == 2000)
        #expect(inherited.maxKVSize == 2048)
        #expect(inherited.seed == 7)
        #expect(inherited.topK == 20)
    }

    /// The lowest top-p the controls allow is still a filter, not "off".
    @Test func theLowestTopPTheControlsAllowIsNotOff() {
        let settings = GenerationSettings(topP: GenerationSettingsLimits.topP.lowerBound)
        #expect(SamplingPlan(settings: settings, modelContextLength: nil).topP == 0.01)
    }
}
