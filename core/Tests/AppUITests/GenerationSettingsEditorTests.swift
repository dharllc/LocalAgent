import AppCore
import Foundation
import Testing

@testable import AppUI

@Suite("GenerationSettingsEditor", .hangBackstop)
struct GenerationSettingsEditorTests {
    static let locale = Locale(identifier: "en_US")

    /// An editor for the chat's layer over a model whose files set a temperature and top-k,
    /// and whose maximum context is 8192.
    private func chatEditor(
        userDefaults: GenerationSettingsOverrides = .init(),
        modelDefaults: GenerationSettingsOverrides = .init(temperature: 0.6, topK: 20),
        perModel: GenerationSettingsOverrides = .init(),
        perChat: GenerationSettingsOverrides = .init(),
        contextMaximum: Int? = 8192
    ) -> GenerationSettingsEditor {
        GenerationSettingsEditor(
            layers: GenerationSettingsLayers(
                userDefaults: userDefaults,
                modelDefaults: modelDefaults,
                perModel: perModel,
                perChat: perChat
            ),
            editing: .perChat,
            contextMaximum: contextMaximum,
            locale: Self.locale
        )
    }

    // MARK: What the controls show

    @Test("With nothing set, every control shows the inherited value and where it comes from")
    func inheritedValues() {
        let editor = chatEditor(userDefaults: .init(maxTokens: 2000), perModel: .init(seed: 7))

        #expect(editor.overrides.isEmpty)
        #expect(!editor.hasOverrides)
        #expect(editor.temperature == 0.6)
        #expect(editor.topP == 0.95)
        #expect(!editor.isRepetitionPenaltyOn)
        #expect(editor.isMaxTokensOn)
        #expect(editor.maxTokens == 2000)
        #expect(!editor.isContextWindowOn)
        #expect(editor.isSeedOn)
        #expect(editor.seed == 7)

        #expect(editor.source(of: .temperature) == .modelDefaults)
        #expect(editor.sourceLabel(for: .temperature) == "Model's default")
        #expect(editor.sourceLabel(for: .topP) == "App default")
        #expect(editor.sourceLabel(for: .maxTokens) == "Your default")
        #expect(editor.sourceLabel(for: .seed) == "Your model setting")
        for setting in GenerationSettingsEditor.exposed {
            #expect(!editor.isOverridden(setting))
        }
    }

    @Test("The exposed settings are the spec's few, with the response limit first; top-k is not one")
    func exposedSettings() {
        #expect(
            GenerationSettingsEditor.exposed
                == [.maxTokens, .temperature, .topP, .repetitionPenalty, .contextWindow, .seed]
        )
        #expect(!GenerationSettingsEditor.exposed.contains(.topK))
    }

    @Test("A top-k from the model's files is not something this layer can override or reset")
    func topKIsNotAnOverride() {
        var editor = chatEditor()
        #expect(editor.effective.topK == 20)
        #expect(!editor.hasOverrides)
        editor.temperature = 1
        #expect(editor.effective.topK == 20)
    }

    // MARK: Changing a value sets it at this layer

    @Test("Moving a slider sets the value for this layer only, and reset inherits again")
    func slidersSetAndReset() {
        var editor = chatEditor()
        editor.temperature = 1.25
        editor.topP = 0.5

        #expect(editor.overrides == GenerationSettingsOverrides(temperature: 1.25, topP: 0.5))
        #expect(editor.temperature == 1.25)
        #expect(editor.hasOverrides)
        #expect(editor.isOverridden(.temperature))
        #expect(editor.sourceLabel(for: .temperature) == "This chat")
        #expect(editor.layers.modelDefaults.temperature == 0.6, "The other layers are untouched")

        editor.reset(.temperature)
        #expect(editor.temperature == 0.6)
        #expect(editor.sourceLabel(for: .temperature) == "Model's default")
        #expect(editor.overrides == GenerationSettingsOverrides(topP: 0.5))

        editor.resetAll()
        #expect(editor.overrides.isEmpty)
        #expect(editor.topP == 0.95)
    }

    @Test("Values are kept in range: temperature 0 to 2, top-p just above 0 to 1, penalty 1 to 2")
    func rangesAreEnforced() {
        var editor = chatEditor()
        editor.temperature = 9
        #expect(editor.temperature == 2)
        editor.temperature = -1
        #expect(editor.temperature == 0)

        editor.topP = 0
        #expect(editor.topP == 0.01, "The library reads 0 as off, so the floor is just above it")
        editor.topP = 1.7
        #expect(editor.topP == 1)

        editor.repetitionPenalty = 0.2
        #expect(editor.repetitionPenalty == 1)
        editor.repetitionPenalty = 5
        #expect(editor.repetitionPenalty == 2)

        editor.maxTokens = 0
        #expect(editor.maxTokens == 1)
        editor.maxTokens = -50
        #expect(editor.maxTokens == 1)
    }

    @Test("Slider noise beyond two decimals is dropped")
    func slidersAreRounded() {
        var editor = chatEditor()
        editor.temperature = 0.700_000_000_1
        #expect(editor.temperature == 0.7)
        editor.topP = 0.333_33
        #expect(editor.topP == 0.33)
        #expect(GenerationSettingsEditor.clamp(1.005_1, to: 0...2) == 1.01)
    }

    @Test("Temperature 0 is greedy decoding, and reaches the resolved settings as exactly 0")
    func temperatureZero() {
        var editor = chatEditor()
        editor.temperature = 0
        #expect(editor.overrides.temperature == 0)
        #expect(editor.layers.resolved().temperature == 0)
        #expect(editor.valueLabel(for: .temperature) == "0.00 (greedy)")
    }

    // MARK: Settings that can be off

    @Test("Turning a setting on starts from a sensible value; turning it off says so explicitly")
    func togglesSetExplicitStates() {
        var editor = chatEditor()

        editor.isRepetitionPenaltyOn = true
        #expect(editor.overrides.repetitionPenalty == .value(1.1))
        editor.isMaxTokensOn = true
        #expect(editor.overrides.maxTokens == .value(2048))
        editor.isContextWindowOn = true
        #expect(editor.overrides.contextWindow == .value(4096), "Half the model's 8192")
        editor.isSeedOn = true
        #expect(editor.overrides.seed == .value(42))
        #expect(editor.isRepetitionPenaltyOn && editor.isMaxTokensOn && editor.isContextWindowOn && editor.isSeedOn)

        editor.isRepetitionPenaltyOn = false
        editor.isMaxTokensOn = false
        editor.isContextWindowOn = false
        editor.isSeedOn = false
        #expect(editor.overrides.repetitionPenalty == .off)
        #expect(editor.overrides.maxTokens == .off)
        #expect(editor.overrides.contextWindow == .off)
        #expect(editor.overrides.seed == .off)
        #expect(!editor.isRepetitionPenaltyOn && !editor.isMaxTokensOn && !editor.isContextWindowOn && !editor.isSeedOn)
        // Off is this layer's say, so it shows as set here and can be reset.
        #expect(editor.sourceLabel(for: .maxTokens) == "This chat")
        #expect(editor.isOverridden(.seed))
    }

    @Test("This layer can turn off what an earlier layer set, and reset brings it back")
    func offOverridesAnEarlierLayer() {
        var editor = chatEditor(
            userDefaults: .init(maxTokens: 2000),
            modelDefaults: .init(repetitionPenalty: 1.2),
            perModel: .init(contextWindow: 2048, seed: 7)
        )
        #expect(editor.isMaxTokensOn && editor.isRepetitionPenaltyOn && editor.isContextWindowOn && editor.isSeedOn)

        editor.isMaxTokensOn = false
        editor.isRepetitionPenaltyOn = false
        editor.isContextWindowOn = false
        editor.isSeedOn = false

        let resolved = editor.layers.resolved()
        #expect(resolved.maxTokens == nil)
        #expect(resolved.repetitionPenalty == nil)
        #expect(resolved.contextWindow == nil)
        #expect(resolved.seed == nil)

        editor.reset(.maxTokens)
        #expect(editor.maxTokens == 2000)
        #expect(editor.sourceLabel(for: .maxTokens) == "Your default")
    }

    @Test("Turning a setting back on keeps the value it inherits")
    func turningOnKeepsTheInheritedValue() {
        var editor = chatEditor(userDefaults: .init(maxTokens: 2000))
        editor.isMaxTokensOn = true
        #expect(editor.overrides.maxTokens == .value(2000))
    }

    @Test("Typing a value sets it")
    func typedValues() {
        var editor = chatEditor()
        editor.maxTokens = 512
        editor.seed = 123_456_789_012
        editor.repetitionPenalty = 1.3
        editor.contextWindow = 2048
        #expect(
            editor.overrides
                == GenerationSettingsOverrides(
                    repetitionPenalty: 1.3,
                    maxTokens: 512,
                    contextWindow: 2048,
                    seed: 123_456_789_012
                )
        )
    }

    // MARK: Context window

    @Test("The context window stays between the floor and the model's maximum")
    func contextWindowRange() {
        var editor = chatEditor()
        #expect(editor.contextWindowRange == 512...8192)
        #expect(editor.canLimitContextWindow)

        editor.contextWindow = 100
        #expect(editor.contextWindow == 512)
        editor.contextWindow = 6000
        #expect(editor.overrides.contextWindow == .value(6000))
    }

    @Test("A window raised to the model's maximum is the maximum, which is what off means")
    func contextWindowAtTheMaximumIsOff() {
        var editor = chatEditor()
        editor.contextWindow = 8192
        #expect(editor.overrides.contextWindow == .off)
        #expect(!editor.isContextWindowOn)
        editor.contextWindow = 50_000
        #expect(editor.overrides.contextWindow == .off)
        #expect(editor.valueLabel(for: .contextWindow) == "8,192 (maximum)")
    }

    @Test("A window saved for a larger model shows as the model's maximum on a smaller one")
    func contextWindowLargerThanTheModel() {
        let editor = chatEditor(perModel: .init(contextWindow: 32_768))
        #expect(!editor.isContextWindowOn)
        #expect(editor.effective.contextWindow == nil)
        #expect(editor.contextWindow == 4096, "Where it would start if lowered")
    }

    @Test("With no model, or one that states no maximum, any window above the floor is allowed")
    func contextWindowWithoutAMaximum() {
        var editor = chatEditor(contextMaximum: nil)
        #expect(editor.contextWindowRange == 512...Int.max)
        #expect(editor.valueLabel(for: .contextWindow) == "Model maximum")
        editor.isContextWindowOn = true
        #expect(editor.overrides.contextWindow == .value(4096))
        editor.contextWindow = 1_000_000
        #expect(editor.overrides.contextWindow == .value(1_000_000))
    }

    @Test("A model whose maximum is at the floor has nothing to lower")
    func contextWindowOfATinyModel() {
        var editor = chatEditor(contextMaximum: 512)
        #expect(!editor.canLimitContextWindow)
        editor.isContextWindowOn = true
        #expect(editor.overrides.contextWindow == .off)

        var small = chatEditor(contextMaximum: 1024)
        #expect(small.canLimitContextWindow)
        small.isContextWindowOn = true
        #expect(small.overrides.contextWindow == .value(512), "Half of 1024, which is the floor")
    }

    // MARK: Labels

    @Test("Each value is shown in words")
    func valueLabels() {
        let off = chatEditor(modelDefaults: .init())
        #expect(off.valueLabel(for: .temperature) == "0.70")
        #expect(off.valueLabel(for: .topP) == "0.95")
        #expect(off.valueLabel(for: .topK) == "Off")
        #expect(off.valueLabel(for: .repetitionPenalty) == "Off")
        #expect(off.valueLabel(for: .maxTokens) == "No limit")
        #expect(off.valueLabel(for: .contextWindow) == "8,192 (maximum)")
        #expect(off.valueLabel(for: .seed) == "Random")

        let on = chatEditor(
            perChat: GenerationSettingsOverrides(
                temperature: 1.5,
                topP: 1,
                topK: 40,
                repetitionPenalty: 1.15,
                maxTokens: 12_000,
                contextWindow: 4096,
                seed: 18_446_744_073_709_551_615
            )
        )
        #expect(on.valueLabel(for: .temperature) == "1.50")
        #expect(on.valueLabel(for: .topP) == "1.00 (off)")
        #expect(on.valueLabel(for: .topK) == "40")
        #expect(on.valueLabel(for: .repetitionPenalty) == "1.15")
        #expect(on.valueLabel(for: .maxTokens) == "12,000")
        #expect(on.valueLabel(for: .contextWindow) == "4,096")
        #expect(on.valueLabel(for: .seed) == "18446744073709551615", "A seed is an identifier: no grouping")
    }

    @Test("Numbers follow the locale")
    func localizedLabels() {
        var editor = chatEditor(perChat: .init(temperature: 0.5, maxTokens: 12_000))
        editor.locale = Locale(identifier: "de_DE")
        #expect(editor.valueLabel(for: .temperature) == "0,50")
        #expect(editor.valueLabel(for: .maxTokens) == "12.000")
    }

    @Test("Every setting has a title and a line of help, and every layer a name")
    func titlesAndHelp() {
        let titles = GenerationSetting.allCases.map(GenerationSettingsEditor.title)
        #expect(
            titles == [
                "Temperature", "Top-p", "Top-k", "Repetition penalty", "Max response tokens", "Context window", "Seed",
            ]
        )
        let help = GenerationSetting.allCases.map(GenerationSettingsEditor.help)
        #expect(Set(help).count == GenerationSetting.allCases.count)
        #expect(help.allSatisfy { !$0.isEmpty })
        // Open question 16: say what "no limit" means where the limit is set.
        #expect(GenerationSettingsEditor.help(for: .maxTokens).contains("Stop"))

        let names = GenerationSettingsLayer.allCases.map(GenerationSettingsEditor.label)
        #expect(
            names == ["App default", "Your default", "Model's default", "Your model setting", "This chat"]
        )
    }

    // MARK: Other layers

    @Test("An editor for the user's defaults sees only the app defaults beneath it")
    func defaultsEditor() {
        var editor = GenerationSettingsEditor(
            layers: GenerationSettingsLayers(modelDefaults: .init(temperature: 0.1), perChat: .init(temperature: 0.2)),
            editing: .userDefaults,
            locale: Self.locale
        )
        #expect(editor.temperature == 0.7, "Later layers do not show through")
        #expect(editor.sourceLabel(for: .temperature) == "App default")

        editor.temperature = 0.4
        editor.isMaxTokensOn = true
        #expect(editor.layers.userDefaults == GenerationSettingsOverrides(temperature: 0.4, maxTokens: 2048))
        #expect(editor.sourceLabel(for: .temperature) == "Your default")
        #expect(editor.layers.perChat.temperature == 0.2)
    }

    @Test("An editor for a model's settings shows the model's own values until it sets its own")
    func modelEditor() {
        var editor = GenerationSettingsEditor(
            layers: GenerationSettingsLayers(
                userDefaults: .init(temperature: 0.3, topP: 0.8),
                modelDefaults: .init(temperature: 0.6)
            ),
            editing: .perModel,
            contextMaximum: 4096,
            locale: Self.locale
        )
        #expect(editor.temperature == 0.6)
        #expect(editor.sourceLabel(for: .temperature) == "Model's default")
        #expect(editor.sourceLabel(for: .topP) == "Your default")

        editor.temperature = 1
        #expect(editor.layers.perModel == GenerationSettingsOverrides(temperature: 1))
        #expect(editor.sourceLabel(for: .temperature) == "Your model setting")
    }
}

@Suite("SystemPromptEditor", .hangBackstop)
struct SystemPromptEditorTests {
    static let defaultPrompt = "Answer briefly."
    static let modelPrompt = "You are a careful prover."

    private func chatEditor(
        userDefault: String = "",
        perModel: SystemPromptOverride = .init(),
        perChat: SystemPromptOverride = .init()
    ) -> SystemPromptEditor {
        SystemPromptEditor(
            layers: SystemPromptLayers(userDefault: userDefault, perModel: perModel, perChat: perChat),
            editing: .perChat
        )
    }

    @Test("With nothing anywhere there is no prompt, and the field says so")
    func nothingSet() {
        let editor = chatEditor()
        #expect(editor.text.isEmpty)
        #expect(!editor.isOff)
        #expect(!editor.isOverridden)
        #expect(!editor.canTurnOff, "There is nothing to turn off")
        #expect(editor.effective == ResolvedSystemPrompt(text: "", source: .appDefaults))
        #expect(editor.placeholder == "No system prompt")
        #expect(editor.status == "No system prompt.")
    }

    @Test("An empty field shows the inherited prompt and where it comes from")
    func inheriting() {
        let fromDefault = chatEditor(userDefault: Self.defaultPrompt)
        #expect(fromDefault.placeholder == Self.defaultPrompt)
        #expect(fromDefault.status == "Using your default prompt.")
        #expect(fromDefault.effective.text == Self.defaultPrompt)
        #expect(!fromDefault.isOverridden)

        let fromModel = chatEditor(userDefault: Self.defaultPrompt, perModel: .init(text: Self.modelPrompt))
        #expect(fromModel.placeholder == Self.modelPrompt)
        #expect(fromModel.status == "Using the prompt saved for this model.")

        let modelOff = chatEditor(userDefault: Self.defaultPrompt, perModel: .init(isOff: true))
        #expect(modelOff.placeholder == "No system prompt")
        #expect(modelOff.status == "No system prompt.")
    }

    @Test("Typing sets this chat's own prompt; clearing the field inherits again")
    func typing() {
        var editor = chatEditor(userDefault: Self.defaultPrompt)
        editor.text = "Reply in French."
        #expect(editor.override == SystemPromptOverride(text: "Reply in French."))
        #expect(editor.isOverridden)
        #expect(editor.effective == ResolvedSystemPrompt(text: "Reply in French.", source: .perChat))
        #expect(editor.status == "Used in this chat only.")
        #expect(editor.inherited.text == Self.defaultPrompt)
        #expect(editor.layers.userDefault == Self.defaultPrompt, "The default is untouched")

        editor.text = ""
        #expect(!editor.isOverridden)
        #expect(editor.effective.text == Self.defaultPrompt)
    }

    @Test("No system prompt: off wins over the defaults, keeps the text, and reset forgets both")
    func turningOff() {
        var editor = chatEditor(userDefault: Self.defaultPrompt, perChat: .init(text: "Reply in French."))
        editor.isOff = true
        #expect(editor.override == SystemPromptOverride(text: "Reply in French.", isOff: true))
        #expect(editor.effective == ResolvedSystemPrompt(text: "", source: .perChat))
        #expect(editor.isOverridden)
        #expect(editor.status == "No system prompt in this chat, whatever the defaults are.")

        editor.isOff = false
        #expect(editor.effective.text == "Reply in French.")

        editor.isOff = true
        editor.reset()
        #expect(editor.override == SystemPromptOverride())
        #expect(editor.effective.text == Self.defaultPrompt)
    }

    @Test("There is a prompt to turn off once one is inherited or typed, and one that is off can be turned on")
    func canTurnOff() {
        #expect(chatEditor(userDefault: Self.defaultPrompt).canTurnOff)
        #expect(chatEditor(perModel: .init(text: Self.modelPrompt)).canTurnOff)
        #expect(!chatEditor(userDefault: Self.defaultPrompt, perModel: .init(isOff: true)).canTurnOff)

        var own = chatEditor(perChat: .init(text: "Reply in French."))
        #expect(own.canTurnOff)
        own.isOff = true
        #expect(own.isOff)
        #expect(own.canTurnOff)

        // The default that was turned off may since have been cleared.
        var left = chatEditor(perChat: .init(isOff: true))
        #expect(left.canTurnOff)
        left.isOff = false
        #expect(!left.isOff)
        #expect(!left.canTurnOff)
        left.isOff = true
        #expect(!left.isOff, "It cannot be turned off while there is none")
    }

    @Test("A model's prompt is edited the same way, on top of the default")
    func modelLayer() {
        var editor = SystemPromptEditor(
            layers: SystemPromptLayers(userDefault: Self.defaultPrompt, perChat: .init(text: "A chat's own")),
            editing: .perModel
        )
        #expect(editor.canTurnOff)
        #expect(editor.placeholder == Self.defaultPrompt)
        #expect(editor.effective.text == Self.defaultPrompt, "A chat's prompt does not show through")
        #expect(editor.status == "Using your default prompt.")

        editor.text = Self.modelPrompt
        #expect(editor.layers.perModel == SystemPromptOverride(text: Self.modelPrompt))
        #expect(editor.status == "Used in chats with this model, unless a chat has its own.")

        editor.isOff = true
        #expect(editor.layers.perModel.isOff)
        #expect(editor.effective == ResolvedSystemPrompt(text: "", source: .perModel))
        #expect(editor.status == "No system prompt in chats with this model, unless a chat has its own.")
    }

    @Test("The default prompt is plain text: it cannot be off, and empty means none")
    func defaultLayer() {
        var editor = SystemPromptEditor(
            layers: SystemPromptLayers(perModel: .init(text: Self.modelPrompt)),
            editing: .userDefaults
        )
        #expect(!editor.canTurnOff)
        #expect(editor.placeholder == "No system prompt")
        #expect(editor.status == "No system prompt.")

        editor.isOff = true
        #expect(!editor.isOff)

        editor.text = Self.defaultPrompt
        #expect(editor.layers.userDefault == Self.defaultPrompt)
        #expect(editor.isOverridden)
        #expect(editor.status == "Used in every chat, unless the model or the chat has its own.")
        #expect(editor.inherited == ResolvedSystemPrompt(text: "", source: .appDefaults))

        editor.reset()
        #expect(editor.layers.userDefault.isEmpty)
    }
}
