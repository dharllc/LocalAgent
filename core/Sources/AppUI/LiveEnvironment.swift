import AppCore
import Foundation
import Inference
import MCPClient
import ModelCatalog
import Persistence
import ScreenshotOrganizer

extension AppEnvironment {
    /// Wires the real implementations together. This is the only place in the package that
    /// names the concrete service types; everything else sees the protocols.
    ///
    /// The bridge passes the production values (the MLX engines, the database in the app's
    /// data folder, the standard user defaults; `boot` in electron/Bridge/Runtime.swift).
    /// Tests pass a scripted engine, a temporary database and in-memory defaults, and get the
    /// same wiring.
    ///
    /// - Parameters:
    ///   - database: The opened database. Open it once per process and share it.
    ///   - engine: The inference engine.
    ///   - isArchitectureSupported: Whether the engine implements a `model_type`.
    ///   - memoryBytes: The memory a model's weights take, when the engine knows it to be less
    ///     than the model's size on disk.
    ///   - takesImages: Whether the engine can show a model images.
    ///   - unsupportedReason: The engine's own reason for not running a model whose type it does
    ///     not implement as a language model, when it has one.
    ///   - modelFolders: The default model folders, used until the user chooses others.
    ///   - defaults: Where preferences are stored.
    ///   - appVersion: Stored with each response's metrics.
    ///   - physicalMemory: The Mac's physical memory in bytes, for the memory check before a
    ///     model is loaded. The app leaves this to the system; tests pass a fixed size.
    ///   - imageEngine: The engine that makes the images of `generate_image`: the app's
    ///     MLX one. Left out, as by tests that make no images, the
    ///     service makes none and no chat is offered the tool
    ///     (`AppEnvironment.makesImages`).
    ///   - videoEngine: The engine that makes the videos of `generate_video`: the app's
    ///     MLX one. Left out, the service makes none and no chat is
    ///     offered the tool (`AppEnvironment.makesVideos`).
    ///   - serverLauncher: What starts an MCP server. `nil` for the app's own: a child
    ///     process, through the user's login shell. Tests pass a scripted one.
    ///   - serverFile: Where the MCP servers are kept: `mcp.json`, beside the database. The
    ///     app always says where. Left out, as by tests that have no servers, the servers
    ///     are held in memory and there is no file.
    ///   - serverFileWatcher: Reports changes in that file's folder, so that an edit made
    ///     outside the app is applied at once. `nil` for the system's file events.
    ///   - skillsFolder: Where the skills are kept: `skills`, beside the database. The app
    ///     always says where. Left out, as by tests that have no skills, there are none
    ///     and neither of the skill tools is offered.
    ///   - skillsFolderWatcher: Reports changes in that folder, so that a skill added or
    ///     edited outside the app is seen at once. `nil` for the system's file events.
    ///   - screenshotOrganizer: The screenshot organizer's task, in the app's data folder
    ///     and with the command-line tool in the app's bundle. Left out, as by tests that
    ///     have no tasks, the Tasks window has no such task to offer. "Delete everything"
    ///     removes what it keeps and its launch agent with the rest.
    ///   - tasksFolder: Where the scheduled tasks are kept: `tasks`, beside the database.
    ///     The app always says where. Left out, as by tests that have no tasks, there are
    ///     none, nothing is scheduled and there is no Tasks window. "Delete everything"
    ///     removes every task and its runs with the rest.
    ///   - tasksFolderWatcher: Reports changes in that folder, so that a task written or
    ///     edited outside the app, and a run the command-line tool saves, is seen at once.
    ///     `nil` for the system's file events.
    @MainActor
    public static func live(
        database: AppDatabase,
        engine: any Engine,
        imageEngine: (any ImageEngine)? = nil,
        videoEngine: (any VideoEngine)? = nil,
        isArchitectureSupported: @escaping @Sendable (String) async -> Bool,
        memoryBytes: @escaping @Sendable (ModelDescriptor) -> Int64? = { _ in nil },
        takesImages: @escaping @Sendable (ModelDescriptor) async -> Bool = { _ in false },
        unsupportedReason: @escaping @Sendable (ModelDescriptor) async -> String? = { _ in nil },
        modelFolders: [URL],
        defaults: UserDefaults,
        appVersion: String,
        physicalMemory: @escaping @Sendable () -> Int64 = MemoryAssessment.systemPhysicalMemory,
        serverLauncher: (any MCPServerLaunching)? = nil,
        serverFile: URL? = nil,
        serverFileWatcher: (any FolderWatching)? = nil,
        skillsFolder: URL? = nil,
        skillsFolderWatcher: (any FolderWatching)? = nil,
        screenshotOrganizer: ScreenshotOrganizerTask? = nil,
        tasksFolder: URL? = nil,
        tasksFolderWatcher: (any FolderWatching)? = nil
    ) -> AppEnvironment {
        let metrics = database.metrics
        let permissions = database.permissions
        // One manager owns every MCP server's process. ServerDirectory checks enabled
        // servers at launch and checks new or changed programs when it rereads the file.
        // The servers are in a file that a person or a coding agent can edit; the saved
        // "always allow" of their tools is in the database. The file's folder is watched,
        // as the model folders are, and the file is read again when something there changes.
        //
        // The file's store is also the app's store of those grants, over the database's
        // rows: it saves one only for a server the file defines, so none is left for a
        // server that is gone (`ServerFileStore`). Nothing else is handed the rows.
        var toolPermissions: any ServerToolPermissionCatalog = database.toolPermissions
        let servers: any MCPServerStore
        if let serverFile {
            let file = ServerFileStore(fileURL: serverFile, permissions: database.toolPermissions)
            let watcher = serverFileWatcher ?? FSEventsFolderWatcher()
            watcher.watch([serverFile.deletingLastPathComponent()]) {
                Task { await file.reload() }
            }
            Task { await file.retain(watcher) }
            servers = file
            toolPermissions = file
        } else {
            servers = InMemoryMCPServerStore()
        }
        // The skills are folders that a person or a coding agent can change as well as the
        // app, so their folder is watched as the servers file's is. It is made now, so that
        // there is something to watch and to show in the Finder before the first skill.
        var skillStore: SkillFolderStore?
        if let skillsFolder {
            let store = SkillFolderStore(folder: skillsFolder)
            try? FileManager.default.createDirectory(at: skillsFolder, withIntermediateDirectories: true)
            let watcher = skillsFolderWatcher ?? FSEventsFolderWatcher()
            watcher.watch([skillsFolder]) {
                Task { await store.reload() }
            }
            Task { await store.retain(watcher) }
            skillStore = store
        }
        // The tasks are folders too, each with a file a person or a coding agent can write,
        // and the screenshot organizer's tool saves its runs below the same folder.
        var taskStore: ScheduledTaskFolderStore?
        if let tasksFolder {
            let store = ScheduledTaskFolderStore(folder: tasksFolder, reserved: [ScreenshotOrganizerTask.identifier])
            try? FileManager.default.createDirectory(at: tasksFolder, withIntermediateDirectories: true)
            let watcher = tasksFolderWatcher ?? FSEventsFolderWatcher()
            watcher.watch([tasksFolder]) {
                Task { await store.reload() }
            }
            Task { await store.retain(watcher) }
            taskStore = store
        }
        let directory = ServerDirectory(
            store: servers,
            permissions: toolPermissions,
            manager: MCPServerManager(
                client: MCPClientInfo(name: "LocalAgent", version: appVersion),
                launcher: serverLauncher
            ),
            checksAutomatically: true,
            // What each server started when it was last read, so that "always allow" does
            // not pass from one program to another under the same name.
            launchRecords: .defaults(defaults)
        )
        var environment = AppEnvironment(
            inference: InferenceService(
                engine: engine,
                imageEngine: imageEngine,
                videoEngine: videoEngine,
                physicalMemory: physicalMemory
            ),
            catalog: ModelCatalog(
                folders: modelFolders,
                isArchitectureSupported: isArchitectureSupported,
                memoryBytes: memoryBytes,
                takesImages: takesImages,
                unsupportedReason: unsupportedReason
            ),
            library: database.chatLibrary,
            metricsRecorder: metrics,
            metricsReader: metrics,
            // "Delete everything" removes the servers file and the skills with the rest,
            // the screenshot organizer's settings, runs and launch agent (a run names what
            // a screenshot showed), and every scheduled task (a task's file holds what the
            // user wrote for a model).
            eraser: AppDataEraser(
                database: database.eraser,
                servers: servers,
                skills: skillStore,
                also: { [taskStore] in
                    try screenshotOrganizer?.removeEverything()
                    try await taskStore?.removeAll()
                }
            ),
            modelSettings: database.modelSettings,
            permissions: permissions,
            permissionCatalog: permissions,
            // An anonymous chat's store has no database handle at all.
            makeAnonymousStore: { InMemoryChatStore() },
            preferences: Preferences(defaults: defaults),
            appVersion: appVersion,
            servers: directory,
            skills: SkillDirectory(store: skillStore)
        )
        environment.makesImages = imageEngine != nil
        environment.makesVideos = videoEngine != nil
        environment.traces = database.chatLibrary
        environment.screenshotOrganizer = screenshotOrganizer
        environment.scheduledTasks = taskStore
        return environment
    }
}
