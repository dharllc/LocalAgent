import AppCore
import Foundation

/// Why a scheduled task could not be saved or removed.
public enum ScheduledTaskStoreError: Error, Hashable, Sendable {
    /// There is no task of this name in the tasks folder.
    case notFound(String)
    /// The task's folder or file could not be written.
    case notSaved
    /// The task's folder could not be removed.
    case notRemoved

    public var message: String {
        switch self {
        case .notFound(let id): "There is no task \u{201C}\(id)\u{201D} any more."
        case .notSaved: "The task could not be saved."
        case .notRemoved: "The task could not be deleted."
        }
    }
}

/// The scheduled tasks, kept as a folder of folders beside the database:
///
/// ```
/// tasks/
///   daily-briefing/
///     TASK.md          the task: its settings and its instructions
///     state.json       how far its schedule has been dealt with
///     runs/
///       20261220T091700Z-<id>.json    one file for each run
///     files/           the folder an agent task works in, unless it was given another
/// ```
///
/// A task is its folder, and the folder's name is the task's `id`. There is no index and no
/// database row: what is in the folder is what there is, so a task can be written, edited
/// or removed by hand or by a coding agent, as well as in the app. A folder without a
/// `TASK.md` is not one of these tasks: the screenshot organizer keeps its own files in
/// `tasks/screenshot-organizer`. See docs/spec/tasks.md, "What a task keeps".
///
/// The store reads the folder each time it is asked. Changes are made one at a time (it is
/// an actor), each from start to finish.
public actor ScheduledTaskFolderStore {
    public nonisolated let folder: URL
    /// Folder names the app's own tasks keep, which no scheduled task is given.
    private let reserved: Set<String>
    private let broadcaster = ChangeBroadcaster()
    /// Whatever watches the folder for changes made outside the app, kept alive with the store.
    private var watcher: (any Sendable)?

    /// How many runs of a task are kept: the newest.
    public static let keptRuns = 200
    /// The largest `TASK.md` that is read.
    static let maxDocumentBytes = 256_000

    /// - Parameters:
    ///   - folder: The tasks folder. It need not exist: it is made when the first task is saved.
    ///   - reserved: Folder names that are not offered to a new task.
    public init(folder: URL, reserved: Set<String> = []) {
        self.folder = folder.standardizedFileURL
        self.reserved = reserved
    }

    /// Keeps `watcher` alive for as long as the store is.
    public func retain(_ watcher: any Sendable) {
        self.watcher = watcher
    }

    /// Something in the folder changed outside the app. Whoever shows tasks reads them again.
    public func reload() {
        broadcaster.notify()
    }

    public nonisolated func changes() -> AsyncStream<Void> {
        broadcaster.stream()
    }

    // MARK: Tasks

    /// Every task in the folder, by name.
    public func tasks() -> [ScheduledTaskEntry] {
        names().compactMap(entry).sorted {
            $0.task.name.localizedStandardCompare($1.task.name) == .orderedAscending
        }
    }

    /// The task in the folder of this name, if it holds one.
    public func task(_ id: String) -> ScheduledTaskEntry? {
        ScheduledTask.isIdentifier(id) ? entry(named: id) : nil
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
            .filter(ScheduledTask.isIdentifier)
    }

    private func entry(named id: String) -> ScheduledTaskEntry? {
        let path = file(of: id).path(percentEncoded: false)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int else { return nil }
        let unusable = ScheduledTask(id: id, name: id, instructions: "", schedule: TaskSchedule(cadence: .manual))
        guard size <= Self.maxDocumentBytes, let data = FileManager.default.contents(atPath: path),
            let text = String(data: data, encoding: .utf8)
        else {
            let name = ScheduledTaskDocument.fileName
            return ScheduledTaskEntry(task: unusable, problem: "\(name) could not be read as text.")
        }
        do throws(ScheduledTaskProblem) {
            return ScheduledTaskEntry(task: try ScheduledTaskDocument.task(id: id, parsing: text))
        } catch {
            return ScheduledTaskEntry(task: unusable, problem: error.message)
        }
    }

    /// Saves a new task in a folder named after it, and returns it with the `id` it was
    /// given: its name in lowercase with hyphens, and a number after it when that folder
    /// is taken.
    public func create(_ task: ScheduledTask) throws(ScheduledTaskStoreError) -> ScheduledTask {
        var task = task
        let base = ScheduledTask.identifier(for: task.name)
        let taken = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        )
        .union(reserved)
        task.id = base
        var number = 2
        while taken.contains(task.id) {
            task.id = "\(base)-\(number)"
            number += 1
        }
        try write(task)
        return task
    }

    /// Saves a task that is already there, over its file.
    public func save(_ task: ScheduledTask) throws(ScheduledTaskStoreError) {
        guard self.task(task.id) != nil else { throw .notFound(task.id) }
        try write(task)
    }

    private func write(_ task: ScheduledTask) throws(ScheduledTaskStoreError) {
        do {
            try FileManager.default.createDirectory(at: location(of: task.id), withIntermediateDirectories: true)
            try Data(ScheduledTaskDocument.text(for: task).utf8).write(to: file(of: task.id), options: .atomic)
        } catch {
            throw .notSaved
        }
        broadcaster.notify()
    }

    /// Removes a task with its state and its runs. The chats its runs made are ordinary
    /// saved chats and stay.
    public func remove(_ id: String) throws(ScheduledTaskStoreError) {
        guard task(id) != nil else { throw .notFound(id) }
        do {
            try FileManager.default.removeItem(at: location(of: id))
        } catch {
            throw .notRemoved
        }
        broadcaster.notify()
    }

    /// Removes every scheduled task, for "Delete everything". Folders that hold no
    /// `TASK.md` are another task's and are left to it.
    public func removeAll() throws(ScheduledTaskStoreError) {
        let manager = FileManager.default
        defer { broadcaster.notify() }
        do {
            let items = try manager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            for id in items where ScheduledTask.isIdentifier(id) {
                // Delete only folders with a task document. A failed read must not look
                // like a missing document (docs/spec/privacy-and-storage.md, "Deleting data").
                do {
                    _ = try manager.attributesOfItem(atPath: file(of: id).path(percentEncoded: false))
                } catch CocoaError.fileReadNoSuchFile {
                    continue
                }
                try manager.removeItem(at: location(of: id))
            }
        } catch CocoaError.fileReadNoSuchFile {
            // No task folder has been created yet.
            return
        } catch {
            throw .notRemoved
        }
    }

    // MARK: State

    public func state(of id: String) -> ScheduledTaskState {
        let file = location(of: id).appending(path: "state.json", directoryHint: .notDirectory)
        guard let data = FileManager.default.contents(atPath: file.path(percentEncoded: false)) else {
            return ScheduledTaskState()
        }
        return (try? Self.decoder.decode(ScheduledTaskState.self, from: data)) ?? ScheduledTaskState()
    }

    /// Saves what a task remembers. A task that is gone remembers nothing.
    public func save(_ state: ScheduledTaskState, of id: String) {
        guard task(id) != nil, let data = try? Self.encoder.encode(state) else { return }
        try? data.write(
            to: location(of: id).appending(path: "state.json", directoryHint: .notDirectory),
            options: .atomic
        )
    }

    // MARK: Runs

    /// A task's runs, newest first.
    public func runs(of id: String, limit: Int = keptRuns) -> [ScheduledRun] {
        guard ScheduledTask.isIdentifier(id) else { return [] }
        return runFiles(of: id).prefix(limit).compactMap { name in
            let file = runsFolder(of: id).appending(path: name, directoryHint: .notDirectory)
            return FileManager.default.contents(atPath: file.path(percentEncoded: false))
                .flatMap { try? Self.decoder.decode(ScheduledRun.self, from: $0) }
        }
    }

    /// Saves a run, over what was saved of it before, and lets go of the runs past the
    /// newest ``keptRuns``. A run of a task that is gone is not saved.
    public func save(_ run: ScheduledRun, of id: String) {
        guard task(id) != nil, let data = try? Self.encoder.encode(run) else { return }
        let runs = runsFolder(of: id)
        try? FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
        try? data.write(
            to: runs.appending(path: Self.fileName(for: run), directoryHint: .notDirectory),
            options: .atomic
        )
        for name in runFiles(of: id).dropFirst(Self.keptRuns) {
            try? FileManager.default.removeItem(at: runs.appending(path: name, directoryHint: .notDirectory))
        }
        broadcaster.notify()
    }

    /// Removes every saved run of a task. The chats they made stay.
    public func clearRuns(of id: String) {
        guard task(id) != nil else { return }
        try? FileManager.default.removeItem(at: runsFolder(of: id))
        broadcaster.notify()
    }

    /// The names of a task's run files, newest first: a name begins with the time the run
    /// started.
    private func runFiles(of id: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: runsFolder(of: id).path(percentEncoded: false))) ?? [])
            .filter { $0.hasSuffix(".json") }
            .sorted(by: >)
    }

    /// `20261220T091700Z-<id>.json`: the time the run started, to the second, and its id.
    static func fileName(for run: ScheduledRun) -> String {
        let style = Date.ISO8601FormatStyle(
            dateSeparator: .omitted,
            dateTimeSeparator: .standard,
            timeSeparator: .omitted
        )
        return "\(run.startedAt.formatted(style))-\(run.id.uuidString.lowercased()).json"
    }

    // MARK: Where things are

    private func location(of id: String) -> URL {
        folder.appending(path: id, directoryHint: .isDirectory)
    }

    private func file(of id: String) -> URL {
        location(of: id).appending(path: ScheduledTaskDocument.fileName, directoryHint: .notDirectory)
    }

    private func runsFolder(of id: String) -> URL {
        location(of: id).appending(path: "runs", directoryHint: .isDirectory)
    }

    /// The folder of a task's own: where its agent works when the task names no other.
    /// It is in the task's folder, and goes when the task is deleted.
    public nonisolated func ownFolder(of id: String) -> String {
        folder.appending(path: id, directoryHint: .isDirectory).appending(path: "files", directoryHint: .isDirectory)
            .path
    }

    /// Makes the task's own folder, if it is not there, and returns where it is. A folder
    /// that cannot be made is found missing by the run, which says so.
    public func makeOwnFolder(of id: String) -> String {
        let path = ownFolder(of: id)
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
