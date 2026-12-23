import AppCore
import Foundation
import ModelCatalog
import Observation
import Persistence

/// What a scheduled task's run starts its chat with.
struct ScheduledChat: Equatable {
    /// The task's name, which the chat is titled with.
    var title: String
    /// The chat's first message.
    var instructions: String
    /// The task's model. `nil` for the model a new chat starts with.
    var model: ModelRef?
    /// The working folder of an agent chat. `nil` for a plain chat.
    var folder: String?
}

/// Runs the scheduled tasks: looks every minute, while the app is open, for a task whose
/// time has come, and starts its run. See docs/spec/tasks.md, "How a scheduled task runs".
///
/// A run is a saved chat like any other. The scheduler starts it through the app session,
/// which keeps it working with no window on it, and records when it began, what began it
/// and how it ended in the task's folder. It never reads the conversation.
///
/// There is one for the app, made by the session, and it runs whether or not the Tasks
/// window is open. Nothing runs while the app is closed or the Mac is asleep: what a task
/// missed is made up for once, when the app next looks (``tick()``).
@MainActor
@Observable
public final class TaskScheduler {
    @ObservationIgnored private weak var session: AppSession?
    @ObservationIgnored let store: ScheduledTaskFolderStore
    @ObservationIgnored private let environment: AppEnvironment

    /// A run under way: the task it is of, and the run as it was saved when it began.
    struct LiveRun: Equatable {
        var task: String
        var run: ScheduledRun
        /// A time of the task's came due while this run was under way, and was recorded as skipped.
        var hasSkipped = false
    }

    /// The runs under way, by the chat each one is.
    private(set) var live: [UUID: LiveRun] = [:]
    @ObservationIgnored private(set) var loop: Task<Void, Never>?
    /// Saving how the last run to end ended.
    @ObservationIgnored private(set) var saveTask: Task<Void, Never>?

    /// How often the schedule is looked at, in seconds: at the start of every minute, which
    /// is the shortest time between two runs of a task.
    static let interval: TimeInterval = 60
    /// A run that starts this long after its time is one that was missed and made up for.
    static let lateAfter: TimeInterval = 5 * 60
    /// A time that was missed longer ago than this is let go.
    static let catchUpWindow: TimeInterval = 7 * 24 * 60 * 60

    static let stillRunning = "The run before it was still under way."
    static let appClosing = "LocalAgent was closing."

    init(session: AppSession, store: ScheduledTaskFolderStore, environment: AppEnvironment) {
        self.session = session
        self.store = store
        self.environment = environment
    }

    // MARK: Looking at the schedule

    /// Starts looking at the schedule, until ``stop()``. Does nothing the second time.
    public func start() {
        guard loop == nil else { return }
        loop = Task { await run() }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Looks now and then at the start of every minute, until the surrounding task is
    /// cancelled. Waiting for the minute to turn, and not for sixty seconds, keeps a task
    /// that runs every minute from missing one when a look takes a moment.
    func run() async {
        await closeInterrupted()
        while !Task.isCancelled {
            await tick()
            do {
                try await environment.sleep(.seconds(Self.untilNextLook(from: environment.now())))
            } catch {
                return
            }
        }
    }

    /// The seconds from `date` to the start of the next minute.
    static func untilNextLook(from date: Date) -> TimeInterval {
        let passed = date.timeIntervalSinceReferenceDate
        return (passed / interval).rounded(.down) * interval + interval - passed
    }

    /// A run that was saved without an end and is not under way was cut off when the app
    /// last quit. It is marked so, once, before anything new starts.
    func closeInterrupted() async {
        for entry in await store.tasks() {
            for var run in await store.runs(of: entry.id) where run.outcome == nil && !isLive(run) {
                run.outcome = .interrupted
                await store.save(run, of: entry.id)
            }
        }
    }

    private func isLive(_ run: ScheduledRun) -> Bool {
        live.values.contains { $0.run.id == run.id }
    }

    /// Starts the run of every task whose time has come since it was last looked at.
    ///
    /// A task's schedule is dealt with up to a time it remembers. When the last time the
    /// schedule named is after that, the task is due: it runs once, for that time, however
    /// many it missed, and anything missed more than a week ago is let go. A paused task's
    /// times pass without a run, as do the times before the app first saw the task.
    func tick() async {
        let now = environment.now()
        for entry in await store.tasks() where entry.isUsable {
            let task = entry.task
            guard let due = task.schedule.latest(atOrBefore: now, calendar: environment.calendar) else { continue }
            var state = await store.state(of: task.id)
            // A task written by hand, which the app has not seen before, counts from now.
            let handled = state.handledThrough ?? now
            guard due > handled || state.handledThrough == nil else { continue }
            state.handledThrough = max(due, handled)
            await store.save(state, of: task.id)
            guard due > handled, !task.isPaused, now.timeIntervalSince(due) <= Self.catchUpWindow else { continue }
            let isLate = now.timeIntervalSince(due) > Self.lateAfter
            await begin(task, trigger: isLate ? .catchUp : .schedule, scheduledFor: due)
        }
    }

    // MARK: Runs

    /// Whether a run of this task is under way.
    func isRunning(_ id: String) -> Bool {
        live.values.contains { $0.task == id }
    }

    /// The chat of the task's run that is under way.
    func liveChat(of id: String) -> UUID? {
        live.first { $0.value.task == id }?.key
    }

    /// Starts a run now, because the user asked. One at a time for a task: while a run is
    /// under way this does nothing.
    public func runNow(_ id: String) async {
        guard !isRunning(id), let entry = await store.task(id), entry.isUsable else { return }
        await begin(entry.task, trigger: .manual)
    }

    /// Starts a run and saves it. A run that cannot start is saved as failed, with the
    /// reason; a run that comes due while the one before it is still under way is saved as
    /// skipped, once for the run in its way however many times come due meanwhile, so that
    /// a task that runs every minute does not fill its history with them.
    ///
    /// - Returns: The run as it was saved, or `nil` for a skipped time that was not recorded.
    @discardableResult
    func begin(
        _ task: ScheduledTask,
        trigger: ScheduledRun.Trigger,
        scheduledFor: Date? = nil
    ) async -> ScheduledRun? {
        var run = ScheduledRun(trigger: trigger, scheduledFor: scheduledFor, startedAt: environment.now())
        if let underWay = liveChat(of: task.id) {
            guard live[underWay]?.hasSkipped == false else { return nil }
            live[underWay]?.hasSkipped = true
            run.outcome = .skipped
            run.message = Self.stillRunning
        } else {
            let chat = UUID()
            run.chatID = chat
            // Known by its chat before the chat exists, so that its end always finds it.
            live[chat] = LiveRun(task: task.id, run: run)
            if let refusal = await start(task, chat: chat) {
                live[chat] = nil
                run.chatID = nil
                run.outcome = .failed
                run.message = refusal
            }
        }
        if run.outcome != nil { run.endedAt = environment.now() }
        await store.save(run, of: task.id)
        return run
    }

    /// Finds the task's model and starts the run's chat. Returns why it could not.
    private func start(_ task: ScheduledTask, chat: UUID) async -> String? {
        guard let session else { return Self.appClosing }
        var model: ModelRef?
        if let repository = task.model {
            let named = await environment.catalog.models().filter { $0.ref.repoID == repository }
            guard let found = named.first(where: { $0.ref.sourceFolder == task.modelFolder }) ?? named.first else {
                return ChatViewModel.scheduledNoModel
            }
            model = found.ref
        }
        // An agent works in the folder the task names, or in one of the task's own.
        var folder: String?
        if task.mode == .agent {
            folder = await ownOrChosenFolder(of: task)
        }
        let run = ScheduledChat(title: task.name, instructions: task.instructions, model: model, folder: folder)
        return await session.startScheduledChat(run, id: chat)
    }

    private func ownOrChosenFolder(of task: ScheduledTask) async -> String {
        if let folder = task.folder { return folder }
        return await store.makeOwnFolder(of: task.id)
    }

    /// The turn of a run's chat is over: the run is saved with how it ended.
    func chatOver(_ chat: UUID, _ outcome: ScheduledRun.Outcome, _ message: String?) {
        guard var ended = live.removeValue(forKey: chat) else { return }
        ended.run.outcome = outcome
        ended.run.message = message
        ended.run.endedAt = environment.now()
        let (store, saved) = (store, ended)
        saveTask = Task { await store.save(saved.run, of: saved.task) }
    }

    // MARK: Changing tasks

    /// Saves a new task. Its schedule counts from now.
    func create(_ task: ScheduledTask) async throws(ScheduledTaskStoreError) -> ScheduledTask {
        var task = task
        task.created = environment.now()
        let created = try await store.create(task)
        await store.save(ScheduledTaskState(handledThrough: environment.now()), of: created.id)
        return created
    }

    /// Saves a task over what it was. A schedule that changed, or a task that was resumed,
    /// counts from now: a time that passed before is not made up for.
    func update(_ task: ScheduledTask) async throws(ScheduledTaskStoreError) {
        let before = await store.task(task.id)?.task
        try await store.save(task)
        if before?.schedule != task.schedule || before?.isPaused != task.isPaused {
            await store.save(ScheduledTaskState(handledThrough: environment.now()), of: task.id)
        }
    }

    /// Removes a task with its runs. A run under way goes on as the chat it is, and is no
    /// longer anybody's run.
    func delete(_ id: String) async throws(ScheduledTaskStoreError) {
        try await store.remove(id)
        for chat in live.filter({ $0.value.task == id }).keys {
            live[chat] = nil
        }
    }
}
