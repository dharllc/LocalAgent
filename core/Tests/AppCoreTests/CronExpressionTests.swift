import Foundation
import Testing

@testable import AppCore

/// A custom schedule of five fields: how it is read, what it names, and the times it finds.
/// Dates are in UTC unless a test says otherwise, so that the answers do not depend on the Mac.
@Suite("Scheduled tasks: custom schedules")
struct CronExpressionTests {
    private let open = String(UnicodeScalar(0x201C)!)
    private let close = String(UnicodeScalar(0x201D)!)

    let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    let newYork: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    /// A moment written with its offset, such as `2026-12-20T09:30:00Z` or `2026-03-08T01:30:00-05:00`.
    func at(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    func expression(_ text: String) throws -> CronExpression {
        try CronExpression(text)
    }

    func problem(_ text: String) -> String {
        do throws(ScheduledTaskProblem) {
            _ = try CronExpression(text)
        } catch {
            return error.message
        }
        Issue.record("The schedule was read: \(text)")
        return ""
    }

    // MARK: Reading

    @Test("Every form of a field is read: every value, one, a range, a list and a step")
    func syntax() throws {
        #expect(try expression("* * * * *").minutes == Set(0...59))
        #expect(try expression("7 * * * *").minutes == [7])
        #expect(try expression("10-14 * * * *").minutes == [10, 11, 12, 13, 14])
        #expect(try expression("0,30 * * * *").minutes == [0, 30])
        #expect(try expression("*/15 * * * *").minutes == [0, 15, 30, 45])
        #expect(try expression("10-50/10 * * * *").minutes == [10, 20, 30, 40, 50])
        // A single value with a step runs from it to the field's end.
        #expect(try expression("5/20 * * * *").minutes == [5, 25, 45])
        #expect(try expression("1-5,30,*/20 * * * *").minutes == [0, 1, 2, 3, 4, 5, 20, 30, 40])
        #expect(try expression("0 */6 * * *").hours == [0, 6, 12, 18])
        #expect(try expression("0 0 1,15 * *").days == [1, 15])
        #expect(try expression("0 0 * */3 *").months == [1, 4, 7, 10])
        #expect(try expression("0 0 * * 1-5").weekdays == [1, 2, 3, 4, 5])
    }

    @Test("Months and days of the week can be written by name, in any case, and 7 is Sunday")
    func names() throws {
        #expect(try expression("0 0 * jan *").months == [1])
        #expect(try expression("0 0 * DEC *").months == [12])
        #expect(try expression("0 0 * Mar-JUN *").months == [3, 4, 5, 6])
        #expect(try expression("0 0 * sep/2 *").months == [9, 11])
        #expect(try expression("0 0 * * Mon").weekdays == [1])
        #expect(try expression("0 0 * * MON-fri").weekdays == [1, 2, 3, 4, 5])
        #expect(try expression("0 0 * * sun,sat").weekdays == [0, 6])
        #expect(try expression("0 0 * * 7").weekdays == [0])
        #expect(try expression("0 0 * * 5-7").weekdays == [5, 6, 0])
        #expect(try expression("0 0 * * 0-7").weekdays == Set(0...6))
        #expect(try expression("0 0 * * */2").weekdays == [0, 2, 4, 6])
    }

    @Test("The fields may be separated by any run of spaces and tabs")
    func whitespace() throws {
        #expect(try expression("  30\t8   * *  1-5 \n") == expression("30 8 * * 1-5"))
    }

    @Test("A schedule that is not five fields says how it is written")
    func notFiveFields() {
        let expected =
            "A custom schedule is five fields: minute, hour, day of the month, month and day of the week. "
            + "\(open)*/15 * * * *\(close) is every 15 minutes."
        #expect(problem("") == expected)
        #expect(problem("   ") == expected)
        #expect(problem("* * * *") == expected)
        #expect(problem("* * * * * *") == expected)
    }

    @Test("A field that is wrong is named, with its range")
    func badFields() {
        func message(_ field: String, _ text: String, _ low: Int, _ high: Int) -> String {
            "The \(field) of the schedule is \(open)\(text)\(close). It can be * for every one, a number from "
                + "\(low) to \(high), a range such as \(low)-\(low + 4), a list with commas, or any of those with a "
                + "step, such as */\(low + 5)."
        }
        #expect(problem("60 * * * *") == message("minute", "60", 0, 59))
        #expect(problem("* 24 * * *") == message("hour", "24", 0, 23))
        #expect(problem("* * 0 * *") == message("day of the month", "0", 1, 31))
        #expect(problem("* * * 13 *") == message("month", "13", 1, 12))
        #expect(problem("* * * * 8") == message("day of the week", "8", 0, 7))
        // The whole field is quoted, not the item in it.
        #expect(problem("0,99 * * * *") == message("minute", "0,99", 0, 59))
        #expect(problem("* * * * mon-xyz") == message("day of the week", "mon-xyz", 0, 7))
    }

    @Test(
        "Anything else in a field is refused",
        arguments: [
            "a", "-1", "+5", "5-", "-", "5-1", "1-2-3", "*-5", "*/0", "5/0", "*/", "*/x", "1/2/3", "1,", ",1", "1,,2",
            "/5", "\u{663}", "1.5", "fri-mon", "monday",
        ]
    )
    func refused(text: String) {
        #expect(problem("\(text) * * * *").hasPrefix("The minute of the schedule is"))
    }

    @Test("A day that none of the named months has is refused, unless a day of the week is named")
    func neverComes() throws {
        let expected = "The schedule names a day that none of its months has, so it would never run."
        #expect(problem("0 0 31 2 *") == expected)
        #expect(problem("0 0 30 2 *") == expected)
        #expect(problem("0 0 31 4,6,9,11 *") == expected)
        #expect(problem("0 0 30-31 feb *") == expected)
        _ = try expression("0 0 31 2 mon")
        _ = try expression("0 0 29 2 *")
        _ = try expression("0 0 31 2,3 *")
        _ = try expression("0 0 30 4 *")
    }

    // MARK: Finding times

    @Test("The next time is the first minute after the moment that the schedule names")
    func next() throws {
        let daily = try expression("30 8 * * *")
        #expect(daily.next(after: at("2026-12-20T08:00:00Z"), calendar: utc) == at("2026-12-20T08:30:00Z"))
        #expect(daily.next(after: at("2026-12-20T08:29:59Z"), calendar: utc) == at("2026-12-20T08:30:00Z"))
        // A time is not after itself, and the seconds of its minute are part of it.
        #expect(daily.next(after: at("2026-12-20T08:30:00Z"), calendar: utc) == at("2026-12-21T08:30:00Z"))
        #expect(daily.next(after: at("2026-12-20T08:30:30Z"), calendar: utc) == at("2026-12-21T08:30:00Z"))
        #expect(daily.next(after: at("2026-12-31T09:00:00Z"), calendar: utc) == at("2027-01-01T08:30:00Z"))

        let quarter = try expression("*/15 * * * *")
        #expect(quarter.next(after: at("2026-12-20T09:46:00Z"), calendar: utc) == at("2026-12-20T10:00:00Z"))
        #expect(quarter.next(after: at("2026-12-20T23:50:00Z"), calendar: utc) == at("2026-12-21T00:00:00Z"))

        // Monday to Friday: the 18th is a Friday.
        let weekdays = try expression("0 9 * * 1-5")
        #expect(weekdays.next(after: at("2026-12-18T09:00:00Z"), calendar: utc) == at("2026-12-21T09:00:00Z"))
    }

    @Test("The latest time is the last minute at or before the moment that the schedule names")
    func latest() throws {
        let daily = try expression("30 8 * * *")
        #expect(daily.latest(atOrBefore: at("2026-12-20T12:00:00Z"), calendar: utc) == at("2026-12-20T08:30:00Z"))
        #expect(daily.latest(atOrBefore: at("2026-12-20T08:30:00Z"), calendar: utc) == at("2026-12-20T08:30:00Z"))
        #expect(daily.latest(atOrBefore: at("2026-12-20T08:30:59Z"), calendar: utc) == at("2026-12-20T08:30:00Z"))
        #expect(daily.latest(atOrBefore: at("2026-12-20T08:29:59Z"), calendar: utc) == at("2026-12-19T08:30:00Z"))
        #expect(daily.latest(atOrBefore: at("2027-01-01T08:00:00Z"), calendar: utc) == at("2026-12-31T08:30:00Z"))

        let weekdays = try expression("0 9 * * 1-5")
        #expect(weekdays.latest(atOrBefore: at("2026-12-21T08:00:00Z"), calendar: utc) == at("2026-12-18T09:00:00Z"))
    }

    @Test("31 February with a day of the week is read, and runs on that day of the week in February")
    func februaryThirtyFirstOnAMonday() throws {
        let either = try expression("0 0 31 2 mon")
        #expect(either.next(after: at("2026-12-20T00:00:00Z"), calendar: utc) == at("2027-02-01T00:00:00Z"))
        #expect(either.latest(atOrBefore: at("2026-12-20T00:00:00Z"), calendar: utc) == at("2026-02-23T00:00:00Z"))
    }

    @Test("A schedule that names 29 February finds the next leap day, and the last")
    func leapDay() throws {
        let leap = try expression("0 0 29 2 *")
        #expect(leap.next(after: at("2026-12-20T00:00:00Z"), calendar: utc) == at("2028-02-29T00:00:00Z"))
        #expect(leap.next(after: at("2028-02-29T00:00:00Z"), calendar: utc) == at("2032-02-29T00:00:00Z"))
        #expect(leap.latest(atOrBefore: at("2026-12-20T00:00:00Z"), calendar: utc) == at("2024-02-29T00:00:00Z"))
    }

    @Test("When both the day of the month and the day of the week are named, either one counts")
    func eitherDay() throws {
        // The 13th, or a Friday. The 11th and the 18th of December 2026 are Fridays; the 13th a Sunday.
        let either = try expression("0 0 13 * fri")
        #expect(either.next(after: at("2026-12-04T00:00:00Z"), calendar: utc) == at("2026-12-11T00:00:00Z"))
        #expect(either.next(after: at("2026-12-11T00:00:00Z"), calendar: utc) == at("2026-12-13T00:00:00Z"))
        #expect(either.next(after: at("2026-12-13T00:00:00Z"), calendar: utc) == at("2026-12-18T00:00:00Z"))
        #expect(either.latest(atOrBefore: at("2026-12-17T00:00:00Z"), calendar: utc) == at("2026-12-13T00:00:00Z"))

        // Naming only one narrows by only that one: Fridays, or the 13th, and not both together.
        let onlyDays = try expression("0 0 13 * *")
        #expect(onlyDays.next(after: at("2026-12-04T00:00:00Z"), calendar: utc) == at("2026-12-13T00:00:00Z"))
        let onlyWeekdays = try expression("0 0 * * fri")
        #expect(onlyWeekdays.next(after: at("2026-12-11T00:00:00Z"), calendar: utc) == at("2026-12-18T00:00:00Z"))
        // A step over every day of the week narrows nothing.
        let wide = try expression("0 0 13 * 0-7")
        #expect(wide.next(after: at("2026-12-04T00:00:00Z"), calendar: utc) == at("2026-12-13T00:00:00Z"))
    }

    @Test("A month that is not named is passed over")
    func months() throws {
        let summer = try expression("0 12 1 jun-aug *")
        #expect(summer.next(after: at("2026-12-20T00:00:00Z"), calendar: utc) == at("2027-06-01T12:00:00Z"))
        #expect(summer.latest(atOrBefore: at("2026-12-20T00:00:00Z"), calendar: utc) == at("2026-08-01T12:00:00Z"))
    }

    @Test("A search that does not reach a time within its horizon finds none")
    func horizon() throws {
        let leap = try expression("0 0 29 2 *")
        #expect(leap.next(after: at("2026-12-20T00:00:00Z"), calendar: utc, within: 3600) == nil)
        #expect(leap.latest(atOrBefore: at("2026-12-20T00:00:00Z"), calendar: utc, within: 3600) == nil)
        let daily = try expression("0 0 * * *")
        #expect(daily.next(after: at("2026-12-20T00:30:00Z"), calendar: utc, within: 3600) == nil)
        #expect(daily.next(after: at("2026-12-20T00:30:00Z"), calendar: utc, within: 24 * 3600) != nil)
        #expect(daily.latest(atOrBefore: at("2026-12-20T12:00:00Z"), calendar: utc, within: 3600) == nil)
        #expect(daily.latest(atOrBefore: at("2026-12-20T12:00:00Z"), calendar: utc, within: 13 * 3600) != nil)
    }

    @Test("The next time of a time and the latest time of that next time are one")
    func nextAndLatestAgree() throws {
        let texts = [
            "* * * * *", "*/7 * * * *", "30 8 * * *", "0 9 * * 1-5", "15,45 */6 * * *", "0 0 1 * *", "0 0 29 2 *",
            "0 0 13 * fri", "59 23 31 dec *", "0 0 * jun-aug mon",
        ]
        let starts = [
            "2026-12-20T09:30:30Z", "2026-12-31T23:59:59Z", "2027-02-28T00:00:00Z", "2026-03-08T06:59:00Z",
            "2026-11-01T05:59:00Z", "2026-11-01T06:00:00Z",
        ]
        for calendar in [utc, newYork] {
            for text in texts {
                let schedule = try expression(text)
                for start in starts.map(at) {
                    let next = try #require(schedule.next(after: start, calendar: calendar), "\(text)")
                    #expect(next > start, "\(text)")
                    #expect(schedule.latest(atOrBefore: next, calendar: calendar) == next, "\(text)")
                    // Nothing is named between them: just before the next, the latest is no later than the start.
                    let before = try #require(
                        schedule.latest(atOrBefore: next.addingTimeInterval(-60), calendar: calendar)
                    )
                    #expect(before <= start, "\(text)")
                    // And the next after the latest at the start is after the start.
                    if let last = schedule.latest(atOrBefore: start, calendar: calendar) {
                        #expect(last <= start, "\(text)")
                        #expect(try #require(schedule.next(after: last, calendar: calendar)) > last, "\(text)")
                    }
                }
            }
        }
    }

    // MARK: Daylight saving

    @Test("On the night the clocks go forward, a time the clock skips does not come")
    func springForward() throws {
        // 2026-03-08: at 2:00 New York clocks go to 3:00.
        let skipped = try expression("30 2 * * *")
        let start = at("2026-03-08T00:00:00-05:00")
        #expect(skipped.next(after: start, calendar: newYork) == at("2026-03-09T02:30:00-04:00"))
        let before = try expression("30 1 * * *")
        #expect(before.next(after: start, calendar: newYork) == at("2026-03-08T01:30:00-05:00"))
        let after = try expression("30 3 * * *")
        #expect(after.next(after: start, calendar: newYork) == at("2026-03-08T03:30:00-04:00"))
        // Going back from the day after, the skipped time is passed over to the day before.
        #expect(
            skipped.latest(atOrBefore: at("2026-03-08T12:00:00-04:00"), calendar: newYork)
                == at("2026-03-07T02:30:00-05:00")
        )
    }

    @Test("On the night the clocks go back, a time the clock shows twice comes twice")
    func fallBack() throws {
        // 2026-11-01: at 2:00 New York clocks go back to 1:00.
        let twice = try expression("30 1 * * *")
        let first = at("2026-11-01T01:30:00-04:00")
        let second = at("2026-11-01T01:30:00-05:00")
        #expect(second.timeIntervalSince(first) == 3600)
        #expect(twice.next(after: at("2026-11-01T00:00:00-04:00"), calendar: newYork) == first)
        #expect(twice.next(after: first, calendar: newYork) == second)
        #expect(twice.next(after: second, calendar: newYork) == at("2026-11-02T01:30:00-05:00"))
        #expect(twice.latest(atOrBefore: at("2026-11-01T01:45:00-05:00"), calendar: newYork) == second)
        #expect(twice.latest(atOrBefore: at("2026-11-01T01:15:00-05:00"), calendar: newYork) == first)
    }
}
