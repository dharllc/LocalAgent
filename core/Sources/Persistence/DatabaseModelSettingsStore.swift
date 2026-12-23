import AppCore
import Foundation
import GRDB

/// The `model_settings` table. Get it from `AppDatabase.modelSettings`.
///
/// Reads and writes complete even if the calling task is cancelled, like a chat's saves.
/// Nothing here signals the chat library: these rows are not chats.
public struct DatabaseModelSettingsStore: ModelSettingsStore {
    let database: AppDatabase

    public func settings(forKey key: String) async throws -> ModelSettings? {
        try await database.read { db in
            try ModelSettingsRow.fetchOne(db, key: key)?.settings
        }
    }

    public func setSettings(_ settings: ModelSettings, forKey key: String) async throws {
        try await database.write { db in
            if settings.isEmpty {
                try ModelSettingsRow.deleteOne(db, key: key)
            } else {
                try ModelSettingsRow(modelKey: key, settings: settings).save(db)
            }
        }
    }

    public func removeSettings(forKey key: String) async throws {
        try await database.write { db in
            _ = try ModelSettingsRow.deleteOne(db, key: key)
        }
    }

    public func allSettings() async throws -> [String: ModelSettings] {
        try await database.read { db in
            let rows = try ModelSettingsRow.fetchAll(db)
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.modelKey, $0.settings) })
        }
    }
}
