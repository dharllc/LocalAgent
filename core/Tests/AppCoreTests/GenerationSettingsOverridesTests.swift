import AppCore
import Foundation
import Testing

extension GenerationSettingsOverrides {
    /// Every setting that can be turned off, turned off. Temperature and top-p inherit.
    static var allOff: GenerationSettingsOverrides {
        var overrides = GenerationSettingsOverrides()
        overrides.topK = .off
        overrides.repetitionPenalty = .off
        overrides.maxTokens = .off
        overrides.contextWindow = .off
        overrides.seed = .off
        return overrides
    }

    /// This layer with every setting but one reset.
    func keeping(only setting: GenerationSetting) -> GenerationSettingsOverrides {
        var result = self
        for other in GenerationSetting.allCases where other != setting {
            result.reset(other)
        }
        return result
    }
}

@Suite struct GenerationSettingsOverridesTests {
    /// The settings whose resolved value can be absent.
    static let nullable: [GenerationSetting] = [.topK, .repetitionPenalty, .maxTokens, .contextWindow, .seed]

    @Test func initWithNoArgumentsSetsNothing() {
        let overrides = GenerationSettingsOverrides()
        #expect(overrides.temperature == nil)
        #expect(overrides.topP == nil)
        #expect(overrides.topK == .inherit)
        #expect(overrides.repetitionPenalty == .inherit)
        #expect(overrides.maxTokens == .inherit)
        #expect(overrides.contextWindow == .inherit)
        #expect(overrides.seed == .inherit)
        #expect(overrides.isEmpty)
    }

    @Test func initStoresEveryField() {
        let overrides = Fixture.overrides
        #expect(overrides.temperature == 0.25)
        #expect(overrides.topP == 0.5)
        #expect(overrides.topK == .value(40))
        #expect(overrides.repetitionPenalty == .value(1.1))
        #expect(overrides.maxTokens == .value(512))
        #expect(overrides.contextWindow == .value(8192))
        #expect(overrides.seed == .value(42))
        #expect(!overrides.isEmpty)
    }

    @Test(arguments: SettingsField.allCases)
    func isEmptyIsFalseWhenAnySingleFieldIsSet(field: SettingsField) {
        #expect(!field.layer(1).isEmpty)
    }

    /// Setting a field to a "zero" value is still setting it, and so is turning it off.
    @Test func isEmptyIsFalseForZeroValuesAndForOff() {
        #expect(!GenerationSettingsOverrides(temperature: 0).isEmpty)
        #expect(!GenerationSettingsOverrides(seed: 0).isEmpty)
        var off = GenerationSettingsOverrides()
        off.maxTokens = .off
        #expect(!off.isEmpty)
    }

    @Test func isEmptyIsTrueAgainOnceTheFieldIsCleared() {
        var overrides = GenerationSettingsOverrides(maxTokens: 256)
        #expect(!overrides.isEmpty)
        overrides.maxTokens = .inherit
        #expect(overrides.isEmpty)
    }

    // MARK: sets and reset

    @Test(arguments: GenerationSetting.allCases)
    func aLayerSetsOnlyWhatItWasGiven(setting: GenerationSetting) {
        #expect(!GenerationSettingsOverrides().sets(setting))
        #expect(Fixture.overrides.sets(setting))

        let only = Fixture.overrides.keeping(only: setting)
        for other in GenerationSetting.allCases {
            #expect(only.sets(other) == (other == setting))
        }
    }

    @Test(arguments: GenerationSetting.allCases)
    func resetGoesBackToInheritingOneSetting(setting: GenerationSetting) {
        var overrides = Fixture.overrides
        overrides.reset(setting)
        for other in GenerationSetting.allCases {
            #expect(overrides.sets(other) == (other != setting))
        }
        #expect(GenerationSettings.appDefaults.applying(overrides) != Fixture.settings)
    }

    /// Turning a setting off is a say on it, so the layer sets it and reset undoes it.
    @Test(arguments: nullable)
    func turningASettingOffSetsIt(setting: GenerationSetting) {
        var overrides = GenerationSettingsOverrides.allOff.keeping(only: setting)
        #expect(overrides.sets(setting))
        #expect(!overrides.isEmpty)
        overrides.reset(setting)
        #expect(overrides.isEmpty)
    }

    // MARK: Turning a setting off

    /// The flaw this type was reworked for: with "nil means not set", a later layer could
    /// not clear a value an earlier layer had set.
    @Test func aLaterLayerCanTurnOffWhatAnEarlierLayerSet() {
        let resolved = GenerationSettings.resolve(modelDefaults: Fixture.overrides, perChat: .allOff)
        #expect(resolved.topK == nil)
        #expect(resolved.repetitionPenalty == nil)
        #expect(resolved.maxTokens == nil)
        #expect(resolved.contextWindow == nil)
        #expect(resolved.seed == nil)
        // The two settings that always have a value are untouched.
        #expect(resolved.temperature == 0.25)
        #expect(resolved.topP == 0.5)
    }

    @Test func aLayerAfterThatCanSetItAgain() {
        let resolved = GenerationSettings.resolve(
            userDefaults: GenerationSettingsOverrides(maxTokens: 100, seed: 1),
            perModel: .allOff,
            perChat: GenerationSettingsOverrides(maxTokens: 300)
        )
        #expect(resolved.maxTokens == 300)
        #expect(resolved.seed == nil)
    }

    @Test func settingOverrideAppliesItsThreeStates() {
        #expect(SettingOverride<Int>.inherit.applied(to: 5) == 5)
        #expect(SettingOverride<Int>.inherit.applied(to: nil) == nil)
        #expect(SettingOverride<Int>.off.applied(to: 5) == nil)
        #expect(SettingOverride<Int>.value(7).applied(to: 5) == 7)
        #expect(SettingOverride<Int>.value(7).applied(to: nil) == 7)
    }

    @Test func settingOverrideFromAnOptionalInheritsWhenNil() {
        #expect(SettingOverride<Int>(nil) == .inherit)
        #expect(SettingOverride(3) == .value(3))
        #expect(!SettingOverride<Int>.inherit.isSet)
        #expect(SettingOverride<Int>.off.isSet)
        #expect(SettingOverride.value(3).isSet)
        #expect(SettingOverride<Int>.inherit.explicitValue == nil)
        #expect(SettingOverride<Int>.off.explicitValue == nil)
        #expect(SettingOverride.value(3).explicitValue == 3)
    }

    // MARK: Coding

    @Test func codableRoundTripPreservesEveryField() throws {
        #expect(try roundTrip(Fixture.overrides) == Fixture.overrides)
        #expect(try roundTrip(GenerationSettingsOverrides()).isEmpty)
        #expect(try roundTrip(GenerationSettingsOverrides.allOff) == .allOff)
    }

    /// Overrides are stored as `settings_json`. An unset field is left out of the JSON, and a
    /// missing key decodes as unset, so `{}` is the empty layer in both directions.
    @Test func unsetFieldsAreLeftOutOfTheJSON() throws {
        #expect(try jsonObject(GenerationSettingsOverrides()).isEmpty)
        #expect(try decode(GenerationSettingsOverrides.self, from: "{}").isEmpty)

        let object = try jsonObject(GenerationSettingsOverrides(temperature: 0.2, maxTokens: 256))
        #expect(Set(object.keys) == ["temperature", "maxTokens"])
    }

    @Test func decodesAPartialLayerFromJSON() throws {
        let overrides = try decode(GenerationSettingsOverrides.self, from: #"{"topP":0.8,"seed":7}"#)
        #expect(overrides == GenerationSettingsOverrides(topP: 0.8, seed: 7))
    }

    /// A setting that is turned off is written as `null`, which is not the same as leaving
    /// the key out.
    @Test func offIsWrittenAsNull() throws {
        var overrides = GenerationSettingsOverrides(temperature: 0.2)
        overrides.maxTokens = .off
        overrides.seed = .off
        let object = try jsonObject(overrides)
        #expect(Set(object.keys) == ["temperature", "maxTokens", "seed"])
        #expect(object["maxTokens"] is NSNull)
        #expect(object["seed"] is NSNull)

        let decoded = try decode(
            GenerationSettingsOverrides.self,
            from: """
                {"temperature": 0.2, "maxTokens": null, "seed": null, "topK": null,
                 "repetitionPenalty": null, "contextWindow": null}
                """
        )
        var expected = GenerationSettingsOverrides.allOff
        expected.temperature = 0.2
        #expect(decoded == expected)
    }

    /// `null` for a setting that always has a value means nothing: it inherits.
    @Test func nullForTemperatureAndTopPInherits() throws {
        let decoded = try decode(GenerationSettingsOverrides.self, from: #"{"temperature":null,"topP":null}"#)
        #expect(decoded.isEmpty)
    }

    /// The JSON that M1 wrote to `chats.settings_json`, before a layer could turn a setting
    /// off: an object with no keys, or with plain numbers. These literals are that format and
    /// must keep reading exactly as they did.
    @Test func decodesTheFormatStoredByM1() throws {
        #expect(try decode(GenerationSettingsOverrides.self, from: "{}") == GenerationSettingsOverrides())

        let full = try decode(
            GenerationSettingsOverrides.self,
            from: """
                {"contextWindow":8192,"maxTokens":512,"repetitionPenalty":1.1,"seed":42,
                "temperature":0.25,"topK":40,"topP":0.5}
                """
        )
        #expect(full == Fixture.overrides)
        #expect(GenerationSettings.appDefaults.applying(full) == Fixture.settings)

        let partial = try decode(
            GenerationSettingsOverrides.self,
            from: #"{"maxTokens":512,"seed":18446744073709551615,"temperature":0.2,"topK":40}"#
        )
        #expect(partial == GenerationSettingsOverrides(temperature: 0.2, topK: 40, maxTokens: 512, seed: .max))
        // Nothing in the old format reads as "off".
        #expect(partial.repetitionPenalty == .inherit)
        #expect(partial.contextWindow == .inherit)
        #expect(partial.topP == nil)
    }

    @Test func aWrongTypeIsStillAnError() {
        #expect(throws: DecodingError.self) {
            try decode(GenerationSettingsOverrides.self, from: #"{"maxTokens":"many"}"#)
        }
    }
}

@Suite struct GenerationSettingsLayersTests {
    static let editable: [GenerationSettingsLayer] = [.userDefaults, .modelDefaults, .perModel, .perChat]

    /// Layers 1 to 4, each setting every field to its own value.
    static func stack(for field: SettingsField) -> GenerationSettingsLayers {
        GenerationSettingsLayers(
            userDefaults: field.layer(1),
            modelDefaults: field.layer(2),
            perModel: field.layer(3),
            perChat: field.layer(4)
        )
    }

    @Test func layersAreOrderedAsTheyAreApplied() {
        #expect(GenerationSettingsLayer.allCases == [.appDefaults, .userDefaults, .modelDefaults, .perModel, .perChat])
        #expect(GenerationSettingsLayer.allCases.sorted() == GenerationSettingsLayer.allCases)
        #expect(GenerationSettingsLayer.appDefaults < .userDefaults)
        #expect(GenerationSettingsLayer.perModel < .perChat)
        #expect(!(GenerationSettingsLayer.perChat < .perChat))
    }

    @Test func anEmptyStackResolvesToTheAppDefaults() {
        let layers = GenerationSettingsLayers()
        #expect(layers.resolved() == .appDefaults)
        #expect(GenerationSettings.resolve(layers) == .appDefaults)
        for setting in GenerationSetting.allCases {
            #expect(layers.source(of: setting) == .appDefaults)
        }
    }

    @Test func theSubscriptReadsAndWritesEachLayer() {
        var layers = GenerationSettingsLayers()
        for (step, layer) in Self.editable.enumerated() {
            let overrides = GenerationSettingsOverrides(maxTokens: 100 + step)
            layers[layer] = overrides
            #expect(layers[layer] == overrides)
        }
        #expect(layers.userDefaults.maxTokens == .value(100))
        #expect(layers.modelDefaults.maxTokens == .value(101))
        #expect(layers.perModel.maxTokens == .value(102))
        #expect(layers.perChat.maxTokens == .value(103))
    }

    /// The app defaults are fixed. As a layer they set nothing and cannot be written.
    @Test func theAppDefaultsLayerCannotBeChanged() {
        var layers = GenerationSettingsLayers()
        layers[.appDefaults] = Fixture.overrides
        #expect(layers == GenerationSettingsLayers())
        #expect(layers[.appDefaults].isEmpty)
    }

    /// The user's defaults stand in for the app defaults, so the model's own values win
    /// over them, and the user's per-model and per-chat settings win over the model's.
    @Test(arguments: SettingsField.allCases)
    func laterLayersWinInSpecOrder(field: SettingsField) {
        var layers = Self.stack(for: field)
        #expect(layers.resolved() == field.setting(4, in: .appDefaults))
        layers.perChat = .init()
        #expect(layers.resolved() == field.setting(3, in: .appDefaults))
        layers.perModel = .init()
        #expect(layers.resolved() == field.setting(2, in: .appDefaults))
        layers.modelDefaults = .init()
        #expect(layers.resolved() == field.setting(1, in: .appDefaults))
        layers.userDefaults = .init()
        #expect(layers.resolved() == .appDefaults)
    }

    @Test(arguments: SettingsField.allCases)
    func resolvingThroughALayerIgnoresTheLaterOnes(field: SettingsField) {
        let layers = Self.stack(for: field)
        #expect(layers.resolved(through: .appDefaults) == .appDefaults)
        #expect(layers.resolved(through: .userDefaults) == field.setting(1, in: .appDefaults))
        #expect(layers.resolved(through: .modelDefaults) == field.setting(2, in: .appDefaults))
        #expect(layers.resolved(through: .perModel) == field.setting(3, in: .appDefaults))
        #expect(layers.resolved(through: .perChat) == field.setting(4, in: .appDefaults))
    }

    @Test func resolveWithNamedLayersMatchesTheStack() {
        let layers = Self.stack(for: .maxTokens)
        let resolved = GenerationSettings.resolve(
            userDefaults: layers.userDefaults,
            modelDefaults: layers.modelDefaults,
            perModel: layers.perModel,
            perChat: layers.perChat
        )
        #expect(resolved == layers.resolved())
        #expect(GenerationSettings.resolve(userDefaults: .init(temperature: 0.1)).temperature == 0.1)
    }

    // MARK: Where a value comes from

    @Test(arguments: GenerationSetting.allCases)
    func theSourceIsTheLastLayerThatSetsTheSetting(setting: GenerationSetting) {
        let one = Fixture.overrides.keeping(only: setting)
        for (index, layer) in Self.editable.enumerated() {
            // Set by this layer and every one before it; later layers are silent.
            var layers = GenerationSettingsLayers()
            for earlier in Self.editable[...index] {
                layers[earlier] = one
            }
            #expect(layers.source(of: setting) == layer)
            for other in GenerationSetting.allCases where other != setting {
                #expect(layers.source(of: other) == .appDefaults)
            }
        }
    }

    @Test func theSourceCanStopAtALayer() {
        let layers = Self.stack(for: .seed)
        #expect(layers.source(of: .seed) == .perChat)
        #expect(layers.source(of: .seed, through: .perModel) == .perModel)
        #expect(layers.source(of: .seed, through: .modelDefaults) == .modelDefaults)
        #expect(layers.source(of: .seed, through: .userDefaults) == .userDefaults)
        #expect(layers.source(of: .seed, through: .appDefaults) == .appDefaults)
    }

    /// A layer that turns a setting off is where its (absent) value comes from.
    @Test func turningASettingOffIsASource() {
        var layers = GenerationSettingsLayers(modelDefaults: GenerationSettingsOverrides(repetitionPenalty: 1.2))
        layers.perChat.repetitionPenalty = .off
        #expect(layers.resolved().repetitionPenalty == nil)
        #expect(layers.source(of: .repetitionPenalty) == .perChat)
        #expect(layers.source(of: .repetitionPenalty, through: .perModel) == .modelDefaults)
        #expect(layers.resolved(through: .perModel).repetitionPenalty == 1.2)
    }

    // MARK: Limits

    @Test func theLimitsAreTheDocumentedRanges() {
        #expect(GenerationSettingsLimits.temperature == 0...2)
        #expect(GenerationSettingsLimits.topP == 0.01...1)
        #expect(GenerationSettingsLimits.repetitionPenalty == 1...2)
        #expect(GenerationSettingsLimits.minimumMaxTokens == 1)
        #expect(GenerationSettingsLimits.minimumContextWindow == 512)
    }

    @Test func theContextWindowRangeRunsFromTheFloorToTheModelMaximum() {
        #expect(GenerationSettingsLimits.contextWindow(modelMaximum: 8192) == 512...8192)
        #expect(GenerationSettingsLimits.contextWindow(modelMaximum: nil) == 512...Int.max)
        // A model smaller than the floor allows only its own size.
        #expect(GenerationSettingsLimits.contextWindow(modelMaximum: 256) == 256...256)
        #expect(GenerationSettingsLimits.contextWindow(modelMaximum: 0) == 0...1)
    }

    @Test func aContextWindowAtOrAboveTheModelMaximumMeansTheMaximum() {
        let settings = GenerationSettings(contextWindow: 8192)
        #expect(settings.limitingContextWindow(to: 4096).contextWindow == nil)
        #expect(settings.limitingContextWindow(to: 8192).contextWindow == nil)
        #expect(settings.limitingContextWindow(to: 16384).contextWindow == 8192)
        #expect(settings.limitingContextWindow(to: nil).contextWindow == 8192)
        #expect(GenerationSettings().limitingContextWindow(to: 4096).contextWindow == nil)
        // Nothing else changes.
        #expect(Fixture.settings.limitingContextWindow(to: 100_000) == Fixture.settings)
        var limited = Fixture.settings
        limited.contextWindow = nil
        #expect(Fixture.settings.limitingContextWindow(to: 8192) == limited)
    }
}
