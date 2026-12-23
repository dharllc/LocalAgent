import AppCore
import Foundation
import Inference
import ModelCatalog
import ScreenshotOrganizer

/// What the command-line tool works with. The live one is made by ``live`` from the MLX
/// engine the entry point hands it (`electron/CLI/main.swift`); tests pass a scripted
/// engine, a temporary home folder and a recorder in place of the terminal.
public struct CommandLineEnvironment: Sendable {
    /// The app's inference service.
    public var inference: any InferenceServing
    /// The installed models. `extraFolder` is a model folder to look in besides the usual
    /// ones: where the saved model was found.
    public var models: @Sendable (_ extraFolder: String?) async -> [ModelDescriptor]
    /// Makes what watches a folder for `--watch`.
    public var folderWatcher: @Sendable () -> any FolderWatching
    public var fileSystem: FileSystem
    public var clock: OrganizerClock
    public var commands: CommandRunner
    /// The user's home folder.
    public var home: String
    /// The folder the tool was started in, which a path that is not absolute is taken from.
    public var workingDirectory: String
    /// The tool's own path, which the launch agent is told to start.
    public var executable: String
    public var userID: UInt32
    /// The app's version.
    public var version: String
    /// The time zone times are written in.
    public var timeZone: TimeZone
    /// Writes one line to standard output.
    public var write: @Sendable (String) -> Void
    /// Writes one line to standard error.
    public var writeError: @Sendable (String) -> Void

    public init(
        inference: any InferenceServing,
        models: @escaping @Sendable (String?) async -> [ModelDescriptor],
        folderWatcher: @escaping @Sendable () -> any FolderWatching,
        fileSystem: FileSystem = .system,
        clock: OrganizerClock = .system,
        commands: CommandRunner = .system,
        home: String,
        workingDirectory: String,
        executable: String,
        userID: UInt32 = getuid(),
        version: String,
        timeZone: TimeZone = .current,
        write: @escaping @Sendable (String) -> Void,
        writeError: @escaping @Sendable (String) -> Void
    ) {
        self.inference = inference
        self.models = models
        self.folderWatcher = folderWatcher
        self.fileSystem = fileSystem
        self.clock = clock
        self.commands = commands
        self.home = home
        self.workingDirectory = workingDirectory
        self.executable = executable
        self.userID = userID
        self.version = version
        self.timeZone = timeZone
        self.write = write
        self.writeError = writeError
    }

    /// How long a model stays in memory after the last screenshot. The watcher may run for
    /// weeks; it should not hold gigabytes between two screenshots an hour apart.
    public static let idleUnloadInterval = Duration.seconds(120)

    /// Wires the real implementations together, around the engine the entry point names.
    ///
    /// - Parameters:
    ///   - engine: The MLX engine. The inference service made over it is the app's own,
    ///     with its memory check and its idle unloading.
    ///   - isArchitectureSupported, memoryBytes, takesImages, unsupportedReason: What the
    ///     catalog asks of the engine, as the app passes them (`MLXSupport`).
    ///   - modelFolders: The model folders chosen in the app's Settings. Empty for the
    ///     default, the Hugging Face cache.
    public static func live(
        engine: any Engine,
        isArchitectureSupported: @escaping @Sendable (String) async -> Bool,
        memoryBytes: @escaping @Sendable (ModelDescriptor) -> Int64?,
        takesImages: @escaping @Sendable (ModelDescriptor) async -> Bool,
        unsupportedReason: @escaping @Sendable (ModelDescriptor) async -> String?,
        modelFolders: [String],
        executable: String,
        version: String,
        write: @escaping @Sendable (String) -> Void,
        writeError: @escaping @Sendable (String) -> Void
    ) -> CommandLineEnvironment {
        let chosen = modelFolders.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let catalog = ModelCatalog(
            folders: chosen.isEmpty ? ModelFolders.defaults() : chosen,
            isArchitectureSupported: isArchitectureSupported,
            memoryBytes: memoryBytes,
            takesImages: takesImages,
            unsupportedReason: unsupportedReason,
            // The folders are read each time a model is needed. Nothing has to watch them.
            watcher: UnwatchedFolders()
        )
        return CommandLineEnvironment(
            inference: InferenceService(engine: engine, idleUnloadInterval: idleUnloadInterval),
            models: { extraFolder in
                if let extraFolder {
                    let folders = await catalog.folders()
                    let wanted = ModelFolders.unique(folders + [URL(fileURLWithPath: extraFolder, isDirectory: true)])
                    if wanted != folders { await catalog.setFolders(wanted) }
                }
                return await catalog.refresh()
            },
            folderWatcher: { FSEventsFolderWatcher() },
            home: FileManager.default.homeDirectoryForCurrentUser.path,
            workingDirectory: FileManager.default.currentDirectoryPath,
            executable: executable,
            version: version,
            write: write,
            writeError: writeError
        )
    }
}

/// A folder watcher that watches nothing, for a catalog that is asked to scan every time.
struct UnwatchedFolders: FolderWatching {
    func watch(_ folders: [URL], onChange: @escaping @Sendable () -> Void) {}
    func stop() {}
}
