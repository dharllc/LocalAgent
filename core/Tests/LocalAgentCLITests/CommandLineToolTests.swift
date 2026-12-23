import AppCore
import Foundation
import ScreenshotOrganizer
import Testing

@testable import LocalAgentCLI

@Suite("The command-line tool")
struct CommandLineToolTests {
    let mac = Home()

    /// Nothing was made, asked or run: the home folder is as it was.
    private func expectNothingDone(sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(mac.scratch.files() == [], sourceLocation: sourceLocation)
        #expect(mac.launchctl.calls == [], sourceLocation: sourceLocation)
        #expect(mac.askedFolders == [], sourceLocation: sourceLocation)
        #expect(await mac.engine.loadRequests.isEmpty, sourceLocation: sourceLocation)
    }

    @Test("The statuses are 0 for done, 1 for failed and 2 for a command that was not understood")
    func statuses() {
        #expect(ExitStatus.done == 0)
        #expect(ExitStatus.failed == 1)
        #expect(ExitStatus.usage == 2)
        #expect(CommandLineTool.name == "localagent")
    }

    @Test("With no command the tool prints its help", arguments: [[], ["--help"], ["-h"], ["help"]])
    func help(_ arguments: [String]) async {
        #expect(await CommandLineTool(mac.environment).run(arguments) == 0)
        #expect(mac.terminal.text == HelpText.general)
        #expect(mac.terminal.errors == [])
        await expectNothingDone()
    }

    @Test("help with a command's name, and a command's own --help, print that command's help")
    func helpForACommand() async {
        #expect(await mac.run("help", "models") == 0)
        #expect(await mac.run("models", "--help") == 0)
        #expect(await mac.run("models", "-h") == 0)
        #expect(mac.terminal.text == [HelpText.models, HelpText.models, HelpText.models].joined(separator: "\n"))

        let organizer = Home()
        #expect(await organizer.run("help", "organize-screenshot") == 0)
        #expect(await organizer.run("organize-screenshot", "--help") == 0)
        // Help is printed whatever else was given, even what would otherwise be refused.
        #expect(await organizer.run("organize-screenshot", "--status", "--dry-run", "-h") == 0)
        #expect(
            organizer.terminal.text
                == Array(repeating: HelpText.organizeScreenshot, count: 3).joined(separator: "\n")
        )
        #expect(organizer.terminal.errors == [])
        await expectNothingDone()
    }

    @Test("help for a command there is not is a mistake")
    func helpForNoCommand() async {
        #expect(await mac.run("help", "frobnicate") == 2)
        #expect(mac.terminal.errors == ["There is no command named frobnicate. See localagent --help."])
        #expect(mac.terminal.lines == [])
        await expectNothingDone()
    }

    @Test("--version prints the app's version")
    func version() async {
        #expect(await mac.run("--version") == 0)
        #expect(mac.terminal.lines == ["localagent 9.8.7"])
        #expect(mac.terminal.errors == [])
        await expectNothingDone()
    }

    @Test(
        "A command there is not is answered with 2, and nothing is done",
        arguments: ["frobnicate", "organize", "Models", "--file", "-v", ""]
    )
    func unknownCommand(_ command: String) async {
        mac.screenshot()
        #expect(await mac.run(command, "--existing") == 2)
        #expect(mac.terminal.errors == ["Unknown command: \(command). See localagent --help."])
        #expect(mac.terminal.lines == [])
        #expect(mac.scratch.files() == ["home/Desktop/" + Home.screenshotName])
        #expect(mac.launchctl.calls == [])
        #expect(mac.askedFolders == [])
    }

    // MARK: - models

    @Test("models lists every installed model in a column, with what it is for")
    func models() async {
        var broken = Models.vision("org/broken")
        broken.availability = .unavailable(reason: "Needs 40 GB of memory.")
        var painter = Models.text("org/a-painter-with-a-long-name")
        painter.format = .imageGeneration
        var filmmaker = Models.text("org/filmmaker")
        filmmaker.format = .videoGeneration
        let mac = Home(models: [Models.vision(), Models.text(), broken, painter, filmmaker])

        #expect(await mac.run("models") == 0)
        #expect(
            mac.terminal.lines == [
                "org/vision                      takes images",
                "org/text                        text only",
                "org/broken                      cannot be used: Needs 40 GB of memory.",
                "org/a-painter-with-a-long-name  makes images",
                "org/filmmaker                   makes video",
            ]
        )
        #expect(mac.terminal.errors == [])
        // The usual model folders, and no other.
        #expect(mac.askedFolders == [nil])
        #expect(await mac.engine.loadRequests.isEmpty)
    }

    @Test("models with nothing installed says so, and where to read how to add one")
    func noModels() async {
        let mac = Home(models: [])
        #expect(await mac.run("models") == 0)
        #expect(mac.terminal.lines == ["No models are installed. docs/adding-a-model.md says how to add one."])
        #expect(mac.terminal.errors == [])
    }

    @Test("models takes no argument and no other option")
    func modelsMistakes() async {
        #expect(await mac.run("models", "vision") == 2)
        #expect(await mac.run("models", "--all") == 2)
        #expect(await mac.run("models", "--help=now") == 2)
        #expect(
            mac.terminal.errors == [
                "Unexpected argument: vision. Put a path with spaces in quotes. See localagent models --help.",
                "Unknown option: --all. See localagent models --help.",
                "--help takes no value. See localagent models --help.",
            ]
        )
        #expect(mac.terminal.lines == [])
        await expectNothingDone()
    }

    @Test("What a model is for: making pictures comes first, then why it cannot be used, then images or text")
    func kinds() {
        #expect(CommandLineTool.kind(of: Models.vision()) == "takes images")
        #expect(CommandLineTool.kind(of: Models.text()) == "text only")

        // A model that takes images and has no chat template cannot be asked about one.
        var completion = Models.vision()
        completion.hasChatTemplate = false
        #expect(CommandLineTool.kind(of: completion) == "text only")

        var unavailable = Models.vision()
        unavailable.availability = .unavailable(reason: "GGUF is not supported.")
        #expect(CommandLineTool.kind(of: unavailable) == "cannot be used: GGUF is not supported.")

        var painter = unavailable
        painter.format = .imageGeneration
        #expect(CommandLineTool.kind(of: painter) == "makes images")
        painter.format = .videoGeneration
        #expect(CommandLineTool.kind(of: painter) == "makes video")
    }

    // MARK: - organize-screenshot

    @Test("organize-screenshot is the organizer's command")
    func organizer() async {
        #expect(ScreenshotOrganizerTask.command == "organize-screenshot")
        #expect(await mac.run("organize-screenshot", "--runs") == 0)
        #expect(mac.terminal.lines == ["No runs yet."])
    }
}
