import AppCore
import Foundation
import Persistence
import Testing

@testable import Persistence

/// A temporary directory with a tasks folder in it. Everything is made writable again and
/// removed when it is released.
final class TasksFolderFixture: Sendable {
    let root: URL
    var tasks: URL { root.appending(path: "tasks", directoryHint: .isDirectory) }

    init() throws {
        let made = FileManager.default.temporaryDirectory
            .appending(path: "TasksFolderTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = made.resolvingSymlinksInPath()
    }

    deinit {
        if let paths = FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] {
            for path in paths { chmod(root.path + "/" + path, 0o700) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ path: String, _ text: String) throws {
        try write(path, Data(text.utf8))
    }

    func write(_ path: String, _ data: Data) throws {
        let url = tasks.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: tasks.appending(path: path).path)
    }

    func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: tasks.appending(path: path).path).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    func listing(_ path: String = "") -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: tasks.appending(path: path).path)) ?? []).sorted()
    }
}

@Suite("The scheduled tasks folder")
struct ScheduledTaskFolderStoreTests {
    let fixture: TasksFolderFixture
    let store: ScheduledTaskFolderStore

    init() throws {
        fixture = try TasksFolderFixture()
        store = ScheduledTaskFolderStore(folder: fixture.tasks, reserved: ["screenshot-organizer"])
    }

    private func task(_ name: String, instructions: String = "Say hello.") -> ScheduledTask {
        ScheduledTask(name: name, instructions: instructions, schedule: TaskSchedule(cadence: .manual))
    }

    @discardableResult
    private func add(_ name: String) async throws -> ScheduledTask {
        try await store.create(task(name))
    }

    private func run(_ seconds: Double, outcome: ScheduledRun.Outcome? = .completed) -> ScheduledRun {
        ScheduledRun(
            trigger: .manual,
            startedAt: Date(timeIntervalSince1970: 1_797_000_000 + seconds),
            endedAt: outcome == nil ? nil : Date(timeIntervalSince1970: 1_797_000_001 + seconds),
            outcome: outcome
        )
    }

    // MARK: Tasks

    @Test("A folder that is not there holds no tasks")
    func empty() async {
        #expect(await store.tasks().isEmpty)
        #expect(await store.task("anything") == nil)
        #expect(store.folder == fixture.tasks)
    }

    @Test("A new task is saved in a folder named after it, and returned with that name")
    func create() async throws {
        var changes = store.changes().makeAsyncIterator()
        let made = try await store.create(task("Daily briefing", instructions: "Read the notes."))
        await changes.next()
        #expect(made.id == "daily-briefing")
        #expect(fixture.listing() == ["daily-briefing"])
        #expect(fixture.listing("daily-briefing") == ["TASK.md"])
        #expect(fixture.read("daily-briefing/TASK.md") == ScheduledTaskDocument.text(for: made))
        let entry = try #require(await store.task("daily-briefing"))
        #expect(entry.isUsable)
        #expect(entry.task == made)
        #expect(entry.task.instructions == "Read the notes.")
    }

    @Test("A name that is taken, by a task or by any other folder, or that the app keeps, gets a number")
    func numbered() async throws {
        #expect(try await store.create(task("Notes")).id == "notes")
        #expect(try await store.create(task("Notes")).id == "notes-2")
        #expect(try await store.create(task("notes!")).id == "notes-3")
        try fixture.write("other/readme.txt", "not a task")
        #expect(try await store.create(task("Other")).id == "other-2")
        // The screenshot organizer keeps its files in a folder of this name.
        #expect(try await store.create(task("Screenshot organizer")).id == "screenshot-organizer-2")
        #expect(try await store.create(task("")).id == "task")
        #expect(await store.tasks().count == 6)
    }

    @Test("Tasks are listed by name, numbers in order")
    func sorted() async throws {
        for name in ["Task 10", "task 2", "Alpha", "Task 1"] { try await add(name) }
        #expect(await store.tasks().map(\.task.name) == ["Alpha", "Task 1", "task 2", "Task 10"])
    }

    @Test("A folder without a TASK.md, and one whose name is not a task's, are not tasks")
    func notTasks() async throws {
        try fixture.write("screenshot-organizer/settings.json", "{}")
        try fixture.write("Not A Task/TASK.md", "---\n---\nGo.")
        try fixture.write(".hidden/TASK.md", "---\n---\nGo.")
        try fixture.write("loose-file", "text")
        try await add("Real")
        #expect(await store.tasks().map(\.id) == ["real"])
        #expect(await store.task("screenshot-organizer") == nil)
        #expect(await store.task("loose-file") == nil)
        #expect(await store.task("Not A Task") == nil)
        #expect(await store.task("../tasks/real") == nil)
        #expect(await store.task("") == nil)
    }

    @Test("A file that cannot be used is listed with the reason, as a stand-in that cannot run")
    func unusable() async throws {
        try fixture.write("not-text/TASK.md", Data([0xFF, 0xFE, 0xFD, 0x00]))
        try fixture.write(
            "huge/TASK.md",
            "---\n---\n" + String(repeating: "x", count: ScheduledTaskFolderStore.maxDocumentBytes)
        )
        try fixture.write("no-settings/TASK.md", "Just words.")
        try fixture.write("bad-time/TASK.md", "---\ntime: noon\n---\nGo.")
        let entries = await store.tasks()
        #expect(entries.map(\.id) == ["bad-time", "huge", "no-settings", "not-text"])
        #expect(entries.allSatisfy { !$0.isUsable })
        let problems = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.problem ?? "") })
        #expect(problems["not-text"] == "TASK.md could not be read as text.")
        #expect(problems["huge"] == "TASK.md could not be read as text.")
        #expect(problems["no-settings"]?.hasPrefix("TASK.md must begin with its settings") == true)
        #expect(problems["bad-time"]?.hasPrefix("time in TASK.md is") == true)
        let stand = try #require(entries.first)
        #expect(stand.task.name == stand.id)
        #expect(stand.task.schedule.cadence == .manual)
        #expect(stand.task.instructions.isEmpty)
    }

    @Test("A file just under the limit is read")
    func largest() async throws {
        let head = "---\nname: Big\n---\n"
        let body = String(repeating: "x", count: ScheduledTaskFolderStore.maxDocumentBytes - head.utf8.count)
        try fixture.write("big/TASK.md", head + body)
        #expect(try #require(await store.task("big")).isUsable)
    }

    // MARK: Saving and removing

    @Test("Saving writes a task that is there over its file, and says so")
    func save() async throws {
        var made = try await store.create(task("Notes"))
        var changes = store.changes().makeAsyncIterator()
        made.instructions = "Something else."
        made.isPaused = true
        try await store.save(made)
        await changes.next()
        #expect(try #require(await store.task("notes")).task == made)
        #expect(fixture.listing() == ["notes"])
    }

    @Test("A task that is not there is not saved, removed or given a state")
    func missing() async throws {
        var ghost = task("Ghost")
        ghost.id = "ghost"
        await expectStoreError(.notFound("ghost")) { try await store.save(ghost) }
        await expectStoreError(.notFound("ghost")) { try await store.remove("ghost") }
        await expectStoreError(.notFound("../x")) { try await store.remove("../x") }
        await store.save(ScheduledTaskState(handledThrough: Date()), of: "ghost")
        await store.save(run(1), of: "ghost")
        await store.clearRuns(of: "ghost")
        #expect(!fixture.exists("ghost"))
        #expect(await store.runs(of: "ghost").isEmpty)
        #expect(await store.state(of: "ghost") == ScheduledTaskState())
    }

    @Test("Removing a task removes its folder with its state and runs, and says so")
    func remove() async throws {
        let made = try await store.create(task("Notes"))
        try await add("Keep")
        await store.save(ScheduledTaskState(handledThrough: Date()), of: made.id)
        await store.save(run(1), of: made.id)
        var changes = store.changes().makeAsyncIterator()
        try await store.remove("notes")
        await changes.next()
        #expect(fixture.listing() == ["keep"])
    }

    @Test("A folder that cannot be written is said, for saving, creating and removing")
    func notWritten() async throws {
        let made = try await store.create(task("Notes"))
        let folder = fixture.tasks.appending(path: "notes").path
        chmod(folder, 0o500)
        await expectStoreError(.notSaved) { try await store.save(made) }
        chmod(folder, 0o700)

        chmod(fixture.tasks.path, 0o500)
        await expectStoreError(.notRemoved) { try await store.remove("notes") }
        await expectStoreError(.notSaved) { _ = try await store.create(task("Another")) }
        chmod(fixture.tasks.path, 0o700)
        #expect(fixture.listing() == ["notes"])

        // A tasks folder that is a file cannot hold a task.
        try Data("x".utf8).write(to: fixture.root.appending(path: "blocked"))
        let blocked = ScheduledTaskFolderStore(folder: fixture.root.appending(path: "blocked"))
        await expectStoreError(.notSaved) { _ = try await blocked.create(task("Anything")) }
    }

    @Test("Each way a change can fail has words for the person who made it")
    func messages() {
        #expect(ScheduledTaskStoreError.notFound("x").message == "There is no task \u{201C}x\u{201D} any more.")
        #expect(ScheduledTaskStoreError.notSaved.message == "The task could not be saved.")
        #expect(ScheduledTaskStoreError.notRemoved.message == "The task could not be deleted.")
    }

    @Test("Removing everything reports a task folder the system refuses to delete")
    func cannotRemoveAll() async throws {
        _ = try await store.create(task("Notes"))
        chmod(fixture.tasks.path, 0o500)
        defer { chmod(fixture.tasks.path, 0o700) }
        await expectStoreError(.notRemoved) { try await store.removeAll() }
    }

    @Test("Removing everything removes every task and leaves a folder that holds none")
    func removeAll() async throws {
        try await store.removeAll()
        let made = try await store.create(task("Notes"))
        try await add("More")
        try fixture.write("broken/TASK.md", "no settings")
        try fixture.write("notes/files/output.txt", "generated")
        try fixture.write("screenshot-organizer/settings.json", "{}")
        try fixture.write("elsewhere/data.txt", "kept")
        await store.save(run(1), of: made.id)
        var changes = store.changes().makeAsyncIterator()
        try await store.removeAll()
        await changes.next()
        #expect(fixture.listing() == ["elsewhere", "screenshot-organizer"])
        #expect(fixture.exists("screenshot-organizer/settings.json"))
        #expect(await store.tasks().isEmpty)
    }

    // MARK: State

    @Test("A task's state is saved and read back; with none saved, or one that is garbled, it is empty")
    func state() async throws {
        let made = try await store.create(task("Notes"))
        #expect(await store.state(of: made.id) == ScheduledTaskState())
        let state = ScheduledTaskState(handledThrough: Date(timeIntervalSince1970: 1_797_000_000))
        await store.save(state, of: made.id)
        #expect(await store.state(of: made.id) == state)
        #expect(fixture.exists("notes/state.json"))
        try fixture.write("notes/state.json", "{ not json")
        #expect(await store.state(of: made.id) == ScheduledTaskState())
    }

    // MARK: Runs

    @Test("Runs are saved over what was saved before, and read newest first")
    func runs() async throws {
        let made = try await store.create(task("Notes"))
        var changes = store.changes().makeAsyncIterator()
        var first = run(10, outcome: nil)
        let second = run(20)
        await store.save(second, of: made.id)
        await changes.next()
        await store.save(first, of: made.id)
        await changes.next()
        #expect(await store.runs(of: made.id) == [second, first])
        first.outcome = .failed
        first.message = "No."
        await store.save(first, of: made.id)
        #expect(await store.runs(of: made.id) == [second, first])
        #expect(fixture.listing("notes/runs").count == 2)
        #expect(await store.runs(of: made.id, limit: 1) == [second])
        #expect(await store.runs(of: "../notes").isEmpty)
        #expect(await store.runs(of: "nothing").isEmpty)
    }

    @Test("A run's file is named by when it started and what run it is")
    func fileName() {
        let started = ScheduledRun(
            id: UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD")!,
            trigger: .manual,
            startedAt: Date(timeIntervalSince1970: 1_797_758_220)
        )
        #expect(
            ScheduledTaskFolderStore.fileName(for: started)
                == "20261220T091700Z-0a1b2c3d-0000-4000-8000-00000000abcd.json"
        )
    }

    @Test("Files in the runs folder that are not runs are left out")
    func strangeRunFiles() async throws {
        let made = try await store.create(task("Notes"))
        await store.save(run(1), of: made.id)
        try fixture.write("notes/runs/99999999T000000Z-garbled.json", "{ no")
        try fixture.write("notes/runs/readme.txt", "words")
        #expect(await store.runs(of: made.id).count == 1)
    }

    @Test("Only the newest 200 runs are kept")
    func pruning() async throws {
        let made = try await store.create(task("Notes"))
        for second in 0..<205 { await store.save(run(Double(second)), of: made.id) }
        let kept = await store.runs(of: made.id)
        #expect(kept.count == ScheduledTaskFolderStore.keptRuns)
        #expect(fixture.listing("notes/runs").count == 200)
        #expect(kept.first?.startedAt == Date(timeIntervalSince1970: 1_797_000_204))
        #expect(kept.last?.startedAt == Date(timeIntervalSince1970: 1_797_000_005))
    }

    @Test("Clearing the runs removes them, and nothing else of the task")
    func clearRuns() async throws {
        let made = try await store.create(task("Notes"))
        await store.save(run(1), of: made.id)
        var changes = store.changes().makeAsyncIterator()
        await store.clearRuns(of: made.id)
        await changes.next()
        #expect(await store.runs(of: made.id).isEmpty)
        #expect(fixture.listing("notes") == ["TASK.md"])
        // With none to clear it is no failure.
        await store.clearRuns(of: made.id)
    }

    // MARK: A task's own folder

    @Test("A task's own folder is files in its folder, and is not made until it is asked for")
    func ownFolderPath() async throws {
        let made = try await store.create(task("Notes"))
        let path = store.ownFolder(of: made.id)
        #expect(path == fixture.tasks.appending(path: "notes/files").path)
        #expect(!fixture.exists("notes/files"))
        #expect(fixture.listing("notes") == ["TASK.md"])
    }

    @Test("Making the task's own folder makes it once, keeps what is in it, and returns where it is")
    func makeOwnFolder() async throws {
        let made = try await store.create(task("Notes"))
        let path = await store.makeOwnFolder(of: made.id)
        #expect(path == store.ownFolder(of: made.id))
        var isFolder: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue)
        try fixture.write("notes/files/result.txt", "kept")
        #expect(await store.makeOwnFolder(of: made.id) == path)
        #expect(fixture.read("notes/files/result.txt") == "kept")
        // It is still one task, with no runs, and the folder is no task of its own.
        #expect(await store.tasks().map(\.id) == ["notes"])
        #expect(await store.runs(of: made.id).isEmpty)
    }

    @Test("The task's own folder goes with the task, and clearing the runs leaves it")
    func ownFolderLifetime() async throws {
        let made = try await store.create(task("Notes"))
        _ = await store.makeOwnFolder(of: made.id)
        try fixture.write("notes/files/result.txt", "kept")
        await store.clearRuns(of: made.id)
        #expect(fixture.exists("notes/files/result.txt"))
        try await store.remove("notes")
        #expect(!fixture.exists("notes"))
    }

    @Test("A folder that cannot be made is still named, for the run to find missing")
    func ownFolderNotMade() async throws {
        let made = try await store.create(task("Notes"))
        // A file where the folder goes.
        try fixture.write("notes/files", "in the way")
        let path = await store.makeOwnFolder(of: made.id)
        #expect(path == store.ownFolder(of: made.id))
        #expect(fixture.read("notes/files") == "in the way")
    }

    // MARK: Following

    @Test("Whoever watches the folder can tell the store something changed, and the store keeps the watcher")
    func reload() async {
        var changes = store.changes().makeAsyncIterator()
        await store.reload()
        await changes.next()

        final class Marker: Sendable {}
        weak var weakMarker: Marker?
        do {
            let marker = Marker()
            weakMarker = marker
            await store.retain(marker)
        }
        #expect(weakMarker != nil)
    }
}

/// Runs `body`, which should throw `expected`.
private func expectStoreError(
    _ expected: ScheduledTaskStoreError,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: () async throws -> Void
) async {
    do {
        try await body()
        Issue.record("Nothing was refused.", sourceLocation: sourceLocation)
    } catch {
        #expect(error as? ScheduledTaskStoreError == expected, sourceLocation: sourceLocation)
    }
}
