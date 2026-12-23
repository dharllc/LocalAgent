import AgentTools
import AppCore
import Foundation
import Inference
import ModelCatalog
import Persistence
import ScreenshotOrganizer

/// Shows a file to the user outside the app. The app's one implementation asks the Finder
/// (`FinderRevealer`); tests record what was asked for.
public protocol FileRevealing: Sendable {
    @MainActor func reveal(_ url: URL)
}

/// Hands a generated image to the user outside the chat: on the pasteboard, or in a file
/// they choose. Both are the user's own action on an image of their own chat. The app's
/// one implementation uses the system's pasteboard and save panel (`SystemImageExporter`);
/// tests record what was asked for.
public protocol ImageExporting: Sendable {
    /// Puts the image on the pasteboard.
    @MainActor func copy(_ image: Attachment)
    /// Asks the user where to save the image, and writes it there. Returns when the
    /// question is over, whatever the answer was.
    @MainActor func save(_ image: Attachment, suggestedName: String) async
}

/// Hands a generated video to the user outside the chat, in a file they choose: the user's
/// own action on a video of their own chat. The app's one implementation uses the system's
/// save panel (`SystemVideoExporter`); tests record what was asked for.
public protocol VideoExporting: Sendable {
    /// Asks the user where to save the video, and writes its MP4 there. Returns when the
    /// question is over, whatever the answer was.
    @MainActor func save(_ video: Attachment, suggestedName: String) async
}

/// Everything the UI depends on. The Electron bridge builds one with the real
/// implementations (`AppEnvironment.live`) and makes the app's `AppSession` over it; tests
/// build one with fakes.
///
/// The UI only ever sees these protocols. In particular an anonymous chat is given a store
/// from `makeAnonymousStore`, which has no database handle, and reaches disk only through
/// `metricsRecorder`, whose input types cannot carry conversation text.
public struct AppEnvironment: Sendable {
    public var inference: any InferenceServing
    public var catalog: any ModelCatalogProviding
    /// Persisted chats: the sidebar, and the store for each persisted window.
    public var library: any ChatLibrary
    public var metricsRecorder: any MetricsRecorder
    public var metricsReader: any MetricsReader
    public var eraser: any DataEraser
    /// What the user saved for each model. Chats read it; only Settings writes it.
    public var modelSettings: any ModelSettingsStore
    /// "Always allow" per working folder, as saved for persisted chats. Every tool session
    /// is handed this one store; an anonymous chat's session never reads or writes it.
    public var permissions: any PermissionStore
    /// The same saved settings as Settings shows them: the folders with "always allow",
    /// and revoking one.
    public var permissionCatalog: any PermissionCatalog
    /// The MCP servers: the stored configurations, the one manager that owns their
    /// processes, and the saved "always allow" of their tools. Shared by every chat and by
    /// Settings. An anonymous chat's session never reads or writes the saved permissions.
    public var servers: ServerDirectory
    /// The skills: what the skills folder holds, for every agent chat and for Settings. An
    /// environment that is given none has no skills and nowhere to keep one.
    public var skills: SkillDirectory
    /// Which section of Settings a chat last asked for (Defaults…, Model Folders…). Shared
    /// by every chat and by Settings.
    public var settingsTabs: SettingsTabRequests
    /// A fresh in-memory store for one anonymous window.
    public var makeAnonymousStore: @Sendable () -> any ChatStore
    public var preferences: Preferences
    /// Models the user has agreed to load despite a memory warning. In memory only.
    public var memoryConsent = MemoryConsent()
    /// The version from the bundle. Shown at the foot of the sidebar and stored as
    /// `generations.app_version`.
    public var appVersion: String
    /// One ticker per chat window; streamed text reaches the screen at most once per tick.
    public var makeFrameTicker: @MainActor @Sendable () -> any FrameTicker
    /// The clock, injectable so tests are deterministic.
    public var now: @Sendable () -> Date
    /// Waits for as long as it is told, or throws when the waiting task is cancelled: the
    /// pause the context meter lets typing take before it asks for a count. Tests pass one
    /// that does not wait.
    public var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// Used to group the sidebar by date.
    public var calendar: Calendar
    /// The shell `run_command` starts commands with: the user's login shell in the app.
    /// Tests use a plain one that reads nothing from the home folder.
    public var commandShell: CommandShell = .login()
    /// Shows a file in the Finder: what clicking a changed file in the inspector does.
    public var fileRevealer: any FileRevealing
    /// Whether this copy of the app can make images: its inference service was given an
    /// image engine. The app gives one. An environment that was given none never offers an
    /// agent chat `generate_image` (docs/spec/image-generation.md).
    public var makesImages = false
    /// Copies and saves a generated image: what the menu on the picture does.
    public var imageExporter: any ImageExporting = SystemImageExporter()
    /// Whether this copy of the app can make videos: its inference service was given a
    /// video engine. The app gives one. An environment that was given none never offers an
    /// agent chat `generate_video` (docs/spec/video-generation.md).
    public var makesVideos = false
    /// Saves a generated video: what the menu on the video does.
    public var videoExporter: any VideoExporting = SystemVideoExporter()
    /// Reads a saved chat whole, for its trace: Copy Trace (docs/spec/trace-export.md).
    /// The app reads the database. An environment that is given nothing has no saved chat
    /// to make a trace of.
    public var traces: any ChatTraceReading = NoSavedTraces()
    /// How much may be attached to a message (docs/spec/attachments.md, "Limits"). Tests
    /// pass small limits.
    public var attachmentLimits: AttachmentLimits = .standard
    /// The screenshot organizer, as the Tasks window sets it up and reads its runs: its
    /// files in the app's data folder, its launch agent, and the command-line tool in the
    /// app's bundle that does the work (docs/spec/screenshot-organizer.md). The bridge
    /// gives one. An environment that is given none has no tasks.
    public var screenshotOrganizer: ScreenshotOrganizerTask?
    /// The scheduled tasks: the tasks folder in the app's data folder, where each task is a
    /// file and each of its runs is one (docs/spec/tasks.md). The bridge gives one. An
    /// environment that is given none has no tasks, no scheduler and no Tasks window.
    public var scheduledTasks: ScheduledTaskFolderStore?

    public init(
        inference: any InferenceServing,
        catalog: any ModelCatalogProviding,
        library: any ChatLibrary,
        metricsRecorder: any MetricsRecorder,
        metricsReader: any MetricsReader,
        eraser: any DataEraser,
        modelSettings: any ModelSettingsStore,
        permissions: any PermissionStore,
        permissionCatalog: any PermissionCatalog,
        makeAnonymousStore: @escaping @Sendable () -> any ChatStore,
        preferences: Preferences,
        appVersion: String,
        makeFrameTicker: @escaping @MainActor @Sendable () -> any FrameTicker = { TimerFrameTicker() },
        now: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .autoupdatingCurrent,
        fileRevealer: any FileRevealing = FinderRevealer(),
        servers: ServerDirectory = .empty(),
        skills: SkillDirectory = .empty(),
        settingsTabs: SettingsTabRequests = SettingsTabRequests()
    ) {
        self.inference = inference
        self.catalog = catalog
        self.library = library
        self.metricsRecorder = metricsRecorder
        self.metricsReader = metricsReader
        self.eraser = eraser
        self.modelSettings = modelSettings
        self.permissions = permissions
        self.permissionCatalog = permissionCatalog
        self.makeAnonymousStore = makeAnonymousStore
        self.preferences = preferences
        self.appVersion = appVersion
        self.makeFrameTicker = makeFrameTicker
        self.now = now
        self.calendar = calendar
        self.fileRevealer = fileRevealer
        self.servers = servers
        self.skills = skills
        self.settingsTabs = settingsTabs
    }

    /// Pushes the saved preferences into the services: model folders to the catalog, and the
    /// idle unload time and how many chats may answer at once to the inference service; hands
    /// the stored MCP servers to their manager (which starts none of them), and reads the
    /// skills folder. Call once at launch, before the first window appears. Safe to call
    /// again.
    ///
    /// The catalog's own folders, as they are before any preference is applied, are
    /// remembered as the defaults that "Reset to Default" in Settings goes back to.
    ///
    /// Also removes the folder the system's open panel last showed, in case one was left
    /// in preferences by an earlier run (`Preferences.forgetOpenPanelFolder`).
    @MainActor
    public func applyPreferences() async {
        preferences.forgetOpenPanelFolder()
        if preferences.defaultModelFolders == nil {
            preferences.defaultModelFolders = await catalog.folders().map(\.path)
        }
        if !preferences.modelFolders.isEmpty {
            await catalog.setFolders(preferences.modelFolders.map { URL(fileURLWithPath: $0, isDirectory: true) })
        }
        await inference.setIdleUnloadInterval(preferences.idleUnload.interval)
        await inference.setResponsesAtOnce(preferences.responsesAtOnce)
        await servers.loaded()
        await skills.loaded()
        // Every server that is switched on is started now, in the background, so that the
        // mark beside it says whether it works before anyone asks. This returns at once.
        servers.checkAtLaunch()
    }

    /// Stops every MCP server's process, for good, and returns when they have gone, which
    /// can take a few seconds for a server that does not exit when asked. Call when the app
    /// quits: nothing is started after this, so a tool turn still running cannot bring a
    /// server back in the moments before the app's process ends.
    public func stopServers() async {
        await servers.manager.shutDown()
    }
}
