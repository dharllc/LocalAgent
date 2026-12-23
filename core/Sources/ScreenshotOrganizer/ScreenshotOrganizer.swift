import AppCore
import Foundation

/// Organizes screenshots one at a time: waits for the file to settle, shows it to the
/// model, and moves it to `<destination>/<Category>/<Name>.<extension>`. See
/// docs/spec/screenshot-organizer.md.
///
/// The original is never replaced and never deleted on a failure. Whatever goes wrong, the
/// file is where it was, and the failure is remembered against it so that it is tried
/// again a few times and then left alone.
public struct ScreenshotOrganizer: Sendable {
    /// The settings, with the folders as absolute paths.
    public struct Configuration: Hashable, Sendable {
        public var watchedFolder: String
        public var destinationFolder: String
        public var minimumConfidence: Double
        public var uncertain: OrganizerSettings.Uncertain
        public var acceptsAnyImageName: Bool

        public init(
            watchedFolder: String,
            destinationFolder: String,
            minimumConfidence: Double = OrganizerSettings.defaultMinimumConfidence,
            uncertain: OrganizerSettings.Uncertain = .review,
            acceptsAnyImageName: Bool = false
        ) {
            self.watchedFolder = watchedFolder
            self.destinationFolder = destinationFolder
            self.minimumConfidence = minimumConfidence
            self.uncertain = uncertain
            self.acceptsAnyImageName = acceptsAnyImageName
        }
    }

    /// Which of the watched folder's screenshots a run takes.
    public enum Scope: Hashable, Sendable {
        /// Those saved since the folder was first watched, or since the task was enabled.
        case new
        /// All of them. Only ever asked for by a person.
        case existing
    }

    public var configuration: Configuration
    public var fileSystem: FileSystem
    public var clock: OrganizerClock
    public var state: StateStore
    public var stability: StabilityCheck
    public var limits: AttachmentLimits

    public init(
        configuration: Configuration,
        state: StateStore,
        fileSystem: FileSystem = .system,
        clock: OrganizerClock = .system,
        stability: StabilityCheck = StabilityCheck(),
        limits: AttachmentLimits = .standard
    ) {
        self.configuration = configuration
        self.state = state
        self.fileSystem = fileSystem
        self.clock = clock
        self.stability = stability
        self.limits = limits
    }

    /// How many times a file that fails is tried before it is left alone.
    public static let maxAttempts = 3

    /// How long after its `attempts`-th failure a file is tried again: 30 seconds, then
    /// two minutes.
    static func retryDelay(afterAttempts attempts: Int) -> TimeInterval {
        30 * pow(4, Double(max(attempts, 1) - 1))
    }

    private var mover: FileMover { FileMover(fileSystem: fileSystem) }

    // MARK: - Which files

    /// Starts counting screenshots as new from now, when the watched folder has never been
    /// watched, or when `reset` says to start again. What is in the folder already is
    /// thereby left alone.
    public func markWatched(reset: Bool) throws(OrganizeFailure) {
        let (folder, now) = (configuration.watchedFolder, clock.now())
        try state.update { state in
            if reset || state.since[folder] == nil { state.since[folder] = now }
        }
    }

    /// The screenshots in the watched folder that a run should take, oldest first.
    ///
    /// Only the folder's own files are looked at, never a folder inside it, so the
    /// destination's tree is not entered even when it is inside the watched folder. A file
    /// that was handled is skipped unless it has changed since. One that failed is taken
    /// again when its wait is over and it has attempts left; when a person asks for every
    /// existing screenshot, failed ones are taken whatever their count.
    public func candidates(_ scope: Scope) throws(OrganizeFailure) -> [String] {
        let folder = configuration.watchedFolder
        let names: [String]
        do {
            names = try fileSystem.children(folder)
        } catch {
            throw .folderUnreadable(path: folder, permission: FileSystem.isPermission(error))
        }
        let filter = ScreenshotFilter(acceptsAnyName: configuration.acceptsAnyImageName)
        let known = state.read()
        let now = clock.now()
        var found: [(path: String, created: Date)] = []
        var present = Set<String>()
        for name in names {
            let path = folder + "/" + name
            let status = fileSystem.status(path)
            let verdict = filter.verdict(name: name, status: status) { fileSystem.hasScreenCaptureMark(path) }
            guard verdict == .candidate, let status else { continue }
            present.insert(status.identity)
            let record = known.files[status.identity]
            if let record, record.size == status.size, record.modified == status.modified {
                guard record.status == .failed else { continue }
                if scope == .new {
                    let due = record.at.addingTimeInterval(Self.retryDelay(afterAttempts: record.attempts))
                    guard record.retryable, record.attempts < Self.maxAttempts, now >= due else { continue }
                }
            } else if scope == .new, status.created < known.since[folder] ?? now {
                // A folder that was never watched has nothing new in it yet.
                continue
            }
            found.append((path, status.created))
        }
        forgetFailures(notAmong: present, in: known)
        return found.sorted { ($0.created, $0.path) < ($1.created, $1.path) }.map(\.path)
    }

    /// A failed file that is no longer in the folder is forgotten, so that nothing waits
    /// to try it again.
    private func forgetFailures(notAmong present: Set<String>, in known: OrganizerState) {
        let gone = known.files.filter { $0.value.status == .failed && !present.contains($0.key) }.map(\.key)
        if !gone.isEmpty {
            _ = try? state.update { state in
                for identity in gone where state.files[identity]?.status == .failed { state.files[identity] = nil }
            }
        }
    }

    /// How long until a failed file is due to be tried again, or `nil` when none is
    /// waiting. Never less than a second.
    public func nextRetry() -> Duration? {
        let now = clock.now()
        let waits = state.read().files.values.compactMap { record -> TimeInterval? in
            guard record.status == .failed, record.retryable, record.attempts < Self.maxAttempts else { return nil }
            return record.at.addingTimeInterval(Self.retryDelay(afterAttempts: record.attempts)).timeIntervalSince(now)
        }
        return waits.min().map { .milliseconds(Int64(max($0, 1) * 1000)) }
    }

    // MARK: - One file

    /// Organizes one file, and says what became of it.
    ///
    /// - Parameter dryRun: Classify and say where the file would go. Nothing is made,
    ///   moved or remembered.
    public func organize(
        _ path: String,
        classifier: any ScreenshotClassifying,
        dryRun: Bool
    ) async -> TaskRun.Item {
        let started = clock.now()
        var item = TaskRun.Item(source: (path as NSString).lastPathComponent, outcome: .failed)
        var settled: FileStatus?
        do {
            let status = try await stability.settled(path, fileSystem: fileSystem, clock: clock)
            settled = status
            try await organize(path, status, classifier: classifier, dryRun: dryRun, into: &item)
        } catch {
            item.outcome = .failed
            item.message = error.message
            item.destination = nil
            if !dryRun, let settled, error.isRecorded { remember(settled, .failed, retryable: error.isRetryable) }
        }
        item.seconds = clock.now().timeIntervalSince(started)
        return item
    }

    private func organize(
        _ path: String,
        _ status: FileStatus,
        classifier: any ScreenshotClassifying,
        dryRun: Bool,
        into item: inout TaskRun.Item
    ) async throws(OrganizeFailure) {
        if !dryRun, let finished = finishInterruptedMove(of: path, status) {
            item.outcome = .organized
            item.destination = finished.path
            item.message = Self.finishedMoveNote(sourceRemoved: finished.sourceRemoved)
            remember(status, .organized)
            return
        }
        let image = try ScreenshotImage.attachment(at: path, fileSystem: fileSystem, limits: limits)
        let existing = Destination.categories(in: configuration.destinationFolder, fileSystem: fileSystem)
        let fileExtension = (path as NSString).pathExtension
        let answer = try await classifier.classify(image, sourceExtension: fileExtension, existingCategories: existing)
        item.category = Destination.matching(answer.category, among: existing)
        item.name = answer.filename
        item.confidence = answer.confidence
        item.reason = answer.reason

        let isUncertain = answer.confidence < configuration.minimumConfidence
        if isUncertain, configuration.uncertain == .leave {
            item.outcome = .left
            if !dryRun { remember(status, .left) }
            return
        }
        // A screenshot the model was not sure of keeps its own name: the model's guess
        // at one is in the run's record, and is not put on the file.
        let category = isUncertain ? Destination.needsReview : Destination.matching(answer.category, among: existing)
        let base =
            isUncertain ? ((path as NSString).lastPathComponent as NSString).deletingPathExtension : answer.filename
        let folder = configuration.destinationFolder + "/" + category
        if dryRun {
            item.destination = try mover.freePath(folder: folder, base: base, fileExtension: fileExtension)
            item.outcome = .planned
            return
        }
        let moved = try move(path, status, into: folder, base: base, fileExtension: fileExtension)
        item.outcome = isUncertain ? .review : .organized
        item.destination = moved.path
        if !moved.sourceRemoved { item.message = Self.finishedMoveNote(sourceRemoved: false) }
        remember(status, isUncertain ? .review : .organized)
    }

    static func finishedMoveNote(sourceRemoved: Bool) -> String {
        sourceRemoved
            ? "A move that was cut short was finished."
            : "It was copied to the destination's volume, but the original could not be removed."
    }

    // MARK: - Moving

    private func move(
        _ path: String,
        _ status: FileStatus,
        into folder: String,
        base: String,
        fileExtension: String
    ) throws(OrganizeFailure) -> (path: String, sourceRemoved: Bool) {
        switch try mover.rename(path, into: folder, base: base, fileExtension: fileExtension) {
        case .moved(let destination):
            return (destination, true)
        case .crossesVolumes:
            // The copy is announced before it is made, so that a run cut short between the
            // copy and the removal of the original is finished by the next one and the
            // screenshot is not filed twice.
            let partial = folder + "/.localagent-partial-" + UUID().uuidString
            let identity = status.identity
            try state.update { $0.pending[identity] = OrganizerState.PendingMove(partial: partial) }
            defer { _ = try? state.update { $0.pending[identity] = nil } }
            return try mover.copyAcross(path, into: folder, base: base, fileExtension: fileExtension, partial: partial)
            {
                destination in
                _ = try? state.update { $0.pending[identity]?.destination = destination }
            }
        }
    }

    /// Finishes a move across volumes that an earlier run began and did not end: when the
    /// copy is in place and is the same as the original, the original is removed. Otherwise
    /// what was left of the attempt is cleared away and the file is organized afresh.
    private func finishInterruptedMove(of path: String, _ status: FileStatus) -> (path: String, sourceRemoved: Bool)? {
        if let pending = state.read().pending[status.identity] {
            defer { _ = try? state.update { $0.pending[status.identity] = nil } }
            if let destination = pending.destination, fileSystem.status(destination)?.kind == .file,
                fileSystem.sameContents(path, destination)
            {
                return (destination, (try? fileSystem.remove(path)) != nil)
            }
            try? fileSystem.remove(pending.partial)
        }
        return nil
    }

    // MARK: - Remembering

    /// Remembers what became of a file. Best effort: the file has been dealt with whether
    /// or not that can be written down.
    private func remember(_ status: FileStatus, _ outcome: OrganizerState.FileRecord.Status, retryable: Bool = false) {
        let now = clock.now()
        _ = try? state.update { state in
            // A failure counts on from the earlier ones of the same file as it is now. One
            // that changed since starts again.
            var attempts = 0
            if outcome == .failed {
                attempts = 1
                if let earlier = state.files[status.identity], earlier.size == status.size,
                    earlier.modified == status.modified
                {
                    attempts += earlier.attempts
                }
            }
            state.files[status.identity] = OrganizerState.FileRecord(
                size: status.size,
                modified: status.modified,
                status: outcome,
                attempts: attempts,
                retryable: retryable,
                at: now
            )
        }
    }
}
