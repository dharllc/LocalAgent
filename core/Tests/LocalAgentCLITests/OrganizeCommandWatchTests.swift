import Foundation
import ScreenshotOrganizer
import Testing

@testable import LocalAgentCLI

@Suite("organize-screenshot --watch")
struct OrganizeCommandWatchTests {
    static let receipt = Models.answer("Receipts", "Coffee Receipt")
    static let shot = Home.screenshotName
    static let started =
        "Watching ~/Desktop for new screenshots, and filing them in ~/Desktop/Screenshots. Stop with Control-C."
    static let model = "Model: org/vision. It runs on this Mac; nothing is sent anywhere."

    /// How many screenshots the watcher has said the end of.
    private func finished(_ mac: Home) -> Int {
        mac.terminal.lines.count { $0.hasPrefix("          took") }
    }

    @Test(
        "The watcher says what it watches and the model it will use, each screenshot with the time, and that it stopped"
    )
    func watch() async throws {
        let mac = Home([Self.receipt, Self.receipt])
        mac.screenshot()

        let watching = Task { await mac.organize("--watch") }
        await eventually { finished(mac) == 1 }
        #expect(mac.watcher.isWatching)
        #expect(mac.watcher.folders == [URL(fileURLWithPath: mac.desktop, isDirectory: true)])

        // A minute later another is saved, and the folder is seen to change.
        mac.clock.advance(by: 60)
        mac.screenshot("Screenshot 2026-12-19 at 10.16.30.png")
        mac.watcher.change()
        await eventually { finished(mac) == 2 }
        // A change with nothing new in it says nothing.
        mac.watcher.change()

        watching.cancel()
        #expect(await watching.value == 0)

        #expect(
            mac.terminal.lines == [
                Self.started,
                Self.model,
                "03:04:05  \(Self.shot)",
                "          moved to        ~/Desktop/Screenshots/Receipts/Coffee Receipt.png",
                "          category        Receipts",
                "          name            Coffee Receipt",
                "          confidence      0.95",
                "          reason          A test picture.",
                "          took            0.8 s",
                "03:05:05  Screenshot 2026-12-19 at 10.16.30.png",
                "          moved to        ~/Desktop/Screenshots/Receipts/Coffee Receipt 2.png",
                "          category        Receipts",
                "          name            Coffee Receipt",
                "          confidence      0.95",
                "          reason          A test picture.",
                "          took            0.8 s",
                "Stopped watching.",
            ]
        )
        #expect(mac.terminal.errors == [])
        #expect(mac.filed("Receipts") == ["Coffee Receipt 2.png", "Coffee Receipt.png"])
        #expect(mac.scratch.names("home/Desktop") == ["Screenshots"])
        // The watcher was let go of.
        #expect(!mac.watcher.isWatching)
        #expect(mac.watcher.stops == 1)
        // Each batch is a run of its own, started by the watcher.
        #expect(mac.runs.count == 2)
        #expect(mac.runs.allSatisfy { $0.trigger == .watch && $0.model == "org/vision" && $0.endedAt != nil })
        #expect(mac.launchctl.calls == [])
    }

    @Test("What was in the folder before it was first watched is left alone")
    func leavesWhatWasThere() async {
        let mac = Home([Self.receipt])
        mac.screenshot("Screenshot 2025-11-02 at 08.00.00.png", created: ManualClock.start.addingTimeInterval(-3600))

        let watching = Task { await mac.organize("--watch") }
        await eventually { mac.terminal.lines.count == 2 }
        mac.screenshot()
        mac.watcher.change()
        await eventually { finished(mac) == 1 }
        watching.cancel()
        #expect(await watching.value == 0)

        #expect(mac.scratch.names("home/Desktop") == ["Screenshot 2025-11-02 at 08.00.00.png", "Screenshots"])
        #expect(
            mac.terminal.lines.filter { !$0.hasPrefix("   ") } == [
                Self.started, Self.model, "03:04:05  \(Self.shot)", "Stopped watching.",
            ]
        )
    }

    @Test("A screenshot that could not be classified is said with why, stays where it is, and the watcher goes on")
    func failure() async throws {
        let mac = Home([.reply("I cannot tell."), .reply("Still cannot."), Self.receipt])
        // The wait before the file is tried again does not end by itself.
        mac.clock.hold(from: .seconds(1))
        let path = mac.screenshot()
        let original = try #require(FileManager.default.contents(atPath: path))

        let watching = Task { await mac.organize("--watch") }
        await eventually { finished(mac) == 1 && mac.clock.held == 1 }

        let message = try #require(mac.runs.first?.items.first?.message)
        #expect(message.hasPrefix("The model's answer could not be used ("))
        #expect(
            mac.terminal.lines == [
                Self.started,
                Self.model,
                "03:04:05  \(Self.shot)",
                "          failed          \(message)",
                "          took            0.8 s",
            ]
        )
        #expect(mac.scratch.data("home/Desktop/" + Self.shot) == original)
        #expect(mac.filed() == [])

        // The next screenshot is organized all the same.
        mac.screenshot("Screenshot 2026-12-19 at 10.16.30.png")
        mac.watcher.change()
        await eventually { finished(mac) == 2 }
        watching.cancel()
        #expect(await watching.value == 0)

        #expect(mac.terminal.lines.last == "Stopped watching.")
        #expect(
            mac.terminal.lines.contains("          moved to        ~/Desktop/Screenshots/Receipts/Coffee Receipt.png")
        )
        #expect(mac.terminal.errors == [])
        #expect(mac.scratch.names("home/Desktop") == [Self.shot, "Screenshots"])
        #expect(mac.watcher.stops == 1)
        #expect(mac.clock.held == 0)
    }

    @Test("With no model to use the watcher says so at once and goes on watching")
    func noModel() async throws {
        let mac = Home(models: [Models.text()])
        let sentence = "No installed model takes images. docs/adding-a-model.md says how to add one."
        mac.screenshot()

        // Said once at the start, and once by the run that found a screenshot it could not classify.
        let watching = Task { await mac.organize("--watch") }
        await eventually { mac.terminal.errors.count == 2 }
        #expect(mac.watcher.isWatching)
        #expect(mac.terminal.lines == [Self.started])

        // It is still watching: the next change is another run, which ends the same way.
        mac.watcher.change()
        await eventually { mac.terminal.errors.count == 3 }
        watching.cancel()
        #expect(await watching.value == 0)

        #expect(mac.terminal.errors == [sentence, sentence, sentence])
        #expect(mac.terminal.lines == [Self.started, "Stopped watching."])
        // The screenshot stays where it is, and the run says why, once for both times.
        #expect(mac.scratch.names("home/Desktop") == [Self.shot])
        #expect(mac.runs.count == 1)
        let run = try #require(mac.runs.first)
        #expect(run.problem == sentence)
        #expect(run.trigger == .watch)
        #expect(run.repeats == 2)
        #expect(mac.watcher.stops == 1)
        #expect(await mac.engine.loadRequests.isEmpty)
    }

    @Test("The folder, the destination and the model given are the ones used, and said")
    func options() async throws {
        let mac = Home([Self.receipt], models: [Models.vision(), Models.vision("org/other")])
        mac.scratch.file("work/Shots/" + Self.shot)
        try mac.task().save(OrganizerSettings(model: "org/vision", modelFolder: "/models/extra"))

        let watching = Task {
            await mac.organize(
                "--watch",
                "Shots",
                "--destination",
                "~/Sorted",
                "--model",
                "other",
                "--started-by",
                "app"
            )
        }
        await eventually { finished(mac) == 1 }
        watching.cancel()
        #expect(await watching.value == 0)

        #expect(
            Array(mac.terminal.lines.prefix(4)) == [
                "Watching \(mac.work)/Shots for new screenshots, and filing them in ~/Sorted. Stop with Control-C.",
                "Model: org/other. It runs on this Mac; nothing is sent anywhere.",
                "03:04:05  \(Self.shot)",
                "          moved to        ~/Sorted/Receipts/Coffee Receipt.png",
            ]
        )
        #expect(mac.watcher.folders == [URL(fileURLWithPath: mac.work + "/Shots", isDirectory: true)])
        #expect(mac.scratch.names("home/Sorted/Receipts") == ["Coffee Receipt.png"])
        // The model is looked for where the saved one was found, at the start and for the run.
        #expect(mac.askedFolders == ["/models/extra", "/models/extra"])
        #expect(await mac.engine.requestModels.map(\.repoID) == ["org/other"])
        // The watcher's runs are the watcher's, whatever started the watcher.
        #expect(mac.runs.map(\.trigger) == [.watch])
        // Nothing given was saved.
        #expect(try mac.task().settings() == OrganizerSettings(model: "org/vision", modelFolder: "/models/extra"))
    }

    @Test("Settings changed while it watches are the ones the next screenshot is organized with")
    func settingsChanged() async throws {
        let mac = Home([Self.receipt, Self.receipt, Self.receipt])
        try mac.task().save(OrganizerSettings())
        mac.screenshot()

        let watching = Task { await mac.organize("--watch", "--started-by", "watch") }
        await eventually { finished(mac) == 1 }
        #expect(mac.filed("Receipts") == ["Coffee Receipt.png"])

        // The destination is changed in the app. Nothing happens until a screenshot is
        // saved; then the watcher begins again and files it in the new place.
        try mac.task().save(OrganizerSettings(destinationFolder: "~/Sorted"))
        mac.screenshot("Screenshot 2026-12-19 at 10.16.30.png")
        mac.watcher.change()
        await eventually { finished(mac) == 2 }
        #expect(mac.scratch.names("home/Sorted/Receipts") == ["Coffee Receipt.png"])
        #expect(mac.filed("Receipts") == ["Coffee Receipt.png"])

        // A settings file that cannot be read just now does not stop it: it goes on with
        // the settings it has.
        try Data("{".utf8).write(to: URL(fileURLWithPath: mac.paths.settingsFile))
        mac.screenshot("Screenshot 2026-12-19 at 10.17.30.png")
        mac.watcher.change()
        await eventually { finished(mac) == 3 }
        #expect(mac.scratch.names("home/Sorted/Receipts") == ["Coffee Receipt 2.png", "Coffee Receipt.png"])

        watching.cancel()
        #expect(await watching.value == 0)
        let moved = "Watching ~/Desktop for new screenshots, and filing them in ~/Sorted. Stop with Control-C."
        #expect(
            mac.terminal.lines.filter { !$0.hasPrefix("   ") && !$0.hasPrefix("03:") } == [
                Self.started, Self.model, "The settings were changed.", moved, Self.model, "Stopped watching.",
            ]
        )
        #expect(mac.terminal.errors == [])
        // Each time it began it watched anew, and let go of the watch before.
        #expect(mac.watcher.stops == 2)
        #expect(!mac.watcher.isWatching)
        #expect(mac.runs.count == 3)
    }

    @Test("Settings changed into ones that cannot be used end the watcher with the reason, for launchd to try again")
    func settingsChangedToUnusable() async throws {
        let mac = Home([Self.receipt])
        try mac.task().save(OrganizerSettings())
        let watching = Task { await mac.organize("--watch") }
        await eventually { mac.terminal.lines.count == 2 }

        // The watched folder is now inside the destination.
        try mac.task().save(OrganizerSettings(destinationFolder: "~"))
        mac.screenshot()
        mac.watcher.change()
        #expect(await watching.value == 1)
        #expect(
            mac.terminal.errors == [
                "The watched folder cannot be inside the destination folder: "
                    + "a screenshot filed there would be organized again."
            ]
        )
        #expect(mac.terminal.lines == [Self.started, Self.model, "The settings were changed."])
        #expect(mac.scratch.names("home/Desktop") == [Self.shot])
        #expect(mac.runs.map(\.problem) == mac.terminal.errors)
        #expect(mac.watcher.stops == 1)
    }

    @Test("A folder that is not there is said, and the watcher goes on until it is stopped")
    func missingFolder() async throws {
        let mac = Home()
        let watching = Task { await mac.organize("--watch", "~/Nowhere") }
        await eventually { mac.terminal.errors.count == 1 }
        watching.cancel()
        #expect(await watching.value == 0)

        #expect(mac.terminal.errors == ["\(mac.home)/Nowhere could not be read. Check that the folder exists."])
        #expect(
            mac.terminal.lines == [
                "Watching ~/Nowhere for new screenshots, and filing them in ~/Desktop/Screenshots. "
                    + "Stop with Control-C.",
                Self.model,
                "Stopped watching.",
            ]
        )
        #expect(mac.runs.count == 1)
        #expect(mac.watcher.stops == 1)
    }

    @Test("A watcher stopped before it began says that it stopped, and organizes nothing")
    func stoppedAtOnce() async {
        let mac = Home([Self.receipt])
        mac.screenshot()
        let watching = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await mac.organize("--watch")
        }
        #expect(await watching.value == 0)
        #expect(mac.terminal.lines.first == Self.started)
        #expect(mac.terminal.lines.last == "Stopped watching.")
        #expect(mac.watcher.stops == 1)
    }
}
