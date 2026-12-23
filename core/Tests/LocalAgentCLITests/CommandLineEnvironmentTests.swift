import AppCore
import Foundation
import Inference
import ModelCatalog
import ScreenshotOrganizer
import Synchronization
import Testing

@testable import LocalAgentCLI

@Suite("The tool's environment")
struct CommandLineEnvironmentTests {
    let scratch = Scratch()
    let terminal = Terminal()

    static let executable = "/Applications/LocalAgent.app/Contents/MacOS/localagent-cli"

    /// Puts a model in a model folder of the test's own, laid out as the Hugging Face cache is.
    private func install(_ repository: String, in folder: String) {
        let name = "models--" + repository.replacingOccurrences(of: "/", with: "--")
        scratch.file(
            "\(folder)/\(name)/snapshots/abc/config.json",
            Data(#"{"model_type": "llama", "hidden_size": 16}"#.utf8)
        )
    }

    /// The live environment over a scripted engine and the test's own model folders.
    private func live(_ folders: [String]) -> CommandLineEnvironment {
        CommandLineEnvironment.live(
            engine: ScriptedEngine(),
            isArchitectureSupported: { _ in true },
            memoryBytes: { _ in nil },
            takesImages: { _ in true },
            unsupportedReason: { _ in nil },
            modelFolders: folders.map { scratch.path + "/" + $0 },
            executable: Self.executable,
            version: "9.8.7",
            write: terminal.write,
            writeError: terminal.writeError
        )
    }

    @Test("The live environment is the process's own: its home, its folder, its user, the real file system and clock")
    func live() {
        let environment = live(["models"])
        #expect(environment.home == FileManager.default.homeDirectoryForCurrentUser.path)
        #expect(environment.workingDirectory == FileManager.default.currentDirectoryPath)
        #expect(environment.userID == getuid())
        #expect(environment.timeZone == .current)
        #expect(environment.executable == Self.executable)
        #expect(environment.version == "9.8.7")
        #expect(environment.inference is InferenceService)
        #expect(environment.folderWatcher() is FSEventsFolderWatcher)
        // Within a few seconds of now.
        #expect(abs(environment.clock.now().timeIntervalSinceNow) < 5)

        environment.write("an answer")
        environment.writeError("a mistake")
        #expect(terminal.lines == ["an answer"])
        #expect(terminal.errors == ["a mistake"])
    }

    @Test("A model stays in memory for two minutes after the last screenshot")
    func idleUnload() {
        #expect(CommandLineEnvironment.idleUnloadInterval == .seconds(120))
    }

    @Test("The installed models are read from the model folders given, each time they are asked for")
    func models() async {
        install("org/one", in: "models")
        let environment = live(["models"])

        #expect(await environment.models(nil).map(\.ref.repoID) == ["org/one"])

        // The folders are read again each time: a model added since is found.
        install("org/two", in: "models")
        #expect(await Set(environment.models(nil).map(\.ref.repoID)) == ["org/one", "org/two"])
    }

    @Test("The folder a saved model was found in is looked in besides the usual ones, from then on")
    func extraFolder() async {
        install("org/one", in: "models")
        install("org/saved", in: "elsewhere")
        let environment = live(["models"])
        let extra = scratch.path + "/elsewhere"

        #expect(await environment.models(nil).map(\.ref.repoID) == ["org/one"])
        #expect(await Set(environment.models(extra).map(\.ref.repoID)) == ["org/one", "org/saved"])
        // Asked again, the folder is not added a second time.
        let again = await environment.models(extra)
        #expect(again.count == 2)
        #expect(Set(again.map(\.ref.sourceFolder)).count == 2)
        // One of the usual folders named as the extra one is not another folder.
        #expect(await environment.models(scratch.path + "/models").count == 2)
        #expect(await environment.models(nil).count == 2)
    }

    @Test("The models command, over the live environment, lists what is in the folders given")
    func modelsCommand() async {
        install("org/one", in: "models")
        #expect(await CommandLineTool(live(["models"])).run(["models"]) == 0)
        #expect(terminal.lines.count == 1)
        #expect(terminal.lines[0].hasPrefix("org/one  "))
        #expect(terminal.errors == [])

        let empty = Terminal()
        var environment = live(["nothing-here"])
        environment.write = empty.write
        #expect(await CommandLineTool(environment).run(["models"]) == 0)
        #expect(empty.lines == ["No models are installed. docs/adding-a-model.md says how to add one."])
    }

    @Test("The catalog's folders are not watched: they are read each time")
    func unwatched() {
        let changes = Mutex(0)
        let watcher = UnwatchedFolders()
        watcher.watch([URL(fileURLWithPath: scratch.path, isDirectory: true)]) { changes.withLock { $0 += 1 } }
        scratch.file("models/new-file")
        watcher.stop()
        #expect(changes.withLock { $0 } == 0)
    }
}
