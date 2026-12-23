import Foundation

/// What one layer (a model's saved settings, or a chat) says about the system prompt.
///
/// - Blank text, and not off: inherit the prompt from the layers before.
/// - Text: use it.
/// - Off: no system prompt at all, even if an earlier layer has one. The text is kept, so
///   turning the prompt back on brings it back.
public struct SystemPromptOverride: Hashable, Sendable {
    public var text: String
    public var isOff: Bool

    public init(text: String = "", isOff: Bool = false) {
        self.text = text
        self.isOff = isOff
    }

    /// Whether this layer leaves the prompt to the earlier ones.
    public var isInherited: Bool { !isOff && SystemPromptLayers.isBlank(text) }
}

/// The system prompt in effect, and the layer it came from. A source of `.appDefaults`
/// means no layer set one: the app itself has no system prompt.
public struct ResolvedSystemPrompt: Hashable, Sendable {
    /// Empty when there is no system prompt.
    public var text: String
    public var source: GenerationSettingsLayer

    public init(text: String, source: GenerationSettingsLayer) {
        self.text = text
        self.source = source
    }
}

/// The system prompt's layers, later ones winning: the user's default prompt, the prompt
/// saved for the model, and the chat's own. Models do not ship a system prompt of their own.
public struct SystemPromptLayers: Hashable, Sendable {
    /// The default prompt from Settings. Blank means none.
    public var userDefault: String
    public var perModel: SystemPromptOverride
    public var perChat: SystemPromptOverride

    public init(
        userDefault: String = "",
        perModel: SystemPromptOverride = .init(),
        perChat: SystemPromptOverride = .init()
    ) {
        self.userDefault = userDefault
        self.perModel = perModel
        self.perChat = perChat
    }

    /// One layer's say. Only the user's defaults, a model's saved settings and a chat have
    /// one: the app and the models themselves ship no system prompt, so those layers read
    /// as inheriting and cannot be written. The user's default is a plain prompt and cannot
    /// be "off": an empty default already means none.
    public subscript(layer: GenerationSettingsLayer) -> SystemPromptOverride {
        get {
            switch layer {
            case .appDefaults, .modelDefaults: SystemPromptOverride()
            case .userDefaults: SystemPromptOverride(text: userDefault)
            case .perModel: perModel
            case .perChat: perChat
            }
        }
        set {
            switch layer {
            case .appDefaults, .modelDefaults: break
            case .userDefaults: userDefault = newValue.text
            case .perModel: perModel = newValue
            case .perChat: perChat = newValue
            }
        }
    }

    /// The prompt in effect once every layer up to and including `layer` has had its say:
    /// the last of them that does not inherit decides.
    public func resolved(through layer: GenerationSettingsLayer = .perChat) -> ResolvedSystemPrompt {
        for source in GenerationSettingsLayer.allCases.reversed() where source <= layer && !self[source].isInherited {
            return ResolvedSystemPrompt(text: self[source].isOff ? "" : self[source].text, source: source)
        }
        return ResolvedSystemPrompt(text: "", source: .appDefaults)
    }

    static func isBlank(_ text: String) -> Bool {
        text.allSatisfy(\.isWhitespace)
    }
}

/// What the user saved for one model: overrides for the generation settings, and a default
/// system prompt for chats with it. Stored as JSON in `model_settings.settings_json`, keyed
/// by `ModelRef.settingsKey`.
public struct ModelSettings: Hashable, Codable, Sendable {
    public var generation: GenerationSettingsOverrides
    /// Blank inherits the user's default prompt.
    public var systemPrompt: String
    /// No system prompt for this model, even though there is a default one.
    public var systemPromptOff: Bool

    public init(
        generation: GenerationSettingsOverrides = .init(),
        systemPrompt: String = "",
        systemPromptOff: Bool = false
    ) {
        self.generation = generation
        self.systemPrompt = systemPrompt
        self.systemPromptOff = systemPromptOff
    }

    /// True when nothing is saved for the model, so there is no reason to keep a row for it.
    public var isEmpty: Bool { generation.isEmpty && systemPromptOverride.isInherited }

    public var systemPromptOverride: SystemPromptOverride {
        get { SystemPromptOverride(text: systemPrompt, isOff: systemPromptOff) }
        set {
            systemPrompt = newValue.text
            systemPromptOff = newValue.isOff
        }
    }

    private enum CodingKeys: String, CodingKey {
        case generation, systemPrompt, systemPromptOff
    }

    /// Every key is optional, so a row written by a version that knew fewer still reads.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generation = try container.decodeIfPresent(GenerationSettingsOverrides.self, forKey: .generation) ?? .init()
        systemPrompt = try container.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""
        systemPromptOff = try container.decodeIfPresent(Bool.self, forKey: .systemPromptOff) ?? false
    }
}
