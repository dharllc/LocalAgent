import Foundation

/// How the user set the screenshot organizer up. Saved as `settings.json` in the task's
/// folder, by the app's Tasks window and by `localagent organize-screenshot --enable`, and
/// read by every run. See docs/spec/screenshot-organizer.md, "Settings".
public struct OrganizerSettings: Codable, Hashable, Sendable {
    /// What is done with a screenshot the model was not sure of.
    public enum Uncertain: String, Codable, Sendable, CaseIterable {
        /// Move it to "Needs Review" in the destination, under its own name.
        case review
        /// Leave it where it is.
        case leave
    }

    /// Whether the task runs by itself: a launch agent is installed for it.
    public var enabled: Bool
    /// The folder screenshots are saved to. A leading `~` is the home folder.
    public var watchedFolder: String
    /// The folder the category folders are made in.
    public var destinationFolder: String
    /// The repository of the model that classifies. `nil` until one is chosen: then the
    /// one installed model that takes images is used, if there is exactly one.
    public var model: String?
    /// The model folder that model was found in, so a run finds it there again whatever
    /// the environment it is started in.
    public var modelFolder: String?
    /// Below this confidence, 0 to 1, a screenshot is uncertain.
    public var minimumConfidence: Double
    public var uncertain: Uncertain
    /// Whether every image in the watched folder is organized, not only those that are
    /// likely screenshots.
    public var acceptsAnyImageName: Bool
    /// How often a run is started, in minutes. `nil` runs as each screenshot is saved.
    public var everyMinutes: Int?
    /// The user's own instructions to the model, added to the prompt.
    public var instructions: String

    public init(
        enabled: Bool = false,
        watchedFolder: String = OrganizerSettings.defaultWatchedFolder,
        destinationFolder: String = OrganizerSettings.defaultDestinationFolder,
        model: String? = nil,
        modelFolder: String? = nil,
        minimumConfidence: Double = OrganizerSettings.defaultMinimumConfidence,
        uncertain: Uncertain = .review,
        acceptsAnyImageName: Bool = false,
        everyMinutes: Int? = nil,
        instructions: String = ""
    ) {
        self.enabled = enabled
        self.watchedFolder = watchedFolder
        self.destinationFolder = destinationFolder
        self.model = model
        self.modelFolder = modelFolder
        self.minimumConfidence = minimumConfidence
        self.uncertain = uncertain
        self.acceptsAnyImageName = acceptsAnyImageName
        self.everyMinutes = everyMinutes
        self.instructions = instructions
    }

    public static let defaultWatchedFolder = "~/Desktop"
    public static let defaultDestinationFolder = "~/Desktop/Screenshots"
    public static let defaultMinimumConfidence = 0.6
    /// The schedules the app offers, in minutes. Any whole number of minutes is accepted.
    public static let offeredIntervals = [5, 15, 60, 1440]

    /// A settings file may leave anything out, and what it leaves out is the default: a
    /// person can write one by hand, and one from an earlier version still reads.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = OrganizerSettings()
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? defaults.enabled
        watchedFolder = try values.decodeIfPresent(String.self, forKey: .watchedFolder) ?? defaults.watchedFolder
        destinationFolder =
            try values.decodeIfPresent(String.self, forKey: .destinationFolder) ?? defaults.destinationFolder
        model = try values.decodeIfPresent(String.self, forKey: .model)
        modelFolder = try values.decodeIfPresent(String.self, forKey: .modelFolder)
        minimumConfidence =
            try values.decodeIfPresent(Double.self, forKey: .minimumConfidence) ?? defaults.minimumConfidence
        uncertain = try values.decodeIfPresent(Uncertain.self, forKey: .uncertain) ?? defaults.uncertain
        acceptsAnyImageName =
            try values.decodeIfPresent(Bool.self, forKey: .acceptsAnyImageName) ?? defaults.acceptsAnyImageName
        everyMinutes = try values.decodeIfPresent(Int.self, forKey: .everyMinutes)
        instructions = try values.decodeIfPresent(String.self, forKey: .instructions) ?? defaults.instructions
    }
}

/// Where the organizer keeps its files, and how a folder the user names is read.
public struct OrganizerPaths: Hashable, Sendable {
    /// The user's home folder.
    public var home: String
    /// The app's data folder.
    public var dataFolder: String

    public init(home: String, dataFolder: String? = nil) {
        self.home = home
        self.dataFolder = dataFolder ?? home + "/" + Self.defaultDataFolder
    }

    /// The app's data folder, from the home folder. It kept the name it had when the app
    /// was the Electron edition (docs/decisions.md, 0018).
    public static let defaultDataFolder = "Library/Application Support/LocalAgent Electron"

    /// Everything of this task's: its settings, its record of handled files, its runs.
    public var taskFolder: String { dataFolder + "/tasks/" + ScreenshotOrganizerTask.identifier }
    public var settingsFile: String { taskFolder + "/settings.json" }
    public var stateFile: String { taskFolder + "/state.json" }
    public var runsFolder: String { taskFolder + "/runs" }
    /// The launch agent's definition, where launchd looks for a user's agents.
    public var launchAgentFile: String { home + "/Library/LaunchAgents/" + LaunchAgent.label + ".plist" }

    /// A folder as the user wrote it, as an absolute path without `.` or `..`: a leading
    /// `~` is the home folder, and a path that is not absolute is taken from `base`.
    public func expanded(_ path: String, relativeTo base: String? = nil) -> String {
        var path = path
        if path == "~" {
            path = home
        } else if path.hasPrefix("~/") {
            path = home + path.dropFirst(1)
        } else if !path.hasPrefix("/") {
            path = (base ?? home) + "/" + path
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// A path for showing, with the home folder written `~`.
    public func abbreviated(_ path: String) -> String {
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
