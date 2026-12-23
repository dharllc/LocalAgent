import AppCore
import Foundation

/// A sidebar section: chats that fall in the same date bucket.
struct ChatGroup: Identifiable, Hashable {
    var title: String
    var chats: [ChatSummary]

    var id: String { title }
}

/// Groups chats for the sidebar: Today, Yesterday, Previous 7 Days, Previous 30 Days, then
/// one group per month ("October 2026"). Pure; the clock and calendar are passed in.
enum ChatDateGrouping {
    static func groups(for summaries: [ChatSummary], now: Date, calendar: Calendar) -> [ChatGroup] {
        let startOfToday = calendar.startOfDay(for: now)
        var monthFormat = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.wide).year()
        if let locale = calendar.locale {
            monthFormat = monthFormat.locale(locale)
        }

        var groups: [ChatGroup] = []
        for summary in summaries.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let title = title(
                for: summary.updatedAt,
                startOfToday: startOfToday,
                calendar: calendar,
                monthFormat: monthFormat
            )
            if groups.last?.title == title {
                groups[groups.count - 1].chats.append(summary)
            } else {
                groups.append(ChatGroup(title: title, chats: [summary]))
            }
        }
        return groups
    }

    private static func title(
        for date: Date,
        startOfToday: Date,
        calendar: Calendar,
        monthFormat: Date.FormatStyle
    ) -> String {
        let buckets: [(daysBack: Int, title: String)] = [
            (0, "Today"), (1, "Yesterday"), (7, "Previous 7 Days"), (30, "Previous 30 Days"),
        ]
        for bucket in buckets {
            if let start = calendar.date(byAdding: .day, value: -bucket.daysBack, to: startOfToday), date >= start {
                return bucket.title
            }
        }
        return date.formatted(monthFormat)
    }
}
