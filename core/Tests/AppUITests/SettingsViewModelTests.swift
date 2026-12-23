import AppCore
import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("Settings and applying preferences", .hangBackstop)
struct SettingsViewModelTests {
    let harness = Harness()
    let defaultFolder = "/models/hub"

    private func makeSettings() async -> SettingsViewModel {
        let settings = harness.session.makeSettings()
        await settings.load()
        return settings
    }

    // MARK: Applying preferences at launch

    @Test("At launch, default preferences leave the catalog's folders alone and set the idle time and three at once")
    func applyDefaults() async {
        await harness.environment.applyPreferences()
        #expect(harness.catalog.setFolderCalls.isEmpty)
        #expect(harness.inference.idleIntervals == [.seconds(900)])
        #expect(harness.inference.responseLimits == [3])
        #expect(harness.preferences.defaultModelFolders == [defaultFolder])
    }

    @Test("At launch, saved folders go to the catalog, and the idle time and limit to the inference service")
    func applySaved() async {
        harness.preferences.modelFolders = ["/custom/a", "/custom/b"]
        harness.preferences.idleUnload = .never
        harness.preferences.responsesAtOnce = 1
        await harness.environment.applyPreferences()

        #expect(harness.catalog.setFolderCalls.map { $0.map(\.path) } == [["/custom/a", "/custom/b"]])
        #expect(harness.inference.idleIntervals == [nil])
        #expect(harness.inference.responseLimits == [1])
        #expect(harness.preferences.defaultModelFolders == [defaultFolder])

        // Applying again does not mistake the custom folders for the defaults.
        await harness.environment.applyPreferences()
        #expect(harness.preferences.defaultModelFolders == [defaultFolder])
    }

    @Test("The environment's defaults: a timer ticker, the system clock and calendar, and a real pause")
    func environmentDefaults() async throws {
        let environment = AppEnvironment(
            inference: harness.inference,
            catalog: harness.catalog,
            library: harness.library,
            metricsRecorder: harness.recorder,
            metricsReader: harness.reader,
            eraser: harness.eraser,
            modelSettings: harness.modelSettings,
            permissions: harness.permissions,
            permissionCatalog: harness.permissions,
            makeAnonymousStore: { FakeChatStore(mode: .anonymous) },
            preferences: harness.preferences,
            appVersion: "1.0"
        )
        #expect(environment.makeFrameTicker() is TimerFrameTicker)
        #expect(abs(environment.now().timeIntervalSinceNow) < 60)
        #expect(environment.calendar == .autoupdatingCurrent)
        #expect(environment.makeAnonymousStore().privacyMode == .anonymous)
        // The context meter's pause before a count: over after its time, and at once when
        // the wait is cancelled.
        try await environment.sleep(.zero)
        let waiting = Task { try await environment.sleep(.seconds(600)) }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }

    // MARK: Models

    @Test("Settings shows the folders in effect")
    func load() async {
        let settings = await makeSettings()
        #expect(settings.folders == [defaultFolder])
        #expect(settings.usesDefaultFolders)
        #expect(settings.displayPath(NSHomeDirectory() + "/models") == "~/models")

        harness.preferences.modelFolders = ["/custom"]
        await settings.load()
        #expect(settings.folders == ["/custom"])
        #expect(!settings.usesDefaultFolders)
    }

    @Test("Folders cannot be changed before the defaults are known")
    func notLoaded() async {
        let settings = harness.session.makeSettings()
        settings.resetFolders()
        settings.addFolder(URL(fileURLWithPath: "/custom"))
        #expect(settings.applyTask == nil)
        #expect(settings.folders.isEmpty)
        #expect(harness.catalog.setFolderCalls.isEmpty)
    }

    @Test("Adding a folder keeps the defaults and tells the catalog")
    func addFolder() async {
        let settings = await makeSettings()
        settings.chooseFolder()
        #expect(settings.isChoosingFolder)
        settings.folderChosen(.success(URL(fileURLWithPath: "/custom/../custom/models/", isDirectory: true)))
        await settings.applyTask?.value

        #expect(settings.folders == [defaultFolder, "/custom/models"])
        #expect(harness.preferences.modelFolders == [defaultFolder, "/custom/models"])
        #expect(harness.catalog.setFolderCalls.last?.map(\.path) == [defaultFolder, "/custom/models"])

        // Adding it again, or cancelling the chooser, changes nothing.
        settings.addFolder(URL(fileURLWithPath: "/custom/models"))
        settings.folderChosen(.failure(FakeFailure()))
        #expect(settings.folders.count == 2)
        #expect(harness.catalog.setFolderCalls.count == 1)
    }

    @Test("The folder chooser leaves no folder of its own in preferences, chosen or cancelled")
    func chooserForgetsItsFolder() async {
        let settings = await makeSettings()
        harness.defaults.set("/Users/someone/Downloads", forKey: "NSNavLastRootDirectory")
        settings.folderChosen(.failure(FakeFailure()))
        #expect(harness.defaults.object(forKey: "NSNavLastRootDirectory") == nil)

        harness.defaults.set("/Users/someone/Downloads", forKey: "NSOSPLastRootDirectory")
        settings.folderChosen(.success(URL(fileURLWithPath: "/custom/models", isDirectory: true)))
        await settings.applyTask?.value
        #expect(harness.defaults.object(forKey: "NSOSPLastRootDirectory") == nil)
        #expect(settings.folders == [defaultFolder, "/custom/models"])
    }

    @Test("Defaults… and Model Folders… open Settings on their section, once")
    func sectionRequests() async {
        let settings = harness.session.makeSettings()
        // Nothing has been asked for.
        settings.handle(tabRequest: settings.tabRequest)
        #expect(settings.selectedTab == .general)

        let (chat, _) = await harness.makeChat()
        chat.showSettings(.models)
        #expect(settings.tabRequest.count == 1)
        settings.handle(tabRequest: settings.tabRequest)
        #expect(settings.selectedTab == .models)

        // The same request does nothing more: not in this window, and not in a window
        // opened later.
        settings.selectedTab = .privacy
        settings.handle(tabRequest: settings.tabRequest)
        #expect(settings.selectedTab == .privacy)
        let reopened = harness.session.makeSettings()
        reopened.handle(tabRequest: reopened.tabRequest)
        #expect(reopened.selectedTab == .general)

        // Asking again is a new request, even for the same section.
        chat.showSettings(.models)
        settings.handle(tabRequest: settings.tabRequest)
        #expect(settings.selectedTab == .models)
        settings.selectedTab = .general
        chat.showSettings(.models)
        settings.handle(tabRequest: settings.tabRequest)
        #expect(settings.selectedTab == .models)
    }

    @Test("Removing folders, down to none, goes back to the defaults")
    func removeFolder() async {
        let settings = await makeSettings()
        settings.addFolder(URL(fileURLWithPath: "/custom"))
        settings.removeFolder(defaultFolder)
        #expect(settings.folders == ["/custom"])
        #expect(harness.preferences.modelFolders == ["/custom"])

        settings.removeFolder("/custom")
        await settings.applyTask?.value
        #expect(settings.folders == [defaultFolder])
        #expect(settings.usesDefaultFolders)
        #expect(harness.catalog.setFolderCalls.last?.map(\.path) == [defaultFolder])
    }

    @Test("Reset to Default clears the saved folders")
    func resetFolders() async {
        harness.preferences.modelFolders = ["/custom"]
        await harness.environment.applyPreferences()
        let settings = await makeSettings()
        #expect(settings.folders == ["/custom"])

        settings.resetFolders()
        await settings.applyTask?.value
        #expect(settings.folders == [defaultFolder])
        #expect(harness.preferences.modelFolders.isEmpty)
        #expect(harness.catalog.setFolderCalls.last?.map(\.path) == [defaultFolder])
    }

    @Test("Changing the idle unload time saves it and tells the inference service")
    func idleUnload() async {
        let settings = await makeSettings()
        #expect(settings.idleUnload == .minutes(15))
        settings.idleUnload = .minutes(60)
        await settings.applyTask?.value
        #expect(harness.preferences.idleUnload == .minutes(60))
        #expect(harness.inference.idleIntervals == [.seconds(3600)])

        settings.idleUnload = .never
        await settings.applyTask?.value
        #expect(harness.inference.idleIntervals == [.seconds(3600), nil])
    }

    @Test("Changing how many chats answer at once saves it and tells the inference service")
    func responsesAtOnce() async {
        let settings = await makeSettings()
        #expect(settings.responsesAtOnce == 3)
        settings.responsesAtOnce = 1
        await settings.applyTask?.value
        #expect(harness.preferences.responsesAtOnce == 1)
        #expect(harness.inference.responseLimits == [1])

        settings.responsesAtOnce = 4
        await settings.applyTask?.value
        #expect(harness.inference.responseLimits == [1, 4])
    }

    // MARK: Privacy

    @Test("Each deletion waits for confirmation")
    func confirmation() async {
        let settings = await makeSettings()
        settings.confirmPendingAction()
        #expect(settings.deleteTask == nil)

        #expect(!settings.isConfirming)
        settings.request(.deleteAllChats)
        #expect(settings.pendingAction == .deleteAllChats)
        #expect(settings.isConfirming)
        settings.cancelPendingAction()
        #expect(settings.pendingAction == nil)

        // Dismissing the dialog cancels too; presenting it is only done by asking.
        settings.request(.deleteEverything)
        settings.isConfirming = true
        #expect(settings.pendingAction == .deleteEverything)
        settings.isConfirming = false
        #expect(settings.pendingAction == nil)
        settings.confirmPendingAction()
        #expect(harness.eraser.calls.isEmpty)
    }

    @Test(
        "A confirmed deletion runs and reports",
        arguments: zip(PrivacyAction.allCases, ["deleteAllChats", "deleteAllAnalytics", "deleteEverything"])
    )
    func confirmed(action: PrivacyAction, call: String) async {
        harness.preferences.defaultWorkingFolder = "/work/project"
        let settings = await makeSettings()
        settings.request(action)
        settings.confirmPendingAction()
        #expect(settings.isDeleting)
        #expect(settings.pendingAction == nil)
        await settings.deleteTask?.value

        #expect(harness.eraser.calls == [call])
        #expect(settings.statusMessage == action.doneMessage)
        #expect(!settings.isDeleting)
        // The default working folder names a folder the user worked in: only "Delete
        // everything" forgets it.
        #expect(harness.preferences.defaultWorkingFolder == (action == .deleteEverything ? nil : "/work/project"))
        #expect(harness.defaultsDump.contains("/work/project") == (action != .deleteEverything))

        // Asking again clears the old outcome.
        settings.request(action)
        #expect(settings.statusMessage == nil)
    }

    @Test("Deleting chats moves open windows to a new chat first, then refreshes their sidebars")
    func windowsReset() async throws {
        let id = UUID()
        harness.library.setSummaries([ChatSummary(id: id, title: "Saved", updatedAt: Harness.now)])
        let window = harness.session.makeWindow(chatID: id)
        let task = Task { await window.run() }
        await eventually { window.chat.isLoaded && window.sidebar.hasLoaded }
        let old = window.chat
        let settings = await makeSettings()

        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        settings.request(.deleteAllChats)
        settings.confirmPendingAction()
        await settings.deleteTask?.value

        #expect(harness.eraser.calls == ["deleteEverything"], "A second deletion cannot start while one is running")
        #expect(window.chatID != id)
        #expect(old.isClosed)
        let eraseIndex = try #require(harness.log.index(of: "eraser.deleteEverything"))
        #expect(harness.log.index(of: "inference.discard")! < eraseIndex)
        #expect(harness.log.all.lastIndex(of: "library.summaries")! > eraseIndex)

        harness.catalog.finishUpdates()
        harness.library.finishChanges()
        await task.value
    }

    @Test("Delete Everything waits for a chat that is still being deleted from the sidebar, so nothing lands after it")
    func everythingWaitsForASidebarDeletion() async throws {
        let window = harness.session.makeWindow(chatID: UUID())
        let task = Task { await window.run() }
        await eventually { window.chat.isLoaded && window.picker.hasLoaded && window.sidebar.hasLoaded }
        let doomed = window.chat
        let id = window.chatID
        doomed.selectModel(.primary)
        let run = harness.inference.enqueueRun()
        doomed.send("Hello")
        await run.emit(.started, .text("Partial"))
        window.newChat()
        let shown = window.chat
        // Deleted from the sidebar: it is stopping, and has a reply and a metrics row to write.
        window.deleteChat(id)
        await eventually { self.harness.inference.cancelled.contains(id) }
        let settings = await makeSettings()

        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await eventually { shown.isClosed }
        #expect(settings.isDeleting)
        #expect(settings.statusMessage == nil, "not done while a chat is still writing")

        await run.end(.finished(.fixture(outputTokens: 1, stopReason: .cancelled)))
        await settings.deleteTask?.value
        await window.deleteTask?.value
        #expect(settings.statusMessage == PrivacyAction.deleteEverything.doneMessage)
        #expect(harness.recorder.records.count == 1)
        let eraseIndex = try #require(harness.log.index(of: "eraser.deleteEverything"))
        #expect(try #require(harness.log.all.lastIndex(of: "recorder.record")) < eraseIndex)
        #expect(try #require(harness.log.all.lastIndex(of: "store.append")) < eraseIndex)

        harness.catalog.finishUpdates()
        harness.library.finishChanges()
        await task.value
    }

    @Test("Deleting analytics leaves open chats alone")
    func analyticsOnly() async {
        let window = harness.session.makeWindow(chatID: UUID())
        harness.session.register(window)
        let chat = window.chat
        let settings = await makeSettings()
        settings.request(.deleteAllAnalytics)
        settings.confirmPendingAction()
        await settings.deleteTask?.value

        #expect(window.chat === chat)
        #expect(harness.eraser.calls == ["deleteAllAnalytics"])
    }

    @Test("A failed deletion says so without quoting the error")
    func deleteFailure() async {
        let settings = await makeSettings()
        harness.eraser.setFailing(true)
        settings.request(.deleteAllChats)
        settings.confirmPendingAction()
        await settings.deleteTask?.value

        #expect(settings.statusMessage == SettingsViewModel.deleteFailure)
        #expect(settings.statusMessage?.contains(FakeFailure.secret) == false)
    }

    @Test("Every deletion has its own wording")
    func wording() {
        for action in PrivacyAction.allCases {
            #expect(action.buttonTitle.hasSuffix("…"))
            #expect(!action.explanation.isEmpty)
            #expect(action.confirmationTitle.hasSuffix("?"))
            #expect(action.buttonTitle.hasPrefix(action.confirmLabel))
            #expect(action.id == action.rawValue)
        }
        #expect(PrivacyAction.allCases.map(\.deletesChats) == [true, false, true])
        #expect(Set(PrivacyAction.allCases.map(\.doneMessage)).count == 3)
        for action in PrivacyAction.allCases {
            #expect(action.confirmationMessage.hasSuffix("This cannot be undone."))
            #expect(action.confirmationMessage.contains("scheduled tasks") == (action == .deleteEverything))
        }
    }
}
