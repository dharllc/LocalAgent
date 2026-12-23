import AppCore
import Foundation
import Testing

/// One settings field, so the layering rules can be checked field by field.
enum SettingsField: CaseIterable, Sendable {
    case temperature, topP, topK, repetitionPenalty, maxTokens, contextWindow, seed

    /// A layer with only this field set, to a value that depends on `step`.
    func layer(_ step: Int) -> GenerationSettingsOverrides {
        switch self {
        case .temperature: .init(temperature: Double(step) / 10)
        case .topP: .init(topP: Double(step) / 10)
        case .topK: .init(topK: step * 10)
        case .repetitionPenalty: .init(repetitionPenalty: 1 + Double(step) / 10)
        case .maxTokens: .init(maxTokens: step * 100)
        case .contextWindow: .init(contextWindow: step * 1024)
        case .seed: .init(seed: UInt64(step))
        }
    }

    /// `base` with only this field changed, to the same value `layer(step)` carries.
    func setting(_ step: Int, in base: GenerationSettings) -> GenerationSettings {
        var result = base
        switch self {
        case .temperature: result.temperature = Double(step) / 10
        case .topP: result.topP = Double(step) / 10
        case .topK: result.topK = step * 10
        case .repetitionPenalty: result.repetitionPenalty = 1 + Double(step) / 10
        case .maxTokens: result.maxTokens = step * 100
        case .contextWindow: result.contextWindow = step * 1024
        case .seed: result.seed = UInt64(step)
        }
        return result
    }
}

@Suite struct GenerationSettingsTests {
    // MARK: App defaults

    /// The table in docs/spec/inference.md: temperature 0.7, top-p 0.95, repetition penalty
    /// off, no token limit, the model's own context size, a random seed.
    @Test func appDefaultsMatchTheSpecTable() {
        let defaults = GenerationSettings.appDefaults
        #expect(defaults.temperature == 0.7)
        #expect(defaults.topP == 0.95)
        #expect(defaults.topK == nil)
        #expect(defaults.repetitionPenalty == nil)
        #expect(defaults.maxTokens == nil)
        #expect(defaults.contextWindow == nil)
        #expect(defaults.seed == nil)
    }

    @Test func initWithNoArgumentsIsTheAppDefaults() {
        #expect(GenerationSettings() == GenerationSettings.appDefaults)
    }

    @Test func initStoresEveryField() {
        let settings = Fixture.settings
        #expect(settings.temperature == 0.25)
        #expect(settings.topP == 0.5)
        #expect(settings.topK == 40)
        #expect(settings.repetitionPenalty == 1.1)
        #expect(settings.maxTokens == 512)
        #expect(settings.contextWindow == 8192)
        #expect(settings.seed == 42)
    }

    // MARK: applying

    @Test func applyingEmptyOverridesChangesNothing() {
        #expect(Fixture.settings.applying(.init()) == Fixture.settings)
        #expect(GenerationSettings.appDefaults.applying(.init()) == GenerationSettings.appDefaults)
    }

    @Test func applyingFullOverridesReplacesEveryField() {
        #expect(GenerationSettings.appDefaults.applying(Fixture.overrides) == Fixture.settings)
    }

    @Test(arguments: SettingsField.allCases)
    func applyingOneFieldChangesOnlyThatField(field: SettingsField) {
        let applied = Fixture.settings.applying(field.layer(7))
        #expect(applied == field.setting(7, in: Fixture.settings))
        #expect(applied != Fixture.settings)
    }

    @Test func applyingReturnsACopyAndLeavesTheReceiverAlone() {
        let base = Fixture.settings
        _ = base.applying(.init(temperature: 1.5, seed: 7))
        #expect(base == Fixture.settings)
    }

    /// A nil field means "not set at this layer". It never clears a value an earlier layer set.
    @Test func applyingNilFieldsDoesNotClearValuesAlreadySet() {
        let applied = Fixture.settings.applying(.init(temperature: 0.9))
        #expect(applied.temperature == 0.9)
        #expect(applied.topP == 0.5)
        #expect(applied.topK == 40)
        #expect(applied.repetitionPenalty == 1.1)
        #expect(applied.maxTokens == 512)
        #expect(applied.contextWindow == 8192)
        #expect(applied.seed == 42)
    }

    // MARK: resolve

    @Test func resolveWithNoLayersIsTheAppDefaults() {
        #expect(GenerationSettings.resolve() == GenerationSettings.appDefaults)
    }

    @Test(arguments: SettingsField.allCases)
    func modelDefaultsOverrideAppDefaults(field: SettingsField) {
        let resolved = GenerationSettings.resolve(modelDefaults: field.layer(1))
        #expect(resolved == field.setting(1, in: .appDefaults))
    }

    @Test(arguments: SettingsField.allCases)
    func perModelOverridesAppDefaults(field: SettingsField) {
        let resolved = GenerationSettings.resolve(perModel: field.layer(2))
        #expect(resolved == field.setting(2, in: .appDefaults))
    }

    @Test(arguments: SettingsField.allCases)
    func perChatOverridesAppDefaults(field: SettingsField) {
        let resolved = GenerationSettings.resolve(perChat: field.layer(3))
        #expect(resolved == field.setting(3, in: .appDefaults))
    }

    @Test(arguments: SettingsField.allCases)
    func perModelWinsOverModelDefaults(field: SettingsField) {
        let resolved = GenerationSettings.resolve(modelDefaults: field.layer(1), perModel: field.layer(2))
        #expect(resolved == field.setting(2, in: .appDefaults))
    }

    @Test(arguments: SettingsField.allCases)
    func perChatWinsOverModelDefaults(field: SettingsField) {
        let resolved = GenerationSettings.resolve(modelDefaults: field.layer(1), perChat: field.layer(3))
        #expect(resolved == field.setting(3, in: .appDefaults))
    }

    @Test(arguments: SettingsField.allCases)
    func perChatWinsOverPerModel(field: SettingsField) {
        let resolved = GenerationSettings.resolve(perModel: field.layer(2), perChat: field.layer(3))
        #expect(resolved == field.setting(3, in: .appDefaults))
    }

    @Test(arguments: SettingsField.allCases)
    func perChatWinsWhenEveryLayerSetsTheField(field: SettingsField) {
        let resolved = GenerationSettings.resolve(
            modelDefaults: field.layer(1),
            perModel: field.layer(2),
            perChat: field.layer(3)
        )
        #expect(resolved == field.setting(3, in: .appDefaults))
    }

    /// A later layer that leaves a field unset lets the earlier layer's value through.
    @Test(arguments: SettingsField.allCases)
    func laterLayersThatDoNotSetAFieldLeaveItAlone(field: SettingsField) {
        // Later layers set a different field, so they are not empty, only silent on this one.
        let other: SettingsField = field == .temperature ? .seed : .temperature
        let resolved = GenerationSettings.resolve(
            modelDefaults: field.layer(1),
            perModel: other.layer(2),
            perChat: other.layer(3)
        )
        #expect(resolved == field.setting(1, in: other.setting(3, in: .appDefaults)))
    }

    /// Each field is taken from the last layer that sets it, independently of the others.
    @Test func resolveTakesEachFieldFromTheLastLayerThatSetsIt() {
        let resolved = GenerationSettings.resolve(
            modelDefaults: .init(temperature: 0.1, topP: 0.5, topK: 40, repetitionPenalty: 1.1),
            perModel: .init(temperature: 0.2, topP: 0.6, maxTokens: 512),
            perChat: .init(temperature: 0.3, seed: 42)
        )
        let expected = GenerationSettings(
            temperature: 0.3,
            topP: 0.6,
            topK: 40,
            repetitionPenalty: 1.1,
            maxTokens: 512,
            contextWindow: nil,
            seed: 42
        )
        #expect(resolved == expected)
    }

    // MARK: Coding

    @Test func codableRoundTripPreservesEveryField() throws {
        #expect(try roundTrip(Fixture.settings) == Fixture.settings)
        #expect(try roundTrip(GenerationSettings.appDefaults) == GenerationSettings.appDefaults)
    }

    @Test func seedSurvivesCodingAtItsFullWidth() throws {
        let settings = GenerationSettings(seed: .max)
        #expect(try roundTrip(settings).seed == UInt64.max)
    }
}
