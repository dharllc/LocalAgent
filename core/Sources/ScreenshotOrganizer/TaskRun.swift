import Foundation

/// One run of a task, as it is saved for the user to look at. See
/// docs/spec/tasks.md, "What a task keeps".
///
/// A run is a batch of screenshots handled together: the ones a scheduled run found, the
/// ones that arrived while the watcher was at work, or the ones a person named. It holds
/// what happened to each. That is content: the category and the name say what a screenshot
/// shows. It is kept in the app's data folder for the user and is nowhere else: not in a
/// log, and not in the metrics tables.
public struct TaskRun: Codable, Hashable, Identifiable, Sendable {
    /// What started the run.
    public enum Trigger: String, Codable, Sendable {
        /// A person, from the terminal.
        case manual
        /// The watcher, when a screenshot was saved.
        case watch
        /// The schedule.
        case schedule
        /// Run Now, in the app.
        case app
    }

    public struct Item: Codable, Hashable, Sendable {
        public enum Outcome: String, Codable, Sendable {
            /// Moved into its category.
            case organized
            /// Moved into "Needs Review": the model was not sure.
            case review
            /// Left where it was: the model was not sure, and the setting says to leave it.
            case left
            /// A dry run: where it would go. Nothing was moved.
            case planned
            case failed
        }

        /// The file's name before it was organized.
        public var source: String
        public var outcome: Outcome
        /// What the model answered, when it did.
        public var category: String?
        public var name: String?
        public var confidence: Double?
        public var reason: String?
        /// Where the file is now, or in a dry run where it would be.
        public var destination: String?
        /// Why it failed, or what else there is to say.
        public var message: String?
        /// How long it took, classification included.
        public var seconds: Double?

        public init(source: String, outcome: Outcome) {
            self.source = source
            self.outcome = outcome
        }
    }

    public var id: UUID
    /// Which task ran. One so far: ``ScreenshotOrganizerTask/identifier``.
    public var task: String
    public var trigger: Trigger
    public var startedAt: Date
    /// `nil` while the run is under way.
    public var endedAt: Date?
    /// The model that classified, by repository.
    public var model: String?
    public var items: [Item]
    /// Why the run could do nothing: no model, a folder that may not be read.
    public var problem: String?
    /// How many times in a row the run ended with this same problem and nothing else. One
    /// record stands for all of them, so a schedule that fails every few minutes does not
    /// fill the list.
    public var repeats: Int

    public init(
        id: UUID = UUID(),
        task: String,
        trigger: Trigger,
        startedAt: Date,
        endedAt: Date? = nil,
        model: String? = nil,
        items: [Item] = [],
        problem: String? = nil,
        repeats: Int = 1
    ) {
        self.id = id
        self.task = task
        self.trigger = trigger
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.model = model
        self.items = items
        self.problem = problem
        self.repeats = repeats
    }

    /// How many items ended each way.
    public func count(_ outcome: Item.Outcome) -> Int {
        items.count { $0.outcome == outcome }
    }
}

/// The saved runs: one JSON file each, in a folder of the task's own. A file's name begins
/// with the time the run started, so the names sort by time. The newest `kept` are kept.
public struct RunStore: Sendable {
    public var folder: String
    var fileSystem: FileSystem

    public init(folder: String, fileSystem: FileSystem = .system) {
        self.folder = folder
        self.fileSystem = fileSystem
    }

    /// The most runs kept.
    public static let kept = 200

    /// How much of the end of a file's name says which run it is: a hyphen, the first
    /// eight characters of the run's identifier, and the extension.
    static let identifierLength = "-00000000.json".count

    static func fileName(for run: TaskRun) -> String {
        let milliseconds = Int64((run.startedAt.timeIntervalSince1970 * 1000).rounded())
        let stamp = String(repeating: "0", count: max(0, 15 - String(milliseconds).count)) + String(milliseconds)
        return "\(stamp)-\(run.id.uuidString.lowercased().prefix(8)).json"
    }

    /// Saves a run, over what was saved of it before, and removes the oldest runs beyond
    /// the number kept. Saving is best effort: a run that cannot be recorded does not undo
    /// the work it describes.
    ///
    /// A run that is saved already keeps its file, found by the run's identifier: a date
    /// is saved to the second, so a run read back and saved again would otherwise be given
    /// another name and be listed twice.
    public func save(_ run: TaskRun) {
        guard (try? fileSystem.createFolder(folder)) != nil else { return }
        // Encoding a value of these plain types cannot fail.
        let data = try! StateStore.encoder.encode(run)
        let fresh = Self.fileName(for: run)
        let name = names().first { $0.hasSuffix(fresh.suffix(Self.identifierLength)) } ?? fresh
        try? fileSystem.write(data, folder + "/" + name)
        for name in names().dropFirst(Self.kept) {
            try? fileSystem.remove(folder + "/" + name)
        }
    }

    /// Ends a run that could do nothing, and saves it unless `saved` says not to. When the
    /// run saved last ended the same way, that record is counted up instead of another
    /// being added.
    @discardableResult
    public func failed(_ run: TaskRun, _ problem: String, at now: Date, saved: Bool = true) -> TaskRun {
        var run = run
        if saved, let last = latest(), last.problem == problem, last.items.isEmpty, last.trigger == run.trigger {
            run = last
            run.repeats += 1
        }
        run.problem = problem
        run.endedAt = now
        if saved { save(run) }
        return run
    }

    /// The saved runs, newest first. A file that cannot be read as a run is skipped.
    public func runs(limit: Int = RunStore.kept) -> [TaskRun] {
        names().prefix(limit).compactMap { name in
            guard let data = try? fileSystem.read(folder + "/" + name, Int.max - 1) else { return nil }
            return try? StateStore.decoder.decode(TaskRun.self, from: data)
        }
    }

    public func latest() -> TaskRun? {
        runs(limit: 1).first
    }

    /// Removes every saved run.
    public func clear() {
        for name in names() {
            try? fileSystem.remove(folder + "/" + name)
        }
    }

    /// The run files' names, newest first.
    private func names() -> [String] {
        let all = (try? fileSystem.children(folder)) ?? []
        return all.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted(by: >)
    }
}
