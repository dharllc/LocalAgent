import Foundation
import ScreenshotOrganizer
import Testing

@testable import LocalAgentCLI

@Suite("What organize-screenshot was asked to do")
struct OrganizeRequestTests {
    private func request(_ arguments: String...) throws -> OrganizeRequest {
        try OrganizeRequest(Arguments(arguments, options: OrganizeRequest.options))
    }

    // MARK: - Actions

    @Test("--file names the images, and may be given more than once")
    func files() throws {
        let one = try request("--file", "a.png")
        #expect(one.action == .files(["a.png"]))
        #expect(try request("--file", "a.png", "--file=b c.png").action == .files(["a.png", "b c.png"]))
        // A file is not a folder to watch: the watched folder stays what was saved.
        #expect(one.folder == nil)
        let settings = one.settings(over: OrganizerSettings(), paths: Self.paths, workingDirectory: "/work")
        #expect(settings.watchedFolder == "~/Desktop")
    }

    @Test("--watch, --new and --existing take the watched folder, or leave it to the settings")
    func folderActions() throws {
        let watch = try request("--watch")
        #expect(watch.action == .watch)
        #expect(watch.folder == nil)
        #expect(try request("--watch", "Shots").folder == "Shots")

        let new = try request("--new", "~/Pictures")
        #expect(new.action == .new)
        #expect(new.folder == "~/Pictures")
        #expect(try request("--new").folder == nil)

        let existing = try request("--existing=/Volumes/Disk/Shots")
        #expect(existing.action == .existing)
        #expect(existing.folder == "/Volumes/Disk/Shots")
    }

    @Test("With --enable, --watch names the folder and is not a second thing to do")
    func enable() throws {
        let enable = try request("--enable", "--watch", "~/Shots", "--every", "15")
        #expect(enable.action == .enable)
        #expect(enable.folder == "~/Shots")
        #expect(enable.schedule == .every(minutes: 15))

        let plain = try request("--watch", "--enable")
        #expect(plain.action == .enable)
        #expect(plain.folder == nil)
        #expect(plain.schedule == nil)
        #expect(try request("--enable", "--on-save").schedule == .onSave)
    }

    @Test("--disable, --status and --runs ask about the task and take no setting")
    func questions() throws {
        #expect(try request("--disable").action == .disable)
        #expect(try request("--status").action == .status)
        #expect(try request("--runs").action == .runs)
        let elsewhere = try request("--status", "--data-folder", "/tmp/data")
        #expect(elsewhere.dataFolder == "/tmp/data")
        #expect(elsewhere.folder == nil)
    }

    @Test("Every option is read into the request")
    func options() throws {
        let request = try request(
            "--existing",
            "--destination",
            "Sorted",
            "--model",
            "org/vision",
            "--min-confidence",
            "0.85",
            "--uncertain",
            "leave",
            "--any-name",
            "--instructions",
            "Group by project.",
            "--dry-run",
            "--started-by",
            "app",
            "--data-folder",
            "~/data",
            "--home",
            "/tmp/home"
        )
        #expect(request.action == .existing)
        #expect(request.destination == "Sorted")
        #expect(request.model == "org/vision")
        #expect(request.minimumConfidence == 0.85)
        #expect(request.uncertain == .leave)
        #expect(request.acceptsAnyImageName == true)
        #expect(request.instructions == "Group by project.")
        #expect(request.dryRun)
        #expect(request.trigger == .app)
        #expect(request.dataFolder == "~/data")
        #expect(request.home == "/tmp/home")
        #expect(request.schedule == nil)
    }

    @Test("What is not given is left to the saved settings")
    func nothingGiven() throws {
        let request = try request("--new")
        #expect(request.destination == nil)
        #expect(request.model == nil)
        #expect(request.minimumConfidence == nil)
        #expect(request.uncertain == nil)
        #expect(request.acceptsAnyImageName == nil)
        #expect(request.instructions == nil)
        #expect(request.schedule == nil)
        #expect(!request.dryRun)
        #expect(request.trigger == nil)
        #expect(request.dataFolder == nil)
        #expect(request.home == nil)
        #expect(try self.request("--new", "--screenshots-only").acceptsAnyImageName == false)
        #expect(try self.request("--new", "--min-confidence", "0").minimumConfidence == 0)
        #expect(try self.request("--new", "--min-confidence=1").minimumConfidence == 1)
        #expect(try self.request("--new", "--uncertain", "review").uncertain == .review)
    }

    @Test("A request for a run is one that organizes; the rest change the task or ask about it")
    func isRun() throws {
        for run in [["--file", "a.png"], ["--watch"], ["--new"], ["--existing"]] {
            #expect(try OrganizeRequest(Arguments(run, options: OrganizeRequest.options)).isRun)
        }
        for other in ["--enable", "--disable", "--status", "--runs"] {
            #expect(try !request(other).isRun)
        }
    }

    @Test("A run was started by what the launch agent or the app said, or else the watcher or a person")
    func startedBy() throws {
        #expect(try request("--watch").startedBy == .watch)
        #expect(try request("--new").startedBy == .manual)
        #expect(try request("--existing").startedBy == .manual)
        #expect(try request("--file", "a.png").startedBy == .manual)
        #expect(try request("--new", "--started-by", "schedule").startedBy == .schedule)
        #expect(try request("--watch", "--started-by", "app").startedBy == .app)
        #expect(try request("--new", "--started-by", "watch").startedBy == .watch)
        #expect(try request("--watch", "--started-by", "manual").startedBy == .manual)
    }

    // MARK: - Mistakes

    static let mistakes: [([String], String)] = [
        (
            [],
            "Say what to do: --file, --watch, --new, --existing, --enable, --disable, --status, --runs."
        ),
        (["--dry-run"], "Say what to do: --file, --watch, --new, --existing, --enable, --disable, --status, --runs."),
        (["--file", "a.png", "--watch"], "--file and --watch cannot be given together."),
        (["--existing", "--new"], "--new and --existing cannot be given together."),
        (["--status", "--runs", "--disable"], "--disable and --status cannot be given together."),
        (["--enable", "--new"], "--new and --enable cannot be given together."),
        (["--status", "--model", "org/vision"], "--model cannot be given with --status."),
        (["--runs", "--destination", "x"], "--destination cannot be given with --runs."),
        (["--disable", "--any-name"], "--any-name cannot be given with --disable."),
        (["--disable", "--screenshots-only"], "--screenshots-only cannot be given with --disable."),
        (["--status", "--min-confidence", "0.5"], "--min-confidence cannot be given with --status."),
        (["--status", "--uncertain", "leave"], "--uncertain cannot be given with --status."),
        (["--runs", "--instructions", "x"], "--instructions cannot be given with --runs."),
        (["--disable", "--every", "5"], "--every cannot be given with --disable."),
        (["--status", "--on-save"], "--on-save cannot be given with --status."),
        (["--runs", "--dry-run"], "--dry-run cannot be given with --runs."),
        (["--new", "--min-confidence", "high"], "--min-confidence takes a number from 0 to 1."),
        (["--new", "--min-confidence", "1.5"], "--min-confidence takes a number from 0 to 1."),
        (["--new", "--min-confidence", "-0.1"], "--min-confidence takes a number from 0 to 1."),
        (["--new", "--min-confidence", "nan"], "--min-confidence takes a number from 0 to 1."),
        (["--new", "--uncertain", "delete"], "--uncertain takes review or leave."),
        (["--new", "--uncertain", "Review"], "--uncertain takes review or leave."),
        (["--new", "--any-name", "--screenshots-only"], "--any-name and --screenshots-only cannot be given together."),
        (["--new", "--every", "5"], "--every and --on-save go with --enable."),
        (["--watch", "--on-save"], "--every and --on-save go with --enable."),
        (["--enable", "--every", "5", "--on-save"], "--every and --on-save cannot be given together."),
        (["--enable", "--every", "0"], "--every takes a whole number of minutes, 1 or more."),
        (["--enable", "--every", "-5"], "--every takes a whole number of minutes, 1 or more."),
        (["--enable", "--every", "1.5"], "--every takes a whole number of minutes, 1 or more."),
        (["--enable", "--every", "hourly"], "--every takes a whole number of minutes, 1 or more."),
        (["--watch", "--dry-run"], "--dry-run goes with --file, --new or --existing."),
        (["--enable", "--dry-run"], "--dry-run goes with --file, --new or --existing."),
        (["--new", "--started-by", "cron"], "--started-by takes manual, watch, schedule or app."),
        (["--enable", "--home", "/tmp/home"], "--home cannot be given with --enable."),
        (["--disable", "--home", "/tmp/home"], "--home cannot be given with --disable."),
        (["--new", "Desktop", "Shots"], "Unexpected argument: Shots. Put a path with spaces in quotes."),
        (["--file"], "--file needs a value."),
        (["--new", "--force"], "Unknown option: --force."),
        (["--status=now"], "--status takes no value."),
    ]

    @Test("A mistake is answered with a sentence, the status 2, and nothing is done", arguments: mistakes)
    func mistake(_ arguments: [String], _ sentence: String) async {
        let mac = Home([Models.answer("Receipts", "Coffee Receipt")])
        mac.screenshot()
        mac.scratch.file("work/a.png")

        #expect(await CommandLineTool(mac.environment).run(["organize-screenshot"] + arguments) == 2)

        #expect(mac.terminal.errors == [sentence + " See localagent organize-screenshot --help."])
        #expect(mac.terminal.lines == [])
        #expect(mac.scratch.files() == ["home/Desktop/" + Home.screenshotName, "work/a.png"])
        #expect(mac.launchctl.calls == [])
        #expect(mac.askedFolders == [])
        #expect(await mac.engine.requests.isEmpty)
        #expect(!mac.watcher.isWatching)
    }

    // MARK: - Settings

    private static let paths = OrganizerPaths(home: "/Users/ada")

    @Test("With nothing given the saved settings stand")
    func savedSettingsStand() throws {
        let saved = OrganizerSettings(
            enabled: true,
            watchedFolder: "~/Shots",
            destinationFolder: "/Volumes/Disk/Sorted",
            model: "org/vision",
            modelFolder: "/models",
            minimumConfidence: 0.8,
            uncertain: .leave,
            acceptsAnyImageName: true,
            everyMinutes: 15,
            instructions: "Group by project."
        )
        let settings = try request("--new").settings(over: saved, paths: Self.paths, workingDirectory: "/work")
        #expect(settings == saved)
        #expect(
            try request("--file", "a.png").settings(
                over: OrganizerSettings(),
                paths: Self.paths,
                workingDirectory: "/work"
            )
                == OrganizerSettings()
        )
    }

    @Test("What is given is laid over what was saved, and nothing else changes")
    func givenOverSaved() throws {
        let saved = OrganizerSettings(
            enabled: true,
            watchedFolder: "~/Shots",
            destinationFolder: "~/Sorted",
            model: "org/vision",
            modelFolder: "/models",
            minimumConfidence: 0.8,
            uncertain: .leave,
            acceptsAnyImageName: true,
            everyMinutes: 15,
            instructions: "Group by project."
        )
        let request = try request(
            "--enable",
            "--watch",
            "~/Desktop",
            "--destination",
            "/Volumes/Disk/Sorted",
            "--model",
            "org/other",
            "--min-confidence",
            "0.4",
            "--uncertain",
            "review",
            "--screenshots-only",
            "--instructions",
            "",
            "--on-save"
        )
        let settings = request.settings(over: saved, paths: Self.paths, workingDirectory: "/work")
        #expect(
            settings
                == OrganizerSettings(
                    enabled: true,
                    watchedFolder: "~/Desktop",
                    destinationFolder: "/Volumes/Disk/Sorted",
                    model: "org/other",
                    modelFolder: "/models",
                    minimumConfidence: 0.4,
                    uncertain: .review,
                    acceptsAnyImageName: false,
                    everyMinutes: nil,
                    instructions: ""
                )
        )

        var one = saved
        one.minimumConfidence = 0.5
        #expect(
            try self.request("--new", "--min-confidence", "0.5")
                .settings(over: saved, paths: Self.paths, workingDirectory: "/work") == one
        )
    }

    @Test("--every sets the schedule, --on-save removes it, and neither leaves it")
    func schedule() throws {
        let saved = OrganizerSettings(everyMinutes: 15)
        func minutes(_ arguments: String...) throws -> Int? {
            try OrganizeRequest(Arguments(arguments, options: OrganizeRequest.options))
                .settings(over: saved, paths: Self.paths, workingDirectory: "/work").everyMinutes
        }
        #expect(try minutes("--enable") == 15)
        #expect(try minutes("--enable", "--every", "60") == 60)
        #expect(try minutes("--enable", "--on-save") == nil)
    }

    @Test("An empty --model goes back to the only installed model")
    func noModel() throws {
        let saved = OrganizerSettings(model: "org/vision")
        #expect(
            try request("--new", "--model=").settings(over: saved, paths: Self.paths, workingDirectory: "/work").model
                == nil
        )
        #expect(
            try request("--new", "--model", "").settings(over: saved, paths: Self.paths, workingDirectory: "/work")
                .model
                == nil
        )
    }

    @Test("A folder is written as by hand: absolute, the home folder as ~, a relative one from where the tool started")
    func folders() throws {
        func folders(_ watched: String, _ destination: String, from work: String) throws -> [String] {
            let settings = try request("--new", watched, "--destination", destination)
                .settings(over: OrganizerSettings(), paths: Self.paths, workingDirectory: work)
            return [settings.watchedFolder, settings.destinationFolder]
        }
        // Not absolute: from the folder the tool was started in.
        #expect(try folders("Shots", "Shots/Sorted", from: "/work") == ["/work/Shots", "/work/Shots/Sorted"])
        #expect(try folders(".", "./Sorted", from: "/work") == ["/work", "/work/Sorted"])
        #expect(try folders("../other", "a/../b", from: "/work/here") == ["/work/other", "/work/here/b"])
        // Started inside the home folder, a relative folder is under ~.
        #expect(try folders("Desktop", "Desktop/Sorted", from: "/Users/ada") == ["~/Desktop", "~/Desktop/Sorted"])
        #expect(try folders(".", "Sorted", from: "/Users/ada/Desktop") == ["~/Desktop", "~/Desktop/Sorted"])
        // The home folder, however it was written.
        #expect(try folders("~/Desktop", "~", from: "/work") == ["~/Desktop", "~"])
        #expect(try folders("/Users/ada/Desktop", "/Users/ada", from: "/work") == ["~/Desktop", "~"])
        // Absolute and elsewhere: as it is, without what the path did not need.
        #expect(
            try folders("/Volumes/Disk/Shots/", "/Volumes/Disk/./Sorted", from: "/work")
                == ["/Volumes/Disk/Shots", "/Volumes/Disk/Sorted"]
        )
        // Another user's home is not this one's.
        #expect(
            try folders("/Users/adam/Desktop", "/Users/adam", from: "/work") == ["/Users/adam/Desktop", "/Users/adam"]
        )
    }
}
