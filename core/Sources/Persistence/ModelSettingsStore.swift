import AppCore
import Foundation

/// What the user saved for each model: overrides for the generation settings and a default
/// system prompt. See docs/spec/inference.md, "Generation settings".
///
/// Keys are `ModelRef.settingsKey`, so a new revision of a repository keeps its settings.
/// These are settings, not conversations: nothing here refers to a chat, and a chat never
/// writes here. An anonymous chat reads its model's settings like any other chat and
/// keeps its own in memory.
public protocol ModelSettingsStore: Sendable {
    /// The settings saved under `key`, or `nil` when there are none.
    func settings(forKey key: String) async throws -> ModelSettings?

    /// Saves `settings` under `key`, replacing what was there. Saving settings that set
    /// nothing removes the entry instead.
    func setSettings(_ settings: ModelSettings, forKey key: String) async throws

    /// Removes what is saved under `key`. Removing a key that has nothing is not an error.
    func removeSettings(forKey key: String) async throws

    /// Everything saved, by key. Includes models that are no longer on disk.
    func allSettings() async throws -> [String: ModelSettings]
}
