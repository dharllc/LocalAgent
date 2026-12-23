import AppCore
import Foundation
import Testing

@testable import AppUI

/// Settings > Models, inside its lines: the user's defaults and what they saved for each model.
@MainActor
@Suite("Generation settings in Settings", .hangBackstop)
struct GenerationSettingsViewModelTests {
    let harness: Harness
    let tuned = ModelDescriptor.fixture(
        "mlx-community/Tuned-7B-8bit",
        defaults: GenerationSettingsOverrides(temperature: 0.6, topK: 20, repetitionPenalty: 1.05)
    )

    static let defaultPrompt = "Answer briefly."
    static let modelPrompt = "You are a careful prover."

    init() {
        harness = Harness(models: [tuned, .secondary, .unavailable])
    }

    private var tunedKey: String { tuned.ref.settingsKey }
    private var secondaryKey: String { ModelDescriptor.secondary.ref.settingsKey }

    private func makeModel() async -> GenerationSettingsViewModel {
        let model = GenerationSettingsViewModel(environment: harness.environment, locale: Locale(identifier: "en_US"))
        await model.load()
        return model
    }

    // MARK: What can be edited

    @Test("It starts on the defaults and lists the usable models")
    func startsOnTheDefaults() async {
        let model = await makeModel()

        #expect(model.scope == .defaults)
        #expect(model.selectedChoice == nil)
        #expect(model.choices.map(\.name) == ["mlx-community/Tuned-7B-8bit", "mlx-community/Other-3B-4bit"])
        #expect(model.choices.map(\.key) == [tunedKey, secondaryKey])
        #expect(model.choices.map(\.id) == [tunedKey, secondaryKey])
        #expect(model.choices.map(\.scope) == [.model(tunedKey), .model(secondaryKey)])
        #expect(model.choices.allSatisfy { !$0.isCustomized })
        #expect(model.explanation == GenerationSettingsViewModel.defaultsExplanation)
        #expect(model.modelDefaults.isEmpty)
        #expect(!model.canReset)
        #expect(model.errorMessage == nil)
    }

    @Test("Two revisions of one repository are one model here, and unusable models are left out")
    func choicesAreOnePerSettingsKey() async {
        harness.catalog.setModels([
            tuned, .fixture("mlx-community/Tuned-7B-8bit", revision: "newer"), .unavailable,
        ])
        let model = await makeModel()

        #expect(model.choices.map(\.key) == [tunedKey])
    }

    @Test("A model with saved settings that is no longer on disk is still listed, so they can be removed")
    func missingModelsWithSavedSettingsAreListed() async {
        let goneKey = "/models/hub|org/Gone-1B"
        harness.modelSettings.seed(ModelSettings(systemPrompt: Self.modelPrompt), forKey: goneKey)
        harness.modelSettings.seed(ModelSettings(generation: .init(maxTokens: 10)), forKey: "odd key")
        harness.modelSettings.seed(ModelSettings(generation: .init(maxTokens: 20)), for: tuned)
        let model = await makeModel()

        #expect(
            model.choices.map(\.name) == [
                "mlx-community/Tuned-7B-8bit", "mlx-community/Other-3B-4bit", "org/Gone-1B (not on disk)",
                "odd key (not on disk)",
            ]
        )
        #expect(model.choices.map(\.isCustomized) == [true, false, true, true])
        #expect(model.choices[2].descriptor == nil)

        model.scope = .model(goneKey)
        #expect(model.selectedChoice?.key == goneKey)
        #expect(model.systemPromptEditor.text == Self.modelPrompt)
        #expect(model.editor.contextMaximum == nil)
        #expect(model.modelDefaults.isEmpty)
        #expect(model.canReset)

        // With nothing saved and nothing on disk it is no longer listed, so it cannot stay
        // selected.
        model.reset()
        #expect(model.scope == .defaults)
        #expect(!model.choices.contains { $0.key == goneKey })
        await model.saveTask?.value
        #expect(harness.modelSettings.stored[goneKey] == nil)
        #expect(harness.modelSettings.writes == ["remove \(goneKey)"])
    }

    // MARK: Defaults

    @Test("The defaults are edited over the app defaults and saved in preferences")
    func editingTheDefaults() async {
        let model = await makeModel()
        #expect(model.editor.layer == .userDefaults)
        #expect(model.editor.temperature == 0.7)
        #expect(model.editor.sourceLabel(for: .temperature) == "App default")

        model.editor.temperature = 0.4
        model.editor.isMaxTokensOn = true
        model.editor.maxTokens = 4096
        model.systemPromptEditor.text = Self.defaultPrompt

        let expected = GenerationSettingsOverrides(temperature: 0.4, maxTokens: 4096)
        #expect(harness.preferences.defaultGenerationSettings == expected)
        #expect(harness.preferences.defaultSystemPrompt == Self.defaultPrompt)
        #expect(Preferences(defaults: harness.defaults).defaultGenerationSettings == expected)
        #expect(Preferences(defaults: harness.defaults).defaultSystemPrompt == Self.defaultPrompt)
        #expect(model.editor.sourceLabel(for: .temperature) == "Your default")
        #expect(model.systemPromptEditor.layer == .userDefaults)
        #expect(!model.systemPromptEditor.canTurnOff)
        #expect(model.canReset)
        #expect(harness.modelSettings.writes.isEmpty, "Defaults are not a model's settings")
        #expect(model.saveTask == nil)

        model.reset()
        #expect(harness.preferences.defaultGenerationSettings.isEmpty)
        #expect(harness.preferences.defaultSystemPrompt.isEmpty)
        #expect(!model.canReset)
        #expect(model.editor.temperature == 0.7)
    }

    // MARK: One model

    @Test("A model's settings sit on top of the model's own values and the defaults")
    func modelScopeShowsItsLayers() async {
        harness.preferences.defaultGenerationSettings = GenerationSettingsOverrides(temperature: 0.3, maxTokens: 2000)
        harness.preferences.defaultSystemPrompt = Self.defaultPrompt
        let model = await makeModel()

        model.scope = .model(tunedKey)

        #expect(model.selectedChoice?.descriptor == tuned)
        #expect(model.explanation == GenerationSettingsViewModel.modelExplanation)
        let editor = model.editor
        #expect(editor.layer == .perModel)
        #expect(editor.contextMaximum == 8192)
        #expect(editor.temperature == 0.6)
        #expect(editor.sourceLabel(for: .temperature) == "Model's default")
        #expect(editor.maxTokens == 2000)
        #expect(editor.sourceLabel(for: .maxTokens) == "Your default")
        #expect(editor.isRepetitionPenaltyOn)
        #expect(model.systemPromptEditor.layer == .perModel)
        #expect(model.systemPromptEditor.placeholder == Self.defaultPrompt)
        #expect(model.systemPromptEditor.canTurnOff)
        #expect(!model.canReset)

        // What the model's own files set, top-k included.
        #expect(
            model.modelDefaults == [
                ModelDefaultRow(title: "Temperature", value: "0.60"),
                ModelDefaultRow(title: "Top-k", value: "20"),
                ModelDefaultRow(title: "Repetition penalty", value: "1.05"),
            ]
        )
        #expect(model.modelDefaults.map(\.id) == ["Temperature", "Top-k", "Repetition penalty"])

        model.scope = .model(secondaryKey)
        #expect(model.modelDefaults.isEmpty, "This model's files set nothing")
        #expect(model.editor.temperature == 0.3)
    }

    @Test("Editing a model's settings saves them under its settings key")
    func editingAModel() async {
        let model = await makeModel()
        model.scope = .model(tunedKey)

        model.editor.temperature = 1
        model.editor.isRepetitionPenaltyOn = false
        model.systemPromptEditor.text = Self.modelPrompt
        await model.saveTask?.value

        var expected = ModelSettings(
            generation: GenerationSettingsOverrides(temperature: 1),
            systemPrompt: Self.modelPrompt
        )
        expected.generation.repetitionPenalty = .off
        #expect(harness.modelSettings.stored == [tunedKey: expected])
        #expect(model.saved == [tunedKey: expected])
        #expect(model.choices.first?.isCustomized == true)
        #expect(model.editor.sourceLabel(for: .temperature) == "Your model setting")
        #expect(model.canReset)
        #expect(model.errorMessage == nil)
        #expect(harness.preferences.defaultGenerationSettings.isEmpty, "The defaults are untouched")
        #expect(harness.preferences.defaultSystemPrompt.isEmpty)

        // The other model is unaffected.
        model.scope = .model(secondaryKey)
        #expect(model.editor.temperature == 0.7)
        #expect(model.systemPromptEditor.text.isEmpty)
    }

    @Test("\"No system prompt\" can be saved for a model")
    func modelSystemPromptOff() async {
        harness.preferences.defaultSystemPrompt = Self.defaultPrompt
        let model = await makeModel()
        model.scope = .model(tunedKey)

        model.systemPromptEditor.isOff = true
        await model.saveTask?.value

        #expect(harness.modelSettings.stored == [tunedKey: ModelSettings(systemPromptOff: true)])
        #expect(model.systemPromptEditor.effective == ResolvedSystemPrompt(text: "", source: .perModel))
    }

    @Test("Removing a model's settings, or resetting every control, leaves nothing saved for it")
    func resettingAModel() async {
        harness.modelSettings.seed(
            ModelSettings(generation: .init(temperature: 1.2), systemPrompt: Self.modelPrompt),
            for: tuned
        )
        let model = await makeModel()
        model.scope = .model(tunedKey)
        #expect(model.editor.temperature == 1.2)
        #expect(model.canReset)

        model.reset()
        await model.saveTask?.value

        #expect(harness.modelSettings.stored.isEmpty)
        #expect(harness.modelSettings.writes == ["remove \(tunedKey)"])
        #expect(model.saved.isEmpty)
        #expect(!model.canReset)
        #expect(model.editor.temperature == 0.6)
        #expect(model.scope == .model(tunedKey), "The model stays selected")

        // Resetting the one control that was set has the same result.
        model.editor.temperature = 1.5
        model.editor.reset(.temperature)
        await model.saveTask?.value
        #expect(harness.modelSettings.stored.isEmpty)
        #expect(model.choices.first?.isCustomized == false)
    }

    @Test("Changes made in a burst are saved once per model, with the last value")
    func savesAreCoalesced() async {
        let model = await makeModel()
        let gate = harness.modelSettings.holdWrites()
        model.scope = .model(tunedKey)
        model.editor.temperature = 0.1
        // The first save is under way; these wait together behind it.
        await gate.arrival()
        for step in 2...15 {
            model.editor.temperature = Double(step) / 10
        }
        model.scope = .model(secondaryKey)
        model.editor.isSeedOn = true
        gate.open()
        await model.saveTask?.value

        #expect(harness.modelSettings.writes == ["set \(tunedKey)", "set \(tunedKey)", "set \(secondaryKey)"])
        #expect(harness.modelSettings.stored[tunedKey]?.generation.temperature == 1.5)
        #expect(harness.modelSettings.stored[secondaryKey]?.generation.seed == .value(42))
    }

    // MARK: Failures

    @Test("A failed save is reported without quoting the error, and the next good one clears it")
    func saveFailure() async {
        let model = await makeModel()
        model.scope = .model(tunedKey)
        harness.modelSettings.fail("set")

        model.editor.temperature = 1
        await model.saveTask?.value
        #expect(model.errorMessage == GenerationSettingsViewModel.saveFailure)
        #expect(model.errorMessage?.contains(FakeFailure.secret) == false)
        #expect(model.editor.temperature == 1, "The change is kept in the window")

        harness.modelSettings.fail()
        model.editor.temperature = 1.1
        await model.saveTask?.value
        #expect(model.errorMessage == nil)
        #expect(harness.modelSettings.stored[tunedKey]?.generation.temperature == 1.1)
    }

    @Test("If the saved settings cannot be read, it says so and the defaults can still be edited")
    func loadFailure() async {
        harness.modelSettings.seed(ModelSettings(systemPrompt: Self.modelPrompt), for: tuned)
        harness.modelSettings.fail("all")
        let model = await makeModel()

        #expect(model.errorMessage == GenerationSettingsViewModel.loadFailure)
        #expect(model.saved.isEmpty)
        #expect(model.choices.count == 2)

        harness.modelSettings.fail()
        await model.load()
        #expect(model.errorMessage == nil)
        #expect(model.saved.count == 1)
    }

    @Test("Loading again picks up models that appeared and keeps a model that is still there selected")
    func reloading() async {
        let model = await makeModel()
        model.scope = .model(secondaryKey)

        harness.catalog.setModels([.secondary, .primary])
        await model.load()
        #expect(model.scope == .model(secondaryKey))
        #expect(model.choices.map(\.name) == ["mlx-community/Other-3B-4bit", "mlx-community/Example-7B-8bit"])

        harness.catalog.setModels([.primary])
        await model.load()
        #expect(model.scope == .defaults, "The selected model is gone and had nothing saved")
    }

    @Test("While the Models tab shows, the models follow the folders, with what is saved for them read once")
    func following() async {
        harness.modelSettings.seed(ModelSettings(generation: .init(temperature: 1)), for: tuned)
        let model = GenerationSettingsViewModel(environment: harness.environment)
        #expect(model.choices.isEmpty)
        let task = Task { await model.run() }
        await eventually { model.choices.count == 2 }
        #expect(model.choices.map(\.isCustomized) == [true, false])

        // A folder was added: its model can be opened at once.
        model.scope = .model(secondaryKey)
        await harness.catalog.publish([tuned, .secondary, .primary])
        #expect(model.choices.count == 3)
        #expect(model.scope == .model(secondaryKey))

        // The open model went, with nothing saved for it: the defaults are what is left.
        await harness.catalog.publish([.primary])
        #expect(model.scope == .defaults)
        #expect(model.choices.map(\.key) == [ModelDescriptor.primary.ref.settingsKey, tunedKey])
        #expect(harness.modelSettings.calls.count { $0 == "all" } == 1)
        harness.catalog.finishUpdates()
        await task.value
    }

    // MARK: The Settings window

    @Test("The Settings window owns the model of what its Models tab opens on")
    func settingsOwnsIt() async {
        let settings = harness.session.makeSettings()
        await settings.generation.load()
        #expect(settings.generation.preferences === harness.preferences)
        #expect(settings.generation.choices.count == 2)
    }

    @Test("Delete Everything also resets the generation defaults and reloads the saved model settings")
    func deleteEverythingResetsGenerationSettings() async {
        harness.preferences.defaultGenerationSettings = GenerationSettingsOverrides(maxTokens: 2000)
        harness.preferences.defaultSystemPrompt = Self.defaultPrompt
        let settings = harness.session.makeSettings()
        await settings.load()
        await settings.generation.load()
        // A change still being saved when the deletion is confirmed lands before it.
        settings.generation.scope = .model(tunedKey)
        settings.generation.editor.temperature = 1
        let readsBefore = harness.modelSettings.calls.count { $0 == "all" }

        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await settings.deleteTask?.value

        #expect(harness.eraser.calls == ["deleteEverything"])
        #expect(harness.preferences.defaultGenerationSettings.isEmpty)
        #expect(harness.preferences.defaultSystemPrompt.isEmpty)
        #expect(!harness.defaultsDump.contains(Self.defaultPrompt))
        #expect(harness.modelSettings.calls.count { $0 == "all" } == readsBefore + 1)
        #expect(harness.modelSettings.writes == ["set \(tunedKey)"])
        #expect(PrivacyAction.deleteEverything.explanation.contains("generation settings"))
    }

    @Test(
        "Deleting only chats or only analytics leaves the generation settings alone",
        arguments: [PrivacyAction.deleteAllChats, .deleteAllAnalytics]
    )
    func otherDeletionsKeepGenerationSettings(action: PrivacyAction) async {
        harness.preferences.defaultGenerationSettings = GenerationSettingsOverrides(maxTokens: 2000)
        harness.preferences.defaultSystemPrompt = Self.defaultPrompt
        let settings = harness.session.makeSettings()
        await settings.load()

        settings.request(action)
        settings.confirmPendingAction()
        await settings.deleteTask?.value

        #expect(harness.preferences.defaultGenerationSettings == GenerationSettingsOverrides(maxTokens: 2000))
        #expect(harness.preferences.defaultSystemPrompt == Self.defaultPrompt)
    }

    @Test("A failed Delete Everything leaves the generation defaults in place")
    func failedDeleteEverythingKeepsDefaults() async {
        harness.preferences.defaultSystemPrompt = Self.defaultPrompt
        harness.eraser.setFailing(true)
        let settings = harness.session.makeSettings()
        await settings.load()

        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await settings.deleteTask?.value

        #expect(settings.statusMessage == SettingsViewModel.deleteFailure)
        #expect(harness.preferences.defaultSystemPrompt == Self.defaultPrompt)
    }
}

/// The generation defaults kept in preferences.
@MainActor
@Suite("Preferences: generation defaults", .hangBackstop)
struct GenerationPreferencesTests {
    let suiteName = "AppUITests.GenerationPreferences.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() {
        defaults = InMemoryDefaults(suite: suiteName)
    }

    private func cleanUp() {
        InMemoryDefaults.discard(suite: suiteName)
    }

    private var stored: [String: Any] {
        defaults.persistentDomain(forName: suiteName) ?? [:]
    }

    @Test("Nothing is set to begin with")
    func defaultValues() {
        defer { cleanUp() }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.defaultGenerationSettings.isEmpty)
        #expect(preferences.defaultSystemPrompt.isEmpty)
    }

    @Test("The defaults survive a relaunch, including a setting turned off")
    func roundTrip() {
        defer { cleanUp() }
        var settings = GenerationSettingsOverrides(temperature: 0.4, maxTokens: 4096, seed: .max)
        settings.repetitionPenalty = .off
        let first = Preferences(defaults: defaults)
        first.defaultGenerationSettings = settings
        first.defaultSystemPrompt = "Answer briefly."

        let second = Preferences(defaults: defaults)
        #expect(second.defaultGenerationSettings == settings)
        #expect(second.defaultSystemPrompt == "Answer briefly.")
        // Stored as JSON text under one key.
        let json = stored[Preferences.Key.defaultGenerationSettings] as? String
        #expect(json?.contains("\"maxTokens\":4096") == true)
        #expect(json?.contains("\"repetitionPenalty\":null") == true)
    }

    @Test("Going back to nothing removes the keys, so no trace of the prompt is left")
    func resetting() {
        defer { cleanUp() }
        let preferences = Preferences(defaults: defaults)
        preferences.defaultGenerationSettings = GenerationSettingsOverrides(temperature: 0.4)
        preferences.defaultSystemPrompt = "RESET-PROMPT-Q4"
        #expect(stored[Preferences.Key.defaultSystemPrompt] != nil)

        preferences.resetGenerationDefaults()

        #expect(preferences.defaultGenerationSettings.isEmpty)
        #expect(preferences.defaultSystemPrompt.isEmpty)
        #expect(stored[Preferences.Key.defaultGenerationSettings] == nil)
        #expect(stored[Preferences.Key.defaultSystemPrompt] == nil)
        #expect(!String(describing: stored).contains("RESET-PROMPT-Q4"))
        #expect(Preferences(defaults: defaults).defaultGenerationSettings.isEmpty)
    }

    @Test("Stored settings that cannot be read fall back to none")
    func invalidStoredValues() {
        defer { cleanUp() }
        defaults.set("not json", forKey: Preferences.Key.defaultGenerationSettings)
        #expect(Preferences(defaults: defaults).defaultGenerationSettings.isEmpty)

        defaults.set(#"{"maxTokens":"many"}"#, forKey: Preferences.Key.defaultGenerationSettings)
        #expect(Preferences(defaults: defaults).defaultGenerationSettings.isEmpty)

        defaults.set(["not": "text"], forKey: Preferences.Key.defaultSystemPrompt)
        #expect(Preferences(defaults: defaults).defaultSystemPrompt.isEmpty)
    }
}
