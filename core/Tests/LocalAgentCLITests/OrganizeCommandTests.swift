import AppCore
import Foundation
import ImageTestSupport
import Inference
import ScreenshotOrganizer
import Testing

@testable import LocalAgentCLI

@Suite("organize-screenshot: a run by hand")
struct OrganizeCommandTests {
    static let receipt = Models.answer("Receipts", "Coffee Receipt")
    static let shot = Home.screenshotName
    /// The rows under a screenshot filed as the receipt it is.
    static func receiptRows(_ outcome: String, _ destination: String, confidence: String = "0.95") -> [String] {
        [
            "  \(outcome.padding(toLength: 16, withPad: " ", startingAt: 0))\(destination)",
            "  category        Receipts",
            "  name            Coffee Receipt",
            "  confidence      \(confidence)",
            "  reason          A test picture.",
            "  took            0.8 s",
        ]
    }

    // MARK: - --file

    @Test("--file classifies the image, moves it, and prints what the model said and where it went")
    func file() async throws {
        let mac = Home([
            Models.answer(
                "Code and Terminals",
                "Swift Build Error",
                confidence: 0.95,
                reason: "A terminal window shows a failed build."
            )
        ])
        let original = TestImage.file(.png)
        mac.scratch.file("work/shot one.png", original)

        // A path that is not absolute is taken from the folder the tool was started in.
        #expect(await mac.organize("--file", "shot one.png") == 0)

        #expect(
            mac.terminal.lines == [
                "shot one.png",
                "  moved to        ~/Desktop/Screenshots/Code and Terminals/Swift Build Error.png",
                "  category        Code and Terminals",
                "  name            Swift Build Error",
                "  confidence      0.95",
                "  reason          A terminal window shows a failed build.",
                "  took            0.8 s",
                "1 organized.",
            ]
        )
        #expect(mac.terminal.errors == [])
        #expect(mac.filed("Code and Terminals") == ["Swift Build Error.png"])
        #expect(mac.scratch.data("home/Desktop/Screenshots/Code and Terminals/Swift Build Error.png") == original)
        #expect(!mac.scratch.exists("work/shot one.png"))

        // The model was shown the image once, by the app's inference service.
        let requests = await mac.engine.requests
        #expect(requests.count == 1)
        #expect(requests[0].messages.flatMap(\.attachments).count == 1)
        #expect(await mac.engine.loadRequests.map(\.ref.repoID) == ["org/vision"])

        // The run is saved for the app to show.
        let run = try #require(mac.runs.first)
        #expect(mac.runs.count == 1)
        #expect(run.trigger == .manual)
        #expect(run.model == "org/vision")
        #expect(run.endedAt != nil)
        #expect(run.problem == nil)
        #expect(run.items.map(\.outcome) == [.organized])
        #expect(run.items[0].source == "shot one.png")
        #expect(run.items[0].destination == mac.desktop + "/Screenshots/Code and Terminals/Swift Build Error.png")
        // Nothing was set up to run by itself.
        #expect(mac.launchctl.calls == [])
        #expect(!mac.watcher.isWatching)
    }

    @Test("--file takes any image, whatever its name and wherever it is, and may be given more than once")
    func files() async {
        let mac = Home([
            Self.receipt, Models.answer("Receipts", "Coffee Receipt"), Models.answer("Maps", "Route To Work"),
        ])
        mac.scratch.file("work/holiday.jpeg", TestImage.file(.jpeg))
        mac.scratch.file("home/Pictures/IMG_0001.png")
        let elsewhere = mac.scratch.file("elsewhere/map.png")

        #expect(
            await mac.organize("--file", "holiday.jpeg", "--file", "~/Pictures/IMG_0001.png", "--file=" + elsewhere)
                == 0
        )

        #expect(
            mac.terminal.lines.filter { !$0.hasPrefix("  ") } == [
                "holiday.jpeg", "IMG_0001.png", "map.png", "3 organized.",
            ]
        )
        // The extension is the file's own, so the two receipts do not have the same name.
        #expect(mac.filed("Receipts") == ["Coffee Receipt.jpeg", "Coffee Receipt.png"])
        #expect(mac.filed("Maps") == ["Route To Work.png"])
        #expect(mac.scratch.names("work") == [])
        #expect(mac.scratch.names("home/Pictures") == [])
        #expect(mac.scratch.names("elsewhere") == [])
        #expect(mac.runs.count == 1)
        #expect(mac.runs[0].items.count == 3)
    }

    @Test("A name that is taken is never overwritten: the file gets a number")
    func collision() async {
        let mac = Home([Self.receipt, Self.receipt])
        let first = TestImage.file(.png)
        let second = TestImage.file(.jpeg)
        mac.scratch.file("work/a.png", first)
        mac.scratch.file("work/b.png", second)

        #expect(await mac.organize("--file", "a.png") == 0)
        #expect(await mac.organize("--file", "b.png") == 0)

        #expect(mac.filed("Receipts") == ["Coffee Receipt 2.png", "Coffee Receipt.png"])
        #expect(mac.scratch.data("home/Desktop/Screenshots/Receipts/Coffee Receipt.png") == first)
        #expect(mac.scratch.data("home/Desktop/Screenshots/Receipts/Coffee Receipt 2.png") == second)
        #expect(mac.terminal.lines.contains("  moved to        ~/Desktop/Screenshots/Receipts/Coffee Receipt 2.png"))
    }

    @Test("--file returns 1 when a file failed, and the others are still organized")
    func oneFailed() async throws {
        let mac = Home([Self.receipt])
        let notes = Data("These are notes, not a picture.".utf8)
        mac.scratch.file("work/notes.png", notes)
        mac.scratch.file("work/a.png")

        #expect(await mac.organize("--file", "missing.png", "--file", "notes.png", "--file", "a.png") == 1)

        #expect(
            mac.terminal.lines == [
                "missing.png",
                "  failed          It was moved or deleted before it could be organized.",
                "  took            0.0 s",
                "notes.png",
                "  failed          It could not be opened as an image. It may be damaged.",
                "  took            0.8 s",
                "a.png",
            ] + Self.receiptRows("moved to", "~/Desktop/Screenshots/Receipts/Coffee Receipt.png") + [
                "1 organized, 2 failed."
            ]
        )
        #expect(mac.terminal.errors == [])
        // What failed is where it was, as it was.
        #expect(mac.scratch.data("work/notes.png") == notes)
        #expect(mac.scratch.names("work") == ["notes.png"])
        #expect(mac.filed() == ["Receipts"])
        let run = try #require(mac.runs.first)
        #expect(run.items.map(\.outcome) == [.failed, .failed, .organized])
        #expect(run.problem == nil)
    }

    @Test("An answer that cannot be used fails the file, which stays where it is")
    func badAnswer() async throws {
        let mac = Home([.reply("It looks like a receipt to me."), .reply(#"{"category": "../Receipts"}"#)])
        let original = TestImage.file(.png)
        mac.scratch.file("work/a.png", original)

        #expect(await mac.organize("--file", "a.png") == 1)

        let message = try #require(mac.runs.first?.items.first?.message)
        #expect(message.hasPrefix("The model's answer could not be used ("))
        #expect(
            mac.terminal.lines == ["a.png", "  failed          \(message)", "  took            0.8 s", "1 failed."]
        )
        #expect(mac.terminal.errors == [])
        #expect(mac.scratch.data("work/a.png") == original)
        #expect(mac.filed() == [])
        // Asked, and asked once more.
        #expect(await mac.engine.requests.count == 2)
    }

    @Test("A file already in the destination can be organized again")
    func fileInTheDestination() async {
        let mac = Home([Self.receipt])
        mac.scratch.file("home/Desktop/Screenshots/Needs Review/Old Shot.png")

        #expect(await mac.organize("--file", "~/Desktop/Screenshots/Needs Review/Old Shot.png") == 0)

        #expect(mac.terminal.errors == [])
        #expect(mac.filed("Receipts") == ["Coffee Receipt.png"])
        #expect(mac.filed("Needs Review") == [])
    }

    // MARK: - No model

    @Test("With no model that takes images nothing is done, and the run that could not start is saved")
    func noModel() async throws {
        let mac = Home(models: [Models.text()])
        mac.scratch.file("work/a.png")
        let sentence = "No installed model takes images. docs/adding-a-model.md says how to add one."

        #expect(await mac.organize("--file", "a.png") == 1)

        #expect(mac.terminal.errors == [sentence])
        #expect(mac.terminal.lines == [])
        #expect(mac.scratch.exists("work/a.png"))
        #expect(mac.filed() == [])
        #expect(await mac.engine.loadRequests.isEmpty)
        let run = try #require(mac.runs.first)
        #expect(run.problem == sentence)
        #expect(run.items == [])
        #expect(run.repeats == 1)

        // The same again is the same record, counted up.
        #expect(await mac.organize("--file", "a.png") == 1)
        #expect(mac.runs.count == 1)
        #expect(mac.runs[0].repeats == 2)
    }

    @Test("With more than one model that takes images, one is chosen with --model, by name or by its last part")
    func chooseModel() async throws {
        let mac = Home(
            [Self.receipt, Self.receipt],
            models: [Models.vision(), Models.vision("org/other"), Models.text()]
        )
        mac.scratch.file("work/a.png")
        mac.scratch.file("work/b.png")

        #expect(await mac.organize("--file", "a.png") == 1)
        #expect(
            mac.terminal.errors
                == [
                    "Choose a model in the Tasks window, or with --model. "
                        + "Installed models that take images: org/vision, org/other."
                ]
        )
        #expect(mac.scratch.exists("work/a.png"))

        mac.clock.advance(by: 60)
        #expect(await mac.organize("--file", "a.png", "--model", "Other") == 0)
        #expect(await mac.organize("--file", "b.png", "--model=org/vision") == 0)
        #expect(await mac.engine.requestModels.map(\.repoID) == ["org/other", "org/vision"])
        #expect(mac.runs.map(\.model) == ["org/vision", "org/other", nil])

        #expect(await mac.organize("--file", "b.png", "--model", "org/text") == 1)
        #expect(
            mac.terminal.errors.last
                == "org/text cannot take images. Installed models that take images: org/vision, org/other."
        )
        #expect(await mac.organize("--file", "b.png", "--model", "org/absent") == 1)
        #expect(
            mac.terminal.errors.last
                == "org/absent is not installed. Installed models that take images: org/vision, org/other."
        )
    }

    // MARK: - --dry-run

    @Test("--dry-run prints where each file would go, and nothing is moved, made or saved")
    func dryRun() async {
        let mac = Home([Self.receipt, Self.receipt])
        mac.screenshot()
        mac.scratch.file("work/a.png")
        let before = mac.scratch.files()

        #expect(await mac.organize("--existing", "--dry-run") == 0)
        #expect(await mac.organize("--file", "a.png", "--dry-run") == 0)

        #expect(
            mac.terminal.lines
                == [Self.shot] + Self.receiptRows("would move to", "~/Desktop/Screenshots/Receipts/Coffee Receipt.png")
                + ["1 would be moved. A dry run: nothing was moved.", "a.png"]
                + Self.receiptRows("would move to", "~/Desktop/Screenshots/Receipts/Coffee Receipt.png")
                + ["1 would be moved. A dry run: nothing was moved."]
        )
        #expect(mac.terminal.errors == [])
        // No category folder, no record of the files, no run: only what was there before.
        #expect(mac.scratch.files() == before)
        #expect(mac.scratch.names("home") == ["Desktop"])
        #expect(mac.scratch.names("home/Desktop") == [Self.shot])
        #expect(mac.runs == [])
    }

    @Test("A dry run that could not start is said and is not saved")
    func dryRunWithNoModel() async {
        let mac = Home(models: [])
        mac.screenshot()

        #expect(await mac.organize("--existing", "--dry-run") == 1)
        #expect(await mac.organize("--new", "Nowhere", "--dry-run") == 1)

        #expect(
            mac.terminal.errors == [
                "No installed model takes images. docs/adding-a-model.md says how to add one.",
                "\(mac.work)/Nowhere could not be read. Check that the folder exists.",
            ]
        )
        #expect(mac.terminal.lines == [])
        #expect(mac.scratch.names("home") == ["Desktop"])
        #expect(mac.runs == [])
    }

    @Test("A dry run that would fail a file returns 1")
    func dryRunFailure() async {
        let mac = Home()
        mac.scratch.file("work/notes.png", Data("notes".utf8))
        #expect(await mac.organize("--file", "notes.png", "--dry-run") == 1)
        #expect(mac.terminal.lines.last == "1 failed. A dry run: nothing was moved.")
        #expect(mac.runs == [])
    }

    // MARK: - --new and --existing

    @Test("--new takes what was saved since the folder was first looked at, and --existing what was there before")
    func newAndExisting() async throws {
        let mac = Home([Self.receipt, Models.answer("Maps", "Route To Work")])
        // There before the folder was ever watched.
        mac.screenshot("Screenshot 2025-11-02 at 08.00.00.png", created: ManualClock.start.addingTimeInterval(-3600))

        #expect(await mac.organize("--new") == 0)
        #expect(
            mac.terminal.lines == [
                "No new screenshots in ~/Desktop. --existing takes the ones that were already there."
            ]
        )
        // Nothing to do is not a run, and loads no model.
        #expect(mac.runs == [])
        #expect(mac.askedFolders == [])
        #expect(await mac.engine.loadRequests.isEmpty)

        mac.screenshot()
        #expect(await mac.organize("--new") == 0)
        #expect(
            Array(mac.terminal.lines.dropFirst())
                == [Self.shot] + Self.receiptRows("moved to", "~/Desktop/Screenshots/Receipts/Coffee Receipt.png")
                + ["1 organized."]
        )
        #expect(mac.scratch.names("home/Desktop") == ["Screenshot 2025-11-02 at 08.00.00.png", "Screenshots"])

        #expect(await mac.organize("--new") == 0)
        #expect(
            mac.terminal.lines.last
                == "No new screenshots in ~/Desktop. --existing takes the ones that were already there."
        )

        #expect(await mac.organize("--existing") == 0)
        #expect(mac.terminal.lines.last == "1 organized.")
        #expect(mac.filed("Maps") == ["Route To Work.png"])
        #expect(mac.scratch.names("home/Desktop") == ["Screenshots"])

        #expect(await mac.organize("--existing") == 0)
        #expect(mac.terminal.lines.last == "No screenshots to organize in ~/Desktop.")
        #expect(mac.terminal.errors == [])
        #expect(mac.runs.count == 2)
        #expect(mac.runs.allSatisfy { $0.trigger == .manual })
    }

    @Test("Only likely screenshots are taken from a folder, unless --any-name says every image")
    func anyName() async {
        let mac = Home([Self.receipt, Models.answer("Holidays", "Beach At Sunset")])
        mac.screenshot()
        mac.scratch.file("home/Desktop/holiday.png")
        mac.scratch.file("home/Desktop/notes.txt", Data("notes".utf8))

        #expect(await mac.organize("--existing") == 0)
        #expect(mac.scratch.names("home/Desktop") == ["Screenshots", "holiday.png", "notes.txt"])

        #expect(await mac.organize("--existing", "--any-name") == 0)
        #expect(mac.scratch.names("home/Desktop") == ["Screenshots", "notes.txt"])
        #expect(mac.filed("Holidays") == ["Beach At Sunset.png"])
    }

    @Test("A folder named with the action is the one looked in, from where the tool was started")
    func namedFolder() async {
        let mac = Home([Self.receipt])
        mac.scratch.file("work/Shots/" + Self.shot)
        mac.screenshot("Screenshot 2026-12-19 at 11.00.00.png")

        #expect(await mac.organize("--existing", "Shots", "--destination", "Shots/Sorted") == 0)

        #expect(
            mac.terminal.lines
                == [Self.shot] + Self.receiptRows("moved to", "\(mac.work)/Shots/Sorted/Receipts/Coffee Receipt.png")
                + ["1 organized."]
        )
        #expect(mac.scratch.names("work/Shots") == ["Sorted"])
        // The Desktop was not looked in.
        #expect(mac.scratch.names("home/Desktop") == ["Screenshot 2026-12-19 at 11.00.00.png"])

        #expect(await mac.organize("--existing=Shots") == 0)
        #expect(mac.terminal.lines.last == "No screenshots to organize in \(mac.work)/Shots.")
    }

    @Test("A folder that is not there cannot be looked in, and the run that could not start is saved")
    func missingFolder() async throws {
        let mac = Home()
        #expect(await mac.organize("--existing", "~/Nowhere", "--started-by", "app") == 1)
        let sentence = "\(mac.home)/Nowhere could not be read. Check that the folder exists."
        #expect(mac.terminal.errors == [sentence])
        #expect(mac.terminal.lines == [])
        let run = try #require(mac.runs.first)
        #expect(run.problem == sentence)
        #expect(run.trigger == .app)
    }

    // MARK: - Settings

    @Test("With nothing saved and nothing given the defaults apply: an uncertain screenshot goes to Needs Review")
    func defaults() async {
        let mac = Home([Models.answer("Receipts", "Coffee Receipt", confidence: 0.59)])
        mac.screenshot()

        #expect(await mac.organize("--existing") == 0)

        // Under its own name: the model's guess at one is not put on the file.
        #expect(
            mac.terminal.lines
                == [Self.shot]
                + Self.receiptRows(
                    "needs review",
                    "~/Desktop/Screenshots/Needs Review/\(Self.shot)",
                    confidence: "0.59"
                )
                + ["1 to review."]
        )
        #expect(mac.filed() == ["Needs Review"])
        #expect(mac.filed("Needs Review") == [Self.shot])
    }

    @Test("What was saved is used when nothing is given, and what is given is used over it for that command only")
    func precedence() async throws {
        let mac = Home([Self.receipt, Self.receipt, Self.receipt])
        let saved = OrganizerSettings(
            destinationFolder: "~/Sorted",
            model: "org/vision",
            modelFolder: "/models/extra",
            minimumConfidence: 0.99,
            uncertain: .leave,
            instructions: "Group by project."
        )
        try mac.task().save(saved)
        mac.scratch.file("work/a.png")
        mac.scratch.file("work/b.png")

        // Saved: the answer's 0.95 is below 0.99, and an uncertain screenshot is left.
        #expect(await mac.organize("--file", "a.png") == 0)
        #expect(
            mac.terminal.lines == [
                "a.png",
                "  left            where it is: the model was not sure",
                "  category        Receipts",
                "  name            Coffee Receipt",
                "  confidence      0.95",
                "  reason          A test picture.",
                "  took            0.8 s",
                "1 left where it was.",
            ]
        )
        #expect(mac.scratch.exists("work/a.png"))
        // The model is looked for where it was found when it was saved.
        #expect(mac.askedFolders == ["/models/extra"])
        let instructed = await mac.engine.requests[0].messages.map(\.content).joined(separator: "\n")
        #expect(instructed.contains("Group by project."))

        // Given: over what was saved.
        #expect(await mac.organize("--file", "a.png", "--uncertain", "review") == 0)
        #expect(mac.scratch.names("home/Sorted/Needs Review") == ["a.png"])

        #expect(
            await mac.organize(
                "--file",
                "b.png",
                "--min-confidence",
                "0.9",
                "--destination",
                "Elsewhere",
                "--instructions",
                "By colour."
            ) == 0
        )
        #expect(mac.scratch.names("work/Elsewhere/Receipts") == ["Coffee Receipt.png"])
        let requests = await mac.engine.requests
        let last = requests[2].messages.map(\.content).joined(separator: "\n")
        #expect(last.contains("By colour."))
        #expect(!last.contains("Group by project."))

        // Only --enable saves what was given.
        #expect(try mac.task().settings() == saved)
    }

    @Test("--data-folder says where the task's settings and runs are, in place of the app's data folder")
    func dataFolder() async throws {
        let mac = Home([Self.receipt, Self.receipt])
        mac.scratch.file("work/a.png")
        mac.scratch.file("work/b.png")
        let elsewhere = mac.task(dataFolder: mac.work + "/data")
        try elsewhere.save(OrganizerSettings(destinationFolder: "~/Sorted"))

        // From where the tool was started.
        #expect(await mac.organize("--file", "a.png", "--data-folder", "data") == 0)
        #expect(mac.scratch.names("home/Sorted/Receipts") == ["Coffee Receipt.png"])
        #expect(elsewhere.runs.runs().count == 1)
        #expect(mac.runs == [])
        #expect(!mac.scratch.exists("home/Library"))

        // From the home folder.
        #expect(await mac.organize("--file", "b.png", "--data-folder", "~/data") == 0)
        #expect(mac.task(dataFolder: mac.home + "/data").runs.runs().count == 1)
        #expect(mac.filed("Receipts") == ["Coffee Receipt.png"])

        #expect(await mac.organize("--runs", "--data-folder=data") == 0)
        #expect(mac.terminal.lines.last == "    took            0.8 s")
        #expect(await mac.organize("--runs") == 0)
        #expect(mac.terminal.lines.last == "No runs yet.")
    }

    @Test("--home says what ~ stands for: the folders and the data folder follow it, and launchd is left alone")
    func ownHome() async throws {
        let mac = Home([Self.receipt])
        // A home of a test's own, as the packaged app's tests give the tool, with a
        // screenshot on its Desktop. The one on the user's Desktop must stay.
        mac.scratch.file("other home/Desktop/" + Home.screenshotName)
        let users = mac.screenshot()

        #expect(await mac.organize("--existing", "--home", "../other home") == 0)
        #expect(mac.scratch.names("other home/Desktop/Screenshots/Receipts") == ["Coffee Receipt.png"])
        #expect(mac.scratch.names("other home/Desktop") == ["Screenshots"])
        #expect(mac.terminal.lines.contains("  moved to        ~/Desktop/Screenshots/Receipts/Coffee Receipt.png"))
        // The run is in that home's data folder, and nothing of the user's was touched.
        #expect(mac.scratch.names("other home/Library/Application Support/LocalAgent Electron") == ["tasks"])
        #expect(FileManager.default.fileExists(atPath: users))
        #expect(mac.filed() == [])
        #expect(mac.runs == [])
        #expect(!mac.scratch.exists("home/Library"))

        // The launch agent is the user's own, under one name whatever the home: a tool
        // told to look elsewhere neither loads one over it nor unloads it.
        for action in ["--enable", "--disable"] {
            #expect(await mac.organize(action, "--home", mac.scratch.path + "/other home") == 2)
        }
        #expect(
            mac.terminal.errors == [
                "--home cannot be given with --enable. See localagent organize-screenshot --help.",
                "--home cannot be given with --disable. See localagent organize-screenshot --help.",
            ]
        )
        #expect(mac.launchctl.calls == [])
        #expect(!mac.scratch.exists("other home/Library/LaunchAgents"))
        #expect(!mac.scratch.exists("home/Library"))
    }

    // MARK: - Settings that cannot be used

    @Test("A settings file that cannot be read stops a run, which is saved as one that could not start")
    func unreadableSettings() async throws {
        let mac = Home([Self.receipt])
        let paths = mac.paths
        mac.scratch.file("work/a.png")
        mac.screenshot()
        try FileManager.default.createDirectory(atPath: paths.taskFolder, withIntermediateDirectories: true)
        try Data("{ not the settings".utf8).write(to: URL(fileURLWithPath: paths.settingsFile))
        let sentence = "\(paths.settingsFile) cannot be read as the organizer's settings. Fix or delete it."

        #expect(await mac.organize("--file", "a.png") == 1)
        #expect(mac.terminal.errors == [sentence])
        #expect(mac.terminal.lines == [])
        #expect(mac.scratch.exists("work/a.png"))
        var run = try #require(mac.runs.first)
        #expect(mac.runs.count == 1)
        #expect(run.problem == sentence)
        #expect(run.trigger == .manual)
        #expect(run.items == [])
        #expect(run.endedAt != nil)

        // What started the run is in its record, and the same again is counted up.
        mac.clock.advance(by: 300)
        #expect(await mac.organize("--new", "--started-by", "schedule") == 1)
        mac.clock.advance(by: 300)
        #expect(await mac.organize("--new", "--started-by", "schedule") == 1)
        #expect(mac.runs.count == 2)
        run = try #require(mac.runs.first)
        #expect(run.trigger == .schedule)
        #expect(run.repeats == 2)

        mac.clock.advance(by: 300)
        #expect(await mac.organize("--existing") == 1)
        mac.clock.advance(by: 300)
        #expect(await mac.organize("--watch") == 1)
        #expect(mac.runs.map(\.trigger) == [.watch, .manual, .schedule, .manual])
        #expect(!mac.watcher.isWatching)
        #expect(mac.watcher.stops == 0)

        #expect(mac.terminal.errors == Array(repeating: sentence, count: 5))
        #expect(mac.terminal.lines == [])
        #expect(mac.scratch.names("home/Desktop") == [Self.shot])
        #expect(await mac.engine.requests.isEmpty)
        #expect(mac.askedFolders == [])
    }

    @Test("A settings file that cannot be read stops a dry run and a question too, and neither is saved as a run")
    func unreadableSettingsOutsideARun() async throws {
        let mac = Home()
        let paths = mac.paths
        mac.scratch.file("work/a.png")
        try FileManager.default.createDirectory(atPath: paths.taskFolder, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: URL(fileURLWithPath: paths.settingsFile))
        let sentence = "\(paths.settingsFile) cannot be read as the organizer's settings. Fix or delete it."

        #expect(await mac.organize("--file", "a.png", "--dry-run") == 1)
        #expect(await mac.organize("--existing", "--dry-run") == 1)
        #expect(await mac.organize("--status") == 1)
        #expect(await mac.organize("--runs") == 1)
        #expect(await mac.organize("--enable") == 1)
        #expect(await mac.organize("--disable") == 1)

        #expect(mac.terminal.errors == Array(repeating: sentence, count: 6))
        #expect(mac.terminal.lines == [])
        #expect(mac.runs == [])
        #expect(
            mac.scratch.names("home/Library/Application Support/LocalAgent Electron/tasks/screenshot-organizer") == [
                "settings.json"
            ]
        )
        #expect(!mac.scratch.exists("home/Library/LaunchAgents"))
    }

    @Test("A watched folder inside the destination is refused, and the run that could not start is saved")
    func watchedInsideDestination() async throws {
        let mac = Home()
        mac.scratch.folder("home/Desktop/Screenshots/Inbox")
        let sentence =
            "The watched folder cannot be inside the destination folder: "
            + "a screenshot filed there would be organized again."

        #expect(await mac.organize("--existing", "~/Desktop/Screenshots/Inbox") == 1)
        #expect(await mac.organize("--new", "Inbox", "--destination", ".") == 1)

        #expect(mac.terminal.errors == [sentence, sentence])
        #expect(mac.terminal.lines == [])
        #expect(mac.runs.count == 1)
        #expect(mac.runs[0].problem == sentence)
        #expect(mac.runs[0].repeats == 2)
    }
}
