import AppCore
import Foundation
import ScreenshotOrganizer

/// The status a command ends the process with.
public enum ExitStatus {
    /// Everything asked for was done.
    public static let done: Int32 = 0
    /// A screenshot failed, or a run could not start.
    public static let failed: Int32 = 1
    /// The command was not understood. Nothing was done.
    public static let usage: Int32 = 2
}

/// LocalAgent from the command line: `localagent <command> [options]`. See
/// docs/spec/command-line.md.
///
/// The tool is the app's Swift core in another process. It loads models with the same
/// inference service and reads the same model folders, and what it sets up for the
/// screenshot organizer is what the app's Tasks window shows. Everything it says goes
/// through the two writers it is given; it keeps no log.
public struct CommandLineTool: Sendable {
    /// What a person types. The file in the app's bundle is `localagent-cli`.
    public static let name = "localagent"

    public var environment: CommandLineEnvironment

    public init(_ environment: CommandLineEnvironment) {
        self.environment = environment
    }

    /// Runs one command and returns the status to end with.
    ///
    /// - Parameter arguments: What followed the tool's name.
    public func run(_ arguments: [String]) async -> Int32 {
        guard let command = arguments.first else {
            environment.write(HelpText.general)
            return ExitStatus.done
        }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "help", "-h", "--help":
            return help(rest.first)
        case "--version":
            environment.write("\(Self.name) \(environment.version)")
            return ExitStatus.done
        case "models":
            return await models(rest)
        case ScreenshotOrganizerTask.command:
            return await OrganizeCommand(environment: environment).run(rest)
        default:
            return usage("Unknown command: \(command).", seeing: "\(Self.name) --help")
        }
    }

    private func help(_ topic: String?) -> Int32 {
        switch topic {
        case nil:
            environment.write(HelpText.general)
        case "models":
            environment.write(HelpText.models)
        case ScreenshotOrganizerTask.command:
            environment.write(HelpText.organizeScreenshot)
        case .some(let other):
            return usage("There is no command named \(other).", seeing: "\(Self.name) --help")
        }
        return ExitStatus.done
    }

    private func usage(_ message: String, seeing help: String) -> Int32 {
        environment.writeError("\(message) See \(help).")
        return ExitStatus.usage
    }

    // MARK: - models

    private func models(_ raw: [String]) async -> Int32 {
        do {
            let arguments = try Arguments(raw, options: [.flag("help")])
            if arguments.has("help") {
                environment.write(HelpText.models)
                return ExitStatus.done
            }
        } catch {
            return usage(error.message, seeing: "\(Self.name) models --help")
        }
        let found = await environment.models(nil)
        guard !found.isEmpty else {
            environment.write("No models are installed. docs/adding-a-model.md says how to add one.")
            return ExitStatus.done
        }
        let width = found.map(\.ref.repoID.count).max()! + 2
        for model in found {
            environment.write(
                model.ref.repoID.padding(toLength: width, withPad: " ", startingAt: 0) + Self.kind(of: model)
            )
        }
        return ExitStatus.done
    }

    /// What a model is for, in a few words.
    static func kind(of model: ModelDescriptor) -> String {
        if model.format == .imageGeneration { return "makes images" }
        if model.format == .videoGeneration { return "makes video" }
        if let reason = model.availability.unavailableReason { return "cannot be used: \(reason)" }
        return ModelSelection.eligible([model]).isEmpty ? "text only" : "takes images"
    }
}
