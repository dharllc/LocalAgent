import Foundation

/// A schedule written as five fields, the way `cron` writes one: minute, hour, day of the
/// month, month and day of the week. `*/15 * * * *` is every 15 minutes; `30 8 * * 1-5` is
/// 8:30 on weekdays. See docs/spec/tasks.md, "A custom schedule".
///
/// A field is `*` for every value, a number, a range (`1-5`), a list (`0,30`), or any of
/// those with a step (`*/15`, `10-50/10`, `5/20`). Months and days of the week can be
/// written by their first three letters in English. The day of the week counts from
/// Sunday as 0, and 7 is Sunday too. When both the day of the month and the day of the
/// week are narrowed, a day that matches either one counts, as in `cron`.
///
/// Times are local time, read from the clock: on the night the clocks change, a time the
/// clock skips does not come, and a time it shows twice comes twice.
public struct CronExpression: Hashable, Sendable {
    public var minutes: Set<Int>
    public var hours: Set<Int>
    public var days: Set<Int>
    public var months: Set<Int>
    /// Days of the week, 0 for Sunday to 6 for Saturday.
    public var weekdays: Set<Int>

    /// How far ahead, or back, a time is looked for. A schedule that names 29 February
    /// can be eight years from its next time.
    public static let horizon: TimeInterval = 9 * 366 * 24 * 60 * 60

    static let example = "*/15 * * * *"
    static let shape =
        "A custom schedule is five fields: minute, hour, day of the month, month and day of the week. "
        + "\u{201C}\(example)\u{201D} is every 15 minutes."

    private struct Field {
        var name: String
        var range: ClosedRange<Int>
        var names: [String] = []
        /// The number a name stands for is its place in `names` plus this.
        var firstName = 0
    }

    private static let fields = [
        Field(name: "minute", range: 0...59),
        Field(name: "hour", range: 0...23),
        Field(name: "day of the month", range: 1...31),
        Field(
            name: "month",
            range: 1...12,
            names: ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"],
            firstName: 1
        ),
        Field(name: "day of the week", range: 0...7, names: ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]),
    ]

    /// The most days each month can have, January first.
    private static let longest = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

    /// Reads a schedule. The error says what is wrong, in words for the person who wrote it.
    public init(_ text: String) throws(ScheduledTaskProblem) {
        let written = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard written.count == Self.fields.count else { throw ScheduledTaskProblem(Self.shape) }
        var sets: [Set<Int>] = []
        for (field, text) in zip(Self.fields, written) {
            sets.append(try Self.values(of: text, in: field))
        }
        minutes = sets[0]
        hours = sets[1]
        days = sets[2]
        months = sets[3]
        // Sunday can be written as 7.
        weekdays = Set(sets[4].map { $0 % 7 })
        // A day of the month that no named month has never comes, unless a day of the week is named too.
        let comes = months.contains { month in days.contains { $0 <= Self.longest[month - 1] } }
        guard comes || restrictsWeekday else {
            throw ScheduledTaskProblem("The schedule names a day that none of its months has, so it would never run.")
        }
    }

    /// The numbers one field names.
    private static func values(of text: String, in field: Field) throws(ScheduledTaskProblem) -> Set<Int> {
        var values: Set<Int> = []
        for item in text.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = item.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let step = parts.count == 2 ? Int(parts[1]) : 1
            guard parts.count <= 2, let step, step > 0,
                let span = span(of: parts[0], in: field, open: parts.count == 2)
            else {
                throw ScheduledTaskProblem(
                    "The \(field.name) of the schedule is \u{201C}\(text)\u{201D}. It can be * for every one, a "
                        + "number from \(field.range.lowerBound) to \(field.range.upperBound), a range such as "
                        + "\(field.range.lowerBound)-\(field.range.lowerBound + 4), a list with commas, or any of "
                        + "those with a step, such as */\(field.range.lowerBound + 5)."
                )
            }
            values.formUnion(stride(from: span.lowerBound, through: span.upperBound, by: step))
        }
        return values
    }

    /// The values one item of a field runs over, before its step: every value for `*`,
    /// one value, or a range. A single value with a step runs from it to the field's end.
    private static func span(of text: String, in field: Field, open: Bool) -> ClosedRange<Int>? {
        if text == "*" { return field.range }
        let ends = text.split(separator: "-", omittingEmptySubsequences: false).map { number(String($0), in: field) }
        guard ends.count <= 2, let first = ends[0] else { return nil }
        guard ends.count == 2 else { return first...(open ? field.range.upperBound : first) }
        guard let last = ends[1], first <= last else { return nil }
        return first...last
    }

    /// A number of a field, written in digits or by name.
    private static func number(_ text: String, in field: Field) -> Int? {
        if let index = field.names.firstIndex(of: text.lowercased()) { return index + field.firstName }
        guard let number = Int(text), text.allSatisfy(\.isNumber), field.range.contains(number) else { return nil }
        return number
    }

    private var restrictsDay: Bool { days.count < 31 }
    private var restrictsWeekday: Bool { weekdays.count < 7 }

    /// Whether the schedule names this day. When it narrows both the day of the month and
    /// the day of the week, either one is enough.
    private func namesDay(of moment: Date, _ calendar: Calendar) -> Bool {
        guard months.contains(calendar.component(.month, from: moment)) else { return false }
        let day = days.contains(calendar.component(.day, from: moment))
        let weekday = weekdays.contains(calendar.component(.weekday, from: moment) - 1)
        return restrictsDay && restrictsWeekday ? day || weekday : day && weekday
    }

    /// The whole minute `date` is in.
    private static func minute(of date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
    }

    /// The first time after `date` the schedule names.
    public func next(after date: Date, calendar: Calendar, within horizon: TimeInterval = horizon) -> Date? {
        var moment = Self.minute(of: date).addingTimeInterval(60)
        let end = date.addingTimeInterval(horizon)
        while moment <= end {
            let minute = calendar.component(.minute, from: moment)
            if !namesDay(of: moment, calendar) {
                // On to the first minute of the next day. Noon is in every day, whatever its clock does.
                let noon = calendar.startOfDay(for: moment).addingTimeInterval(36 * 3600)
                moment = calendar.startOfDay(for: noon)
            } else if !hours.contains(calendar.component(.hour, from: moment)) {
                moment.addTimeInterval(TimeInterval((60 - minute) * 60))
            } else if !minutes.contains(minute) {
                moment.addTimeInterval(60)
            } else {
                return moment
            }
        }
        return nil
    }

    /// The last time the schedule named, `date` itself included.
    public func latest(atOrBefore date: Date, calendar: Calendar, within horizon: TimeInterval = horizon) -> Date? {
        var moment = Self.minute(of: date)
        let end = date.addingTimeInterval(-horizon)
        while moment >= end {
            let minute = calendar.component(.minute, from: moment)
            if !namesDay(of: moment, calendar) {
                // Back to the last minute of the day before.
                moment = calendar.startOfDay(for: moment).addingTimeInterval(-60)
            } else if !hours.contains(calendar.component(.hour, from: moment)) {
                moment.addTimeInterval(TimeInterval(-(minute + 1) * 60))
            } else if !minutes.contains(minute) {
                moment.addTimeInterval(-60)
            } else {
                return moment
            }
        }
        return nil
    }
}
