import AppCore
import Foundation
import Inference
import Persistence
import ScreenshotOrganizer
import Synchronization
import Testing

@testable import AppUI

/// `AppEnvironment.live` is the one place that names the concrete services. These tests
/// check that what it hands the UI really is those services, wired to one another.
@MainActor
@Suite("Live wiring", .hangBackstop)
struct LiveWiringTests {
    @Test("The live environment is built from the real services, over the given folder, database and engine")
    func services() async throws {
        let sandbox = try LiveSandbox()
        let martian = "mlx-community/Fixture-Martian-2B-8bit"
        try sandbox.addModel(martian, modelType: "martian", bits: 8)
        let asked = Mutex<[String]>([])
        let harness = try await LiveHarness(sandbox: sandbox) { type in
            asked.withLock { $0.append(type) }
            return type != "martian"
        }
        let environment = harness.environment

        // The catalog scans the folder it was given and classifies what it finds.
        let folders = await environment.catalog.folders()
        #expect(folders.map { $0.resolvingSymlinksInPath() } == [sandbox.modelFolder.resolvingSymlinksInPath()])
        let models = await environment.catalog.models()
        #expect(models.map(\.ref.repoID) == [LiveSandbox.chatModel, martian])
        let model = try #require(models.first)
        #expect(model.format == .mlx)
        #expect(model.availability == .available)
        #expect(model.hasChatTemplate)
        #expect(model.quantizationLabel == "4bit")
        #expect(model.contextLength == 4096)
        #expect(model.modelType == "llama")
        #expect(model.ref.revision == LiveSandbox.revision)
        #expect(model.ref.sourceFolder == folders.first?.path)
        #expect(model.directory?.lastPathComponent == LiveSandbox.revision)
        #expect(model.sizeOnDisk > 0)

        // The engine's answer about architectures reaches the catalog.
        let unsupported = try #require(models.last)
        #expect(Set(asked.withLock { $0 }) == ["llama", "martian"])
        #expect(!unsupported.availability.isAvailable)
        #expect(unsupported.availability.unavailableReason?.contains("martian") == true)

        // The inference service drives the engine it was given, and loads nothing at launch.
        #expect(environment.inference is InferenceService)
        #expect(environment.inference.engineVersion == harness.engine.engineVersion)
        #expect(await harness.engine.currentModel == nil)
        #expect(await harness.engine.loadRequests.isEmpty)
        #expect(environment.appVersion == LiveHarness.appVersion)

        // A persisted chat's store is the database's. An anonymous chat's store is the
        // in-memory one, a new one each time.
        let chatID = UUID()
        let persisted = environment.library.store(forChatID: chatID)
        #expect(persisted is DatabaseChatStore)
        #expect(persisted.privacyMode == .persisted)
        let anonymous = environment.makeAnonymousStore()
        #expect(anonymous is InMemoryChatStore)
        #expect(anonymous.privacyMode == .anonymous)
        let another = environment.makeAnonymousStore()
        #expect(another is InMemoryChatStore)
        #expect(anonymous as AnyObject !== another as AnyObject)
        #expect(harness.anonymousStores.all.count == 2)

        // The library, the recorder, the reader and the eraser share the one database file.
        try await persisted.append(ChatMessage(role: .user, content: "Hello"))
        try await anonymous.append(ChatMessage(role: .user, content: "Hello, privately"))
        #expect(try await environment.library.summaries(matching: "").map(\.id) == [chatID])
        let record = GenerationRecord(
            modelRef: model.ref.analyticsKey,
            engineVersion: environment.inference.engineVersion,
            quantization: model.quantizationLabel,
            anonymous: true,
            metrics: GenerationMetrics(outputTokens: 3),
            appVersion: environment.appVersion
        )
        try await environment.metricsRecorder.record(record)
        #expect(try await environment.metricsReader.allRecords().map(\.id) == [record.id])
        #expect(try sandbox.count("chats") == 1)
        #expect(try sandbox.count("messages") == 1)
        #expect(try sandbox.count("generations") == 1)

        // Folder permissions are the database's too: the store a tool session is handed and
        // the catalog Settings lists are the same saved settings, in the same file.
        #expect(environment.permissions is DatabasePermissionStore)
        #expect(environment.permissionCatalog is DatabasePermissionStore)
        try await environment.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: "/work/project")
        #expect(try await environment.permissionCatalog.foldersWithAlwaysAllow() == ["/work/project"])
        #expect(
            try sandbox.rows("SELECT working_dir, mode FROM folder_permissions") == [["/work/project", "always_allow"]]
        )

        try await environment.eraser.deleteEverything()
        #expect(try sandbox.count("chats") == 0)
        #expect(try sandbox.count("messages") == 0)
        #expect(try sandbox.count("generations") == 0)
        #expect(try sandbox.count("folder_permissions") == 0)
        #expect(try await environment.permissions.permissionMode(forWorkingFolder: "/work/project") == .ask)
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])
        // The eraser has no reach into an anonymous chat: that one lives in memory.
        #expect(try await anonymous.messages().count == 1)
    }

    @Test("Delete everything removes what the screenshot organizer keeps, and its launch agent")
    func deleteEverythingRemovesTheTask() async throws {
        let sandbox = try LiveSandbox()
        let home = sandbox.root.appending(path: "Home").path
        let watcher = ManualFolderWatcher()
        let commands = ScriptedCommands()
        let task = ScreenshotOrganizerTask(
            paths: OrganizerPaths(home: home, dataFolder: sandbox.databaseDirectory.path),
            executable: TasksFixture.tool,
            commands: commands.runner,
            userID: 501
        )
        try FileManager.default.createDirectory(atPath: home + "/Desktop", withIntermediateDirectories: true)
        try task.enable(OrganizerSettings(model: LiveSandbox.visionModel))
        task.runs.save(TaskRun(task: ScreenshotOrganizerTask.identifier, trigger: .watch, startedAt: Date()))
        #expect(FileManager.default.fileExists(atPath: task.paths.launchAgentFile))
        #expect(FileManager.default.fileExists(atPath: task.paths.settingsFile))

        let database = try await AppDatabase.open(at: sandbox.databaseURL)
        let environment = AppEnvironment.live(
            database: database,
            engine: ScriptedEngine(),
            isArchitectureSupported: { _ in true },
            modelFolders: [sandbox.modelFolder],
            defaults: InMemoryDefaults(suite: sandbox.suiteName),
            appVersion: "0.1-test",
            screenshotOrganizer: task,
            tasksFolder: sandbox.databaseDirectory.appending(path: "tasks", directoryHint: .isDirectory),
            tasksFolderWatcher: watcher
        )
        #expect(environment.screenshotOrganizer?.paths == task.paths)

        // The scheduled tasks are kept beside it, and the folder's watcher tells the store.
        let tasks = try #require(environment.scheduledTasks)
        let made = try await tasks.create(ScheduledTask(name: "Notes", instructions: "Go."))
        #expect(await tasks.tasks().map(\.id) == [made.id])
        var changes = tasks.changes().makeAsyncIterator()
        watcher.fire()
        await changes.next()
        // The organizer's folder is not a task, and no task may take its name.
        #expect(
            try await tasks.create(ScheduledTask(name: "Screenshot organizer", instructions: "Go.")).id
                == "screenshot-organizer-2"
        )

        try await environment.eraser.deleteEverything()
        #expect(!FileManager.default.fileExists(atPath: task.paths.taskFolder))
        #expect(!FileManager.default.fileExists(atPath: task.paths.launchAgentFile))
        #expect(commands.calls.last?.dropFirst().first == "bootout")
        #expect(await tasks.tasks().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sandbox.databaseDirectory.appending(path: "tasks/notes").path))
    }

    @Test(
        "Scheduled tasks are watched with the system's file events unless a watcher is given, and there are none unless asked for"
    )
    func tasksFolderDefaults() async throws {
        let sandbox = try LiveSandbox()
        let database = try await AppDatabase.open(at: sandbox.databaseURL)
        func make(tasksFolder: URL?) -> AppEnvironment {
            AppEnvironment.live(
                database: database,
                engine: ScriptedEngine(),
                isArchitectureSupported: { _ in true },
                modelFolders: [sandbox.modelFolder],
                defaults: InMemoryDefaults(suite: sandbox.suiteName),
                appVersion: "0.1-test",
                tasksFolder: tasksFolder
            )
        }
        #expect(make(tasksFolder: nil).scheduledTasks == nil)
        let folder = sandbox.root.appending(path: "Tasks", directoryHint: .isDirectory)
        let environment = make(tasksFolder: folder)
        let tasks = try #require(environment.scheduledTasks)
        #expect(tasks.folder.lastPathComponent == "Tasks")
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test("Saved model folders are read from the given defaults and replace the catalog's own at launch")
    func modelFolderPreference() async throws {
        let sandbox = try LiveSandbox()
        let otherFolder = try sandbox.addModelFolder("OtherModels")
        let otherModel = "mlx-community/Fixture-Other-3B-8bit"
        try sandbox.addModel(otherModel, to: otherFolder, bits: 8)

        // First launch: nothing is saved, so the catalog keeps the folder the app gave it,
        // and that folder is remembered as the default.
        let first = try await LiveHarness(sandbox: sandbox)
        #expect(first.environment.preferences.defaultModelFolders == nil)
        await first.environment.applyPreferences()
        let ownFolders = await first.environment.catalog.folders()
        #expect(ownFolders.map { $0.resolvingSymlinksInPath() } == [sandbox.modelFolder.resolvingSymlinksInPath()])
        #expect(first.environment.preferences.defaultModelFolders == ownFolders.map(\.path))
        #expect(await first.environment.catalog.models().map(\.ref.repoID) == [LiveSandbox.chatModel])

        // The user chooses another folder. Preferences write it to the defaults suite.
        first.environment.preferences.modelFolders = [otherFolder.path]
        #expect(try sandbox.preferencesDump().contains("OtherModels"))

        // Next launch: the saved folder is applied to the catalog, and the default is
        // still the folder the app gave it.
        let second = try await LiveHarness(sandbox: sandbox)
        #expect(second.environment.preferences.modelFolders == [otherFolder.path])
        await second.environment.applyPreferences()
        let chosenFolders = await second.environment.catalog.folders()
        #expect(chosenFolders.map { $0.resolvingSymlinksInPath() } == [otherFolder.resolvingSymlinksInPath()])
        #expect(second.environment.preferences.defaultModelFolders == ownFolders.map(\.path))
        #expect(await second.environment.catalog.models().map(\.ref.repoID) == [otherModel])

        // Applying again changes nothing.
        await second.environment.applyPreferences()
        #expect(second.environment.preferences.defaultModelFolders == ownFolders.map(\.path))
        #expect(await second.environment.catalog.folders() == chosenFolders)
    }

    /// The service's idle timer runs on the real clock, so the only interval a test can see
    /// take effect without waiting is zero: unload as soon as the model is idle. Under the
    /// default (15 minutes) the model is still loaded after a response; once a zero interval
    /// is applied it goes. If `applyPreferences()` did not reach the service this test would
    /// run into its time limit.
    @Test("The idle unload preference reaches the inference service")
    func idleUnloadPreference() async throws {
        let harness = try await LiveHarness(sandbox: LiveSandbox())
        #expect(harness.environment.preferences.idleUnload == .default)
        await harness.environment.applyPreferences()

        let window = await harness.openWindow()
        let model = try await harness.selectChatModel(in: window.chat)
        await harness.exchange(in: window.chat, "Hello", reply: .reply("Hi"))
        #expect(window.chat.messages.last?.content == "Hi")
        #expect(await harness.engine.currentModel == model)
        #expect(await harness.engine.unloadCount == 0)

        harness.environment.preferences.idleUnload = .minutes(0)
        await harness.environment.applyPreferences()
        while await harness.engine.unloadCount == 0 {
            await Task.yield()
        }
        #expect(await harness.engine.unloadCount == 1)
        #expect(await harness.engine.currentModel == nil)

        // The next message loads the model again.
        await harness.exchange(in: window.chat, "Still there?", reply: .reply("Yes"))
        #expect(window.chat.messages.last?.content == "Yes")
        #expect(await harness.engine.loadRequests.count == 2)
        await harness.endWindowTasks()
    }
}
