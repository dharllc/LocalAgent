import Foundation

/// Fully resolved sampling settings for one generation. See docs/spec/inference.md.
public struct GenerationSettings: Hashable, Codable, Sendable {
    public var temperature: Double
    public var topP: Double
    /// Not exposed as a user setting; honored when the model's own defaults specify it.
    public var topK: Int?
    /// `nil` means off.
    public var repetitionPenalty: Double?
    /// `nil` means no limit (bounded by the context window).
    public var maxTokens: Int?
    /// `nil` means the model's stated maximum.
    public var contextWindow: Int?
    /// `nil` means random.
    public var seed: UInt64?

    public init(
        temperature: Double = 0.7,
        topP: Double = 0.95,
        topK: Int? = nil,
        repetitionPenalty: Double? = nil,
        maxTokens: Int? = nil,
        contextWindow: Int? = nil,
        seed: UInt64? = nil
    ) {
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.repetitionPenalty = repetitionPenalty
        self.maxTokens = maxTokens
        self.contextWindow = contextWindow
        self.seed = seed
    }

    /// The app defaults from the table in docs/spec/inference.md.
    public static let appDefaults = GenerationSettings()

    /// Returns a copy with everything `overrides` sets applied. A setting the layer inherits
    /// is left alone; one it turns off becomes `nil`.
    public func applying(_ overrides: GenerationSettingsOverrides) -> GenerationSettings {
        var result = self
        if let value = overrides.temperature { result.temperature = value }
        if let value = overrides.topP { result.topP = value }
        result.topK = overrides.topK.applied(to: result.topK)
        result.repetitionPenalty = overrides.repetitionPenalty.applied(to: result.repetitionPenalty)
        result.maxTokens = overrides.maxTokens.applied(to: result.maxTokens)
        result.contextWindow = overrides.contextWindow.applied(to: result.contextWindow)
        result.seed = overrides.seed.applied(to: result.seed)
        return result
    }

    /// Resolves settings in spec order, later layers winning: the app defaults, the user's
    /// own defaults, the model's own defaults, the user's overrides for the model, and the
    /// chat's overrides.
    public static func resolve(
        userDefaults: GenerationSettingsOverrides = .init(),
        modelDefaults: GenerationSettingsOverrides = .init(),
        perModel: GenerationSettingsOverrides = .init(),
        perChat: GenerationSettingsOverrides = .init()
    ) -> GenerationSettings {
        resolve(
            GenerationSettingsLayers(
                userDefaults: userDefaults,
                modelDefaults: modelDefaults,
                perModel: perModel,
                perChat: perChat
            )
        )
    }

    /// Resolves a whole stack of layers.
    public static func resolve(_ layers: GenerationSettingsLayers) -> GenerationSettings {
        layers.resolved()
    }

    /// A context window at or above the model's stated maximum is the model's maximum, which
    /// is what `nil` means. Without this a window saved for a larger model would be reported
    /// as the context size of a smaller one.
    public func limitingContextWindow(to modelMaximum: Int?) -> GenerationSettings {
        guard let contextWindow, let modelMaximum, contextWindow >= modelMaximum else { return self }
        var result = self
        result.contextWindow = nil
        return result
    }
}

/// The ranges the settings controls accept. Values a model ships in its own files are not
/// forced into them.
public enum GenerationSettingsLimits {
    /// 0 is greedy decoding: always the most likely token.
    public static let temperature: ClosedRange<Double> = 0...2
    /// 1 is off. The MLX library also reads 0 as off, so the smallest value offered is just
    /// above it.
    public static let topP: ClosedRange<Double> = 0.01...1
    /// 1 changes nothing. Off is a separate state.
    public static let repetitionPenalty: ClosedRange<Double> = 1...2
    public static let minimumMaxTokens = 1
    /// Below this a model has no room for a question and an answer.
    public static let minimumContextWindow = 512

    /// The context windows a model allows: from the floor up to its stated maximum. A model
    /// that states none has no upper bound; one that states less than the floor allows only
    /// its own maximum.
    public static func contextWindow(modelMaximum: Int?) -> ClosedRange<Int> {
        guard let modelMaximum else { return minimumContextWindow...Int.max }
        return min(minimumContextWindow, modelMaximum)...max(modelMaximum, 1)
    }
}

/// The settings a layer can set, one case each.
public enum GenerationSetting: String, CaseIterable, Sendable {
    case temperature
    case topP
    case topK
    case repetitionPenalty
    case maxTokens
    case contextWindow
    case seed
}

/// What one layer says about a setting whose resolved value can be absent (repetition
/// penalty off, no token limit, the model's maximum context, a random seed).
///
/// Three states are needed, not two: with only "a value" and "nothing", a layer could not
/// turn a setting back off once an earlier layer had set it.
public enum SettingOverride<Value: Hashable & Sendable>: Hashable, Sendable {
    /// Not set at this layer. The earlier layers decide.
    case inherit
    /// Explicitly absent at this layer, whatever the earlier layers say: off, no limit,
    /// the model's maximum, or random, depending on the setting.
    case off
    case value(Value)

    /// `nil` inherits.
    public init(_ value: Value?) {
        self = value.map(Self.value) ?? .inherit
    }

    /// Whether this layer has a say at all.
    public var isSet: Bool { self != .inherit }

    /// The value this layer sets. `nil` both when it inherits and when it turns the setting off.
    public var explicitValue: Value? {
        if case .value(let value) = self { return value }
        return nil
    }

    /// The resolved value after this layer, given the one before it.
    public func applied(to earlier: Value?) -> Value? {
        switch self {
        case .inherit: earlier
        case .off: nil
        case .value(let value): value
        }
    }
}

/// One layer of settings. Every setting can be left to the earlier layers; the ones whose
/// resolved value can be absent can also be turned off explicitly.
///
/// As JSON (`chats.settings_json`, `model_settings.settings_json`, the user's defaults in
/// preferences) a layer is an object with a key per setting it sets: a missing key inherits,
/// a number sets the value, and `null` turns the setting off. Layers written before `null`
/// had that meaning hold only missing keys and numbers, and read back unchanged.
public struct GenerationSettingsOverrides: Hashable, Codable, Sendable {
    public var temperature: Double?
    public var topP: Double?
    public var topK: SettingOverride<Int>
    public var repetitionPenalty: SettingOverride<Double>
    public var maxTokens: SettingOverride<Int>
    public var contextWindow: SettingOverride<Int>
    public var seed: SettingOverride<UInt64>

    /// A layer that sets what it is given and inherits the rest. To turn a setting off,
    /// assign `.off` to its property.
    public init(
        temperature: Double? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        repetitionPenalty: Double? = nil,
        maxTokens: Int? = nil,
        contextWindow: Int? = nil,
        seed: UInt64? = nil
    ) {
        self.temperature = temperature
        self.topP = topP
        self.topK = SettingOverride(topK)
        self.repetitionPenalty = SettingOverride(repetitionPenalty)
        self.maxTokens = SettingOverride(maxTokens)
        self.contextWindow = SettingOverride(contextWindow)
        self.seed = SettingOverride(seed)
    }

    /// True when no setting is set.
    public var isEmpty: Bool { self == GenerationSettingsOverrides() }

    /// Whether this layer has a say on `setting`.
    public func sets(_ setting: GenerationSetting) -> Bool {
        switch setting {
        case .temperature: temperature != nil
        case .topP: topP != nil
        case .topK: topK.isSet
        case .repetitionPenalty: repetitionPenalty.isSet
        case .maxTokens: maxTokens.isSet
        case .contextWindow: contextWindow.isSet
        case .seed: seed.isSet
        }
    }

    /// Goes back to inheriting `setting`.
    public mutating func reset(_ setting: GenerationSetting) {
        switch setting {
        case .temperature: temperature = nil
        case .topP: topP = nil
        case .topK: topK = .inherit
        case .repetitionPenalty: repetitionPenalty = .inherit
        case .maxTokens: maxTokens = .inherit
        case .contextWindow: contextWindow = .inherit
        case .seed: seed = .inherit
        }
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case temperature, topP, topK, repetitionPenalty, maxTokens, contextWindow, seed
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        temperature = try container.decodeIfPresent(Double.self, forKey: .temperature)
        topP = try container.decodeIfPresent(Double.self, forKey: .topP)
        topK = try Self.decode(Int.self, .topK, from: container)
        repetitionPenalty = try Self.decode(Double.self, .repetitionPenalty, from: container)
        maxTokens = try Self.decode(Int.self, .maxTokens, from: container)
        contextWindow = try Self.decode(Int.self, .contextWindow, from: container)
        seed = try Self.decode(UInt64.self, .seed, from: container)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(temperature, forKey: .temperature)
        try container.encodeIfPresent(topP, forKey: .topP)
        try Self.encode(topK, .topK, to: &container)
        try Self.encode(repetitionPenalty, .repetitionPenalty, to: &container)
        try Self.encode(maxTokens, .maxTokens, to: &container)
        try Self.encode(contextWindow, .contextWindow, to: &container)
        try Self.encode(seed, .seed, to: &container)
    }

    private static func decode<Value: Decodable>(
        _ type: Value.Type,
        _ key: CodingKeys,
        from container: KeyedDecodingContainer<CodingKeys>
    ) throws -> SettingOverride<Value> {
        guard container.contains(key) else { return .inherit }
        if try container.decodeNil(forKey: key) { return .off }
        return .value(try container.decode(type, forKey: key))
    }

    private static func encode<Value: Encodable>(
        _ override: SettingOverride<Value>,
        _ key: CodingKeys,
        to container: inout KeyedEncodingContainer<CodingKeys>
    ) throws {
        switch override {
        case .inherit: break
        case .off: try container.encodeNil(forKey: key)
        case .value(let value): try container.encode(value, forKey: key)
        }
    }
}

/// Where a setting's value comes from, in the order the layers are applied.
public enum GenerationSettingsLayer: Int, CaseIterable, Comparable, Sendable {
    /// The built-in values in docs/spec/inference.md.
    case appDefaults
    /// The user's own defaults, from Settings. They stand in for the app defaults, so a
    /// model's own recommended values still win over them.
    case userDefaults
    /// The model's own `generation_config.json`.
    case modelDefaults
    /// What the user saved for this model.
    case perModel
    /// What the user set in this chat.
    case perChat

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The whole stack of settings layers for one chat with one model.
public struct GenerationSettingsLayers: Hashable, Sendable {
    public var userDefaults: GenerationSettingsOverrides
    public var modelDefaults: GenerationSettingsOverrides
    public var perModel: GenerationSettingsOverrides
    public var perChat: GenerationSettingsOverrides

    public init(
        userDefaults: GenerationSettingsOverrides = .init(),
        modelDefaults: GenerationSettingsOverrides = .init(),
        perModel: GenerationSettingsOverrides = .init(),
        perChat: GenerationSettingsOverrides = .init()
    ) {
        self.userDefaults = userDefaults
        self.modelDefaults = modelDefaults
        self.perModel = perModel
        self.perChat = perChat
    }

    /// One layer's overrides. The app defaults are fixed: reading them gives an empty layer
    /// and writing them does nothing.
    public subscript(layer: GenerationSettingsLayer) -> GenerationSettingsOverrides {
        get {
            switch layer {
            case .appDefaults: GenerationSettingsOverrides()
            case .userDefaults: userDefaults
            case .modelDefaults: modelDefaults
            case .perModel: perModel
            case .perChat: perChat
            }
        }
        set {
            switch layer {
            case .appDefaults: break
            case .userDefaults: userDefaults = newValue
            case .modelDefaults: modelDefaults = newValue
            case .perModel: perModel = newValue
            case .perChat: perChat = newValue
            }
        }
    }

    /// The settings in effect once every layer up to and including `layer` is applied.
    /// Stopping early is how an editor for one layer shows what that layer inherits.
    public func resolved(through layer: GenerationSettingsLayer = .perChat) -> GenerationSettings {
        GenerationSettingsLayer.allCases
            .filter { $0 <= layer }
            .reduce(GenerationSettings.appDefaults) { $0.applying(self[$1]) }
    }

    /// The layer the effective value of `setting` comes from: the last one, up to and
    /// including `layer`, that sets it.
    public func source(
        of setting: GenerationSetting,
        through layer: GenerationSettingsLayer = .perChat
    ) -> GenerationSettingsLayer {
        GenerationSettingsLayer.allCases.last { $0 <= layer && self[$0].sets(setting) } ?? .appDefaults
    }
}
