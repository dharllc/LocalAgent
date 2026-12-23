import AgentTools
import AppCore
import AppKit
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Persistence
import ScreenshotOrganizer
import Synchronization

@testable import AppUI

/// A clock a test moves by hand. The harness's environment reads its time from one.
final class TestClock: Sendable {
    private let time: Mutex<Date>

    init(_ start: Date = Harness.now) {
        time = Mutex(start)
    }

    var now: Date { time.withLock { $0 } }

    func set(_ date: Date) {
        time.withLock { $0 = date }
    }

    func advance(by seconds: TimeInterval) {
        time.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

extension ModelDescriptor {
    static func fixture(
        _ repoID: String = "mlx-community/Example-7B-8bit",
        revision: String = "abc123",
        bits: Int? = 8,
        size: Int64 = 7_100_000_000,
        available: Bool = true,
        reason: String = "Download incomplete",
        hasChatTemplate: Bool = true,
        supportsTools: Bool = false,
        supportsImages: Bool = false,
        defaults: GenerationSettingsOverrides = .init()
    ) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models/hub", repoID: repoID, revision: revision),
            directory: URL(fileURLWithPath: "/models/hub/\(repoID)"),
            format: available ? .mlx : .incomplete,
            availability: available ? .available : .unavailable(reason: reason),
            quantizationBits: bits,
            sizeOnDisk: size,
            hasChatTemplate: hasChatTemplate,
            supportsTools: supportsTools,
            supportsImages: supportsImages,
            contextLength: 8192,
            modelType: "example",
            generationDefaults: defaults
        )
    }

    static let primary = fixture()
    static let secondary = fixture("mlx-community/Other-3B-4bit", revision: "def456", bits: 4, size: 2_000_000_000)
    static let unavailable = fixture("unsloth/Broken-GGUF", revision: "", bits: nil, size: 0, available: false)
    /// A model whose chat template can describe tools, which an agent chat needs.
    static let tools = fixture("mlx-community/Tools-4B-4bit", revision: "t00l", bits: 4, supportsTools: true)
    /// A whole image model, which is what gives an agent chat the `generate_image` tool.
    /// It is never selectable: the picker lists it with what it is for.
    static let imageModel = ModelDescriptor(
        ref: ModelRef(sourceFolder: "/models/hub", repoID: "black-forest-labs/FLUX.2-klein-4B", revision: "k1e1n"),
        directory: URL(fileURLWithPath: "/models/hub/models--black-forest-labs--FLUX.2-klein-4B/snapshots/k1e1n"),
        format: .imageGeneration,
        availability: .unavailable(reason: "An image model. The agent's generate_image tool uses it."),
        sizeOnDisk: 16_000_000_000,
        modelType: "Flux2KleinPipeline"
    )
    /// A second image model, of the other architecture, in a plain folder of models.
    static let zImageModel = ModelDescriptor(
        ref: ModelRef(sourceFolder: "/models/local", repoID: "Z-Image-Turbo", revision: ""),
        directory: URL(fileURLWithPath: "/models/local/Z-Image-Turbo"),
        format: .imageGeneration,
        availability: .unavailable(reason: "An image model. The agent's generate_image tool uses it."),
        sizeOnDisk: 20_800_000_000,
        modelType: "ZImagePipeline"
    )
    /// A whole video model with its text encoder, which is what gives an agent chat the
    /// `generate_video` tool. It is never selectable: the picker lists it with what it is for.
    static let videoModel = ModelDescriptor(
        ref: ModelRef(
            sourceFolder: "/models/hub",
            repoID: "Example/LTX-2.3-FP8",
            revision: "481b"
        ),
        directory: URL(
            fileURLWithPath: "/models/hub/models--Example--LTX-2.3-FP8/snapshots/481b"
        ),
        format: .videoGeneration,
        availability: .unavailable(reason: "A video model. The agent's generate_video tool uses it."),
        sizeOnDisk: 31_500_000_000,
        modelType: "LTX-2.3",
        videoEncoders: [
            VideoEncoder(
                ref: ModelRef(
                    sourceFolder: "/models/hub",
                    repoID: "mlx-community/gemma-3-12b-it-4bit",
                    revision: "1d30"
                ),
                directory: URL(fileURLWithPath: "/models/hub/models--mlx-community--gemma-3-12b-it-4bit/snapshots/1d30")
            )
        ]
    )
    /// A model that takes images, and can use tools.
    static let vision = fixture(
        "mlx-community/Vision-4B-4bit",
        revision: "v1s10n",
        bits: 4,
        supportsTools: true,
        supportsImages: true
    )
}

extension GenerationMetrics {
    static func fixture(
        outputTokens: Int = 512,
        stopReason: StopReason = .end,
        loadMs: Double? = nil
    ) -> GenerationMetrics {
        GenerationMetrics(
            promptTokens: 1024,
            promptTokensCached: 256,
            outputTokens: outputTokens,
            loadMs: loadMs,
            ttftMs: 400,
            promptMs: 350,
            generationMs: 10_622,
            promptTPS: 2194.3,
            generationTPS: 48.2,
            peakMemoryBytes: 7_730_941_132,
            stopReason: stopReason,
            contextWindow: 8192
        )
    }
}

/// The files the UI asked the Finder to show.
final class RevealList: FileRevealing {
    private let urls = Mutex<[URL]>([])

    func reveal(_ url: URL) {
        urls.withLock { $0.append(url) }
    }

    var all: [URL] { urls.withLock { $0 } }
}

/// Records the generated images the UI asked to copy or save, and saves nothing.
final class ExportList: ImageExporting {
    private let state = Mutex<(copied: [Attachment], saved: [(image: Attachment, name: String)])>(([], []))

    func copy(_ image: Attachment) {
        state.withLock { $0.copied.append(image) }
    }

    func save(_ image: Attachment, suggestedName: String) async {
        state.withLock { $0.saved.append((image, suggestedName)) }
    }

    var copied: [Attachment] { state.withLock { $0.copied } }
    var saved: [(image: Attachment, name: String)] { state.withLock { $0.saved } }
}

/// Records the generated videos the UI asked to save, and saves nothing.
final class VideoExportList: VideoExporting {
    private let state = Mutex<[(video: Attachment, name: String)]>([])

    func save(_ video: Attachment, suggestedName: String) async {
        state.withLock { $0.append((video, suggestedName)) }
    }

    var saved: [(video: Attachment, name: String)] { state.withLock { $0 } }
}

extension CommandShell {
    /// What tests run commands with: plain `sh`, and an environment that does not depend
    /// on the machine or read anything from the home folder.
    static let plain = CommandShell(executable: "/bin/sh", arguments: ["-c"], environment: ["PATH": "/usr/bin:/bin"])
}

/// The anonymous stores the environment has handed out.
final class StoreList: Sendable {
    private let stores = Mutex<[FakeChatStore]>([])

    func add(_ store: FakeChatStore) {
        stores.withLock { $0.append(store) }
    }

    var all: [FakeChatStore] { stores.withLock { $0 } }
}

/// Everything a view-model test needs: an environment made of fakes, with handles on each.
@MainActor
final class Harness {
    nonisolated static let now = Date(timeIntervalSince1970: 1_795_000_000)

    let log = EventLog()
    let inference: ScriptedInference
    let catalog: FakeCatalog
    let library: FakeLibrary
    let recorder: FakeRecorder
    let reader = FakeReader()
    let eraser: FakeEraser
    let modelSettings = FakeModelSettingsStore()
    /// The saved folder permissions: the environment's store and its catalog.
    let permissions = FakePermissionStore()
    let ticker = ManualTicker()
    let suiteName = "AppUITests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let preferences: Preferences
    let pasteboard = NSPasteboard.withUniqueName()
    /// Where this harness's session hears that "the app" is quitting. Its own, so a test
    /// that says so stops no other test's chats.
    let notifications = NotificationCenter()
    let anonymousStores = StoreList()
    let environment: AppEnvironment
    let session: AppSession
    /// The files the UI asked the Finder to show.
    let revealed = RevealList()
    /// The generated images the UI asked to copy or save.
    let exported = ExportList()
    /// The generated videos the UI asked to save.
    let exportedVideos = VideoExportList()
    /// The saved chats Copy Trace reads.
    let traces = ScriptedTraces()
    /// Starts nothing: every MCP server the environment's manager "launches" is scripted.
    let launcher = ScriptedLauncher()
    /// The MCP servers and their tools' permissions, in memory.
    let serverStore = InMemoryMCPServerStore()
    /// The environment's server directory, over `serverStore` and a manager on `launcher`.
    let servers: ServerDirectory
    /// The skills folder's store, when the harness was given a folder; and the app's
    /// directory over it, which has no skills otherwise.
    let skillStore: SkillFolderStore?
    let skills: SkillDirectory
    /// The time the environment reads, which a test moves.
    let clock: TestClock

    /// - Parameter engine: With an engine, the environment's inference is the real
    ///   `InferenceService` over it instead of the scripted fake, which is what tool chats
    ///   are tested through: the real tool loop and a real tool session, with only the
    ///   model scripted.
    /// - Parameter imageEngine: The engine the real `InferenceService` makes images with,
    ///   when `engine` is given too. Without one the service makes none.
    /// - Parameter makesImages: Whether the environment says this copy of the app can make
    ///   images, as both editions' does. False stands for a copy of the app that was
    ///   given no image engine.
    /// - Parameter videoEngine: The engine the real `InferenceService` makes videos with,
    ///   when `engine` is given too. Without one the service makes none.
    /// - Parameter makesVideos: Whether the environment says this copy of the app can make
    ///   videos, as both editions' does. False unless a test is about videos, so that
    ///   Settings > Agent has no video row in the tests that were written before there was one.
    /// - Parameter serverClock: The clock the server manager's time limits run on. A test
    ///   that lets one run out passes a clock it moves by hand.
    /// - Parameter skillsFolder: Where the skills are kept, for a test about skills: the
    ///   real folder store over it. Left out, the environment has no skills, as most tests
    ///   want it.
    /// - Parameter tasksFolder: Where the scheduled tasks are kept, for a test about them: the
    ///   real folder store over it, and a scheduler in the session. Left out, there are none.
    /// - Parameter screenshotOrganizer: The screenshot organizer's task, for a test about it.
    /// - Parameter clock: The time the environment reads.
    /// - Parameter timeZone: The calendar's time zone. UTC unless a test is about a zone's own rules.
    /// - Parameter sleep: What the environment waits with. By default the wait is over at
    ///   once, unless the waiting task was cancelled.
    init(
        models: [ModelDescriptor] = [.primary, .secondary, .unavailable],
        engine: ScriptedEngine? = nil,
        imageEngine: ScriptedImageEngine? = nil,
        makesImages: Bool = true,
        videoEngine: ScriptedVideoEngine? = nil,
        makesVideos: Bool = false,
        serverClock: MCPClock = .continuous,
        skillsFolder: URL? = nil,
        tasksFolder: URL? = nil,
        screenshotOrganizer: ScreenshotOrganizerTask? = nil,
        clock: TestClock = TestClock(),
        timeZone: TimeZone = TimeZone(identifier: "UTC")!,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        self.clock = clock
        inference = ScriptedInference(log: log)
        catalog = FakeCatalog(models: models, folders: [URL(fileURLWithPath: "/models/hub")])
        library = FakeLibrary(log: log)
        recorder = FakeRecorder(log: log)
        eraser = FakeEraser(log: log)
        defaults = InMemoryDefaults(suite: suiteName)
        preferences = Preferences(defaults: defaults)
        servers = ServerDirectory(
            store: serverStore,
            permissions: serverStore,
            manager: .scripted(launcher, clock: serverClock)
        )
        skillStore = skillsFolder.map { SkillFolderStore(folder: $0) }
        skills = SkillDirectory(store: skillStore)

        let ticker = ticker
        let log = log
        let anonymousStores = anonymousStores
        let revealed = revealed
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US")
        var environment = AppEnvironment(
            inference: engine.map {
                InferenceService(
                    engine: $0,
                    imageEngine: imageEngine,
                    videoEngine: videoEngine,
                    physicalMemory: { 128 << 30 }
                )
            } ?? inference,
            catalog: catalog,
            library: library,
            metricsRecorder: recorder,
            metricsReader: reader,
            eraser: eraser,
            modelSettings: modelSettings,
            permissions: permissions,
            permissionCatalog: permissions,
            makeAnonymousStore: {
                let store = FakeChatStore(mode: .anonymous, log: log)
                anonymousStores.add(store)
                return store
            },
            preferences: preferences,
            appVersion: "0.1-test",
            makeFrameTicker: { ticker },
            now: { clock.now },
            calendar: calendar,
            fileRevealer: revealed,
            servers: servers,
            skills: skills
        )
        // Commands run by `run_command` in tests use plain `sh` and read nothing from the
        // home folder.
        environment.commandShell = .plain
        // The context meter's pause before a count is over at once, unless the waiting
        // task was cancelled.
        environment.sleep = sleep ?? { _ in try Task.checkCancellation() }
        environment.imageExporter = exported
        environment.makesImages = makesImages
        environment.videoExporter = exportedVideos
        environment.makesVideos = makesVideos
        environment.traces = traces
        environment.screenshotOrganizer = screenshotOrganizer
        environment.scheduledTasks = tasksFolder.map {
            ScheduledTaskFolderStore(folder: $0, reserved: [ScreenshotOrganizerTask.identifier])
        }
        self.environment = environment
        session = AppSession(
            environment: environment,
            pasteboard: pasteboard,
            notifications: notifications
        )
    }

    /// Asks this harness's "app" to quit as the bridge does (`quit` in
    /// electron/Bridge/Runtime.swift). Returns `true` when there is nothing to wait for.
    /// Otherwise the session's work runs, and `finished` is called once it is done; the
    /// three-second limit on that wait is the main process's.
    func quit(then finished: @escaping @MainActor () -> Void) -> Bool {
        guard let work = session.workBeforeQuitting() else { return true }
        Task {
            await work()
            finished()
        }
        return false
    }

    isolated deinit {
        pasteboard.releaseGlobally()
        InMemoryDefaults.discard(suite: suiteName)
    }

    /// A picker that already knows the catalog's models.
    func makePicker() async -> ModelPickerViewModel {
        let picker = session.makePicker()
        picker.refresh()
        await picker.refreshTask?.value
        return picker
    }

    /// A loaded chat view model over `store`, with the primary model selected unless
    /// `selecting` says otherwise.
    func makeChat(
        store: FakeChatStore? = nil,
        mode: PrivacyMode = .persisted,
        selecting model: ModelDescriptor? = .primary,
        startingAs: SessionType? = nil
    ) async -> (chat: ChatViewModel, store: FakeChatStore) {
        let store = store ?? FakeChatStore(mode: mode, log: log)
        let chat = ChatViewModel(
            store: store,
            chatID: store.storedChat.id,
            environment: environment,
            picker: await makePicker(),
            pasteboard: pasteboard,
            startingAs: startingAs
        )
        await chat.load()
        if let model {
            chat.selectModel(model)
            await chat.saveTask?.value
        }
        return (chat, store)
    }

    /// Saves an MCP server and waits until the directory and the manager know it. Nothing
    /// is started. `script` is how the server answers once something starts it.
    @discardableResult
    func addServer(
        _ name: String,
        command: String? = nil,
        script: ScriptedServer = ScriptedServer(),
        isEnabled: Bool = true
    ) async -> MCPServerConfiguration {
        let server = MCPServerConfiguration(name: name, command: command ?? name.lowercased(), isEnabled: isEnabled)
        launcher.setScript(script, for: server.command)
        try? await serverStore.saveServer(server)
        await servers.loaded()
        await servers.reload()
        return server
    }

    /// Everything saved in the preferences suite, flattened to text, for privacy assertions.
    var defaultsDump: String {
        String(describing: defaults.persistentDomain(forName: suiteName) ?? [:])
    }
}

extension ServerDirectory {
    /// Adds a server the way the app does: as a change in the directory's line, which is
    /// the only way to write one.
    func add(_ server: MCPServerConfiguration) async throws {
        var failure: (any Error)?
        await change { changes in
            do {
                _ = try await changes.add([MCPServerAddition(server)])
            } catch {
                failure = error
            }
        }.value
        if let failure { throw failure }
    }
}
