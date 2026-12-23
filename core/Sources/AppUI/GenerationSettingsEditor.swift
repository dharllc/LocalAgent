import AppCore
import Foundation

/// Edits one layer of generation settings on top of the layers before it.
///
/// A value type with no dependencies: the settings popover (the chat's layer) and Settings >
/// Generation (the user's defaults, and a model's saved settings) each expose one as a
/// property, bind their controls to it, and save `overrides` when it changes.
///
/// Every control shows the value in effect at this layer, wherever it comes from. Touching a
/// control sets the value at this layer; `reset` goes back to inheriting it.
struct GenerationSettingsEditor: Equatable {
    /// The settings the user can change, in the order they are shown. `topK` is left out: it
    /// is honored when a model's own files set it and is not a user setting.
    static let exposed: [GenerationSetting] = [
        .maxTokens, .temperature, .topP, .repetitionPenalty, .contextWindow, .seed,
    ]

    /// Where a new value starts when a setting that was off is turned on.
    static let startingRepetitionPenalty = 1.1
    static let startingMaxTokens = 2048
    static let startingContextWindow = 4096
    static let startingSeed: UInt64 = 42

    /// Every layer. The one being edited is `layers[layer]`.
    var layers: GenerationSettingsLayers
    /// The layer the controls write to.
    let layer: GenerationSettingsLayer
    /// The model's stated maximum context, when a model is known and states one.
    var contextMaximum: Int?
    var locale: Locale

    init(
        layers: GenerationSettingsLayers,
        editing layer: GenerationSettingsLayer,
        contextMaximum: Int? = nil,
        locale: Locale = .autoupdatingCurrent
    ) {
        self.layers = layers
        self.layer = layer
        self.contextMaximum = contextMaximum
        self.locale = locale
    }

    // MARK: The layer being edited

    /// What this layer sets. This is what gets saved.
    var overrides: GenerationSettingsOverrides {
        get { layers[layer] }
        set { layers[layer] = newValue }
    }

    /// The settings in effect at this layer.
    var effective: GenerationSettings {
        layers.resolved(through: layer).limitingContextWindow(to: contextMaximum)
    }

    /// Whether this layer sets anything the user can change here.
    var hasOverrides: Bool { Self.exposed.contains(where: isOverridden) }

    func isOverridden(_ setting: GenerationSetting) -> Bool {
        overrides.sets(setting)
    }

    /// Goes back to inheriting one setting.
    mutating func reset(_ setting: GenerationSetting) {
        overrides.reset(setting)
    }

    /// Goes back to inheriting everything.
    mutating func resetAll() {
        overrides = GenerationSettingsOverrides()
    }

    // MARK: Controls

    var temperature: Double {
        get { effective.temperature }
        set { overrides.temperature = Self.clamp(newValue, to: GenerationSettingsLimits.temperature) }
    }

    var topP: Double {
        get { effective.topP }
        set { overrides.topP = Self.clamp(newValue, to: GenerationSettingsLimits.topP) }
    }

    var isRepetitionPenaltyOn: Bool {
        get { effective.repetitionPenalty != nil }
        set { overrides.repetitionPenalty = newValue ? .value(repetitionPenalty) : .off }
    }

    /// The penalty, or where it would start if it were turned on.
    var repetitionPenalty: Double {
        get { effective.repetitionPenalty ?? Self.startingRepetitionPenalty }
        set {
            overrides.repetitionPenalty = .value(Self.clamp(newValue, to: GenerationSettingsLimits.repetitionPenalty))
        }
    }

    var isMaxTokensOn: Bool {
        get { effective.maxTokens != nil }
        set { overrides.maxTokens = newValue ? .value(maxTokens) : .off }
    }

    /// The response token limit, or where it would start if one were set.
    var maxTokens: Int {
        get { effective.maxTokens ?? Self.startingMaxTokens }
        set { overrides.maxTokens = .value(max(newValue, GenerationSettingsLimits.minimumMaxTokens)) }
    }

    /// The context windows the model allows.
    var contextWindowRange: ClosedRange<Int> {
        GenerationSettingsLimits.contextWindow(modelMaximum: contextMaximum)
    }

    /// False for a model whose maximum is already at the floor: there is nothing to lower.
    var canLimitContextWindow: Bool { contextWindowRange.lowerBound < contextWindowRange.upperBound }

    var isContextWindowOn: Bool {
        get { effective.contextWindow != nil }
        set { overrides.contextWindow = newValue && canLimitContextWindow ? .value(contextWindow) : .off }
    }

    /// The context window, or where it would start if it were lowered: half the model's
    /// maximum, or a common size when the maximum is not known.
    var contextWindow: Int {
        get {
            let start = contextMaximum.map { $0 / 2 } ?? Self.startingContextWindow
            return effective.contextWindow ?? max(start, contextWindowRange.lowerBound)
        }
        set {
            // The model's maximum is what "off" means, so a window raised to it is turned off.
            let window = min(max(newValue, contextWindowRange.lowerBound), contextWindowRange.upperBound)
            overrides.contextWindow = window == contextMaximum ? .off : .value(window)
        }
    }

    var isSeedOn: Bool {
        get { effective.seed != nil }
        set { overrides.seed = newValue ? .value(seed) : .off }
    }

    /// The fixed seed, or where it would start if the seed were fixed.
    var seed: UInt64 {
        get { effective.seed ?? Self.startingSeed }
        set { overrides.seed = .value(newValue) }
    }

    // MARK: Labels

    /// Where the value in effect at this layer comes from.
    func source(of setting: GenerationSetting) -> GenerationSettingsLayer {
        layers.source(of: setting, through: layer)
    }

    func sourceLabel(for setting: GenerationSetting) -> String {
        Self.label(for: source(of: setting))
    }

    /// The value in effect at this layer, in words.
    func valueLabel(for setting: GenerationSetting) -> String {
        Self.valueLabel(for: setting, in: effective, contextMaximum: contextMaximum, locale: locale)
    }

    static func valueLabel(
        for setting: GenerationSetting,
        in settings: GenerationSettings,
        contextMaximum: Int?,
        locale: Locale
    ) -> String {
        switch setting {
        case .temperature:
            let value = decimal(settings.temperature, locale: locale)
            return settings.temperature > 0 ? value : "\(value) (greedy)"
        case .topP:
            let value = decimal(settings.topP, locale: locale)
            return settings.topP < 1 ? value : "\(value) (off)"
        case .topK:
            return settings.topK.map { integer($0, locale: locale) } ?? "Off"
        case .repetitionPenalty:
            return settings.repetitionPenalty.map { decimal($0, locale: locale) } ?? "Off"
        case .maxTokens:
            return settings.maxTokens.map { integer($0, locale: locale) } ?? "No limit"
        case .contextWindow:
            if let window = settings.contextWindow { return integer(window, locale: locale) }
            return contextMaximum.map { "\(integer($0, locale: locale)) (maximum)" } ?? "Model maximum"
        case .seed:
            return settings.seed.map { String($0) } ?? "Random"
        }
    }

    static func title(for setting: GenerationSetting) -> String {
        switch setting {
        case .temperature: "Temperature"
        case .topP: "Top-p"
        case .topK: "Top-k"
        case .repetitionPenalty: "Repetition penalty"
        case .maxTokens: "Max response tokens"
        case .contextWindow: "Context window"
        case .seed: "Seed"
        }
    }

    /// One line on what a setting does, shown as the control's tooltip.
    static func help(for setting: GenerationSetting) -> String {
        switch setting {
        case .temperature:
            "How much chance is in each word choice. 0 always picks the most likely word."
        case .topP:
            "Chooses only among the most likely words that together reach this probability. 1 turns it off."
        case .topK:
            "Chooses only among this many of the most likely words."
        case .repetitionPenalty:
            "Makes words that were just used less likely. 1 changes nothing."
        case .maxTokens:
            "Stops a response after this many tokens. With no limit, a model that never ends its answer "
                + "keeps going until the context is full or you press Stop."
        case .contextWindow:
            "How much of the conversation the model keeps in memory. Lower it to save memory."
        case .seed:
            "A fixed seed gives the same response to the same conversation. It has no effect at temperature 0."
        }
    }

    /// How a layer is named beside a value that comes from it.
    static func label(for layer: GenerationSettingsLayer) -> String {
        switch layer {
        case .appDefaults: "App default"
        case .userDefaults: "Your default"
        case .modelDefaults: "Model's default"
        case .perModel: "Your model setting"
        case .perChat: "This chat"
        }
    }

    // MARK: Helpers

    /// Clamps to the range and drops the noise a slider adds beyond two decimals.
    static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        let rounded = (value * 100).rounded() / 100
        return min(max(rounded, range.lowerBound), range.upperBound)
    }

    private static func decimal(_ value: Double, locale: Locale) -> String {
        value.formatted(.number.precision(.fractionLength(2)).locale(locale))
    }

    private static func integer(_ value: Int, locale: Locale) -> String {
        value.formatted(.number.locale(locale))
    }
}

/// Edits one layer's system prompt on top of the layers before it. The counterpart of
/// `GenerationSettingsEditor` for the one setting that is text.
struct SystemPromptEditor: Equatable {
    static let noPrompt = "No system prompt"

    var layers: SystemPromptLayers
    /// The layer the field writes to: the user's default, a model's, or a chat's.
    let layer: GenerationSettingsLayer

    init(layers: SystemPromptLayers, editing layer: GenerationSettingsLayer) {
        self.layers = layers
        self.layer = layer
    }

    /// What this layer says. This is what gets saved.
    var override: SystemPromptOverride {
        get { layers[layer] }
        set { layers[layer] = newValue }
    }

    /// This layer's own prompt. Blank inherits.
    var text: String {
        get { override.text }
        set { override.text = newValue }
    }

    /// "No system prompt" at this layer, even though an earlier layer has one. The text is
    /// kept, so turning this back off restores it.
    var isOff: Bool {
        get { override.isOff }
        set { override.isOff = newValue && canTurnOff }
    }

    /// The user's default prompt cannot be "off": an empty default already means none. Nor can
    /// a model's or a chat's while there is no prompt, neither inherited nor its own, to turn off.
    var canTurnOff: Bool {
        layer > .userDefaults && (override.isOff || !override.text.isEmpty || !inherited.text.isEmpty)
    }

    var isOverridden: Bool { !override.isInherited }

    /// The prompt in effect at this layer.
    var effective: ResolvedSystemPrompt { layers.resolved(through: layer) }

    /// What this layer would get if it said nothing.
    var inherited: ResolvedSystemPrompt {
        var cleared = layers
        cleared[layer] = SystemPromptOverride()
        return cleared.resolved(through: layer)
    }

    /// Shown in the empty field: the prompt that is inherited, or that there is none.
    var placeholder: String {
        inherited.text.isEmpty ? Self.noPrompt : inherited.text
    }

    /// One line under the field saying which prompt is in effect.
    var status: String {
        let effective = effective
        if effective.source == layer {
            return isOff ? Self.offLabel(for: layer) : Self.ownLabel(for: layer)
        }
        return effective.text.isEmpty ? "\(Self.noPrompt)." : Self.inheritedLabel(for: effective.source)
    }

    /// Goes back to inheriting, and forgets this layer's text.
    mutating func reset() {
        override = SystemPromptOverride()
    }

    private static func offLabel(for layer: GenerationSettingsLayer) -> String {
        layer == .perChat
            ? "\(noPrompt) in this chat, whatever the defaults are."
            : "\(noPrompt) in chats with this model, unless a chat has its own."
    }

    private static func ownLabel(for layer: GenerationSettingsLayer) -> String {
        switch layer {
        case .perChat: "Used in this chat only."
        case .perModel: "Used in chats with this model, unless a chat has its own."
        default: "Used in every chat, unless the model or the chat has its own."
        }
    }

    private static func inheritedLabel(for source: GenerationSettingsLayer) -> String {
        source == .perModel ? "Using the prompt saved for this model." : "Using your default prompt."
    }
}
