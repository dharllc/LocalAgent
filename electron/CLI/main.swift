import AppCore
import Darwin
import Dispatch
import Foundation
import Inference
import LocalAgentCLI
import ModelCatalog
import ScreenshotOrganizer

// The command-line tool's entry point: `localagent <command> [options]`. It is built with
// the bridge (electron/project.yml) and packaged as `localagent-cli` beside the app's own
// executable, in `LocalAgent.app/Contents/MacOS`, so that its main bundle is the app and it
// finds the MLX Metal shaders and the package's resource bundles where the app does.
//
// Everything it does is in the Swift package (`core/Sources/LocalAgentCLI`), which never
// names a stream. This file gives it the MLX engine and the two things it writes to: the
// terminal's output for what a command says, and its error output for what went wrong.
// Nothing is logged anywhere else, and under the launch agent neither goes to a file. See
// docs/decisions.md, 0022.

/// Writes one line. A closed pipe (`localagent … | head`) is not an error worth dying for.
func line(to handle: FileHandle) -> @Sendable (String) -> Void {
    { text in try? handle.write(contentsOf: Data((text + "\n").utf8)) }
}

/// The model folders chosen in the app's Settings, from the app's preferences. Empty when
/// the app uses its default, the Hugging Face cache.
///
/// The preferences are those of the app the tool is in, whatever that app's identifier:
/// the copy the packaged tests run has one of its own, and must not read the installed
/// app's. Only a tool that is in no app at all reads the installed app's by name.
func chosenModelFolders() -> [String] {
    let preferences =
        Bundle.main.bundleIdentifier == nil
        ? UserDefaults(suiteName: LaunchAgent.appBundleIdentifier) : UserDefaults.standard
    return preferences?.stringArray(forKey: "modelFolders") ?? []
}

/// Starts the tool again from the file itself when it was started through a link, such as
/// one named `localagent` on someone's PATH. The system takes a program's main bundle from
/// the path it was started by, so through a link the tool would not be inside the app, and
/// would find neither the app's version nor the Metal shaders MLX needs.
func startFromTheFileItself() {
    let marker = "LOCALAGENT_CLI_RESOLVED"
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard getenv(marker) == nil, _NSGetExecutablePath(&buffer, &size) == 0, let resolved = realpath(buffer, nil)
    else { return }
    defer { free(resolved) }
    guard strcmp(resolved, buffer) != 0 else { return }
    // Said once, so that a path that never settles cannot start the tool for ever.
    setenv(marker, "1", 1)
    execv(resolved, CommandLine.unsafeArgv)
}

func run() async -> Int32 {
    signal(SIGPIPE, SIG_IGN)
    // The path launchd is given must be the file itself, not a link to it someone made
    // on their PATH.
    let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? CommandLine.arguments[0]
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let environment = CommandLineEnvironment.live(
        engine: MLXEngine(),
        isArchitectureSupported: MLXSupport.isArchitectureSupported,
        memoryBytes: MLXSupport.memoryBytes(of:),
        takesImages: MLXSupport.takesImages,
        unsupportedReason: MLXSupport.unsupportedReason(for:),
        modelFolders: chosenModelFolders(),
        executable: executable,
        version: version ?? "development build",
        write: line(to: .standardOutput),
        writeError: line(to: .standardError)
    )
    let arguments = Array(CommandLine.arguments.dropFirst())
    let work = Task { await CommandLineTool(environment).run(arguments) }

    // Control-C, and launchd stopping the agent, end the run in order: the screenshot in
    // hand stays where it is, the run is saved, and the watcher ends with success so that
    // launchd does not start it again. A second signal ends the process at once.
    let stops = [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler {
            if work.isCancelled { exit(128 + number) }
            work.cancel()
        }
        source.resume()
        return source
    }
    let status = await work.value
    stops.forEach { $0.cancel() }
    return status
}

startFromTheFileItself()
exit(await run())
