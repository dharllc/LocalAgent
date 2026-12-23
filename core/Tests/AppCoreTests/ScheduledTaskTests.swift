import Foundation
import Testing

@testable import AppCore

/// A scheduled task's name, its file `TASK.md`, and what a run and a state hold.
@Suite("Scheduled tasks: names, TASK.md, runs")
struct ScheduledTaskTests {
    /// The curly quotes the messages put round what was written.
    private let open = String(UnicodeScalar(0x201C)!)
    private let close = String(UnicodeScalar(0x201D)!)

    private func parse(_ text: String, id: String = "daily-briefing") throws(ScheduledTaskProblem) -> ScheduledTask {
        try ScheduledTaskDocument.task(id: id, parsing: text)
    }

    private func problem(_ text: String) -> String {
        do throws(ScheduledTaskProblem) {
            _ = try parse(text)
        } catch {
            return error.message
        }
        Issue.record("The file was read: \(text)")
        return ""
    }

    // MARK: Names

    @Test("A task's folder is its name in lowercase, with a hyphen for each run of anything else")
    func identifiers() {
        #expect(ScheduledTask.identifier(for: "Daily briefing") == "daily-briefing")
        #expect(ScheduledTask.identifier(for: "  --Hello,   World!! ") == "hello-world")
        #expect(ScheduledTask.identifier(for: "To-do sweep (Mondays)") == "to-do-sweep-mondays")
        #expect(ScheduledTask.identifier(for: "Report 2026") == "report-2026")
        #expect(ScheduledTask.identifier(for: "Caf\u{E9} \u{2615}") == "caf\u{E9}")
        #expect(ScheduledTask.identifier(for: "../../etc") == "etc")
    }

    @Test("A name with no letter or digit gets the name task")
    func identifierOfNothing() {
        #expect(ScheduledTask.identifier(for: "") == "task")
        #expect(ScheduledTask.identifier(for: "!!! ???") == "task")
    }

    @Test("A long name is cut at 64 characters, and not at a hyphen")
    func longIdentifier() {
        let long = String(repeating: "a", count: 63) + " bbb"
        #expect(ScheduledTask.identifier(for: long) == String(repeating: "a", count: 63))
        let longer = String(repeating: "word ", count: 40)
        let identifier = ScheduledTask.identifier(for: longer)
        #expect(identifier.count <= ScheduledTask.identifierLimit)
        #expect(!identifier.hasSuffix("-"))
    }

    @Test("A folder name is one component of letters, digits and hyphens, with room for a number")
    func isIdentifier() {
        #expect(ScheduledTask.isIdentifier("daily-briefing"))
        #expect(ScheduledTask.isIdentifier("daily-briefing-12"))
        #expect(ScheduledTask.isIdentifier(String(repeating: "a", count: 72)))
        #expect(!ScheduledTask.isIdentifier(String(repeating: "a", count: 73)))
        for refused in ["", ".", "..", "../x", "a/b", "a b", ".hidden", "a_b", "a.b", "x\u{0}y"] {
            #expect(!ScheduledTask.isIdentifier(refused), "\(refused)")
        }
    }

    @Test("A task starts with the default schedule and nothing else chosen")
    func defaultTask() {
        let task = ScheduledTask(name: "Name", instructions: "Do it.")
        #expect(task.id == "")
        #expect(task.schedule == TaskSchedule())
        #expect(task.model == nil && task.modelFolder == nil && task.folder == nil)
        #expect(task.mode == .agent)
        #expect(!task.isPaused)
        #expect(task.created == nil)
        #expect(ScheduledTask.Mode.allCases.map(\.rawValue) == ["agent", "chat"])
    }

    // MARK: Writing and reading TASK.md

    @Test("Every field survives being written and read back")
    func roundTripEverything() throws {
        let task = ScheduledTask(
            id: "weekly-review",
            name: "Weekly review",
            instructions: "Read the notes.\n\nThen say what is unfinished.",
            schedule: TaskSchedule(cadence: .weekly, hour: 17, minute: 45, weekday: 6),
            model: "mlx-community/Qwen3.6-35B-A3B-4bit",
            modelFolder: "/Users/me/models",
            mode: .agent,
            folder: "/Users/me/Notes",
            isPaused: true,
            created: Date(timeIntervalSince1970: 1_795_000_000)
        )
        let text = ScheduledTaskDocument.text(for: task)
        #expect(text.hasPrefix("---\nname: \"Weekly review\"\nschedule: weekly\ntime: \"17:45\"\nday: friday\n"))
        #expect(text.contains("mode: agent\nfolder: \"/Users/me/Notes\"\nstatus: paused\n"))
        #expect(text.hasSuffix("---\n\nRead the notes.\n\nThen say what is unfinished.\n"))
        #expect(try parse(text, id: "weekly-review") == task)
    }

    @Test("Each cadence is written with the settings it takes, and only those, and read back")
    func roundTripCadences() throws {
        let schedules: [(TaskSchedule, keys: Set<String>)] = [
            (TaskSchedule(cadence: .minutes, interval: 7), ["every"]),
            (TaskSchedule(cadence: .hourly, minute: 45), ["minute"]),
            (TaskSchedule(cadence: .daily, hour: 7, minute: 5), ["time"]),
            (TaskSchedule(cadence: .weekdays, hour: 7, minute: 5), ["time"]),
            (TaskSchedule(cadence: .weekly, hour: 7, minute: 5, weekday: 4), ["time", "day"]),
            (TaskSchedule(cadence: .custom, cron: "*/15 8-18 * * mon-fri"), ["cron"]),
            (TaskSchedule(cadence: .manual), []),
        ]
        #expect(schedules.count == TaskSchedule.Cadence.allCases.count)
        for (schedule, keys) in schedules {
            let task = ScheduledTask(id: "x", name: "X", instructions: "Go.", schedule: schedule)
            let text = ScheduledTaskDocument.text(for: task)
            for key in ["every", "minute", "time", "day", "cron"] {
                #expect(text.contains("\n\(key): ") == keys.contains(key), "\(schedule.cadence) \(key)")
            }
            let back = try parse(text, id: "x").schedule
            #expect(back.cadence == schedule.cadence)
            #expect(back == schedule, "\(schedule.cadence)")
        }
    }

    @Test("Both modes are written and read back, and a plain chat keeps no folder")
    func roundTripModes() throws {
        let agent = ScheduledTask(id: "x", name: "X", instructions: "Go.", mode: .agent, folder: "/Users/me/Notes")
        #expect(ScheduledTaskDocument.text(for: agent).contains("mode: agent\nfolder: "))
        #expect(try parse(ScheduledTaskDocument.text(for: agent), id: "x") == agent)

        let own = ScheduledTask(id: "x", name: "X", instructions: "Go.")
        let ownText = ScheduledTaskDocument.text(for: own)
        #expect(ownText.contains("mode: agent\n") && !ownText.contains("folder: "))
        #expect(try parse(ownText, id: "x") == own)

        // A chat is never written with a folder, even one set in code, and a folder line in a file is dropped.
        let chat = ScheduledTask(id: "x", name: "X", instructions: "Go.", mode: .chat, folder: "/Users/me/Notes")
        let chatText = ScheduledTaskDocument.text(for: chat)
        #expect(chatText.contains("mode: chat\n") && !chatText.contains("folder: "))
        #expect(try parse(chatText, id: "x").mode == .chat)
        #expect(try parse(chatText, id: "x").folder == nil)
        let written = try parse("---\nmode: chat\nfolder: \"/Users/me/Notes\"\n---\nGo.")
        #expect(written.mode == .chat && written.folder == nil)
    }

    @Test("A file with no mode is an agent, in the folder it names or its own")
    func modeLeftOut() throws {
        let task = try parse("---\nfolder: /Users/me/Notes\n---\nGo.")
        #expect(task.mode == .agent)
        #expect(task.folder == "/Users/me/Notes")
        #expect(try parse("---\nmode: \"\"\n---\nGo.").mode == .agent)
        #expect(try parse("---\nmode: CHAT\n---\nGo.").mode == .chat)
    }

    @Test("A quote, a backslash and a number sign in a value come back as they were")
    func roundTripAwkwardValues() throws {
        let task = ScheduledTask(
            id: "awkward",
            name: "Say \"hi\" \\ then # leave",
            instructions: "Go.",
            model: "org/Model \"x\"",
            modelFolder: "C:\\models # one",
            folder: "/Users/me/Notes #1/\"drafts\""
        )
        let back = try parse(ScheduledTaskDocument.text(for: task), id: "awkward")
        #expect(back == task)
    }

    @Test("A name that runs over several lines is written on one")
    func multilineName() throws {
        let task = ScheduledTask(id: "x", name: "First\nSecond\r\nThird", instructions: "Go.")
        let text = ScheduledTaskDocument.text(for: task)
        #expect(text.contains("name: \"First Second Third\"\n"))
        #expect(try parse(text, id: "x").name == "First Second Third")
    }

    @Test("A model's folder is written only with a model, and a task with neither has neither line")
    func modelLines() throws {
        let without = ScheduledTask(id: "x", name: "X", instructions: "Go.", modelFolder: "/models")
        let text = ScheduledTaskDocument.text(for: without)
        #expect(!text.contains("model"))
        #expect(!text.contains("folder"))
        #expect(text.contains("mode: agent\n"))
        #expect(!text.contains("created"))
        #expect(text.contains("status: active\n"))

        let with = ScheduledTask(id: "x", name: "X", instructions: "Go.", model: "org/M")
        let modelOnly = ScheduledTaskDocument.text(for: with)
        #expect(modelOnly.contains("model: \"org/M\"\n"))
        #expect(!modelOnly.contains("model-folder"))
    }

    @Test("A model-folder with no model is not read")
    func modelFolderNeedsAModel() throws {
        let task = try parse("---\nmodel-folder: /models\n---\nGo.")
        #expect(task.model == nil)
        #expect(task.modelFolder == nil)
    }

    @Test("Instructions are trimmed, and a line of hyphens inside them is theirs")
    func instructions() throws {
        let text = "---\nname: X\n---\n\n\n  First.\n---\nSecond.  \n\n"
        #expect(try parse(text).instructions == "First.\n---\nSecond.")
        let written = ScheduledTaskDocument.text(
            for: ScheduledTask(id: "x", name: "X", instructions: "  \n First.\n---\nSecond.\n\n")
        )
        #expect(written.hasSuffix("\n\nFirst.\n---\nSecond.\n"))
        #expect(try parse(written).instructions == "First.\n---\nSecond.")
    }

    // MARK: Defaults

    @Test("With no name the task is named by its folder, and with no schedule it is manual")
    func defaults() throws {
        let task = try parse("---\n---\nGo.", id: "from-the-folder")
        #expect(task.id == "from-the-folder")
        #expect(task.name == "from-the-folder")
        #expect(task.schedule.cadence == .manual)
        #expect(task.model == nil && task.folder == nil)
        #expect(task.mode == .agent)
        #expect(!task.isPaused)
        #expect(task.created == nil)
    }

    @Test("Empty values count as no value")
    func emptyValues() throws {
        let task = try parse(
            "---\nname: \"\"\nschedule: \"\"\ntime: \"\"\nday: \"\"\nminute: \"\"\nevery: \"\"\n"
                + "cron: \"\"\nmode: \"\"\nmodel: \"\"\nfolder: \"\"\n---\nGo.",
            id: "plain"
        )
        #expect(task.name == "plain")
        #expect(task.schedule == TaskSchedule(cadence: .manual))
        #expect(task.model == nil)
        #expect(task.folder == nil)
        #expect(task.mode == .agent)
    }

    @Test("Hand-written settings are read in any case, and a time and a day can be set for any cadence")
    func handWritten() throws {
        let task = try parse(
            "---\nname: Notes\nschedule: Weekdays\ntime: 7:30\nday: SUNDAY\nstatus: Paused\n"
                + "created: 2026-12-20T09:00:00Z\n---\nGo."
        )
        #expect(task.schedule == TaskSchedule(cadence: .weekdays, hour: 7, minute: 30, weekday: 1))
        #expect(task.isPaused)
        #expect(task.created == Date(timeIntervalSince1970: 1_797_757_200))
        // Anything but "paused" is active, and a date that is not one is left out.
        let other = try parse("---\nstatus: sleeping\ncreated: yesterday\n---\nGo.")
        #expect(!other.isPaused)
        #expect(other.created == nil)
    }

    @Test("A file with Windows line endings and a byte-order mark is read")
    func windowsFile() throws {
        let mark = String(UnicodeScalar(0xFEFF)!)
        let text =
            mark
            + "---\r\nname: \"Report\"\r\nschedule: daily\r\ntime: \"08:15\"\r\n---\r\n\r\nLine one.\r\nLine two.\r\n"
        let task = try parse(text)
        #expect(task.name == "Report")
        #expect(task.schedule == TaskSchedule(cadence: .daily, hour: 8, minute: 15))
        #expect(task.instructions == "Line one.\nLine two.")
    }

    @Test("A delimiter may have spaces round it")
    func spacedDelimiters() throws {
        let task = try parse("  ---  \nname: X\n\t---\t\nGo.")
        #expect(task.name == "X")
        #expect(task.instructions == "Go.")
    }

    // MARK: Problems

    @Test("A file that does not begin with its settings says how it should")
    func noSettings() throws {
        let expected =
            "TASK.md must begin with its settings between two lines of three hyphens (---), and the instructions after them."
        #expect(problem("Just instructions.") == expected)
        #expect(problem("") == expected)
        #expect(problem("\n---\nname: X\n---\nGo.") == expected)
        // The settings are never closed.
        #expect(problem("---\nname: X\nGo.") == expected)
    }

    @Test("A file with no instructions says so")
    func noInstructions() throws {
        let expected =
            "TASK.md has no instructions. Write what the model should do after the second line of three hyphens."
        #expect(problem("---\nname: X\n---") == expected)
        #expect(problem("---\nname: X\n---\n  \n\n") == expected)
    }

    @Test("A schedule, a time and a day that are not understood are named, with what to write")
    func badSettings() throws {
        #expect(
            problem("---\nschedule: fortnightly\n---\nGo.")
                == "schedule in TASK.md is \(open)fortnightly\(close). It can be: minutes, hourly, daily, weekdays, weekly, custom, manual."
        )
        #expect(
            problem("---\ntime: 9am\n---\nGo.")
                == "time in TASK.md is \(open)9am\(close). Write the hour and the minute on the 24-hour clock, such as \"09:00\"."
        )
        #expect(
            problem("---\ntime: \"25:00\"\n---\nGo.")
                == "time in TASK.md is \(open)25:00\(close). Write the hour and the minute on the 24-hour clock, such as \"09:00\"."
        )
        #expect(
            problem("---\nday: someday\n---\nGo.")
                == "day in TASK.md is \(open)someday\(close). Write the day's name in English, such as monday."
        )
    }

    @Test("A mode, a minute, a count of minutes and a custom schedule that are not understood are named")
    func badNewSettings() {
        #expect(
            problem("---\nmode: robot\n---\nGo.") == "mode in TASK.md is \(open)robot\(close). It can be: agent, chat."
        )
        let minute = "Write the minute of the hour, from 0 to 59."
        for bad in ["60", "-1", "x", "1.5"] {
            #expect(
                problem("---\nschedule: hourly\nminute: \(bad)\n---\nGo.")
                    == "minute in TASK.md is \(open)\(bad)\(close). \(minute)"
            )
        }
        let every = "Write how many minutes apart the runs are, from 1 to 1440."
        for bad in ["0", "1441", "x", "-3"] {
            #expect(problem("---\nevery: \(bad)\n---\nGo.") == "every in TASK.md is \(open)\(bad)\(close). \(every)")
        }
        #expect(
            problem("---\nschedule: custom\ncron: \"61 * * * *\"\n---\nGo.")
                == "cron in TASK.md cannot be used. The minute of the schedule is \(open)61\(close). It can be * for "
                + "every one, a number from 0 to 59, a range such as 0-4, a list with commas, or any of those with a "
                + "step, such as */5."
        )
        // A custom schedule with no cron says how one is written.
        #expect(
            problem("---\nschedule: custom\n---\nGo.").hasPrefix(
                "cron in TASK.md cannot be used. A custom schedule is five fields"
            )
        )
    }

    @Test("A cron that is wrong in a task that is not custom is ignored, and a custom one is read")
    func cronOnlyForCustom() throws {
        let daily = try parse("---\nschedule: daily\ntime: \"08:00\"\ncron: nonsense\n---\nGo.")
        #expect(daily.schedule.cadence == .daily)
        #expect(daily.schedule.problem == nil)
        let custom = try parse("---\nschedule: custom\ncron: \"*/10 * * * *\"\n---\nGo.")
        #expect(custom.schedule == TaskSchedule(cadence: .custom, cron: "*/10 * * * *"))
        let minutes = try parse("---\nschedule: minutes\nevery: 90\n---\nGo.")
        #expect(minutes.schedule == TaskSchedule(cadence: .minutes, interval: 90))
    }

    @Test("Only an hourly task reads a minute; for any other the minute is its time's")
    func minuteOnlyForHourly() throws {
        let hourly = try parse("---\nschedule: hourly\nminute: 30\n---\nGo.")
        #expect(hourly.schedule == TaskSchedule(cadence: .hourly, minute: 30))
        #expect(try parse("---\nschedule: hourly\ntime: \"05:10\"\n---\nGo.").schedule.minute == 10)
        let daily = try parse("---\nschedule: daily\ntime: \"08:15\"\nminute: 30\n---\nGo.")
        #expect(daily.schedule == TaskSchedule(cadence: .daily, hour: 8, minute: 15))
        // A bad one is ignored too.
        let ignored = try parse("---\nschedule: weekly\ntime: \"08:15\"\nminute: 99\n---\nGo.")
        #expect(ignored.schedule.minute == 15)
        #expect(try parse("---\nschedule: daily\nminute: soon\n---\nGo.").schedule.minute == 0)
        #expect(try parse("---\nschedule: manual\nminute: soon\n---\nGo.").schedule.cadence == .manual)
    }

    // MARK: Entries, problems, runs and state

    @Test("An entry is usable unless it carries a problem, and is known by its task's id")
    func entry() {
        let task = ScheduledTask(id: "x", name: "X", instructions: "")
        #expect(ScheduledTaskEntry(task: task).isUsable)
        #expect(ScheduledTaskEntry(task: task).id == "x")
        let broken = ScheduledTaskEntry(task: task, problem: "No.")
        #expect(!broken.isUsable)
        #expect(broken.problem == "No.")
        #expect(ScheduledTaskProblem("No.").message == "No.")
    }

    @Test("A run is saved with the words its file uses, and holds nothing of the conversation")
    func runRoundTrip() throws {
        let run = ScheduledRun(
            trigger: .catchUp,
            scheduledFor: Date(timeIntervalSince1970: 1_000),
            startedAt: Date(timeIntervalSince1970: 2_000),
            endedAt: Date(timeIntervalSince1970: 3_000),
            outcome: .interrupted,
            chatID: UUID(),
            message: "LocalAgent was closing."
        )
        #expect(try roundTrip(run) == run)
        let object = try jsonObject(run)
        #expect(object["trigger"] as? String == "catch_up")
        #expect(object["outcome"] as? String == "interrupted")
        #expect(
            Set(object.keys) == [
                "id", "trigger", "scheduledFor", "startedAt", "endedAt", "outcome", "chatID", "message",
            ]
        )

        let started = ScheduledRun(trigger: .manual, startedAt: Date(timeIntervalSince1970: 2_000))
        #expect(started.outcome == nil && started.endedAt == nil && started.chatID == nil)
        #expect(try roundTrip(started) == started)
        #expect(ScheduledRun.Trigger.schedule.rawValue == "schedule")
        #expect(
            ScheduledRun.Outcome.allCasesForTest.map(\.rawValue) == [
                "completed", "failed", "stopped", "skipped", "interrupted",
            ]
        )
    }

    @Test("A task's state is how far its schedule was dealt with")
    func state() throws {
        #expect(ScheduledTaskState().handledThrough == nil)
        let state = ScheduledTaskState(handledThrough: Date(timeIntervalSince1970: 5))
        #expect(try roundTrip(state) == state)
    }
}

extension ScheduledRun.Outcome {
    /// Every outcome, in the order the type declares them.
    static let allCasesForTest: [Self] = [.completed, .failed, .stopped, .skipped, .interrupted]
}
