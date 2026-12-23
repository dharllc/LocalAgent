import Foundation

// A scheduled task: instructions the app sends to a model by itself, at the times the
// user chose, each time in a new saved chat. See docs/spec/tasks.md.

/// When a scheduled task runs.
public struct TaskSchedule: Hashable, Sendable {
    public enum Cadence: String, CaseIterable, Sendable {
        /// Every so many minutes, counted from midnight.
        case minutes
        /// Every hour, at a minute past it.
        case hourly
        /// Every day at the time.
        case daily
        /// Monday to Friday at the time.
        case weekdays
        /// One day a week at the time.
        case weekly
        /// At the times a `cron` schedule of five fields names (``CronExpression``).
        case custom
        /// Never by itself: only when the user starts it.
        case manual

        /// Whether a time of day goes with it.
        public var takesTime: Bool { self == .daily || self == .weekdays || self == .weekly }
    }

    /// How many minutes there can be between the runs of a task that runs every so many: a day.
    public static let intervals = 1...1440

    public var cadence: Cadence
    /// The local time it runs at. An hourly task uses the minute alone.
    public var hour: Int
    public var minute: Int
    /// The day a weekly task runs on, numbered as `Calendar` numbers them: 1 is Sunday.
    public var weekday: Int
    /// How many minutes apart the runs are, when the task runs every so many minutes.
    public var interval: Int
    /// The five fields of a custom schedule.
    public var cron: String

    public init(
        cadence: Cadence = .daily,
        hour: Int = 9,
        minute: Int = 0,
        weekday: Int = 2,
        interval: Int = 15,
        cron: String = ""
    ) {
        self.cadence = cadence
        self.hour = hour
        self.minute = minute
        self.weekday = weekday
        self.interval = interval
        self.cron = cron
    }

    /// Why the schedule cannot be used. Only a custom schedule can be written wrongly.
    public var problem: String? {
        guard cadence == .custom else { return nil }
        do throws(ScheduledTaskProblem) {
            _ = try CronExpression(cron)
            return nil
        } catch {
            return error.message
        }
    }

    /// What a run's time has to match, for a schedule the calendar can be asked about.
    private var components: DateComponents? {
        switch cadence {
        case .manual, .minutes, .custom: nil
        case .hourly: DateComponents(minute: minute, second: 0)
        case .daily, .weekdays: DateComponents(hour: hour, minute: minute, second: 0)
        case .weekly: DateComponents(hour: hour, minute: minute, second: 0, weekday: weekday)
        }
    }

    /// The first time after `date` the task is due. `nil` for a task that only runs by
    /// hand, and for a custom schedule that cannot be read.
    public func next(after date: Date, calendar: Calendar) -> Date? {
        switch cadence {
        case .minutes:
            let day = calendar.startOfDay(for: date)
            let tomorrow = calendar.startOfDay(for: day.addingTimeInterval(36 * 3600))
            let following = day.addingTimeInterval((date.timeIntervalSince(day) / span).rounded(.down) * span + span)
            // The count starts again at midnight, so the day's first minute is always one.
            return min(following, tomorrow)
        case .custom: return (try? CronExpression(cron))?.next(after: date, calendar: calendar)
        default: return step(from: date, .forward, calendar)
        }
    }

    /// The last time the task was due, `date` itself included.
    public func latest(atOrBefore date: Date, calendar: Calendar) -> Date? {
        switch cadence {
        case .minutes:
            let day = calendar.startOfDay(for: date)
            return day.addingTimeInterval((date.timeIntervalSince(day) / span).rounded(.down) * span)
        case .custom: return (try? CronExpression(cron))?.latest(atOrBefore: date, calendar: calendar)
        default: return step(from: date.addingTimeInterval(1), .backward, calendar)
        }
    }

    /// The seconds between the runs of a task that runs every so many minutes.
    private var span: TimeInterval {
        TimeInterval(min(max(interval, Self.intervals.lowerBound), Self.intervals.upperBound) * 60)
    }

    private func step(from date: Date, _ direction: Calendar.SearchDirection, _ calendar: Calendar) -> Date? {
        guard let components else { return nil }
        var found = calendar.nextDate(
            after: date,
            matching: components,
            matchingPolicy: .nextTime,
            direction: direction
        )
        // A weekday schedule passes over Saturday and Sunday.
        while cadence == .weekdays, let day = found, [1, 7].contains(calendar.component(.weekday, from: day)) {
            found = calendar.nextDate(after: day, matching: components, matchingPolicy: .nextTime, direction: direction)
        }
        return found
    }

    // MARK: As written in a task's file

    /// The days of the week as a task's file names them, Sunday first.
    public static let dayNames = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]

    /// The time as a task's file and the window's time field write it: `09:05`.
    public var time: String {
        String(format: "%02d:%02d", hour, minute)
    }

    /// Reads a time written as hours and minutes on the 24-hour clock.
    public static func time(_ text: String) -> (hour: Int, minute: Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ (1...2).contains($0.count) }), let hour = Int(parts[0]),
            let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute)
        else { return nil }
        return (hour, minute)
    }
}

/// One scheduled task, as its file says it.
public struct ScheduledTask: Hashable, Sendable, Identifiable {
    /// What a run of the task is.
    public enum Mode: String, CaseIterable, Sendable {
        /// An agent chat in the task's folder, with the tools, servers and skills such a chat has.
        case agent
        /// A plain chat: the model answers, and has no tools.
        case chat
    }

    /// The name of the task's folder: the name it was made with, in lowercase with hyphens.
    public var id: String
    public var name: String
    /// What the model is told each time the task runs: the first message of the run's chat.
    public var instructions: String
    public var schedule: TaskSchedule
    /// The model's repository. `nil` is the default: the model a new chat starts with.
    public var model: String?
    /// The model folder that repository was chosen from, when the task names a model.
    public var modelFolder: String?
    /// Whether a run is an agent, with tools, or a plain chat.
    public var mode: Mode
    /// The folder an agent works in. `nil` is a folder of the task's own, in the task's
    /// folder. A plain chat has no use for it.
    public var folder: String?
    /// A paused task keeps its schedule and does not run by itself.
    public var isPaused: Bool
    public var created: Date?

    public init(
        id: String = "",
        name: String,
        instructions: String,
        schedule: TaskSchedule = TaskSchedule(),
        model: String? = nil,
        modelFolder: String? = nil,
        mode: Mode = .agent,
        folder: String? = nil,
        isPaused: Bool = false,
        created: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.instructions = instructions
        self.schedule = schedule
        self.model = model
        self.modelFolder = modelFolder
        self.mode = mode
        self.folder = folder
        self.isPaused = isPaused
        self.created = created
    }

    /// The longest a task's folder name may be.
    public static let identifierLimit = 64

    /// The folder name for a task of this name: its letters and digits in lowercase, and a
    /// hyphen for each run of anything else. "Daily briefing" is `daily-briefing`.
    public static func identifier(for name: String) -> String {
        let words = name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let joined = words.joined(separator: "-").prefix(identifierLimit)
        let trimmed = joined.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "task" : trimmed
    }

    /// Whether `text` could be a task's folder name: one path component of letters, digits
    /// and hyphens. Anything else, a path to another place included, is not a task.
    public static func isIdentifier(_ text: String) -> Bool {
        !text.isEmpty && text.count <= identifierLimit + 8
            && text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }
}

/// Why a task's file cannot be used, in words for the person who wrote it.
public struct ScheduledTaskProblem: Error, Hashable, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// The text of a task's file, `TASK.md`: a block of settings between two lines of three
/// hyphens, and the instructions after it.
///
/// ```
/// ---
/// name: "Daily briefing"
/// schedule: daily
/// time: "09:00"
/// model: mlx-community/Qwen3.6-35B-A3B-4bit
/// mode: agent
/// folder: "/Users/me/Notes"
/// status: active
/// ---
///
/// Read the notes that changed since yesterday and say what is unfinished.
/// ```
///
/// The app writes the whole file again when the task is edited in the window, so a key it
/// does not read is not kept.
public enum ScheduledTaskDocument {
    public static let fileName = "TASK.md"

    /// Reads a task's file. The folder's name is the task's `id`.
    public static func task(id: String, parsing text: String) throws(ScheduledTaskProblem) -> ScheduledTask {
        var text = text.replacingOccurrences(of: "\r\n", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard isDelimiter(lines[0]), let end = lines.dropFirst().firstIndex(where: isDelimiter) else {
            throw ScheduledTaskProblem(
                "\(fileName) must begin with its settings between two lines of three hyphens (---), and the"
                    + " instructions after them."
            )
        }
        let fields = SkillDocument.fields(of: Array(lines[1..<end]))
        let instructions = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instructions.isEmpty else {
            throw ScheduledTaskProblem(
                "\(fileName) has no instructions. Write what the model should do after the second line of three"
                    + " hyphens."
            )
        }
        var task = ScheduledTask(
            id: id,
            name: fields["name"].flatMap { $0.isEmpty ? nil : $0 } ?? id,
            instructions: instructions
        )
        task.schedule = try schedule(from: fields)
        task.model = fields["model"].flatMap { $0.isEmpty ? nil : $0 }
        task.modelFolder = task.model == nil ? nil : fields["model-folder"].flatMap { $0.isEmpty ? nil : $0 }
        if let written = fields["mode"], !written.isEmpty {
            guard let mode = ScheduledTask.Mode(rawValue: written.lowercased()) else {
                throw ScheduledTaskProblem("mode in \(fileName) is \u{201C}\(written)\u{201D}. It can be: agent, chat.")
            }
            task.mode = mode
        }
        task.folder = task.mode == .chat ? nil : fields["folder"].flatMap { $0.isEmpty ? nil : $0 }
        task.isPaused = fields["status"]?.lowercased() == "paused"
        task.created = fields["created"].flatMap { try? Date($0, strategy: .iso8601) }
        return task
    }

    private static func schedule(from fields: [String: String]) throws(ScheduledTaskProblem) -> TaskSchedule {
        var schedule = TaskSchedule(cadence: .manual)
        if let written = fields["schedule"], !written.isEmpty {
            guard let cadence = TaskSchedule.Cadence(rawValue: written.lowercased()) else {
                let known = TaskSchedule.Cadence.allCases.map(\.rawValue).joined(separator: ", ")
                throw ScheduledTaskProblem(
                    "schedule in \(fileName) is \u{201C}\(written)\u{201D}. It can be: \(known)."
                )
            }
            schedule.cadence = cadence
        }
        if let written = fields["time"], !written.isEmpty {
            guard let time = TaskSchedule.time(written) else {
                throw ScheduledTaskProblem(
                    "time in \(fileName) is \u{201C}\(written)\u{201D}. Write the hour and the minute on the 24-hour"
                        + " clock, such as \"09:00\"."
                )
            }
            (schedule.hour, schedule.minute) = time
        }
        if let written = fields["day"], !written.isEmpty {
            guard let index = TaskSchedule.dayNames.firstIndex(of: written.lowercased()) else {
                throw ScheduledTaskProblem(
                    "day in \(fileName) is \u{201C}\(written)\u{201D}. Write the day's name in English, such as monday."
                )
            }
            schedule.weekday = index + 1
        }
        // The minute of the hour is an hourly task's. A task with a time has its minute there.
        if schedule.cadence == .hourly, let written = fields["minute"], !written.isEmpty {
            guard let minute = Int(written), (0...59).contains(minute) else {
                throw ScheduledTaskProblem(
                    "minute in \(fileName) is \u{201C}\(written)\u{201D}. Write the minute of the hour, from 0 to 59."
                )
            }
            schedule.minute = minute
        }
        if let written = fields["every"], !written.isEmpty {
            guard let interval = Int(written), TaskSchedule.intervals.contains(interval) else {
                throw ScheduledTaskProblem(
                    "every in \(fileName) is \u{201C}\(written)\u{201D}. Write how many minutes apart the runs are, "
                        + "from 1 to 1440."
                )
            }
            schedule.interval = interval
        }
        schedule.cron = fields["cron", default: ""]
        if let problem = schedule.problem {
            throw ScheduledTaskProblem("cron in \(fileName) cannot be used. \(problem)")
        }
        return schedule
    }

    /// The text of a task's file.
    public static func text(for task: ScheduledTask) -> String {
        var lines = ["---", "name: \(quoted(task.name))", "schedule: \(task.schedule.cadence.rawValue)"]
        switch task.schedule.cadence {
        case .minutes: lines.append("every: \(task.schedule.interval)")
        case .hourly: lines.append("minute: \(task.schedule.minute)")
        case .daily, .weekdays: lines.append("time: \(quoted(task.schedule.time))")
        case .weekly:
            lines.append("time: \(quoted(task.schedule.time))")
            lines.append("day: \(TaskSchedule.dayNames[(task.schedule.weekday + 6) % 7])")
        case .custom: lines.append("cron: \(quoted(task.schedule.cron))")
        case .manual: break
        }
        if let model = task.model {
            lines.append("model: \(quoted(model))")
            if let folder = task.modelFolder { lines.append("model-folder: \(quoted(folder))") }
        }
        lines.append("mode: \(task.mode.rawValue)")
        if task.mode == .agent, let folder = task.folder { lines.append("folder: \(quoted(folder))") }
        lines.append("status: \(task.isPaused ? "paused" : "active")")
        if let created = task.created { lines.append("created: \(created.formatted(.iso8601))") }
        lines.append("---")
        return lines.joined(separator: "\n") + "\n\n"
            + task.instructions.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    /// A value on one line in double quotes, so that whatever it holds is read back as it was.
    private static func quoted(_ value: String) -> String {
        let oneLine = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        return "\"" + oneLine.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            + "\""
    }

    private static func isDelimiter(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces) == "---"
    }
}

/// One folder of the tasks folder, as the app reads it: a task that can run, or one whose
/// file cannot be used, with the reason.
public struct ScheduledTaskEntry: Hashable, Sendable, Identifiable {
    /// The task. When the file cannot be used this is a stand-in that carries the folder's
    /// name and never runs.
    public var task: ScheduledTask
    /// Why the file cannot be used. `nil` for a task that can run.
    public var problem: String?

    public var id: String { task.id }
    public var isUsable: Bool { problem == nil }

    public init(task: ScheduledTask, problem: String? = nil) {
        self.task = task
        self.problem = problem
    }
}

/// One run of a scheduled task: when, what started it, how it ended, and the chat it was.
///
/// It holds nothing of the conversation. That is in the chat, which is an ordinary saved
/// chat; a run only names it.
public struct ScheduledRun: Codable, Hashable, Identifiable, Sendable {
    public enum Trigger: String, Codable, Sendable {
        /// The task's schedule, on time.
        case schedule
        /// The task's schedule, late: the app was closed or the Mac asleep at the time.
        case catchUp = "catch_up"
        /// The user, with Run now.
        case manual
    }

    public enum Outcome: String, Codable, Sendable {
        /// The model answered and the turn ended.
        case completed
        /// The run could not start, or its turn ended with an error.
        case failed
        /// The turn was stopped, or stopped itself at a limit, before the model was done.
        case stopped
        /// The task was due and did not run.
        case skipped
        /// The app quit while the run was under way.
        case interrupted
    }

    public var id: UUID
    public var trigger: Trigger
    /// The time the schedule named, for a run the schedule started.
    public var scheduledFor: Date?
    public var startedAt: Date
    public var endedAt: Date?
    /// `nil` while the run is under way.
    public var outcome: Outcome?
    /// The run's chat. `nil` for a run that never started one.
    public var chatID: UUID?
    /// Why the run failed, stopped or was skipped, in the app's own words.
    public var message: String?

    public init(
        id: UUID = UUID(),
        trigger: Trigger,
        scheduledFor: Date? = nil,
        startedAt: Date,
        endedAt: Date? = nil,
        outcome: Outcome? = nil,
        chatID: UUID? = nil,
        message: String? = nil
    ) {
        self.id = id
        self.trigger = trigger
        self.scheduledFor = scheduledFor
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.outcome = outcome
        self.chatID = chatID
        self.message = message
    }
}

/// What a scheduled task remembers between runs.
public struct ScheduledTaskState: Codable, Hashable, Sendable {
    /// The schedule has been dealt with up to this time: a time it named at or before this
    /// has run, was skipped, or passed while the task was paused or not yet made.
    public var handledThrough: Date?

    public init(handledThrough: Date? = nil) {
        self.handledThrough = handledThrough
    }
}
