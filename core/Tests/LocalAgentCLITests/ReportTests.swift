import Foundation
import ScreenshotOrganizer
import Testing

@testable import LocalAgentCLI

@Suite("How runs and the task are written out")
struct ReportTests {
    static let paths = OrganizerPaths(home: "/Users/ada")
    static let greenwich = TimeZone(secondsFromGMT: 0)!
    /// The second of January 2026, at 03:04:05 in Greenwich.
    static let moment = Date(timeIntervalSince1970: 1_767_323_045)

    let report = Report(paths: paths, timeZone: greenwich)

    private func item(_ outcome: TaskRun.Item.Outcome, destination: String? = nil) -> TaskRun.Item {
        var item = TaskRun.Item(source: "Screenshot 2026-12-19 at 10.15.30.png", outcome: outcome)
        item.category = "Code and Terminals"
        item.name = "Swift Build Error"
        item.confidence = 0.954
        item.reason = "A terminal window shows a failed build."
        item.destination = destination
        item.seconds = 14.46
        return item
    }

    private func run(_ items: [TaskRun.Item] = [], trigger: TaskRun.Trigger = .manual) -> TaskRun {
        TaskRun(task: ScreenshotOrganizerTask.identifier, trigger: trigger, startedAt: Self.moment, items: items)
    }

    // MARK: - Times

    @Test("The time of day is written in the time zone given")
    func clockTime() {
        #expect(report.clockTime(Self.moment) == "03:04:05")
        let india = Report(paths: Self.paths, timeZone: TimeZone(secondsFromGMT: 19_800)!)
        #expect(india.clockTime(Self.moment) == "08:34:05")
        // The day turns with the zone.
        let hawaii = Report(paths: Self.paths, timeZone: TimeZone(secondsFromGMT: -36_000)!)
        #expect(hawaii.line(lastRun: run()) == "  last run        2026-01-01 17:04, by hand: Nothing was organized.")
    }

    // MARK: - One screenshot

    @Test("A screenshot that was moved is written as rows under its name: where to, and what the model said")
    func organized() {
        let item = item(
            .organized,
            destination: "/Users/ada/Desktop/Screenshots/Code and Terminals/Swift Build Error.png"
        )
        #expect(
            report.details(of: item) == [
                "  moved to        ~/Desktop/Screenshots/Code and Terminals/Swift Build Error.png",
                "  category        Code and Terminals",
                "  name            Swift Build Error",
                "  confidence      0.95",
                "  reason          A terminal window shows a failed build.",
                "  took            14.5 s",
            ]
        )
    }

    @Test("The first row is the outcome")
    func outcomes() {
        let review = item(.review, destination: "/Users/ada/Desktop/Screenshots/Needs Review/Shot.png")
        #expect(report.details(of: review)[0] == "  needs review    ~/Desktop/Screenshots/Needs Review/Shot.png")

        // A destination outside the home folder is written whole.
        let planned = item(.planned, destination: "/Volumes/Disk/Sorted/Receipts/Coffee.png")
        #expect(report.details(of: planned)[0] == "  would move to   /Volumes/Disk/Sorted/Receipts/Coffee.png")

        let left = item(.left)
        #expect(report.details(of: left)[0] == "  left            where it is: the model was not sure")
        #expect(report.details(of: left).count == 6)

        var failed = TaskRun.Item(source: "Shot.png", outcome: .failed)
        failed.message = "It could not be opened as an image. It may be damaged."
        failed.seconds = 0
        #expect(
            report.details(of: failed) == [
                "  failed          It could not be opened as an image. It may be damaged.",
                "  took            0.0 s",
            ]
        )
    }

    @Test("What else there is to say is a note, and a failure's reason is not said twice")
    func note() {
        var item = item(.organized, destination: "/Volumes/Disk/Sorted/Receipts/Coffee.png")
        item.message = "It was copied to the destination's volume, but the original could not be removed."
        let rows = report.details(of: item)
        #expect(rows.count == 7)
        #expect(
            rows[5]
                == "  note            It was copied to the destination's volume, but the original could not be removed."
        )

        // A failure after the model answered keeps the answer's rows, and has no note.
        item.outcome = .failed
        item.destination = nil
        item.message = "It could not be moved (Permission denied)."
        #expect(
            report.details(of: item) == [
                "  failed          It could not be moved (Permission denied).",
                "  category        Code and Terminals",
                "  name            Swift Build Error",
                "  confidence      0.95",
                "  reason          A terminal window shows a failed build.",
                "  took            14.5 s",
            ]
        )
    }

    @Test("A row with nothing to say is left out")
    func emptyRows() {
        var item = TaskRun.Item(source: "Shot.png", outcome: .organized)
        #expect(report.details(of: item) == [])
        item.reason = ""
        item.category = ""
        item.message = ""
        item.confidence = 1
        #expect(report.details(of: item) == ["  confidence      1.00"])
        item.outcome = .failed
        #expect(report.details(of: item) == ["  confidence      1.00"])
    }

    @Test("The rows are set in as far as asked: under a time for the watcher, under a run for the list")
    func indent() {
        let item = item(.left)
        #expect(report.details(of: item, indent: 10)[1] == "          category        Code and Terminals")
        #expect(report.details(of: item, indent: 4)[1] == "    category        Code and Terminals")
        #expect(report.details(of: item, indent: 0)[1] == "category        Code and Terminals")
    }

    // MARK: - One run

    @Test("A run is summed up by how many ended each way, in one order")
    func summary() {
        #expect(report.summary(of: run()) == "Nothing was organized.")
        #expect(report.summary(of: run([item(.organized)])) == "1 organized.")
        #expect(report.summary(of: run([item(.planned), item(.planned)])) == "2 would be moved.")
        let mixed = run([item(.failed), item(.left), item(.organized), item(.review), item(.organized), item(.planned)])
        #expect(
            report.summary(of: mixed) == "2 organized, 1 to review, 1 left where it was, 1 would be moved, 1 failed."
        )
    }

    @Test("A run that could do nothing is summed up by why, and how many times in a row")
    func problem() {
        var run = run([item(.organized)])
        run.problem = "No installed model takes images."
        #expect(report.summary(of: run) == "No installed model takes images.")
        run.repeats = 2
        #expect(report.summary(of: run) == "No installed model takes images. (2 times in a row)")
        run.repeats = 37
        #expect(report.summary(of: run) == "No installed model takes images. (37 times in a row)")
    }

    @Test("A saved run is its start, what started it and its summary, then each screenshot")
    func runLines() {
        var failed = TaskRun.Item(source: "Broken.png", outcome: .failed)
        failed.message = "It could not be opened as an image. It may be damaged."
        let run = run(
            [
                item(
                    .organized,
                    destination: "/Users/ada/Desktop/Screenshots/Code and Terminals/Swift Build Error.png"
                ), failed,
            ],
            trigger: .schedule
        )
        #expect(
            report.lines(for: run) == [
                "2026-01-02 03:04  on schedule  1 organized, 1 failed.",
                "  Screenshot 2026-12-19 at 10.15.30.png",
                "    moved to        ~/Desktop/Screenshots/Code and Terminals/Swift Build Error.png",
                "    category        Code and Terminals",
                "    name            Swift Build Error",
                "    confidence      0.95",
                "    reason          A terminal window shows a failed build.",
                "    took            14.5 s",
                "  Broken.png",
                "    failed          It could not be opened as an image. It may be damaged.",
            ]
        )

        var stopped = self.run(trigger: .watch)
        stopped.problem = "No installed model takes images."
        stopped.repeats = 3
        #expect(
            report.lines(for: stopped) == [
                "2026-01-02 03:04  on save  No installed model takes images. (3 times in a row)"
            ]
        )
    }

    @Test("What started a run is said in words")
    func triggers() {
        #expect(Report.name(of: .manual) == "by hand")
        #expect(Report.name(of: .watch) == "on save")
        #expect(Report.name(of: .schedule) == "on schedule")
        #expect(Report.name(of: .app) == "from the app")
    }

    // MARK: - The task

    @Test("The default settings are written as rows that say what each default means")
    func defaultSettings() {
        #expect(
            report.lines(for: OrganizerSettings()) == [
                "  watched         ~/Desktop",
                "  destination     ~/Desktop/Screenshots",
                "  model           none chosen: the only installed model that takes images is used",
                "  runs            as each screenshot is saved",
                "  uncertain       below 0.6 confidence: moved to \"Needs Review\"",
                "  takes           likely macOS screenshots",
                "  instructions    none",
            ]
        )
    }

    @Test("Settings that were chosen are written as they were chosen")
    func chosenSettings() {
        let settings = OrganizerSettings(
            enabled: true,
            watchedFolder: "/Volumes/Disk/Shots",
            destinationFolder: "~/Sorted",
            model: "org/vision",
            modelFolder: "/models",
            minimumConfidence: 0.85,
            uncertain: .leave,
            acceptsAnyImageName: true,
            everyMinutes: 15,
            instructions: "Group by project."
        )
        #expect(
            report.lines(for: settings) == [
                "  watched         /Volumes/Disk/Shots",
                "  destination     ~/Sorted",
                "  model           org/vision",
                "  runs            every 15 minutes",
                "  uncertain       below 0.85 confidence: left where it is",
                "  takes           every image",
                "  instructions    Group by project.",
            ]
        )
    }

    @Test("Whether the task runs by itself is said with what launchd says of its agent")
    func agent() {
        #expect(
            report.lines(enabled: false, agent: .notInstalled) == [
                "  by itself       off",
                "  launch agent    not installed",
            ]
        )
        #expect(
            report.lines(enabled: true, agent: .notLoaded) == [
                "  by itself       on",
                "  launch agent    installed, not loaded: it starts at the next login",
            ]
        )
        #expect(
            report.lines(enabled: true, agent: .loaded(running: true, pid: 4242))[1]
                == "  launch agent    loaded, running (process 4242)"
        )
        #expect(
            report.lines(enabled: true, agent: .loaded(running: true, pid: nil))[1]
                == "  launch agent    loaded, running"
        )
        #expect(
            report.lines(enabled: true, agent: .loaded(running: false, pid: nil))[1]
                == "  launch agent    loaded, waiting for its next run"
        )
        // A process that is not running has no number worth saying.
        #expect(
            report.lines(enabled: true, agent: .loaded(running: false, pid: 7))[1]
                == "  launch agent    loaded, waiting for its next run"
        )
    }

    @Test("The files remembered are counted each way, in one order")
    func handled() {
        #expect(report.line(handled: [:]) == "  handled         nothing yet")
        #expect(report.line(handled: [.failed: 2]) == "  handled         2 failed")
        #expect(
            report.line(handled: [.failed: 1, .left: 2, .organized: 30, .review: 4])
                == "  handled         30 organized, 4 to review, 2 left where it was, 1 failed"
        )
    }

    @Test("The last run is its start, what started it and its summary")
    func lastRun() {
        #expect(report.line(lastRun: nil) == "  last run        none")
        #expect(
            report.line(lastRun: run([item(.organized), item(.review)], trigger: .app))
                == "  last run        2026-01-02 03:04, from the app: 1 organized, 1 to review."
        )
    }
}
