import AppCore
import Foundation
import Testing

@testable import AppUI

@Suite("ChatDateGrouping", .hangBackstop)
struct ChatDateGroupingTests {
    let calendar: Calendar
    /// Noon on 20 November 2026, UTC.
    let now: Date

    init() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        self.calendar = calendar
        now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 12))!
    }

    private func summary(_ title: String, daysAgo: Int, hour: Int = 9) -> ChatSummary {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: now))!
        let date = calendar.date(byAdding: .hour, value: hour, to: day)!
        return ChatSummary(id: UUID(), title: title, updatedAt: date)
    }

    @Test("Chats fall into Today, Yesterday, the previous 7 and 30 days, then months")
    func buckets() {
        let summaries = [
            summary("this morning", daysAgo: 0),
            summary("midnight", daysAgo: 0, hour: 0),
            summary("yesterday", daysAgo: 1, hour: 23),
            summary("two days", daysAgo: 2),
            summary("a week", daysAgo: 7, hour: 0),
            summary("eight days", daysAgo: 8),
            summary("thirty days", daysAgo: 30, hour: 0),
            summary("october", daysAgo: 31),
            summary("also october", daysAgo: 45),
            summary("last year", daysAgo: 400),
        ]
        let groups = ChatDateGrouping.groups(for: summaries.shuffled(), now: now, calendar: calendar)

        #expect(
            groups.map(\.title) == [
                "Today", "Yesterday", "Previous 7 Days", "Previous 30 Days", "October 2026", "October 2025",
            ]
        )
        #expect(
            groups.map { $0.chats.map(\.title) } == [
                ["this morning", "midnight"],
                ["yesterday"],
                ["two days", "a week"],
                ["eight days", "thirty days"],
                ["october", "also october"],
                ["last year"],
            ]
        )
        #expect(Set(groups.map(\.id)).count == groups.count)
    }

    @Test("A chat dated in the future counts as today")
    func future() {
        let groups = ChatDateGrouping.groups(for: [summary("tomorrow", daysAgo: -1)], now: now, calendar: calendar)
        #expect(groups.map(\.title) == ["Today"])
    }

    @Test("A calendar with no locale still names months")
    func noLocale() {
        var plain = Calendar(identifier: .gregorian)
        plain.timeZone = calendar.timeZone
        plain.locale = nil
        let groups = ChatDateGrouping.groups(for: [summary("old", daysAgo: 400)], now: now, calendar: plain)
        #expect(groups.first?.title.contains("2025") == true)
    }

    @Test("No chats, no groups")
    func empty() {
        #expect(ChatDateGrouping.groups(for: [], now: now, calendar: calendar).isEmpty)
    }

    @Test("The day boundary follows the calendar's time zone")
    func timeZone() {
        var tokyo = calendar
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        // 20:00 UTC on the 19th is already the 20th in Tokyo.
        let late = calendar.date(from: DateComponents(year: 2026, month: 11, day: 19, hour: 20))!
        let chat = ChatSummary(id: UUID(), title: "late", updatedAt: late)
        #expect(ChatDateGrouping.groups(for: [chat], now: now, calendar: calendar).first?.title == "Yesterday")
        #expect(ChatDateGrouping.groups(for: [chat], now: now, calendar: tokyo).first?.title == "Today")
    }
}
