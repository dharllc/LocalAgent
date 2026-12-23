import Foundation
import ScreenshotOrganizer

/// What `organize-screenshot` was asked to do, read from its arguments.
struct OrganizeRequest: Hashable {
    enum Action: Hashable {
        case files([String])
        case watch
        case new
        case existing
        case enable
        case disable
        case status
        case runs
    }

    /// When the task runs by itself.
    enum Schedule: Hashable {
        case onSave
        case every(minutes: Int)
    }

    var action: Action
    /// The watched folder, when one was named.
    var folder: String?
    var destination: String?
    var model: String?
    var minimumConfidence: Double?
    var uncertain: OrganizerSettings.Uncertain?
    var acceptsAnyImageName: Bool?
    var instructions: String?
    var schedule: Schedule?
    var dryRun = false
    /// What started the run, when the launch agent or the app said.
    var trigger: TaskRun.Trigger?
    var dataFolder: String?
    /// What stands in for the home folder, when the app that started the tool has one of
    /// its own: a test's.
    var home: String?

    static let options: [Option] = [
        .value("file"), .optionalValue("watch"), .optionalValue("new"), .optionalValue("existing"),
        .flag("enable"), .flag("disable"), .flag("status"), .flag("runs"),
        .value("destination"), .value("model"), .value("min-confidence"), .value("uncertain"),
        .flag("any-name"), .flag("screenshots-only"), .value("instructions"),
        .value("every"), .flag("on-save"), .flag("dry-run"),
        .value("started-by"), .value("data-folder"), .value("home"), .flag("help"),
    ]

    /// The options that say what to do, in the order they are listed when none is given.
    static let actions = ["file", "watch", "new", "existing", "enable", "disable", "status", "runs"]
    /// The options that change a setting.
    static let settings = [
        "destination", "model", "min-confidence", "uncertain", "any-name", "screenshots-only", "instructions",
    ]

    init(_ arguments: Arguments) throws(UsageError) {
        var named = Self.actions.filter(arguments.has)
        // With --enable, --watch names the folder and is not a second thing to do.
        if named.contains("enable") { named.removeAll { $0 == "watch" } }
        guard let action = named.first else {
            throw UsageError(message: "Say what to do: " + Self.actions.map { "--\($0)" }.joined(separator: ", ") + ".")
        }
        guard named.count == 1 else {
            throw UsageError(message: "--\(named[0]) and --\(named[1]) cannot be given together.")
        }
        switch action {
        case "file": self.action = .files(arguments.all("file"))
        case "watch": self.action = .watch
        case "new": self.action = .new
        case "existing": self.action = .existing
        case "enable": self.action = .enable
        case "disable": self.action = .disable
        case "status": self.action = .status
        default: self.action = .runs
        }
        // The folder is the value of --watch, --new or --existing. --file's value is a file.
        folder = action == "file" ? nil : arguments.value(action == "enable" ? "watch" : action)
        dataFolder = arguments.value("data-folder")
        home = arguments.value("home")
        // A home folder that stands in for the user's is for runs. The launch agent is
        // the user's own launchd's, under one name whatever the home: a tool that was told
        // to look elsewhere must neither load one over it nor unload it.
        if home != nil, ["enable", "disable"].contains(action) {
            throw UsageError(message: "--home cannot be given with --\(action).")
        }

        let takesSettings = !["disable", "status", "runs"].contains(action)
        if !takesSettings, let extra = (Self.settings + ["every", "on-save", "dry-run"]).first(where: arguments.has) {
            throw UsageError(message: "--\(extra) cannot be given with --\(action).")
        }
        destination = arguments.value("destination")
        model = arguments.value("model")
        instructions = arguments.value("instructions")
        if let text = arguments.value("min-confidence") {
            guard let value = Double(text), (0...1).contains(value) else {
                throw UsageError(message: "--min-confidence takes a number from 0 to 1.")
            }
            minimumConfidence = value
        }
        if let text = arguments.value("uncertain") {
            guard let value = OrganizerSettings.Uncertain(rawValue: text) else {
                throw UsageError(message: "--uncertain takes review or leave.")
            }
            uncertain = value
        }
        if arguments.has("any-name"), arguments.has("screenshots-only") {
            throw UsageError(message: "--any-name and --screenshots-only cannot be given together.")
        }
        if arguments.has("any-name") { acceptsAnyImageName = true }
        if arguments.has("screenshots-only") { acceptsAnyImageName = false }

        if arguments.has("every") || arguments.has("on-save") {
            guard action == "enable" else {
                throw UsageError(message: "--every and --on-save go with --enable.")
            }
            guard !(arguments.has("every") && arguments.has("on-save")) else {
                throw UsageError(message: "--every and --on-save cannot be given together.")
            }
            schedule = .onSave
        }
        if let text = arguments.value("every") {
            guard let minutes = Int(text), minutes >= 1 else {
                throw UsageError(message: "--every takes a whole number of minutes, 1 or more.")
            }
            schedule = .every(minutes: minutes)
        }
        dryRun = arguments.has("dry-run")
        if dryRun, !["file", "new", "existing"].contains(action) {
            throw UsageError(message: "--dry-run goes with --file, --new or --existing.")
        }
        if let text = arguments.value("started-by") {
            guard let value = TaskRun.Trigger(rawValue: text) else {
                throw UsageError(message: "--started-by takes manual, watch, schedule or app.")
            }
            trigger = value
        }
    }

    /// The saved settings with what the arguments say laid over them.
    ///
    /// A folder is kept as it would be written by hand: absolute, with the home folder as
    /// `~`. One that is not absolute is taken from the folder the tool was started in.
    func settings(over saved: OrganizerSettings, paths: OrganizerPaths, workingDirectory: String) -> OrganizerSettings {
        var settings = saved
        func written(_ path: String) -> String {
            paths.abbreviated(paths.expanded(path, relativeTo: workingDirectory))
        }
        if let folder { settings.watchedFolder = written(folder) }
        if let destination { settings.destinationFolder = written(destination) }
        if let model { settings.model = model.isEmpty ? nil : model }
        if let minimumConfidence { settings.minimumConfidence = minimumConfidence }
        if let uncertain { settings.uncertain = uncertain }
        if let acceptsAnyImageName { settings.acceptsAnyImageName = acceptsAnyImageName }
        if let instructions { settings.instructions = instructions }
        switch schedule {
        case .onSave: settings.everyMinutes = nil
        case .every(let minutes): settings.everyMinutes = minutes
        case nil: break
        }
        return settings
    }
}
