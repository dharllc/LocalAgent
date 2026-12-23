import Foundation
import ScreenshotOrganizer
import Testing

@testable import LocalAgentCLI

@Suite("organize-screenshot: the task that runs by itself")
struct OrganizeCommandTaskTests {
    static let receipt = Models.answer("Receipts", "Coffee Receipt")
    static let service = "gui/501/com.dharllc.LocalAgent.screenshot-organizer"
    static let launchctl = "/bin/launchctl"

    private func definition(_ mac: Home) throws -> [String: Any] {
        let data = try #require(FileManager.default.contents(atPath: mac.paths.launchAgentFile))
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    // MARK: - --enable

    @Test("--enable chooses the model, saves the settings given, installs the launch agent and says how things stand")
    func enable() async throws {
        let mac = Home()
        mac.launchctl.answer(
            "print",
            status: 0,
            output: "\tstate = running\n\tprogram = localagent-cli\n\tpid = 4242\n"
        )

        #expect(await mac.organize("--enable", "--min-confidence", "0.8", "--instructions", "Group by project.") == 0)

        #expect(
            mac.terminal.lines == [
                "The screenshot organizer now runs by itself.",
                "  by itself       on",
                "  launch agent    loaded, running (process 4242)",
                "  watched         ~/Desktop",
                "  destination     ~/Desktop/Screenshots",
                "  model           org/vision",
                "  runs            as each screenshot is saved",
                "  uncertain       below 0.8 confidence: moved to \"Needs Review\"",
                "  takes           likely macOS screenshots",
                "  instructions    Group by project.",
                "  handled         nothing yet",
                "  last run        none",
            ]
        )
        #expect(mac.terminal.errors == [])
        // The model is written down with the folder it is in, for a run started by launchd.
        #expect(
            try mac.task().settings()
                == OrganizerSettings(
                    enabled: true,
                    model: "org/vision",
                    modelFolder: Models.folder,
                    minimumConfidence: 0.8,
                    instructions: "Group by project."
                )
        )
        #expect(mac.askedFolders == [nil])

        // The agent starts the tool as a watcher, in the user's own launchd session.
        let definition = try definition(mac)
        #expect(definition["ProgramArguments"] as? [String] == [mac.executable, "organize-screenshot", "--watch"])
        #expect(definition["Label"] as? String == "com.dharllc.LocalAgent.screenshot-organizer")
        #expect(definition["StartInterval"] == nil)
        #expect(
            mac.launchctl.calls == [
                [Self.launchctl, "bootout", Self.service],
                [Self.launchctl, "bootstrap", "gui/501", mac.paths.launchAgentFile],
                [Self.launchctl, "print", Self.service],
            ]
        )
        // No model was loaded, and no run was made.
        #expect(await mac.engine.loadRequests.isEmpty)
        #expect(mac.runs == [])
    }

    @Test("--enable with --every runs on a schedule, and --watch names the folder")
    func enableOnASchedule() async throws {
        let mac = Home(models: [Models.vision(), Models.vision("org/other", folder: "/models/extra")])
        mac.scratch.folder("work/Shots")
        mac.launchctl.answer("print", status: 0, output: "state = waiting\n")

        #expect(
            await mac.organize(
                "--enable",
                "--watch",
                "Shots",
                "--every",
                "15",
                "--model",
                "other",
                "--destination",
                "~/Sorted",
                "--uncertain",
                "leave",
                "--any-name",
                "--data-folder",
                "data"
            ) == 0
        )

        #expect(
            mac.terminal.lines == [
                "The screenshot organizer now runs by itself.",
                "  by itself       on",
                "  launch agent    loaded, waiting for its next run",
                "  watched         \(mac.work)/Shots",
                "  destination     ~/Sorted",
                "  model           org/other",
                "  runs            every 15 minutes",
                "  uncertain       below 0.6 confidence: left where it is",
                "  takes           every image",
                "  instructions    none",
                "  handled         nothing yet",
                "  last run        none",
            ]
        )
        let saved = try mac.task(dataFolder: mac.work + "/data").settings()
        #expect(
            saved
                == OrganizerSettings(
                    enabled: true,
                    watchedFolder: mac.work + "/Shots",
                    destinationFolder: "~/Sorted",
                    model: "org/other",
                    modelFolder: "/models/extra",
                    uncertain: .leave,
                    acceptsAnyImageName: true,
                    everyMinutes: 15
                )
        )
        // The settings are in the data folder named, and the agent is told where that is.
        #expect(!mac.scratch.exists("home/Library/Application Support"))
        let definition = try definition(mac)
        #expect(
            definition["ProgramArguments"] as? [String] == [
                mac.executable, "organize-screenshot", "--new", "--started-by", "schedule", "--data-folder",
                mac.work + "/data",
            ]
        )
        #expect(definition["StartInterval"] as? Int == 900)
    }

    @Test("--enable again keeps what was saved, changes what is given, and looks for the model where it was found")
    func enableAgain() async throws {
        let mac = Home()
        #expect(
            await mac.organize("--enable", "--every", "60", "--any-name", "--instructions", "Group by project.") == 0
        )
        #expect(await mac.organize("--enable", "--on-save", "--screenshots-only", "--min-confidence", "0.7") == 0)

        #expect(
            try mac.task().settings()
                == OrganizerSettings(
                    enabled: true,
                    model: "org/vision",
                    modelFolder: Models.folder,
                    minimumConfidence: 0.7,
                    instructions: "Group by project."
                )
        )
        #expect(mac.askedFolders == [nil, Models.folder])
        #expect(
            try definition(mac)["ProgramArguments"] as? [String] == [mac.executable, "organize-screenshot", "--watch"]
        )
        // The print answers with nothing here, which is a loaded agent that is not running.
        #expect(mac.terminal.lines.filter { $0.hasPrefix("  launch agent") }.count == 2)
        #expect(mac.terminal.lines.last == "  last run        none")
    }

    @Test("--enable counts screenshots as new from now: what is on the Desktop already is left alone")
    func enableLeavesWhatIsThere() async {
        let mac = Home([Self.receipt])
        mac.screenshot("Screenshot 2025-11-02 at 08.00.00.png", created: ManualClock.start.addingTimeInterval(-3600))
        #expect(await mac.organize("--enable") == 0)
        #expect(await mac.organize("--new", "--started-by", "watch") == 0)
        #expect(
            mac.terminal.lines.last
                == "No new screenshots in ~/Desktop. --existing takes the ones that were already there."
        )
        #expect(mac.scratch.names("home/Desktop") == ["Screenshot 2025-11-02 at 08.00.00.png"])
    }

    @Test("--enable refuses when no model can be used, and nothing is saved or installed")
    func enableWithNoModel() async {
        let none = Home(models: [Models.text()])
        #expect(await none.organize("--enable") == 1)
        #expect(
            none.terminal.errors == ["No installed model takes images. docs/adding-a-model.md says how to add one."]
        )

        let two = Home(models: [Models.vision(), Models.vision("org/other")])
        #expect(await two.organize("--enable") == 1)
        #expect(
            two.terminal.errors == [
                "Choose a model in the Tasks window, or with --model. "
                    + "Installed models that take images: org/vision, org/other."
            ]
        )
        #expect(await two.organize("--enable", "--model", "org/absent") == 1)
        #expect(
            two.terminal.errors.last
                == "org/absent is not installed. Installed models that take images: org/vision, org/other."
        )

        for mac in [none, two] {
            #expect(mac.terminal.lines == [])
            #expect(mac.scratch.files() == [])
            #expect(mac.launchctl.calls == [])
        }
    }

    @Test("--enable refuses a watched folder that is not there")
    func enableWithNoFolder() async {
        let mac = Home()
        #expect(await mac.organize("--enable", "--watch", "~/Nowhere") == 1)
        #expect(mac.terminal.errors == ["The watched folder, ~/Nowhere, is not a folder."])
        #expect(mac.terminal.lines == [])
        #expect(mac.scratch.files() == [])
        #expect(mac.launchctl.calls == [])
    }

    @Test("When launchd does not take the agent the task is saved as not running by itself")
    func enableNotLoaded() async throws {
        let mac = Home()
        mac.launchctl.answer(
            "bootstrap",
            status: 5,
            output: "Bootstrap failed: 5: Input/output error\nTry again as root.\n"
        )

        #expect(await mac.organize("--enable", "--every", "5") == 1)

        #expect(
            mac.terminal.errors == [
                "launchctl could not load the launch agent: Bootstrap failed: 5: Input/output error"
            ]
        )
        #expect(mac.terminal.lines == [])
        let saved = try mac.task().settings()
        #expect(!saved.enabled)
        #expect(saved.everyMinutes == 5)
        #expect(saved.model == "org/vision")
        // Changing the task is not a run.
        #expect(mac.runs == [])
    }

    // MARK: - --disable

    @Test("--disable removes the launch agent and keeps the settings and the runs")
    func disable() async throws {
        let mac = Home([Self.receipt])
        mac.scratch.file("work/a.png")
        #expect(await mac.organize("--enable", "--min-confidence", "0.8") == 0)
        #expect(await mac.organize("--file", "a.png") == 0)
        #expect(mac.scratch.exists("home/Library/LaunchAgents/com.dharllc.LocalAgent.screenshot-organizer.plist"))

        #expect(await mac.organize("--disable") == 0)

        #expect(
            mac.terminal.lines.last
                == "The screenshot organizer no longer runs by itself. Its settings and runs are kept."
        )
        #expect(mac.terminal.errors == [])
        #expect(mac.scratch.names("home/Library/LaunchAgents") == [])
        #expect(mac.launchctl.calls.last == [Self.launchctl, "bootout", Self.service])
        #expect(
            try mac.task().settings()
                == OrganizerSettings(
                    enabled: false,
                    model: "org/vision",
                    modelFolder: Models.folder,
                    minimumConfidence: 0.8
                )
        )
        #expect(mac.runs.count == 1)

        #expect(await mac.organize("--status") == 0)
        #expect(
            Array(mac.terminal.lines.suffix(11)) == [
                "  by itself       off",
                "  launch agent    not installed",
                "  watched         ~/Desktop",
                "  destination     ~/Desktop/Screenshots",
                "  model           org/vision",
                "  runs            as each screenshot is saved",
                "  uncertain       below 0.8 confidence: moved to \"Needs Review\"",
                "  takes           likely macOS screenshots",
                "  instructions    none",
                "  handled         1 organized",
                "  last run        2026-01-02 03:04, by hand: 1 organized.",
            ]
        )
    }

    @Test("--disable with nothing to disable is done all the same")
    func disableWhenOff() async throws {
        let mac = Home()
        #expect(await mac.organize("--disable") == 0)
        #expect(
            mac.terminal.lines == ["The screenshot organizer no longer runs by itself. Its settings and runs are kept."]
        )
        #expect(try mac.task().settings() == OrganizerSettings())
        #expect(mac.launchctl.subcommands == ["bootout"])
    }

    // MARK: - --status

    @Test("--status with nothing set up shows the defaults, and changes nothing")
    func statusOfNothing() async {
        let mac = Home()
        #expect(await mac.organize("--status") == 0)
        #expect(
            mac.terminal.lines == [
                "  by itself       off",
                "  launch agent    not installed",
                "  watched         ~/Desktop",
                "  destination     ~/Desktop/Screenshots",
                "  model           none chosen: the only installed model that takes images is used",
                "  runs            as each screenshot is saved",
                "  uncertain       below 0.6 confidence: moved to \"Needs Review\"",
                "  takes           likely macOS screenshots",
                "  instructions    none",
                "  handled         nothing yet",
                "  last run        none",
            ]
        )
        #expect(mac.terminal.errors == [])
        #expect(mac.scratch.files() == [])
        #expect(mac.launchctl.calls == [])
        #expect(mac.askedFolders == [])
    }

    @Test("--status says what launchd says of the agent, how many files were handled each way, and the last run")
    func status() async throws {
        let mac = Home([
            Self.receipt, Models.answer("Maps", "Route To Work", confidence: 0.2), .reply("?"), .reply("?"),
        ])
        for name in ["a.png", "b.png", "c.png"] { mac.scratch.file("work/" + name) }
        #expect(await mac.organize("--enable", "--every", "5") == 0)
        mac.clock.advance(by: 3600)
        #expect(await mac.organize("--file", "a.png", "--file", "b.png", "--file", "c.png", "--started-by", "app") == 1)

        // launchd does not have the agent: it was written, and will start at the next login.
        mac.launchctl.answer("print", status: 113, output: "Could not find service.")
        #expect(await mac.organize("--status") == 0)
        #expect(
            Array(mac.terminal.lines.suffix(11)) == [
                "  by itself       on",
                "  launch agent    installed, not loaded: it starts at the next login",
                "  watched         ~/Desktop",
                "  destination     ~/Desktop/Screenshots",
                "  model           org/vision",
                "  runs            every 5 minutes",
                "  uncertain       below 0.6 confidence: moved to \"Needs Review\"",
                "  takes           likely macOS screenshots",
                "  instructions    none",
                "  handled         1 organized, 1 to review, 1 failed",
                "  last run        2026-01-02 04:04, from the app: 1 organized, 1 to review, 1 failed.",
            ]
        )

        mac.launchctl.answer("print", status: 0, output: "state = running\n")
        #expect(await mac.organize("--status") == 0)
        #expect(mac.terminal.lines.suffix(10).first == "  launch agent    loaded, running")
        #expect(mac.terminal.errors == [])
    }

    // MARK: - --runs

    @Test("--runs with none says so")
    func noRuns() async {
        let mac = Home()
        #expect(await mac.organize("--runs") == 0)
        #expect(mac.terminal.lines == ["No runs yet."])
        #expect(mac.terminal.errors == [])
        #expect(mac.scratch.files() == [])
    }

    @Test("--runs shows the runs, newest first, with what became of each screenshot")
    func runs() async {
        let mac = Home([Self.receipt], models: [Models.vision()])
        mac.scratch.file("work/a.png")
        mac.scratch.file("work/notes.png", Data("notes".utf8))
        #expect(await mac.organize("--file", "a.png", "--file", "notes.png") == 1)
        mac.clock.advance(by: 86_400)
        #expect(await mac.organize("--existing", "~/Nowhere", "--started-by", "schedule") == 1)
        mac.clock.advance(by: 300)
        #expect(await mac.organize("--existing", "~/Nowhere", "--started-by", "schedule") == 1)
        let before = mac.terminal.lines.count

        #expect(await mac.organize("--runs") == 0)

        #expect(
            Array(mac.terminal.lines.dropFirst(before)) == [
                "2026-01-03 03:04  on schedule  \(mac.home)/Nowhere could not be read. "
                    + "Check that the folder exists. (2 times in a row)",
                "2026-01-02 03:04  by hand  1 organized, 1 failed.",
                "  a.png",
                "    moved to        ~/Desktop/Screenshots/Receipts/Coffee Receipt.png",
                "    category        Receipts",
                "    name            Coffee Receipt",
                "    confidence      0.95",
                "    reason          A test picture.",
                "    took            0.8 s",
                "  notes.png",
                "    failed          It could not be opened as an image. It may be damaged.",
                "    took            0.8 s",
            ]
        )
    }

    @Test("--runs shows the last ten")
    func lastTen() async {
        let mac = Home()
        #expect(OrganizeCommand.shownRuns == 10)
        let store = mac.task().runs
        for minute in 0..<12 {
            var run = TaskRun(
                task: ScreenshotOrganizerTask.identifier,
                trigger: .schedule,
                startedAt: ManualClock.start.addingTimeInterval(Double(minute) * 60)
            )
            run.endedAt = run.startedAt
            store.save(run)
        }

        #expect(await mac.organize("--runs") == 0)

        #expect(mac.terminal.lines.count == 10)
        #expect(mac.terminal.lines.first == "2026-01-02 03:15  on schedule  Nothing was organized.")
        #expect(mac.terminal.lines.last == "2026-01-02 03:06  on schedule  Nothing was organized.")
    }
}
