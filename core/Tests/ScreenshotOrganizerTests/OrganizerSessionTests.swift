import Foundation
import Synchronization
import Testing

@testable import ScreenshotOrganizer

@Suite("Running the organizer and saving each run")
struct OrganizerSessionTests {
    let library = Library()
    let events = EventLog()

    static let route = Classification(
        category: "Maps and Routes",
        filename: "Portland Family Route",
        confidence: 0.92,
        reason: "A map."
    )
    static let receipt = Classification(
        category: "Receipts",
        filename: "Grocery Total",
        confidence: 0.8,
        reason: "A receipt."
    )

    private var clock: ManualClock { library.clock }

    private func session(
        _ classifier: ScriptedClassifier,
        organizer: ScreenshotOrganizer? = nil,
        report: (@Sendable (OrganizerSession.Event) -> Void)? = nil
    ) -> OrganizerSession {
        OrganizerSession(
            organizer: organizer ?? library.organizer(),
            runs: library.runs,
            makeClassifier: { () async throws(OrganizeFailure) in (classifier, "org/vision") },
            report: report ?? events.report
        )
    }

    /// A session whose model cannot be used.
    private func unavailable(_ reason: String = "No installed model takes images.") -> OrganizerSession {
        OrganizerSession(
            organizer: library.organizer(),
            runs: library.runs,
            makeClassifier: { () async throws(OrganizeFailure) in throw .modelUnavailable(reason) },
            report: events.report
        )
    }

    // MARK: - The files a person named

    @Test("The files named are organized in order, and the run says what became of each")
    func organizesFiles() async throws {
        let first = library.screenshot("Screenshot first.png")
        let second = library.screenshot("Screenshot second.png")
        let classifier = ScriptedClassifier([.success(Self.route), .success(Self.receipt)])

        let run = await session(classifier).organize(files: [first, second], trigger: .manual, dryRun: false)

        #expect(run.task == "screenshot-organizer")
        #expect(run.trigger == .manual)
        #expect(run.model == "org/vision")
        #expect(run.problem == nil)
        #expect(run.startedAt == ManualClock.start)
        #expect(try #require(run.endedAt) > run.startedAt)
        #expect(run.items.map(\.source) == ["Screenshot first.png", "Screenshot second.png"])
        #expect(run.items.map(\.outcome) == [.organized, .organized])
        #expect(run.items.map(\.category) == ["Maps and Routes", "Receipts"])
        #expect(library.filed("Receipts") == ["Grocery Total.png"])
        #expect(
            events.events == [
                .detected("Screenshot first.png"), .finished(run.items[0]), .detected("Screenshot second.png"),
                .finished(run.items[1]),
            ]
        )

        let saved = library.runs.runs()
        #expect(saved.count == 1)
        #expect(saved[0].id == run.id)
        #expect(saved[0].items == run.items)
        #expect(saved[0].endedAt != nil)
    }

    @Test("The run is saved as it goes, so one cut short still says what it had done")
    func savedProgressively() async {
        let first = library.screenshot("Screenshot first.png")
        let second = library.screenshot("Screenshot second.png")
        let runs = library.runs
        let seen = Mutex<[String]>([])
        let session = session(ScriptedClassifier([.success(Self.route), .success(Self.receipt)])) { event in
            let saved = runs.latest()
            let state = "\(saved?.items.count ?? -1) saved, \(saved?.endedAt == nil ? "under way" : "ended")"
            seen.withLock { $0.append(state) }
        }

        _ = await session.organize(files: [first, second], trigger: .manual, dryRun: false)

        #expect(
            seen.withLock { $0 } == [
                "0 saved, under way", "0 saved, under way", "1 saved, under way", "1 saved, under way",
            ]
        )
        #expect(runs.latest()?.items.count == 2)
    }

    @Test("A dry run says where each file would go, and is not saved")
    func dryRun() async {
        let source = library.screenshot()
        let run = await session(ScriptedClassifier([.success(Self.route)])).organize(
            files: [source],
            trigger: .manual,
            dryRun: true
        )

        #expect(run.items.map(\.outcome) == [.planned])
        #expect(run.endedAt != nil)
        #expect(FileManager.default.fileExists(atPath: source))
        #expect(!library.scratch.exists("data"))
        #expect(events.events.count == 2)
    }

    @Test("A session says nothing to no one unless it is told whom to tell")
    func silentByDefault() async {
        let source = library.screenshot()
        let classifier = ScriptedClassifier([.success(Self.route)])
        let session = OrganizerSession(
            organizer: library.organizer(),
            runs: library.runs,
            makeClassifier: { () async throws(OrganizeFailure) in (classifier, "org/vision") }
        )
        let run = await session.organize(files: [source], trigger: .app, dryRun: false)
        #expect(run.items.map(\.outcome) == [.organized])
        #expect(run.trigger == .app)
    }

    @Test("A run that was stopped takes up no further file")
    func stopped() async {
        let source = library.screenshot()
        let session = session(ScriptedClassifier([.success(Self.route)]))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await session.organize(files: [source], trigger: .manual, dryRun: false)
        }
        let run = await task.value

        #expect(run.items.isEmpty)
        #expect(run.endedAt != nil)
        #expect(FileManager.default.fileExists(atPath: source))
        #expect(library.runs.runs().count == 1)
    }

    // MARK: - No model

    @Test("With no model to use, the run says why and touches nothing")
    func modelUnavailable() async {
        let source = library.screenshot()
        let run = await unavailable().organize(files: [source], trigger: .watch, dryRun: false)

        #expect(run.problem == "No installed model takes images.")
        #expect(run.items.isEmpty)
        #expect(run.model == nil)
        #expect(run.endedAt != nil)
        #expect(events.events == [.problem("No installed model takes images.")])
        #expect(FileManager.default.fileExists(atPath: source))
        #expect(library.runs.runs().map(\.id) == [run.id])
    }

    @Test("The same failure again counts the one record up, so a schedule does not fill the list")
    func repeatedFailure() async {
        let source = library.screenshot()
        let first = await unavailable().organize(files: [source], trigger: .schedule, dryRun: false)
        clock.advance(by: 300)
        let second = await unavailable().organize(files: [source], trigger: .schedule, dryRun: false)
        clock.advance(by: 300)
        let third = await unavailable().organize(files: [source], trigger: .schedule, dryRun: false)

        #expect(second.id == first.id)
        #expect(third.repeats == 3)
        #expect(third.endedAt == ManualClock.start.addingTimeInterval(600))
        #expect(library.runs.runs().count == 1)
        #expect(library.runs.latest()?.repeats == 3)

        // Another reason is another record.
        let other = await unavailable("Choose a model with --model.").organize(
            files: [source],
            trigger: .schedule,
            dryRun: false
        )
        #expect(other.repeats == 1)
        #expect(library.runs.runs().count == 2)
    }

    @Test("A dry run with no model says why and saves nothing")
    func dryRunWithoutModel() async {
        let run = await unavailable().organize(files: [library.screenshot()], trigger: .manual, dryRun: true)
        #expect(run.problem == "No installed model takes images.")
        #expect(!library.scratch.exists("data"))
    }

    // MARK: - A pass over the folder

    @Test("A pass with nothing to do is not a run, and loads no model")
    func nothingToDo() async {
        let run = await unavailable().pass(.new, trigger: .schedule, dryRun: false)
        #expect(run == nil)
        #expect(library.runs.runs().isEmpty)
        #expect(events.events.isEmpty)
    }

    @Test("The first pass over what is new starts the watch, and takes nothing that was there before")
    func firstPassStartsTheWatch() async {
        library.screenshot("Screenshot before.png", created: clock.now.addingTimeInterval(-60))
        let session = session(ScriptedClassifier([.success(Self.route)]))

        #expect(await session.pass(.new, trigger: .schedule, dryRun: false) == nil)
        #expect(library.state.read().since == [library.watched: ManualClock.start])

        library.screenshot("Screenshot after.png")
        let run = await session.pass(.new, trigger: .schedule, dryRun: false)
        #expect(run?.trigger == .schedule)
        #expect(run?.items.map(\.source) == ["Screenshot after.png"])
        #expect(run?.items.map(\.outcome) == [.organized])
        #expect(library.scratch.exists("Desktop/Screenshot before.png"))
        #expect(library.runs.runs().count == 1)
    }

    @Test("A dry pass, and a pass over what exists, do not start the watch")
    func doesNotStartTheWatch() async {
        library.screenshot("Screenshot before.png", created: clock.now.addingTimeInterval(-60))
        let session = session(ScriptedClassifier([.success(Self.route)]))

        #expect(await session.pass(.new, trigger: .manual, dryRun: true) == nil)
        let planned = await session.pass(.existing, trigger: .manual, dryRun: true)
        #expect(planned?.items.map(\.outcome) == [.planned])
        #expect(!library.scratch.exists("data"))

        let run = await session.pass(.existing, trigger: .manual, dryRun: false)
        #expect(run?.items.map(\.outcome) == [.organized])
        #expect(library.state.read().since.isEmpty)
    }

    @Test("A watched folder that cannot be read is a run that says so")
    func folderUnreadable() async throws {
        try FileManager.default.removeItem(atPath: library.watched)
        let session = session(ScriptedClassifier([.success(Self.route)]))

        let run = await session.pass(.new, trigger: .watch, dryRun: false)
        let problem = "\(library.watched) could not be read. Check that the folder exists."
        #expect(run?.problem == problem)
        #expect(run?.trigger == .watch)
        #expect(events.events == [.problem(problem)])
        #expect(library.runs.latest()?.problem == problem)

        let dry = await session.pass(.existing, trigger: .manual, dryRun: true)
        #expect(dry?.problem == problem)
        #expect(library.runs.runs().count == 1)
    }

    // MARK: - Watching

    @Test("The watcher makes one pass at the start and one for every change, until it is stopped")
    func watches() async throws {
        let organizer = library.organizer()
        try organizer.markWatched(reset: false)
        library.screenshot("Screenshot first.png")
        let watcher = FakeWatcher()
        let session = session(ScriptedClassifier([.success(Self.route), .success(Self.receipt)]), organizer: organizer)
        let library = library

        let task = Task { await session.watch(with: watcher) }
        // What arrived while nothing watched is taken at the start.
        await eventually { library.filed("Maps and Routes") == ["Portland Family Route.png"] }
        #expect(watcher.folders == [URL(fileURLWithPath: library.watched, isDirectory: true)])
        #expect(events.events.first == .watching)

        library.screenshot("Screenshot second.png")
        watcher.change()
        await eventually { library.filed("Receipts") == ["Grocery Total.png"] }
        #expect(watcher.isWatching)

        task.cancel()
        // Stopped, and not because the settings changed.
        #expect(await task.value == false)
        #expect(watcher.stops == 1)
        #expect(!watcher.isWatching)
        #expect(events.outcomes == [.organized, .organized])
        let runs = library.runs.runs()
        #expect(runs.map(\.trigger) == [.watch, .watch])
        #expect(runs.map(\.items.count) == [1, 1])
    }

    @Test("Before every pass the watcher asks whether its settings are still the saved ones, and ends when not")
    func endsWhenTheSettingsChanged() async throws {
        let organizer = library.organizer()
        try organizer.markWatched(reset: false)
        library.screenshot("Screenshot first.png")
        let watcher = FakeWatcher()
        let session = session(ScriptedClassifier([.success(Self.route)]), organizer: organizer)
        let library = library
        let current = Mutex(true)
        let asked = Mutex(0)

        let task = Task {
            await session.watch(with: watcher) {
                asked.withLock { $0 += 1 }
                return current.withLock { $0 }
            }
        }
        await eventually { library.filed("Maps and Routes") == ["Portland Family Route.png"] }
        #expect(asked.withLock { $0 } == 1)

        // The settings were changed, and then a screenshot is saved: it is left for
        // whoever starts the watcher again, with the settings as they are now.
        current.withLock { $0 = false }
        library.screenshot("Screenshot second.png")
        watcher.change()
        #expect(await task.value == true)
        #expect(library.scratch.exists("Desktop/Screenshot second.png"))
        #expect(watcher.stops == 1)
        #expect(!watcher.isWatching)
        #expect(library.runs.runs().count == 1)
    }

    @Test("A change with nothing new in it is not a run")
    func quietChange() async throws {
        let watcher = FakeWatcher()
        let session = session(ScriptedClassifier([.success(Self.route)]))
        let library = library

        let task = Task { await session.watch(with: watcher) }
        await eventually { library.state.read().since[library.watched] != nil }
        library.screenshot("Holiday.png")
        watcher.change()
        library.screenshot("Screenshot new.png")
        watcher.change()
        await eventually { library.filed("Maps and Routes") == ["Portland Family Route.png"] }
        task.cancel()
        await task.value

        #expect(library.runs.runs().count == 1)
        #expect(library.scratch.exists("Desktop/Holiday.png"))
    }

    @Test("A file that failed is tried again when its wait is over, without a change in the folder")
    func retriesByItself() async throws {
        let organizer = library.organizer()
        try organizer.markWatched(reset: false)
        library.screenshot()
        let classifier = ScriptedClassifier([.failure(.malformedAnswer(.empty)), .success(Self.route)])
        let watcher = FakeWatcher()
        let session = session(classifier, organizer: organizer)
        let library = library

        let task = Task { await session.watch(with: watcher) }
        await eventually { library.filed("Maps and Routes") == ["Portland Family Route.png"] }
        task.cancel()
        await task.value

        // The wait of half a minute was slept on the clock the organizer was given.
        #expect(clock.slept.contains { $0 > .seconds(28) && $0 <= .seconds(30) })
        #expect(classifier.calls.count == 2)
        #expect(events.outcomes == [.failed, .organized])
        #expect(library.runs.runs().count == 2)
    }

    @Test("A change while a failed file waits makes a pass at once, and the file still waits its time")
    func changeWhileWaiting() async throws {
        let organizer = library.organizer()
        try organizer.markWatched(reset: false)
        library.screenshot()
        let classifier = ScriptedClassifier(failing: .malformedAnswer(.empty))
        let watcher = FakeWatcher()
        let session = session(classifier, organizer: organizer)
        let clock = clock
        // The waits for a file to settle pass; the wait to try again is held.
        clock.hold(from: .seconds(1))

        let task = Task { await session.watch(with: watcher) }
        await eventually { clock.held == 1 }
        #expect(classifier.calls.count == 1)

        watcher.change()
        await eventually { clock.slept.count { $0 >= .seconds(1) } == 2 && clock.held == 1 }
        // The file was not due, so the model was not asked again.
        #expect(classifier.calls.count == 1)

        task.cancel()
        await task.value
        await eventually { clock.held == 0 }
        #expect(watcher.stops == 1)
        #expect(library.runs.runs().count == 1)
    }
}
