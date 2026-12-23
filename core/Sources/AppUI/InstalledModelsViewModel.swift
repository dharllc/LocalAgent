import AppCore
import Foundation
import ModelCatalog
import Observation

/// A runnable model in Settings. The checkbox, alias and default all address the same
/// installation, even if another folder contains a copy with the same repository name.
struct InstalledModelRow: Identifiable {
    let ref: ModelRef
    let detail: String
    let alias: String
    let enabled: Bool

    var id: String { ref.settingsKey }
}

@MainActor
@Observable
final class InstalledModelsViewModel {
    private let catalog: any ModelCatalogProviding
    private let preferences: Preferences
    let showsImageModels: Bool
    let showsVideoModels: Bool
    private(set) var installed: [ModelDescriptor] = []
    private(set) var hasLoaded = false

    init(environment: AppEnvironment) {
        catalog = environment.catalog
        preferences = environment.preferences
        showsImageModels = environment.makesImages
        showsVideoModels = environment.makesVideos
    }

    /// Follows the same live scan as chat, including changes to the list of folders.
    func run() async {
        for await models in await catalog.updates() {
            installed = models.filter {
                $0.availability.isAvailable || (showsImageModels && $0.isImageModel)
                    || (showsVideoModels && $0.isVideoModel)
            }
            hasLoaded = true
        }
    }

    var chatRows: [InstalledModelRow] { rows(for: installed.filter(\.availability.isAvailable)) }
    var imageRows: [InstalledModelRow] { rows(for: installed.filter(\.isImageModel)) }

    var videoRows: [InstalledModelRow] { rows(for: installed.filter(\.isVideoModel)) }

    /// Show the folder when the repository name alone would be ambiguous.
    private func rows(for models: [ModelDescriptor]) -> [InstalledModelRow] {
        let duplicateRepositories = Dictionary(grouping: models, by: \.ref.repoID).filter { $0.value.count > 1 }.keys
        let formatter = StatsFormatter(locale: .autoupdatingCurrent)
        return models.map { model in
            let ref = model.ref
            var details = [model.quantizationLabel, model.sizeOnDisk > 0 ? formatter.fileSize(model.sizeOnDisk) : nil]
                .compactMap { $0 }
            if duplicateRepositories.contains(ref.repoID) {
                details.append(ModelPickerViewModel.abbreviate(ref.sourceFolder, home: NSHomeDirectory()))
            }
            return InstalledModelRow(
                ref: ref,
                detail: details.joined(separator: StatsFormatter.separator),
                alias: preferences.modelAliases[ref.settingsKey] ?? "",
                enabled: preferences.isModelEnabled(ref)
            )
        }
    }

    struct ModelOption: Identifiable {
        let id: String
        let label: String
    }

    var imageOptions: [ModelOption] { options(for: installed.filter(\.isImageModel)) }
    var videoOptions: [ModelOption] { options(for: installed.filter(\.isVideoModel)) }

    private func options(for models: [ModelDescriptor]) -> [ModelOption] {
        let enabled = models.filter { preferences.isModelEnabled($0.ref) }
        let duplicateNames = Dictionary(grouping: enabled) { preferences.modelName($0.ref) }
            .filter { $0.value.count > 1 }.keys
        return enabled.map { model in
            let name = preferences.modelName(model.ref)
            let label =
                duplicateNames.contains(name)
                ? "\(name) (\(model.ref.repoID), \(ModelPickerViewModel.abbreviate(model.ref.sourceFolder, home: NSHomeDirectory())))"
                : name
            return ModelOption(id: model.ref.settingsKey, label: label)
        }
    }

    var defaultVideoKey: String? { preferences.preferredVideoModel(in: installed)?.ref.settingsKey }
    var defaultImageKey: String? { preferences.preferredImageModel(in: installed)?.ref.settingsKey }
}
