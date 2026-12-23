import AppCore
import Foundation
import ModelCatalog

/// Runs the organizer and saves each run: over the files a person named, over what is new
/// in the watched folder, or for as long as the folder is watched.
public struct OrganizerSession: Sendable {
    /// What a run says while it is at work, for whoever started it to show.
    public enum Event: Hashable, Sendable {
        /// The watcher has started.
        case watching
        /// A screenshot was found and is being organized.
        case detected(String)
        /// What became of one.
        case finished(TaskRun.Item)
        /// The run could do nothing, and why.
        case problem(String)
    }

    /// The model that classifies, found when the first screenshot needs it and not before:
    /// a run that finds nothing new loads nothing.
    public typealias MakeClassifier =
        @Sendable () async throws(OrganizeFailure) -> (classifier: any ScreenshotClassifying, model: String)

    public var organizer: ScreenshotOrganizer
    public var runs: RunStore
    public var makeClassifier: MakeClassifier
    public var report: @Sendable (Event) -> Void

    public init(
        organizer: ScreenshotOrganizer,
        runs: RunStore,
        makeClassifier: @escaping MakeClassifier,
        report: @escaping @Sendable (Event) -> Void = { _ in }
    ) {
        self.organizer = organizer
        self.runs = runs
        self.makeClassifier = makeClassifier
        self.report = report
    }

    private var now: Date { organizer.clock.now() }

    /// Organizes the files named. A dry run is not saved: nothing happened in it.
    public func organize(files: [String], trigger: TaskRun.Trigger, dryRun: Bool) async -> TaskRun {
        var run = TaskRun(task: ScreenshotOrganizerTask.identifier, trigger: trigger, startedAt: now)
        let classifier: any ScreenshotClassifying
        do {
            (classifier, run.model) = try await makeClassifier()
        } catch {
            return fail(run, error.message, saved: !dryRun)
        }
        if !dryRun { runs.save(run) }
        for path in files where !Task.isCancelled {
            report(.detected((path as NSString).lastPathComponent))
            let item = await organizer.organize(path, classifier: classifier, dryRun: dryRun)
            run.items.append(item)
            report(.finished(item))
            if !dryRun { runs.save(run) }
        }
        run.endedAt = now
        if !dryRun { runs.save(run) }
        return run
    }

    /// One pass over the watched folder. `nil` when there was nothing to do, which is not
    /// a run and is not saved.
    public func pass(_ scope: ScreenshotOrganizer.Scope, trigger: TaskRun.Trigger, dryRun: Bool) async -> TaskRun? {
        let files: [String]
        do {
            if scope == .new, !dryRun { try organizer.markWatched(reset: false) }
            files = try organizer.candidates(scope)
        } catch {
            let run = TaskRun(task: ScreenshotOrganizerTask.identifier, trigger: trigger, startedAt: now)
            return fail(run, error.message, saved: !dryRun)
        }
        guard !files.isEmpty else { return nil }
        return await organize(files: files, trigger: trigger, dryRun: dryRun)
    }

    /// Watches the folder until the task is cancelled, organizing each new screenshot as it
    /// is saved. One pass is made at the start, for what arrived while nothing watched.
    ///
    /// A pass is made after every change in the folder, and when a failed file is due to
    /// be tried again. Changes that arrive while a pass is at work are answered by one
    /// more pass after it, however many they were.
    ///
    /// - Parameter isCurrent: Asked before every pass: whether the settings this session
    ///   was made with are still the saved ones. When they are not, the watching ends, for
    ///   whoever started it to start again with the settings as they are now. Asking then,
    ///   and not when the settings' file changes, means the watcher wakes for nothing but
    ///   the watched folder: what it writes itself can never start it again.
    /// - Returns: Whether the watching ended because the settings changed, and not because
    ///   it was stopped.
    @discardableResult
    public func watch(with watcher: any FolderWatching, isCurrent: @Sendable () -> Bool = { true }) async -> Bool {
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        watcher.watch([URL(fileURLWithPath: organizer.configuration.watchedFolder, isDirectory: true)]) {
            signal.yield()
        }
        defer { watcher.stop() }
        report(.watching)
        signal.yield()
        var retry: Task<Void, Never>?
        defer { retry?.cancel() }
        for await _ in changes {
            retry?.cancel()
            guard isCurrent() else { return true }
            _ = await pass(.new, trigger: .watch, dryRun: false)
            if let wait = organizer.nextRetry() {
                let clock = organizer.clock
                retry = Task {
                    if (try? await clock.sleep(wait)) != nil { signal.yield() }
                }
            }
        }
        return false
    }

    private func fail(_ run: TaskRun, _ problem: String, saved: Bool) -> TaskRun {
        report(.problem(problem))
        return runs.failed(run, problem, at: now, saved: saved)
    }
}
