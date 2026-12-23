import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("The saved runs")
struct TaskRunTests {
    let scratch = Scratch()

    private var store: RunStore { RunStore(folder: scratch.path + "/runs") }

    private func run(at seconds: TimeInterval, trigger: TaskRun.Trigger = .watch) -> TaskRun {
        TaskRun(
            task: ScreenshotOrganizerTask.identifier,
            trigger: trigger,
            startedAt: Date(timeIntervalSince1970: 1_767_323_045 + seconds)
        )
    }

    private func item(_ outcome: TaskRun.Item.Outcome) -> TaskRun.Item {
        TaskRun.Item(source: "Screenshot.png", outcome: outcome)
    }

    @Test("A run counts its screenshots by how they ended")
    func counts() {
        var run = run(at: 0)
        run.items = [item(.organized), item(.organized), item(.review), item(.failed)]
        #expect(run.count(.organized) == 2)
        #expect(run.count(.review) == 1)
        #expect(run.count(.failed) == 1)
        #expect(run.count(.left) == 0)
        #expect(run.count(.planned) == 0)
        #expect(run.repeats == 1)
        #expect(run.endedAt == nil && run.model == nil && run.problem == nil)
    }

    @Test("A run is read back as it was saved, with what became of each screenshot")
    func roundTrip() throws {
        var run = run(at: 0, trigger: .schedule)
        run.model = "org/vision"
        run.endedAt = run.startedAt.addingTimeInterval(12)
        var item = item(.organized)
        item.category = "Maps and Routes"
        item.name = "Portland Family Route"
        item.confidence = 0.92
        item.reason = "A map with a route."
        item.destination = "/d/Maps and Routes/Portland Family Route.png"
        item.message = "A note."
        item.seconds = 6.5
        run.items = [item, self.item(.failed)]
        store.save(run)

        #expect(store.runs() == [run])
        #expect(store.latest() == run)
        #expect(scratch.names("runs") == ["001767323045000-\(run.id.uuidString.lowercased().prefix(8)).json"])
    }

    @Test("Saving a run again replaces what was saved of it")
    func savedOver() {
        var run = run(at: 0)
        store.save(run)
        run.items = [item(.organized)]
        run.endedAt = run.startedAt
        store.save(run)

        #expect(store.runs() == [run])
        #expect(scratch.names("runs").count == 1)
    }

    @Test("A run read back and saved again keeps its one record, though its dates are saved to the second")
    func savedAgainAfterReading() throws {
        store.save(run(at: 0.375))
        var read = try #require(store.latest())
        #expect(read.startedAt == run(at: 0).startedAt)
        read.repeats = 2
        store.save(read)

        #expect(store.runs() == [read])
        #expect(scratch.names("runs").count == 1)
    }

    @Test("Runs are listed newest first, as many as are asked for")
    func newestFirst() {
        let runs = [run(at: 0), run(at: 60), run(at: 3600), run(at: 0.5)]
        runs.forEach(store.save)

        #expect(store.runs().map(\.id) == [runs[2], runs[1], runs[3], runs[0]].map(\.id))
        #expect(store.runs(limit: 2).map(\.id) == [runs[2].id, runs[1].id])
        #expect(store.latest()?.id == runs[2].id)
    }

    @Test("No runs are saved before any is, and none is the latest")
    func empty() {
        #expect(store.runs().isEmpty)
        #expect(store.latest() == nil)
        store.clear()
        #expect(!scratch.exists("runs"))
    }

    @Test("Only the newest runs are kept")
    func keepsTheNewest() {
        #expect(RunStore.kept == 200)
        for number in 0..<(RunStore.kept + 3) { store.save(run(at: TimeInterval(number))) }

        let saved = store.runs()
        #expect(saved.count == RunStore.kept)
        #expect(saved.last?.startedAt == run(at: 3).startedAt)
        #expect(scratch.names("runs").count == RunStore.kept)
    }

    @Test("A file in the folder that is not a run is skipped, and left alone")
    func otherFiles() {
        store.save(run(at: 0))
        scratch.file("runs/999999999999999-damaged.json", Data("not json".utf8))
        scratch.file("runs/.hidden.json", Data("{}".utf8))
        scratch.file("runs/notes.txt", Data("words".utf8))

        #expect(store.runs().count == 1)
        #expect(store.latest() == nil)
        store.clear()
        #expect(scratch.names("runs") == [".hidden.json", "notes.txt"])
    }

    @Test("Clearing removes every run")
    func clear() {
        [run(at: 0), run(at: 1)].forEach(store.save)
        store.clear()
        #expect(store.runs().isEmpty)
        #expect(scratch.names("runs").isEmpty)
    }

    @Test("A run that cannot be saved is not an error")
    func cannotSave() {
        scratch.file("runs", Data())
        store.save(run(at: 0))
        #expect(store.runs().isEmpty)
    }

    @Test("A run that could do nothing is saved with why")
    func failed() {
        let ended = Date(timeIntervalSince1970: 1_767_323_100)
        let saved = store.failed(run(at: 0), "No installed model takes images.", at: ended)

        #expect(saved.problem == "No installed model takes images.")
        #expect(saved.endedAt == ended)
        #expect(saved.repeats == 1)
        #expect(store.runs() == [saved])
    }

    @Test("The same failure again counts the one record up, and adds none")
    func repeats() {
        let first = store.failed(run(at: 0), "No model.", at: Date(timeIntervalSince1970: 1_767_323_100))
        let second = store.failed(run(at: 300), "No model.", at: Date(timeIntervalSince1970: 1_767_323_400))
        let third = store.failed(run(at: 600), "No model.", at: Date(timeIntervalSince1970: 1_767_323_700))

        #expect(second.id == first.id)
        #expect(third.repeats == 3)
        #expect(third.startedAt == first.startedAt)
        #expect(third.endedAt == Date(timeIntervalSince1970: 1_767_323_700))
        #expect(store.runs() == [third])
    }

    @Test("Another failure, another trigger, or a run with screenshots in between starts a new record")
    func doesNotRepeat() {
        store.failed(run(at: 0), "No model.", at: Date(timeIntervalSince1970: 1_767_323_100))
        #expect(store.failed(run(at: 60), "The folder could not be read.", at: .now).repeats == 1)
        #expect(store.failed(run(at: 120), "No model.", at: .now).repeats == 1)
        #expect(store.failed(run(at: 180, trigger: .schedule), "No model.", at: .now).repeats == 1)
        #expect(store.runs().count == 4)

        // A run that handled a screenshot and then met the same problem is not the same run.
        var partial = run(at: 240, trigger: .schedule)
        partial.items = [item(.organized)]
        partial.problem = "No model."
        store.save(partial)
        #expect(store.failed(run(at: 300, trigger: .schedule), "No model.", at: .now).repeats == 1)
        #expect(store.runs().count == 6)
    }

    @Test("A failure that is not to be saved is returned and nothing is written")
    func failedUnsaved() {
        let run = store.failed(run(at: 0), "No model.", at: Date(timeIntervalSince1970: 1_767_323_100), saved: false)
        #expect(run.problem == "No model.")
        #expect(run.endedAt != nil)
        #expect(!scratch.exists("runs"))

        // And it does not count up one that was saved.
        store.failed(self.run(at: 0), "No model.", at: .now)
        #expect(store.failed(self.run(at: 60), "No model.", at: .now, saved: false).repeats == 1)
        #expect(store.latest()?.repeats == 1)
    }
}
