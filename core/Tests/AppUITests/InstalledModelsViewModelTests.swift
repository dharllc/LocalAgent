import AppCore
import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("Installed model settings", .hangBackstop)
struct InstalledModelsViewModelTests {
    @Test("Settings follows usable models on disk and distinguishes copies in different folders")
    func catalog() async {
        var copy = ModelDescriptor.primary
        copy.ref.sourceFolder = "/external"
        let harness = Harness(models: [.primary, copy, .vision, .unavailable, .imageModel, .zImageModel])
        let inventory = harness.session.makeSettings().installedModels
        #expect(!inventory.hasLoaded)
        let task = Task { await inventory.run() }
        await eventually { inventory.hasLoaded }
        #expect(inventory.chatRows.map(\.ref) == [ModelDescriptor.primary.ref, copy.ref, ModelDescriptor.vision.ref])
        #expect(inventory.chatRows[1].id == copy.ref.settingsKey)
        #expect(inventory.chatRows[1].detail == "8bit · 7.1 GB · /external")
        #expect(inventory.chatRows.allSatisfy { $0.alias.isEmpty && $0.enabled })
        #expect(inventory.imageRows.map(\.ref) == [ModelDescriptor.imageModel.ref, ModelDescriptor.zImageModel.ref])
        harness.preferences.setModel(copy.ref, enabled: false)
        harness.preferences.setAlias("External", for: copy.ref)
        #expect(inventory.chatRows[0].enabled)
        #expect(inventory.chatRows[1].alias == "External")
        #expect(!inventory.chatRows[1].enabled)
        await harness.catalog.publish([.unavailable, .zImageModel])
        #expect(inventory.chatRows.isEmpty)
        #expect(inventory.imageRows.count == 1)
        harness.catalog.finishUpdates()
        await task.value
    }

    @Test("Video settings select the model used by agent chats and fall back to enabled installations")
    func videoModels() async {
        let video = ModelDescriptor.videoModel
        var copy = video
        copy.ref.sourceFolder = "/external"
        var incomplete = video
        incomplete.videoEncoders = []
        incomplete.ref.sourceFolder = "/incomplete"
        let (harness, chat, _, _) = await VideoToolChatTests.chat(models: [.tools, video, copy, incomplete])
        let settings = harness.session.makeSettings()
        let inventory = settings.installedModels
        let task = Task { await inventory.run() }
        defer { task.cancel() }
        await eventually { inventory.hasLoaded }
        await settings.agent.reload()

        #expect(inventory.showsVideoModels)
        #expect(inventory.videoRows.map(\.ref) == [video.ref, copy.ref])
        #expect(inventory.videoOptions.count == 2)
        #expect(inventory.defaultVideoKey == video.ref.settingsKey)
        harness.preferences.setAlias("External video", for: copy.ref)
        harness.preferences.videoModel = copy.ref.settingsKey
        #expect(inventory.defaultVideoKey == copy.ref.settingsKey)
        #expect(chat.videoModel == copy)
        #expect(settings.agent.videoModelName == "External video")

        harness.preferences.setModel(copy.ref, enabled: false)
        #expect(inventory.videoOptions.map(\.id) == [video.ref.settingsKey])
        #expect(inventory.defaultVideoKey == video.ref.settingsKey)
        #expect(chat.videoModel == video)
        harness.preferences.setModel(video.ref, enabled: false)
        #expect(inventory.defaultVideoKey == nil)
        #expect(chat.videoModel == nil)
        #expect(settings.agent.videoToolNote == AgentSettingsViewModel.noVideoModelNote)

        harness.preferences.resetModelChoices()
        #expect(harness.preferences.videoModel == nil)
        #expect(chat.videoModel == video)
    }

    @Test("Aliases and checkboxes persist across revisions and are shared by chat and settings")
    func aliases() async {
        let harness = Harness(models: [.primary, .unavailable])
        let (chat, _) = await harness.makeChat()
        let ref = ModelDescriptor.primary.ref
        let preferences = harness.preferences
        preferences.setAlias("Study buddy", for: ref)
        #expect(chat.modelButtonTitle == "Study buddy")
        chat.picker.searchText = "BUDDY mlx-community"
        #expect(chat.picker.availableEntries.map(\.name) == ["Study buddy"])
        let generation = harness.session.makeSettings().generation
        await generation.load()
        #expect(generation.choices.first?.name == "Study buddy")
        #expect(chat.selectedModel?.ref == ref)

        preferences.setModel(ref, enabled: false)
        #expect(chat.selectedModel == nil)
        #expect(chat.picker.availableEntries.isEmpty)
        #expect(chat.picker.emptyState?.disabledNotice == "Enable a chat model in Settings > Models.")
        var next = ref
        next.revision = "updated"
        let reopened = Preferences(defaults: harness.defaults)
        #expect(reopened.modelName(next) == "Study buddy")
        #expect(!reopened.isModelEnabled(next))
        preferences.setModel(next, enabled: true)
        #expect(chat.selectedModel?.ref == ref)
        preferences.setAlias("  ", for: ref)
        #expect(chat.modelButtonTitle == ref.shortName)
        #expect(preferences.modelAliases.isEmpty)
        #expect(!harness.defaultsDump.contains(Preferences.Key.disabledModels))
    }

    @Test("Image defaults accept legacy choices and use the next enabled model when a choice disappears")
    func imageChoices() async {
        let flux = ModelDescriptor.imageModel
        let zImage = ModelDescriptor.zImageModel
        let harness = Harness(models: [.tools, flux, zImage])
        let settings = harness.session.makeSettings()
        let inventory = settings.installedModels
        let task = Task { await inventory.run() }
        await eventually { inventory.hasLoaded }
        let (chat, _) = await harness.makeChat(selecting: .tools, startingAs: .agent)
        #expect(inventory.imageOptions.map(\.id) == [flux.ref.settingsKey, zImage.ref.settingsKey])
        #expect(inventory.defaultImageKey == flux.ref.settingsKey)
        harness.preferences.imageModel = zImage.ref.repoID
        #expect(chat.imageModel == zImage)
        harness.preferences.imageModel = zImage.ref.settingsKey
        harness.preferences.setAlias("Studio", for: zImage.ref)
        #expect(inventory.imageOptions.last?.label == "Studio")
        harness.preferences.setAlias("Studio", for: flux.ref)
        #expect(inventory.imageOptions.first?.label.contains(flux.ref.repoID) == true)
        #expect(chat.imageModel == zImage)
        harness.preferences.setModel(zImage.ref, enabled: false)
        #expect(inventory.defaultImageKey == flux.ref.settingsKey)
        #expect(chat.imageModel == flux)
        harness.preferences.setModel(flux.ref, enabled: false)
        #expect(chat.imageModel == nil)
        #expect(inventory.imageOptions.isEmpty)
        #expect(chat.picker.unavailableEntries.isEmpty)
        harness.preferences.setModel(zImage.ref, enabled: true)
        #expect(chat.imageModel == zImage)
        await harness.catalog.publish([.tools, flux])
        #expect(inventory.defaultImageKey == nil)
        await harness.catalog.publish([.tools, flux, zImage])
        #expect(inventory.defaultImageKey == zImage.ref.settingsKey)

        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        #expect(harness.preferences.modelAliases.isEmpty)
        #expect(harness.preferences.disabledModels.isEmpty)
        #expect(harness.preferences.imageModel == nil)
        harness.catalog.finishUpdates()
        await task.value
    }

    @Test("A copy with no image engine lists only chat models")
    func withoutImageEngine() async {
        let unmeasured = ModelDescriptor.fixture("Local/Unmeasured", bits: nil, size: 0)
        let harness = Harness(models: [unmeasured, .imageModel], makesImages: false)
        let inventory = harness.session.makeSettings().installedModels
        let task = Task { await inventory.run() }
        await eventually { inventory.hasLoaded }
        #expect(!inventory.showsImageModels)
        #expect(inventory.chatRows.first?.detail == "")
        #expect(inventory.imageRows.isEmpty)
        harness.catalog.finishUpdates()
        await task.value
    }
}
