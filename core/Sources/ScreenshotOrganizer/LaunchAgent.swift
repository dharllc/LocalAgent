import Foundation

/// The launch agent that runs the organizer without the app: at login and as each
/// screenshot is saved, or on a schedule. See docs/spec/screenshot-organizer.md, "The
/// launch agent".
///
/// It is a property list in `~/Library/LaunchAgents`, loaded into the user's own launchd
/// session with `launchctl`. It starts the command-line tool inside the app's bundle and
/// nothing else. Nothing is installed outside the user's home folder and nothing needs an
/// administrator.
public struct LaunchAgent: Sendable {
    public static let label = "com.dharllc.LocalAgent.screenshot-organizer"
    /// The app's bundle identifier, so that macOS lists the agent under LocalAgent in
    /// System Settings > General > Login Items.
    public static let appBundleIdentifier = "com.dharllc.LocalAgent.Electron"
    static let launchctl = "/bin/launchctl"

    /// What the agent runs, and when.
    public struct Job: Hashable, Sendable {
        /// The command-line tool.
        public var executable: String
        /// Its arguments.
        public var arguments: [String]
        /// How often it is started, in minutes. `nil` starts it once, at login, and
        /// starts it again if it ends in failure: that is the watcher.
        public var everyMinutes: Int?

        public init(executable: String, arguments: [String], everyMinutes: Int?) {
            self.executable = executable
            self.arguments = arguments
            self.everyMinutes = everyMinutes
        }
    }

    public enum Status: Hashable, Sendable {
        /// There is no agent.
        case notInstalled
        /// The definition is there and launchd does not have it: it starts at next login.
        case notLoaded
        /// launchd has it. `running` with its process id while the tool is at work, which
        /// for a schedule is only during a run.
        case loaded(running: Bool, pid: Int?)
    }

    /// Where the definition is written.
    public var file: String
    /// The user launchd runs the agent for.
    public var userID: UInt32
    public var fileSystem: FileSystem
    public var commands: CommandRunner

    public init(
        file: String,
        userID: UInt32 = getuid(),
        fileSystem: FileSystem = .system,
        commands: CommandRunner = .system
    ) {
        self.file = file
        self.userID = userID
        self.fileSystem = fileSystem
        self.commands = commands
    }

    private var domain: String { "gui/\(userID)" }
    private var service: String { "\(domain)/\(Self.label)" }

    /// The agent's definition. It names no log file: the saved runs are the record, and a
    /// launch agent's output would otherwise be a log of file names.
    public static func propertyList(for job: Job) -> [String: Any] {
        var list: [String: Any] = [
            "Label": label,
            "ProgramArguments": [job.executable] + job.arguments,
            "RunAtLoad": true,
            "AssociatedBundleIdentifiers": [appBundleIdentifier],
        ]
        if let minutes = job.everyMinutes {
            list["StartInterval"] = minutes * 60
        } else {
            // The watcher stays up: started again when it ends in failure, not when it
            // was told to stop, and no more often than every thirty seconds.
            list["KeepAlive"] = ["SuccessfulExit": false]
            list["ThrottleInterval"] = 30
        }
        return list
    }

    /// Writes the definition and loads it, in place of one that was loaded before.
    public func install(_ job: Job) throws(OrganizeFailure) {
        // A dictionary of strings, numbers and booleans is always a valid property list.
        let data = try! PropertyListSerialization.data(
            fromPropertyList: Self.propertyList(for: job),
            format: .xml,
            options: 0
        )
        do {
            try fileSystem.createFolder((file as NSString).deletingLastPathComponent)
            try fileSystem.write(data, file)
        } catch {
            throw .launchAgent("The launch agent could not be written to \(file).")
        }
        _ = commands.run(Self.launchctl, ["bootout", service])
        let loaded = commands.run(Self.launchctl, ["bootstrap", domain, file])
        guard loaded.status == 0 else {
            throw .launchAgent("launchctl could not load the launch agent: \(Self.oneLine(loaded.output))")
        }
    }

    /// Stops the agent and removes its definition. Nothing to do is not a failure.
    public func uninstall() throws(OrganizeFailure) {
        let stop = commands.run(Self.launchctl, ["bootout", service])
        if stop.status != 0, commands.run(Self.launchctl, ["print", service]).status == 0 {
            throw .launchAgent("The screenshot organizer could not be stopped.")
        }
        try fileSystem.removeIfPresent(file)
    }

    public func status() -> Status {
        guard fileSystem.status(file) != nil else { return .notInstalled }
        let printed = commands.run(Self.launchctl, ["print", service])
        guard printed.status == 0 else { return .notLoaded }
        let pid = Self.value(of: "pid", in: printed.output).flatMap { Int($0) }
        return .loaded(running: Self.value(of: "state", in: printed.output) == "running", pid: pid)
    }

    /// Starts the agent's program now, if launchd has the agent. For a schedule, that is a
    /// run ahead of time.
    @discardableResult
    public func start() -> Bool {
        commands.run(Self.launchctl, ["kickstart", service]).status == 0
    }

    /// The value of the first `key = value` line of what `launchctl print` wrote.
    static func value(of key: String, in output: String) -> String? {
        output.split(whereSeparator: \.isNewline).lazy
            .map { $0.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) } }
            .first { $0.count == 2 && $0[0] == key }?[1]
    }

    static func oneLine(_ output: String) -> String {
        let line = output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? "no reason was given." : line
    }
}
