import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("The organizer's settings")
struct OrganizerSettingsTests {
    @Test("The defaults watch the Desktop and file into a folder on it")
    func defaults() {
        let settings = OrganizerSettings()
        #expect(!settings.enabled)
        #expect(settings.watchedFolder == "~/Desktop")
        #expect(settings.destinationFolder == "~/Desktop/Screenshots")
        #expect(settings.model == nil)
        #expect(settings.modelFolder == nil)
        #expect(settings.minimumConfidence == 0.6)
        #expect(settings.uncertain == .review)
        #expect(!settings.acceptsAnyImageName)
        #expect(settings.everyMinutes == nil)
        #expect(settings.instructions.isEmpty)
        #expect(OrganizerSettings.offeredIntervals == [5, 15, 60, 1440])
        #expect(OrganizerSettings.Uncertain.allCases == [.review, .leave])
    }

    @Test("Settings are read back as they were saved")
    func roundTrip() throws {
        let settings = OrganizerSettings(
            enabled: true,
            watchedFolder: "~/Pictures/Shots",
            destinationFolder: "/Volumes/Archive/Shots",
            model: "org/vision",
            modelFolder: "/models",
            minimumConfidence: 0.8,
            uncertain: .leave,
            acceptsAnyImageName: true,
            everyMinutes: 15,
            instructions: "File receipts by shop."
        )
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(OrganizerSettings.self, from: data) == settings)
    }

    @Test("A settings file may leave anything out, and what it leaves out is the default")
    func partial() throws {
        #expect(try JSONDecoder().decode(OrganizerSettings.self, from: Data("{}".utf8)) == OrganizerSettings())

        let written = #"{"model": "org/vision", "everyMinutes": 60, "futureSetting": true}"#
        let settings = try JSONDecoder().decode(OrganizerSettings.self, from: Data(written.utf8))
        #expect(settings == OrganizerSettings(model: "org/vision", everyMinutes: 60))
    }

    @Test("A setting of the wrong type is an error, not a default")
    func wrongType() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(OrganizerSettings.self, from: Data(#"{"minimumConfidence": "high"}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(OrganizerSettings.self, from: Data(#"{"uncertain": "discard"}"#.utf8))
        }
    }
}

@Suite("Where the organizer keeps its files")
struct OrganizerPathsTests {
    let paths = OrganizerPaths(home: "/Users/someone")

    @Test("Everything of the task's is in one folder of the app's data folder")
    func taskFolder() {
        let data = "/Users/someone/Library/Application Support/LocalAgent Electron"
        #expect(paths.dataFolder == data)
        #expect(paths.taskFolder == data + "/tasks/screenshot-organizer")
        #expect(paths.settingsFile == data + "/tasks/screenshot-organizer/settings.json")
        #expect(paths.stateFile == data + "/tasks/screenshot-organizer/state.json")
        #expect(paths.runsFolder == data + "/tasks/screenshot-organizer/runs")
        #expect(
            paths.launchAgentFile
                == "/Users/someone/Library/LaunchAgents/com.dharllc.LocalAgent.screenshot-organizer.plist"
        )
    }

    @Test("Another data folder moves the task's files and not the launch agent")
    func otherDataFolder() {
        let paths = OrganizerPaths(home: "/Users/someone", dataFolder: "/tmp/data")
        #expect(paths.taskFolder == "/tmp/data/tasks/screenshot-organizer")
        #expect(paths.launchAgentFile.hasPrefix("/Users/someone/Library/LaunchAgents/"))
    }

    @Test("A folder is read as a person writes one")
    func expanded() {
        #expect(paths.expanded("~") == "/Users/someone")
        #expect(paths.expanded("~/Desktop") == "/Users/someone/Desktop")
        #expect(paths.expanded("/Volumes/Archive/../Shots/./New") == "/Volumes/Shots/New")
        #expect(paths.expanded("/Volumes/Archive/") == "/Volumes/Archive")
        // One that is not absolute is taken from the folder given, or else from the home folder.
        #expect(paths.expanded("Shots", relativeTo: "/work/project") == "/work/project/Shots")
        #expect(paths.expanded("../Shots", relativeTo: "/work/project") == "/work/Shots")
        #expect(paths.expanded("Shots") == "/Users/someone/Shots")
        // A tilde anywhere else is a name.
        #expect(paths.expanded("~other/Desktop") == "/Users/someone/~other/Desktop")
    }

    @Test("A path is shown with the home folder as a tilde")
    func abbreviated() {
        #expect(paths.abbreviated("/Users/someone") == "~")
        #expect(paths.abbreviated("/Users/someone/Desktop/Screenshots") == "~/Desktop/Screenshots")
        #expect(paths.abbreviated("/Users/someone-else/Desktop") == "/Users/someone-else/Desktop")
        #expect(paths.abbreviated("/Volumes/Archive") == "/Volumes/Archive")
    }
}
