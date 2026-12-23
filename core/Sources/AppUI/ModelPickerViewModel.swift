import AppCore
import Foundation
import Inference
import ModelCatalog
import Observation
import Persistence

/// One row of the model picker.
struct ModelPickerEntry: Identifiable, Hashable {
    var descriptor: ModelDescriptor
    /// The user’s alias or the repository ID.
    var name: String
    /// Quantization, size on disk and median speed, for example `8bit · 7.1 GB · 48.2 tok/s`.
    var detail: String
    /// "Completion only" for models with no chat template.
    var note: String?
    /// "No tools" for models whose chat template cannot describe tools, which an agent
    /// chat needs. See docs/spec/models.md, "Tool support".
    var toolNote: String?
    /// "Images" for models that can be shown images. See docs/spec/models.md, "Image
    /// support".
    var imageNote: String?
    /// Why the model cannot be selected. `nil` for available models.
    var unavailableReason: String?
    /// Set when the model is a tight fit for this Mac's memory, or too large for it.
    var memoryWarning: MemoryWarning?

    var id: ModelRef { descriptor.ref }
    var isAvailable: Bool { unavailableReason == nil }
}

/// What the "no models" empty state explains: where the app looks and how to get a model.
struct ModelEmptyState: Hashable {
    /// The folders being watched, with the home folder abbreviated to `~`.
    var folders: [String]
    var disabledNotice: String?
    var exampleCommand: String
}

/// The model picker in a chat's message box. See docs/spec/models.md, "The picker".
///
/// One per window. It lists what the catalog found; the selection itself belongs to the
/// chat (`ChatViewModel.selectedModel`).
@MainActor
@Observable
final class ModelPickerViewModel {
    /// The tool-capable example from the setup guide (docs/spec/models.md, "The picker").
    static let exampleDownloadCommand = "hf download mlx-community/Qwen3-4B-Instruct-2507-4bit"
    static let noToolsNote = "No tools"
    static let imagesNote = "Images"

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let catalog: any ModelCatalogProviding
    @ObservationIgnored private let metricsReader: any MetricsReader
    @ObservationIgnored private let inference: any InferenceServing
    @ObservationIgnored private let formatter = StatsFormatter(locale: .autoupdatingCurrent)
    @ObservationIgnored private(set) var presentTask: Task<Void, Never>?
    @ObservationIgnored private(set) var refreshTask: Task<Void, Never>?

    private(set) var models: [ModelDescriptor] = []
    /// Median generation speed per model, keyed by `ModelRef.analyticsKey`: the same number
    /// the analytics dashboard shows for the model over all time.
    private(set) var speeds: [String: Double] = [:]
    private(set) var folders: [String] = []
    /// False until the catalog has reported once, so the empty state does not flash at launch.
    private(set) var hasLoaded = false
    private(set) var isRefreshing = false
    var isPresented = false
    var searchText = ""

    /// - Parameter inference: Asked how each model compares with this Mac's memory.
    init(
        preferences: Preferences,
        catalog: any ModelCatalogProviding,
        metricsReader: any MetricsReader,
        inference: any InferenceServing
    ) {
        self.preferences = preferences
        self.catalog = catalog
        self.metricsReader = metricsReader
        self.inference = inference
    }

    // MARK: Derived state

    var availableModels: [ModelDescriptor] {
        models.filter { $0.availability.isAvailable && preferences.isModelEnabled($0.ref) }
    }

    var imageModel: ModelDescriptor? { preferences.preferredImageModel(in: models) }

    /// The enabled video model the agent uses on its next turn.
    func videoModel() -> ModelDescriptor? {
        preferences.preferredVideoModel(in: models)
    }

    /// Selectable models that match the search, in catalog order.
    var availableEntries: [ModelPickerEntry] {
        availableModels.filter(matchesSearch).map(entry)
    }

    /// Models that cannot be selected, shown dimmed at the bottom with the reason.
    var unavailableEntries: [ModelPickerEntry] {
        models.filter { !$0.availability.isAvailable && preferences.isModelEnabled($0.ref) }.filter(matchesSearch).map(
            entry
        )
    }

    /// Set once the catalog has reported and found nothing usable.
    var emptyState: ModelEmptyState? {
        guard hasLoaded, availableModels.isEmpty else { return nil }
        let disabledNotice =
            models.contains(where: \.availability.isAvailable)
            ? "Enable a chat model in Settings > Models." : nil
        return ModelEmptyState(
            folders: folders,
            disabledNotice: disabledNotice,
            exampleCommand: Self.exampleDownloadCommand
        )
    }

    /// The available model a saved reference points at. A newer revision of the same
    /// repository in the same folder counts as the same model.
    func availableModel(matching ref: ModelRef?) -> ModelDescriptor? {
        guard let ref else { return nil }
        let available = availableModels
        return available.first { $0.ref == ref } ?? available.first { $0.ref.settingsKey == ref.settingsKey }
    }

    // MARK: Intents

    /// Follows the catalog until the surrounding task is cancelled.
    func run() async {
        await reloadSpeeds()
        for await models in await catalog.updates() {
            await apply(models)
        }
    }

    func present() {
        searchText = ""
        isPresented = true
        presentTask = Task { await reloadSpeeds() }
    }

    func dismiss() {
        isPresented = false
    }

    /// Reads the catalog's list as it is now, without rescanning the folders. A picker
    /// whose window has closed no longer follows the catalog; a chat still using it asks
    /// for this before it relies on a model being there.
    func reloadModels() async {
        await apply(await catalog.models())
    }

    /// Rescan the model folders now.
    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshTask = Task {
            await apply(await catalog.refresh())
            await reloadSpeeds()
            isRefreshing = false
        }
    }

    /// Medians change after every response, so they are re-read when the picker opens and
    /// when a response is recorded. A failed read keeps the previous numbers.
    func reloadSpeeds() async {
        if let speeds = try? await metricsReader.medianGenerationSpeeds() {
            self.speeds = speeds
        }
    }

    // MARK: Private

    private func apply(_ models: [ModelDescriptor]) async {
        let home = NSHomeDirectory()
        folders = await catalog.folders().map { Self.abbreviate($0.path, home: home) }
        self.models = models
        hasLoaded = true
    }

    private func matchesSearch(_ model: ModelDescriptor) -> Bool {
        let terms = searchText.split(whereSeparator: \.isWhitespace)
        let name = preferences.modelName(model.ref)
        return terms.allSatisfy {
            model.ref.repoID.localizedCaseInsensitiveContains($0) || name.localizedCaseInsensitiveContains($0)
        }
    }

    private func entry(for model: ModelDescriptor) -> ModelPickerEntry {
        var details: [String] = []
        if let quantization = model.quantizationLabel {
            details.append(quantization)
        }
        if model.sizeOnDisk > 0 {
            details.append(formatter.fileSize(model.sizeOnDisk))
        }
        if let speed = formatter.speed(speeds[model.ref.analyticsKey]) {
            details.append(speed)
        }
        return ModelPickerEntry(
            descriptor: model,
            name: preferences.modelName(model.ref),
            detail: details.joined(separator: StatsFormatter.separator),
            note: model.hasChatTemplate ? nil : "Completion only",
            toolNote: model.supportsTools ? nil : Self.noToolsNote,
            imageNote: model.supportsImages ? Self.imagesNote : nil,
            unavailableReason: model.availability.unavailableReason,
            memoryWarning: model.availability.isAvailable ? memoryWarning(for: model) : nil
        )
    }

    /// The warning for a model that is a tight fit for this Mac's memory, or too large for
    /// it. `nil` when it fits. The inference service makes the assessment, so the picker
    /// and the service cannot disagree.
    func memoryWarning(for model: ModelDescriptor) -> MemoryWarning? {
        MemoryWarning(inference.memoryAssessment(for: model), model: model, formatter: formatter)
    }

    /// `/Users/me/models` → `~/models`.
    static func abbreviate(_ path: String, home: String) -> String {
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}
