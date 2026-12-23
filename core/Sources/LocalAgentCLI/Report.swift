import Foundation
import ScreenshotOrganizer

/// How runs, screenshots and the task's status are written out for a person to read.
struct Report: Sendable {
    var paths: OrganizerPaths
    var timeZone: TimeZone

    /// A row of a labelled list: the label in a column, then the value.
    private static func row(_ label: String, _ value: String, indent: Int) -> String {
        String(repeating: " ", count: indent) + label.padding(toLength: 16, withPad: " ", startingAt: 0) + value
    }

    private func time(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    /// The time of day, for the watcher's lines.
    func clockTime(_ date: Date) -> String { time(date, "HH:mm:ss") }

    // MARK: - One screenshot

    /// What became of one screenshot, as indented rows under its name.
    func details(of item: TaskRun.Item, indent: Int = 2) -> [String] {
        let destination = item.destination.map(paths.abbreviated)
        let outcome: (String, String?) =
            switch item.outcome {
            case .organized: ("moved to", destination)
            case .review: ("needs review", destination)
            case .planned: ("would move to", destination)
            case .left: ("left", "where it is: the model was not sure")
            case .failed: ("failed", item.message)
            }
        let rows: [(String, String?)] = [
            outcome,
            ("category", item.category),
            ("name", item.name),
            ("confidence", item.confidence.map { String(format: "%.2f", $0) }),
            ("reason", item.reason),
            ("note", item.outcome == .failed ? nil : item.message),
            ("took", item.seconds.map { String(format: "%.1f s", $0) }),
        ]
        return rows.compactMap { label, value in
            value.flatMap { $0.isEmpty ? nil : Self.row(label, $0, indent: indent) }
        }
    }

    // MARK: - One run

    /// How a run ended, in a sentence: what went wrong, or how many ended each way.
    func summary(of run: TaskRun) -> String {
        if let problem = run.problem {
            return run.repeats > 1 ? "\(problem) (\(run.repeats) times in a row)" : problem
        }
        let labels: [(TaskRun.Item.Outcome, String)] = [
            (.organized, "organized"), (.review, "to review"), (.left, "left where it was"),
            (.planned, "would be moved"), (.failed, "failed"),
        ]
        let counts = labels.compactMap { outcome, label in
            let count = run.count(outcome)
            return count > 0 ? "\(count) \(label)" : nil
        }
        return counts.isEmpty ? "Nothing was organized." : counts.joined(separator: ", ") + "."
    }

    /// A saved run with each of its screenshots.
    func lines(for run: TaskRun) -> [String] {
        var lines = ["\(time(run.startedAt, "yyyy-MM-dd HH:mm"))  \(Self.name(of: run.trigger))  \(summary(of: run))"]
        for item in run.items {
            lines.append("  " + item.source)
            lines += details(of: item, indent: 4)
        }
        return lines
    }

    static func name(of trigger: TaskRun.Trigger) -> String {
        switch trigger {
        case .manual: "by hand"
        case .watch: "on save"
        case .schedule: "on schedule"
        case .app: "from the app"
        }
    }

    // MARK: - The task

    /// The settings as rows.
    func lines(for settings: OrganizerSettings) -> [String] {
        let schedule = settings.everyMinutes.map { "every \($0) minutes" }
        let uncertain =
            settings.uncertain == .review ? "moved to \"\(Destination.needsReview)\"" : "left where it is"
        let rows: [(String, String)] = [
            ("watched", settings.watchedFolder),
            ("destination", settings.destinationFolder),
            ("model", settings.model ?? "none chosen: the only installed model that takes images is used"),
            ("runs", schedule ?? "as each screenshot is saved"),
            ("uncertain", "below \(settings.minimumConfidence) confidence: \(uncertain)"),
            ("takes", settings.acceptsAnyImageName ? "every image" : "likely macOS screenshots"),
            ("instructions", settings.instructions.isEmpty ? "none" : settings.instructions),
        ]
        return rows.map { Self.row($0.0, $0.1, indent: 2) }
    }

    /// Whether the task runs by itself, and what launchd says of its agent.
    func lines(enabled: Bool, agent: LaunchAgent.Status) -> [String] {
        let state =
            switch agent {
            case .notInstalled: "not installed"
            case .notLoaded: "installed, not loaded: it starts at the next login"
            case .loaded(running: true, let pid): "loaded, running" + (pid.map { " (process \($0))" } ?? "")
            case .loaded(running: false, _): "loaded, waiting for its next run"
            }
        return [
            Self.row("by itself", enabled ? "on" : "off", indent: 2),
            Self.row("launch agent", state, indent: 2),
        ]
    }

    /// How many files are remembered each way.
    func line(handled: [OrganizerState.FileRecord.Status: Int]) -> String {
        let labels: [(OrganizerState.FileRecord.Status, String)] = [
            (.organized, "organized"), (.review, "to review"), (.left, "left where it was"), (.failed, "failed"),
        ]
        let counts = labels.compactMap { status, label in handled[status].map { "\($0) \(label)" } }
        return Self.row("handled", counts.isEmpty ? "nothing yet" : counts.joined(separator: ", "), indent: 2)
    }

    func line(lastRun run: TaskRun?) -> String {
        let text = run.map {
            "\(time($0.startedAt, "yyyy-MM-dd HH:mm")), \(Self.name(of: $0.trigger)): \(summary(of: $0))"
        }
        return Self.row("last run", text ?? "none", indent: 2)
    }
}
