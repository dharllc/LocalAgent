import Foundation
import Testing

@testable import AppCore

/// When a scheduled task is due: the arithmetic over a calendar, and the time as a task's
/// file writes it. Dates are in UTC so that the answers do not depend on the Mac.
@Suite("Scheduled tasks: schedules")
struct TaskScheduleTests {
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// A time in December 2026. The 18th is a Friday, the 19th a Saturday, the 20th a
    /// Sunday and the 21st a Monday.
    func december(_ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Date {
        calendar.date(
            from: DateComponents(
                year: 2026,
                month: 12,
                day: day,
                hour: hour,
                minute: minute,
                second: second
            )
        )!
    }

    // MARK: Daily

    @Test("A daily task is next due at its time, today if that is still to come, else tomorrow")
    func dailyNext() {
        let schedule = TaskSchedule(cadence: .daily, hour: 9, minute: 30)
        #expect(schedule.next(after: december(20, 8, 0), calendar: calendar) == december(20, 9, 30))
        #expect(schedule.next(after: december(20, 9, 29, 59), calendar: calendar) == december(20, 9, 30))
        // The time itself is not after itself.
        #expect(schedule.next(after: december(20, 9, 30), calendar: calendar) == december(21, 9, 30))
        #expect(schedule.next(after: december(20, 23, 0), calendar: calendar) == december(21, 9, 30))
    }

    @Test("A daily task was last due at its time, the instant itself included")
    func dailyLatest() {
        let schedule = TaskSchedule(cadence: .daily, hour: 9, minute: 30)
        #expect(schedule.latest(atOrBefore: december(20, 12, 0), calendar: calendar) == december(20, 9, 30))
        #expect(schedule.latest(atOrBefore: december(20, 9, 30), calendar: calendar) == december(20, 9, 30))
        #expect(schedule.latest(atOrBefore: december(20, 9, 30, 1), calendar: calendar) == december(20, 9, 30))
        #expect(schedule.latest(atOrBefore: december(20, 9, 29, 59), calendar: calendar) == december(19, 9, 30))
        #expect(schedule.latest(atOrBefore: december(20, 3, 0), calendar: calendar) == december(19, 9, 30))
    }

    // MARK: Minutes

    private var newYork: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    @Test("A task that runs every so many minutes is due on the multiples of them from midnight")
    func minutes() {
        let schedule = TaskSchedule(cadence: .minutes, interval: 15)
        #expect(schedule.next(after: december(20, 10, 0), calendar: calendar) == december(20, 10, 15))
        #expect(schedule.next(after: december(20, 10, 7, 30), calendar: calendar) == december(20, 10, 15))
        #expect(schedule.next(after: december(20, 0, 0), calendar: calendar) == december(20, 0, 15))
        #expect(schedule.latest(atOrBefore: december(20, 10, 7, 30), calendar: calendar) == december(20, 10, 0))
        // At a boundary, the latest is that boundary.
        #expect(schedule.latest(atOrBefore: december(20, 10, 15), calendar: calendar) == december(20, 10, 15))
        #expect(schedule.latest(atOrBefore: december(20, 10, 14, 59), calendar: calendar) == december(20, 10, 0))
        #expect(schedule.latest(atOrBefore: december(20, 0, 0), calendar: calendar) == december(20, 0, 0))
    }

    @Test("A count that does not divide the day starts again at midnight, so the day's first minute is a run")
    func minutesRestartAtMidnight() {
        let schedule = TaskSchedule(cadence: .minutes, interval: 7)
        // 7 times 205 is 1435: the last run of the day is at 23:55, and the next is at midnight, not 00:02.
        #expect(schedule.next(after: december(20, 23, 48), calendar: calendar) == december(20, 23, 55))
        #expect(schedule.next(after: december(20, 23, 55), calendar: calendar) == december(21, 0, 0))
        #expect(schedule.next(after: december(20, 23, 59), calendar: calendar) == december(21, 0, 0))
        #expect(schedule.next(after: december(21, 0, 0), calendar: calendar) == december(21, 0, 7))
        #expect(schedule.latest(atOrBefore: december(20, 23, 59, 30), calendar: calendar) == december(20, 23, 55))
        #expect(schedule.latest(atOrBefore: december(21, 0, 3), calendar: calendar) == december(21, 0, 0))
    }

    @Test("The minutes are counted from midnight in the calendar's own time zone")
    func minutesInAZone() {
        let schedule = TaskSchedule(cadence: .minutes, interval: 7)
        let midnight = newYork.date(from: DateComponents(year: 2026, month: 12, day: 20))!
        // Midnight in New York is 05:00 in UTC, and 05:00 is not a multiple of 7 from midnight in UTC.
        #expect(
            schedule.next(after: midnight.addingTimeInterval(10 * 60), calendar: newYork)
                == midnight.addingTimeInterval(14 * 60)
        )
        #expect(
            schedule.latest(atOrBefore: midnight.addingTimeInterval(10 * 60), calendar: newYork)
                == midnight.addingTimeInterval(7 * 60)
        )
    }

    @Test("A count of the whole day runs once a day, at midnight")
    func minutesOfADay() {
        let schedule = TaskSchedule(cadence: .minutes, interval: 1440)
        #expect(schedule.next(after: december(20, 10, 0), calendar: calendar) == december(21, 0, 0))
        #expect(schedule.next(after: december(20, 0, 0), calendar: calendar) == december(21, 0, 0))
        #expect(schedule.latest(atOrBefore: december(20, 23, 59), calendar: calendar) == december(20, 0, 0))
    }

    @Test("A count set in code that is not from 1 to 1440 is held to those")
    func minutesClamped() {
        let none = TaskSchedule(cadence: .minutes, interval: 0)
        #expect(none.next(after: december(20, 10, 0), calendar: calendar) == december(20, 10, 1))
        #expect(
            TaskSchedule(cadence: .minutes, interval: -5).next(after: december(20, 10, 0), calendar: calendar)
                == december(20, 10, 1)
        )
        #expect(
            TaskSchedule(cadence: .minutes, interval: 1).latest(atOrBefore: december(20, 10, 0, 40), calendar: calendar)
                == december(20, 10, 0)
        )
        let long = TaskSchedule(cadence: .minutes, interval: 5000)
        #expect(long.next(after: december(20, 10, 0), calendar: calendar) == december(21, 0, 0))
        #expect(long.latest(atOrBefore: december(20, 10, 0), calendar: calendar) == december(20, 0, 0))
        #expect(TaskSchedule.intervals == 1...1440)
    }

    // MARK: Hourly

    @Test("An hourly task is due at its minute past the hour")
    func hourly() {
        let schedule = TaskSchedule(cadence: .hourly, hour: 4, minute: 17)
        #expect(schedule.next(after: december(20, 10, 30), calendar: calendar) == december(20, 11, 17))
        #expect(schedule.next(after: december(20, 10, 10), calendar: calendar) == december(20, 10, 17))
        #expect(schedule.next(after: december(20, 10, 17), calendar: calendar) == december(20, 11, 17))
        #expect(schedule.next(after: december(20, 23, 59), calendar: calendar) == december(21, 0, 17))
        #expect(schedule.latest(atOrBefore: december(20, 10, 30), calendar: calendar) == december(20, 10, 17))
        #expect(schedule.latest(atOrBefore: december(20, 10, 17), calendar: calendar) == december(20, 10, 17))
        #expect(schedule.latest(atOrBefore: december(21, 0, 17, 1), calendar: calendar) == december(21, 0, 17))
        #expect(schedule.latest(atOrBefore: december(20, 10, 16, 59), calendar: calendar) == december(20, 9, 17))
    }

    @Test("An hourly task at minute 0 is due on the hour")
    func hourlyOnTheHour() {
        let schedule = TaskSchedule(cadence: .hourly, minute: 0)
        #expect(schedule.next(after: december(20, 10, 30), calendar: calendar) == december(20, 11, 0))
        #expect(schedule.latest(atOrBefore: december(20, 10, 0), calendar: calendar) == december(20, 10, 0))
    }

    // MARK: Custom

    @Test("A custom schedule is due when its five fields say, and gives the same times as the expression")
    func custom() throws {
        let schedule = TaskSchedule(cadence: .custom, cron: "30 8 * * 1-5")
        let expression = try CronExpression("30 8 * * 1-5")
        #expect(schedule.problem == nil)
        // Friday the 18th, then Monday the 21st.
        #expect(schedule.next(after: december(18, 9, 0), calendar: calendar) == december(21, 8, 30))
        #expect(
            schedule.next(after: december(18, 9, 0), calendar: calendar)
                == expression.next(after: december(18, 9, 0), calendar: calendar)
        )
        #expect(schedule.latest(atOrBefore: december(21, 8, 0), calendar: calendar) == december(18, 8, 30))
        #expect(schedule.latest(atOrBefore: december(21, 8, 30), calendar: calendar) == december(21, 8, 30))
    }

    @Test("A custom schedule that cannot be read has no time, and says why")
    func customUnreadable() {
        for cron in ["", "nonsense", "61 * * * *", "0 0 31 2 *"] {
            let schedule = TaskSchedule(cadence: .custom, cron: cron)
            #expect(schedule.next(after: december(20, 9, 0), calendar: calendar) == nil, "\(cron)")
            #expect(schedule.latest(atOrBefore: december(20, 9, 0), calendar: calendar) == nil, "\(cron)")
            #expect(schedule.problem?.isEmpty == false, "\(cron)")
        }
        #expect(TaskSchedule(cadence: .custom, cron: "").problem == CronExpression.shape)
    }

    @Test("Only a custom schedule can have a problem")
    func problemOnlyForCustom() {
        for cadence in TaskSchedule.Cadence.allCases where cadence != .custom {
            #expect(TaskSchedule(cadence: cadence, cron: "nonsense").problem == nil)
        }
    }

    // MARK: Weekdays

    @Test("A weekday task passes over Saturday and Sunday going forward")
    func weekdaysNext() {
        let schedule = TaskSchedule(cadence: .weekdays, hour: 9, minute: 0)
        #expect(schedule.next(after: december(17, 12, 0), calendar: calendar) == december(18, 9, 0))
        #expect(schedule.next(after: december(18, 8, 0), calendar: calendar) == december(18, 9, 0))
        // After Friday's time, the next is Monday's: Saturday's and Sunday's are passed over.
        #expect(schedule.next(after: december(18, 9, 0), calendar: calendar) == december(21, 9, 0))
        #expect(schedule.next(after: december(19, 12, 0), calendar: calendar) == december(21, 9, 0))
        #expect(schedule.next(after: december(20, 12, 0), calendar: calendar) == december(21, 9, 0))
        #expect(schedule.next(after: december(21, 8, 0), calendar: calendar) == december(21, 9, 0))
    }

    @Test("A weekday task passes over Saturday and Sunday going back")
    func weekdaysLatest() {
        let schedule = TaskSchedule(cadence: .weekdays, hour: 9, minute: 0)
        #expect(schedule.latest(atOrBefore: december(18, 12, 0), calendar: calendar) == december(18, 9, 0))
        #expect(schedule.latest(atOrBefore: december(18, 9, 0), calendar: calendar) == december(18, 9, 0))
        #expect(schedule.latest(atOrBefore: december(19, 12, 0), calendar: calendar) == december(18, 9, 0))
        #expect(schedule.latest(atOrBefore: december(20, 12, 0), calendar: calendar) == december(18, 9, 0))
        #expect(schedule.latest(atOrBefore: december(21, 8, 0), calendar: calendar) == december(18, 9, 0))
        #expect(schedule.latest(atOrBefore: december(21, 9, 0), calendar: calendar) == december(21, 9, 0))
    }

    // MARK: Weekly

    @Test("A weekly task is due on its day of the week, numbered from Sunday as 1")
    func weekly() {
        let monday = TaskSchedule(cadence: .weekly, hour: 9, minute: 0, weekday: 2)
        #expect(monday.next(after: december(20, 12, 0), calendar: calendar) == december(21, 9, 0))
        #expect(monday.next(after: december(21, 9, 0), calendar: calendar) == december(28, 9, 0))
        #expect(monday.latest(atOrBefore: december(21, 9, 0), calendar: calendar) == december(21, 9, 0))
        #expect(monday.latest(atOrBefore: december(21, 8, 59), calendar: calendar) == december(14, 9, 0))
        #expect(monday.latest(atOrBefore: december(20, 12, 0), calendar: calendar) == december(14, 9, 0))

        let sunday = TaskSchedule(cadence: .weekly, hour: 18, minute: 15, weekday: 1)
        #expect(sunday.next(after: december(18, 12, 0), calendar: calendar) == december(20, 18, 15))
        #expect(sunday.latest(atOrBefore: december(20, 18, 14), calendar: calendar) == december(13, 18, 15))

        let saturday = TaskSchedule(cadence: .weekly, hour: 7, minute: 0, weekday: 7)
        #expect(saturday.next(after: december(18, 12, 0), calendar: calendar) == december(19, 7, 0))
    }

    // MARK: Manual

    @Test("A manual task is never due by itself")
    func manual() {
        let schedule = TaskSchedule(cadence: .manual)
        #expect(schedule.next(after: december(20, 12, 0), calendar: calendar) == nil)
        #expect(schedule.latest(atOrBefore: december(20, 12, 0), calendar: calendar) == nil)
    }

    // MARK: Cadences

    @Test("Only the cadences that name a time of day take one")
    func takesTime() {
        let takers = TaskSchedule.Cadence.allCases.filter(\.takesTime)
        #expect(takers == [.daily, .weekdays, .weekly])
        #expect(
            TaskSchedule.Cadence.allCases.map(\.rawValue)
                == ["minutes", "hourly", "daily", "weekdays", "weekly", "custom", "manual"]
        )
    }

    @Test("A schedule starts as daily at nine on a Monday")
    func defaults() {
        let schedule = TaskSchedule()
        #expect(schedule.cadence == .daily)
        #expect((schedule.hour, schedule.minute, schedule.weekday) == (9, 0, 2))
        #expect(schedule.interval == 15)
        #expect(schedule.cron == "")
    }

    // MARK: Times

    @Test("A time is written with two digits for each of the hour and the minute")
    func writtenTime() {
        #expect(TaskSchedule(hour: 9, minute: 5).time == "09:05")
        #expect(TaskSchedule(hour: 23, minute: 59).time == "23:59")
        #expect(TaskSchedule(hour: 0, minute: 0).time == "00:00")
    }

    @Test(
        "A time is read as hours and minutes on the 24-hour clock",
        arguments: [
            ("09:05", 9, 5), ("9:05", 9, 5), ("9:5", 9, 5), ("00:00", 0, 0), ("23:59", 23, 59),
        ]
    )
    func readTime(text: String, hour: Int, minute: Int) throws {
        let time = try #require(TaskSchedule.time(text))
        #expect((time.hour, time.minute) == (hour, minute))
    }

    @Test(
        "Anything else is not a time",
        arguments: ["", ":", "9", "9:", ":30", "24:00", "9:60", "009:00", "9:005", "a:b", "9:30:00", "-1:30", "9 :30"]
    )
    func notATime(text: String) {
        #expect(TaskSchedule.time(text) == nil)
    }

    @Test("The days of the week are named from Sunday")
    func dayNames() {
        #expect(TaskSchedule.dayNames.count == 7)
        #expect(TaskSchedule.dayNames.first == "sunday")
        #expect(TaskSchedule.dayNames.last == "saturday")
    }
}
