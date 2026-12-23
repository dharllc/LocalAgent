import AppCore
import Foundation
import ModelCatalog
import Observation
import Persistence

/// What the open line of Settings > Models is editing: the defaults for every model, or one model's
/// saved settings, identified by `ModelRef.settingsKey`.
enum GenerationScope: Hashable {
    case defaults
    case model(String)
}

/// A model that settings can be saved for, in Settings > Models.
struct GenerationModelChoice: Identifiable, Hashable {
    /// `ModelRef.settingsKey`.
    var key: String
    var name: String
    /// `nil` when settings are saved for a model that is no longer on disk. It is still
    /// listed, so those settings can be seen and removed.
    var descriptor: ModelDescriptor?
    /// Whether anything is saved for it.
    var isCustomized: Bool

    var id: String { key }
    var scope: GenerationScope { .model(key) }
}

/// One value a model's own files set, for the "from the model's files" list.
struct ModelDefaultRow: Identifiable, Hashable {
    var title: String
    var value: String

    var id: String { title }
}

/// Settings > Models, inside its lines: the user's default settings and default system prompt, and what
/// they saved for each model. See docs/spec/inference.md, "Generation settings".
///
/// The defaults live in preferences; a model's settings live in the settings store. Neither
/// is tied to a chat, and nothing typed in a chat ever reaches this view model.
@MainActor
@Observable
final class GenerationSettingsViewModel {
    static let saveFailure = "The settings could not be saved."
    static let loadFailure = "The settings saved for your models could not be read."
    static let missingSuffix = " (not on disk)"
    static let defaultsExplanation =
        "Used for every model. A model's own recommended values, and anything you set for a model or in a chat, "
        + "take precedence."
    static let modelExplanation =
        "Used in every chat with this model, ahead of the model's own values and your defaults. "
        + "A chat can still set its own."

    @ObservationIgnored private let store: any ModelSettingsStore
    @ObservationIgnored private let catalog: any ModelCatalogProviding
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private(set) var saveTask: Task<Void, Never>?
    /// Models with a save queued that has not started.
    @ObservationIgnored private var waitingKeys: Set<String> = []
    let preferences: Preferences

    private(set) var models: [ModelDescriptor] = []
    /// Everything saved, by settings key.
    private(set) var saved: [String: ModelSettings] = [:]
    /// What the controls are editing.
    var scope: GenerationScope = .defaults
    /// A read or save that failed. Shown under the controls.
    private(set) var errorMessage: String?

    init(environment: AppEnvironment, locale: Locale = .autoupdatingCurrent) {
        store = environment.modelSettings
        catalog = environment.catalog
        preferences = environment.preferences
        self.locale = locale
    }

    // MARK: Loading

    /// Reads everything saved, and follows the same live scan as the list the settings are
    /// opened from, so that a model that comes into the list can be opened at once. The
    /// Models tab runs it for as long as it is showing.
    func run() async {
        await readSaved()
        for await models in await catalog.updates() {
            self.models = models
            leaveUnlistedModel()
        }
    }

    /// Reads the catalog and everything saved, once. Safe to call again.
    func load() async {
        models = await catalog.models()
        await readSaved()
        leaveUnlistedModel()
    }

    private func readSaved() async {
        do {
            saved = try await store.allSettings()
            errorMessage = nil
        } catch {
            errorMessage = Self.loadFailure
        }
    }

    /// A model that is gone from disk is listed only while it has something saved. Once it
    /// is no longer listed it cannot stay selected, so the defaults are shown instead.
    private func leaveUnlistedModel() {
        if case .model(let key) = scope, !choices.contains(where: { $0.key == key }) {
            scope = .defaults
        }
    }

    // MARK: Choosing what to edit

    /// The usable models on disk, one per settings key, followed by models that have saved
    /// settings but are no longer on disk.
    var choices: [GenerationModelChoice] {
        var seen: Set<String> = []
        var result: [GenerationModelChoice] = []
        for model in models where model.availability.isAvailable && seen.insert(model.ref.settingsKey).inserted {
            let key = model.ref.settingsKey
            result.append(
                GenerationModelChoice(
                    key: key,
                    name: preferences.modelName(model.ref),
                    descriptor: model,
                    isCustomized: saved[key] != nil
                )
            )
        }
        for key in saved.keys.sorted() where !seen.contains(key) {
            // The key is the source folder, a bar, and the repository id, which has no bar.
            let repoID = String(key.reversed().prefix { $0 != "|" }.reversed())
            let name = repoID + Self.missingSuffix
            result.append(GenerationModelChoice(key: key, name: name, descriptor: nil, isCustomized: true))
        }
        return result
    }

    /// The model being edited. `nil` when the defaults are.
    var selectedChoice: GenerationModelChoice? {
        guard case .model(let key) = scope else { return nil }
        return choices.first { $0.key == key }
    }

    private var selectedKey: String? {
        if case .model(let key) = scope { return key }
        return nil
    }

    private var selectedSettings: ModelSettings {
        selectedKey.flatMap { saved[$0] } ?? ModelSettings()
    }

    /// One line on what the scope's settings apply to.
    var explanation: String {
        scope == .defaults ? Self.defaultsExplanation : Self.modelExplanation
    }

    // MARK: Editing

    /// The controls: the user's defaults, or the selected model's saved settings on top of
    /// the defaults and the model's own values.
    var editor: GenerationSettingsEditor {
        get {
            let descriptor = selectedChoice?.descriptor
            return GenerationSettingsEditor(
                layers: GenerationSettingsLayers(
                    userDefaults: preferences.defaultGenerationSettings,
                    modelDefaults: descriptor?.generationDefaults ?? .init(),
                    perModel: selectedSettings.generation
                ),
                editing: selectedKey == nil ? .userDefaults : .perModel,
                contextMaximum: descriptor?.contextLength,
                locale: locale
            )
        }
        set {
            guard let key = selectedKey else {
                preferences.defaultGenerationSettings = newValue.overrides
                return
            }
            var settings = selectedSettings
            settings.generation = newValue.overrides
            save(settings, forKey: key)
        }
    }

    /// The system prompt field: the default prompt, or the selected model's.
    var systemPromptEditor: SystemPromptEditor {
        get {
            SystemPromptEditor(
                layers: SystemPromptLayers(
                    userDefault: preferences.defaultSystemPrompt,
                    perModel: selectedSettings.systemPromptOverride
                ),
                editing: selectedKey == nil ? .userDefaults : .perModel
            )
        }
        set {
            guard let key = selectedKey else {
                preferences.defaultSystemPrompt = newValue.text
                return
            }
            var settings = selectedSettings
            settings.systemPromptOverride = newValue.override
            save(settings, forKey: key)
        }
    }

    /// Whether the scope has anything to reset.
    var canReset: Bool {
        editor.hasOverrides || systemPromptEditor.isOverridden
    }

    /// Back to the app's defaults, or, for a model, back to nothing saved.
    func reset() {
        guard let key = selectedKey else {
            preferences.resetGenerationDefaults()
            return
        }
        save(ModelSettings(), forKey: key)
    }

    /// The values the selected model's own files set, which sit between the user's defaults
    /// and what the user saved for the model. Empty when the files set none.
    var modelDefaults: [ModelDefaultRow] {
        guard let descriptor = selectedChoice?.descriptor else { return [] }
        let values = GenerationSettings.appDefaults.applying(descriptor.generationDefaults)
        return GenerationSetting.allCases.filter(descriptor.generationDefaults.sets).map { setting in
            ModelDefaultRow(
                title: GenerationSettingsEditor.title(for: setting),
                value: GenerationSettingsEditor.valueLabel(
                    for: setting,
                    in: values,
                    contextMaximum: descriptor.contextLength,
                    locale: locale
                )
            )
        }
    }

    /// Keeps the new settings in memory at once and writes them after any save already
    /// under way. Each save writes what is current by then, so the last change sticks, and
    /// changes to a model that already has a save waiting ride along with it. Settings that
    /// set nothing are removed.
    private func save(_ settings: ModelSettings, forKey key: String) {
        saved[key] = settings.isEmpty ? nil : settings
        leaveUnlistedModel()
        guard waitingKeys.insert(key).inserted else { return }
        let previous = saveTask
        saveTask = Task {
            await previous?.value
            waitingKeys.remove(key)
            do {
                if let current = saved[key] {
                    try await store.setSettings(current, forKey: key)
                } else {
                    try await store.removeSettings(forKey: key)
                }
                errorMessage = nil
            } catch {
                errorMessage = Self.saveFailure
            }
        }
    }
}
