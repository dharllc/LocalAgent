import AppCore
import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("ModelPickerViewModel", .hangBackstop)
struct ModelPickerViewModelTests {
    let harness = Harness()

    @Test("Follows the catalog: available models first, unavailable ones with their reason")
    func followsCatalog() async throws {
        let picker = harness.session.makePicker()
        #expect(picker.emptyState == nil, "No empty state before the catalog has reported")
        let task = Task { await picker.run() }
        await eventually { picker.hasLoaded }

        #expect(
            picker.availableEntries.map(\.name) == ["mlx-community/Example-7B-8bit", "mlx-community/Other-3B-4bit"]
        )
        #expect(picker.availableEntries.allSatisfy { $0.isAvailable })
        #expect(picker.emptyState == nil)
        let broken = try #require(picker.unavailableEntries.first)
        #expect(picker.unavailableEntries.count == 1)
        #expect(broken.name == "unsloth/Broken-GGUF")
        #expect(broken.unavailableReason == "Download incomplete")
        #expect(!broken.isAvailable)
        #expect(broken.id == ModelDescriptor.unavailable.ref)
        #expect(broken.detail.isEmpty, "Nothing on disk, so no size to show")

        // A new model appears on disk.
        let added = ModelDescriptor.fixture("mlx-community/Added-1B-4bit", bits: 4)
        await harness.catalog.publish([.primary, .secondary, added, .unavailable])
        #expect(picker.availableEntries.count == 3)

        harness.catalog.finishUpdates()
        await task.value
    }

    @Test("Entries show quantization, size, and median speed once known")
    func entryDetails() async throws {
        harness.reader.setSpeeds([ModelDescriptor.primary.ref.analyticsKey: 48.2])
        let base = ModelDescriptor.fixture("org/Base", bits: nil, size: 1_500_000_000, hasChatTemplate: false)
        harness.catalog.setModels([.primary, base])
        let picker = await harness.makePicker()

        let first = try #require(picker.availableEntries.first)
        #expect(first.detail == "8bit · 7.1 GB · 48.2 tok/s")
        #expect(first.note == nil)
        let second = try #require(picker.availableEntries.last)
        #expect(second.detail == "1.5 GB", "No quantization and no speed yet")
        #expect(second.note == "Completion only")
        #expect(picker.speeds.count == 1)
    }

    @Test("Typing filters by every word, ignoring case")
    func search() async {
        let picker = await harness.makePicker()
        picker.searchText = "OTHER 4bit"
        #expect(picker.availableEntries.map(\.name) == ["mlx-community/Other-3B-4bit"])
        #expect(picker.unavailableEntries.isEmpty)

        picker.searchText = "gguf"
        #expect(picker.availableEntries.isEmpty)
        #expect(picker.unavailableEntries.count == 1)
        #expect(picker.emptyState == nil, "A search with no matches is not the no-models state")

        picker.searchText = "   "
        #expect(picker.availableEntries.count == 2)
    }

    @Test("Refresh rescans on demand")
    func refresh() async {
        let picker = await harness.makePicker()
        #expect(harness.catalog.refreshes == 1)
        harness.catalog.setModels([.secondary])
        picker.refresh()
        #expect(picker.isRefreshing)
        picker.refresh()
        await picker.refreshTask?.value

        #expect(!picker.isRefreshing)
        #expect(harness.catalog.refreshes == 2, "A refresh in progress is not doubled")
        #expect(picker.availableModels == [.secondary])
    }

    @Test("With no usable models, the empty state says where the app looks and how to get one")
    func emptyState() async throws {
        let home = NSHomeDirectory()
        let catalog = FakeCatalog(
            models: [.unavailable],
            folders: [URL(fileURLWithPath: "\(home)/.cache/huggingface/hub"), URL(fileURLWithPath: "/Volumes/Models")]
        )
        let picker = ModelPickerViewModel(
            preferences: harness.preferences,
            catalog: catalog,
            metricsReader: harness.reader,
            inference: harness.inference
        )
        picker.refresh()
        await picker.refreshTask?.value

        let state = try #require(picker.emptyState)
        #expect(state.folders == ["~/.cache/huggingface/hub", "/Volumes/Models"])
        #expect(state.exampleCommand == "hf download mlx-community/Qwen3-4B-Instruct-2507-4bit")
    }

    @Test("Paths under the home folder are abbreviated")
    func abbreviate() {
        #expect(ModelPickerViewModel.abbreviate("/Users/me/models", home: "/Users/me") == "~/models")
        #expect(ModelPickerViewModel.abbreviate("/Users/me", home: "/Users/me") == "~")
        #expect(ModelPickerViewModel.abbreviate("/Users/merlin/models", home: "/Users/me") == "/Users/merlin/models")
        #expect(ModelPickerViewModel.abbreviate("/Volumes/x", home: "/Users/me") == "/Volumes/x")
    }

    @Test("Opening the picker clears the search and re-reads the speeds")
    func present() async {
        let picker = await harness.makePicker()
        picker.searchText = "stale"
        harness.reader.setSpeeds([ModelDescriptor.secondary.ref.analyticsKey: 99])
        picker.present()
        await picker.presentTask?.value

        #expect(picker.isPresented)
        #expect(picker.searchText.isEmpty)
        #expect(picker.speeds[ModelDescriptor.secondary.ref.analyticsKey] == 99)

        picker.dismiss()
        #expect(!picker.isPresented)
    }

    @Test("A failed read of the speeds keeps the previous numbers")
    func speedsFailure() async {
        harness.reader.setSpeeds(["key": 10])
        let picker = await harness.makePicker()
        harness.reader.setFailing(true)
        await picker.reloadSpeeds()
        #expect(picker.speeds == ["key": 10])
    }

    @Test("A saved reference resolves to an available model, across revisions")
    func availableModel() async {
        let picker = await harness.makePicker()
        #expect(picker.availableModel(matching: nil) == nil)
        #expect(picker.availableModel(matching: ModelDescriptor.primary.ref) == .primary)
        #expect(picker.availableModel(matching: ModelDescriptor.unavailable.ref) == nil)

        var older = ModelDescriptor.secondary.ref
        older.revision = "older"
        #expect(picker.availableModel(matching: older) == .secondary)

        var elsewhere = ModelDescriptor.secondary.ref
        elsewhere.sourceFolder = "/another/folder"
        #expect(picker.availableModel(matching: elsewhere) == nil)
    }
}
