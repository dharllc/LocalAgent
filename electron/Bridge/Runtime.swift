import AppKit
import Foundation
import Inference
import ModelCatalog
import Persistence
import ScreenshotOrganizer
import Synchronization

@_cdecl("local_agent_request")
public func localAgentRequest(_ value: UnsafePointer<CChar>) {
    // Copy while the caller owns the C string. Handle the request on the main actor, where
    // the view models live, and yield normally while MLX or GRDB is working.
    let json = String(cString: value)
    Task { @MainActor in await ElectronRuntime.shared.request(json) }
}

@MainActor
private final class ElectronRuntime {
    static let shared = ElectronRuntime()
    private var chats: ElectronChats?
    private var auxiliary: ElectronAux?
    private var session: AppSession?
    private var remote: RemoteBridge?

    private func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
            let json = String(data: data, encoding: .utf8)
        else {
            // Do not log a failed payload: it may contain an anonymous conversation.
            if let id = object["id"] as? Int {
                send(["id": id, "error": "The app could not display this result."])
            }
            return
        }
        json.withCString { local_agent_emit($0) }
    }

    private func event(_ name: String, _ payload: [String: Any]) {
        send(["event": name, "payload": payload])
    }

    /// The screenshot organizer's task: its files in the app's data folder, its launch
    /// agent in the user's own launchd session, and the command-line tool beside this
    /// app's executable.
    ///
    /// The packaged tests name a home folder of their own (`tasksHome`). The launch agent's
    /// definition is then written there, not into the home of the person at the Mac, and
    /// `launchctl` is answered here and never run, so nothing a test turns on outlives it.
    /// The tool itself is still run for real.
    private static func screenshotOrganizer(dataFolder: String, _ args: [String: Any]) -> ScreenshotOrganizerTask {
        let executable = Bundle.main.bundleURL.appending(path: "Contents/MacOS/localagent-cli").path
        guard let home = args["tasksHome"] as? String else {
            let paths = OrganizerPaths(home: NSHomeDirectory(), dataFolder: dataFolder)
            return ScreenshotOrganizerTask(paths: paths, executable: executable)
        }
        let launchd = PretendLaunchd()
        let commands = CommandRunner { program, arguments in
            program == "/bin/launchctl" ? launchd.answer(arguments) : CommandRunner.system.run(program, arguments)
        }
        let paths = OrganizerPaths(home: home, dataFolder: dataFolder)
        return ScreenshotOrganizerTask(paths: paths, executable: executable, commands: commands)
    }

    func request(_ json: String) async {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
            let id = object["id"] as? Int, let command = object["command"] as? String
        else { return }
        let args = object["args"] as? [String: Any] ?? [:]
        let window = object["window"] as? String ?? ""
        do {
            let result = try await perform(command, args, window: window)
            send(["id": id, "value": result])
        } catch {
            // Arbitrary errors from storage, a tool or model can reference user content.
            // Chat-specific recovery and diagnostics are already part of the snapshot.
            send([
                "id": id,
                "error": command == "boot"
                    ? "Could not open LocalAgent’s local data." : "The action could not be completed.",
            ])
        }
    }

    private func perform(_ command: String, _ args: [String: Any], window: String) async throws -> Any {
        if command == "boot" {
            guard session == nil, let path = args["dataDir"] as? String, let version = args["version"] as? String else {
                throw CocoaError(.coderInvalidValue)
            }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let database = try await AppDatabase.open(at: folder.appending(path: "localagent.sqlite"))
            // The live wiring: the MLX engines, the model catalog and the database. The MCP
            // servers file and the skills folder are beside the database, in the data
            // folder the main process names.
            let environment = AppEnvironment.live(
                database: database,
                engine: MLXEngine(),
                imageEngine: MLXImageEngine(),
                videoEngine: MLXVideoEngine(),
                isArchitectureSupported: MLXSupport.isArchitectureSupported,
                memoryBytes: MLXSupport.memoryBytes(of:),
                takesImages: MLXSupport.takesImages,
                unsupportedReason: MLXSupport.unsupportedReason(for:),
                modelFolders: ModelFolders.defaults(),
                defaults: .standard,
                appVersion: version,
                serverFile: folder.appending(path: "mcp.json", directoryHint: .notDirectory),
                skillsFolder: folder.appending(path: "skills", directoryHint: .isDirectory),
                screenshotOrganizer: Self.screenshotOrganizer(dataFolder: path, args),
                tasksFolder: folder.appending(path: "tasks", directoryHint: .isDirectory)
            )
            await environment.applyPreferences()
            // The general pasteboard, unless the packaged tests named one of their own: what
            // they copy must not reach the clipboard of the person at the Mac.
            let pasteboard = (args["pasteboard"] as? String).map { NSPasteboard(name: NSPasteboard.Name($0)) }
            let session = AppSession(environment: environment, pasteboard: pasteboard ?? .general)
            self.session = session
            // From here until the app quits, a scheduled task runs when its time comes,
            // whether or not the Tasks window is open (docs/spec/tasks.md).
            session.scheduler?.start()
            let chats = ElectronChats(session: session)
            chats.changed = { [weak self] in self?.event("changed", ["window": $0]) }
            chats.focusWindow = { [weak self] in self?.event("focus", ["window": $0]) }
            self.chats = chats
            let showWindows = args["showWindows"] as? Bool != false
            auxiliary = ElectronAux(session: session, chats: chats, showWindows: showWindows) { [weak self] in
                self?.event($0, $1)
            }
            return true
        }
        guard let chats, let auxiliary, let session else { throw CocoaError(.coderValueNotFound) }
        switch command {
        case "open":
            let result = try await chats.handle(command, args, window: window)
            // Only the main process constructs this address, using BrowserWindow's handle.
            if let hex = args["viewHandle"] as? String, let address = UInt(hex, radix: 16),
                let pointer = UnsafeRawPointer(bitPattern: address)
            {
                auxiliary.attach(window: window, view: Unmanaged<NSView>.fromOpaque(pointer).takeUnretainedValue())
            }
            return result
        case "close":
            auxiliary.close(window: window)
            return try await chats.handle(command, args, window: window)
        case "remote.request" where window.isEmpty:
            let service = remote ?? RemoteBridge(session)
            remote = service
            return try await service.request(args)
        case "remote.close" where window.isEmpty:
            remote = nil
            return true
        case "windowGroups":
            return auxiliary.windowGroups()
        case "quit":
            // A preference is handed to the system's preferences service a moment after
            // it is set, and the main process ends as soon as this returns, or after three
            // seconds if the work below takes longer (a model still loading, a server slow
            // to stop). Wait for the service first, so that what was chosen just before
            // quitting (the last model, for one) is kept even then.
            UserDefaults.standard.synchronize()
            if let work = session.workBeforeQuitting() { await work() }
            // Electron's quit does not post `NSApplication.willTerminateNotification`, which
            // is where the session would otherwise stop every turn that is still running and
            // kill a command with everything it started. So it is asked here.
            session.stopAllTurns()
            // And again for anything the work above saved.
            UserDefaults.standard.synchronize()
            return true
        case let name where name.hasPrefix("aux.") || ElectronSurfaces.handles(name):
            return try await auxiliary.handle(name, args, window: window)
        default:
            return try await chats.handle(command, args, window: window)
        }
    }
}

/// What `launchctl` would say, for the packaged tests: an agent is loaded once it has been
/// bootstrapped and until it is booted out, and nothing is ever started.
private final class PretendLaunchd: Sendable {
    private let loaded = Mutex(false)

    func answer(_ arguments: [String]) -> CommandRunner.Result {
        switch arguments.first {
        case "bootstrap":
            loaded.withLock { $0 = true }
        case "bootout":
            loaded.withLock { $0 = false }
        case "print":
            guard loaded.withLock({ $0 }) else { return CommandRunner.Result(status: 113, output: "") }
            return CommandRunner.Result(status: 0, output: "state = running\npid = 1")
        default:
            break
        }
        return CommandRunner.Result(status: 0, output: "")
    }
}
