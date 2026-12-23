import AppCore
import Foundation
import Testing

@testable import AppUI

@Suite("AnalyticsFilter", .hangBackstop)
struct AnalyticsFilterTests {
    private static let day: TimeInterval = 86_400
    private let now = Harness.now

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }

    @Test("The presets are rolling windows that end now")
    func presets() {
        func bounds(_ range: AnalyticsDateRange) -> (lower: Date?, upper: Date?) {
            range.bounds(now: now, calendar: utc)
        }
        #expect(bounds(.last24Hours).lower == ago(Self.day))
        #expect(bounds(.last7Days).lower == ago(7 * Self.day))
        #expect(bounds(.last30Days).lower == ago(30 * Self.day))
        #expect(bounds(.allTime).lower == nil)
        for range in [AnalyticsDateRange.last24Hours, .last7Days, .last30Days, .allTime] {
            #expect(bounds(range).upper == nil, "A preset has no end, so a response made a moment ago is in")
        }
    }

    @Test("A preset includes its lower edge and everything after it")
    func presetEdges() {
        let edge = GenerationRecord.sample(at: ago(Self.day))
        let before = GenerationRecord.sample(at: ago(Self.day + 1))
        let recent = GenerationRecord.sample(at: ago(60))
        let ahead = GenerationRecord.sample(at: now.addingTimeInterval(60))
        let filter = AnalyticsFilter(range: .last24Hours)
        #expect(
            filter.apply(to: [before, edge, recent, ahead], now: now, calendar: utc).map(\.id)
                == [edge.id, recent.id, ahead.id]
        )
    }

    @Test("A custom range is whole days in the calendar, both ends included")
    func customRange() throws {
        let calendar = utc
        let first = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 15)))
        let last = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 5, hour: 9)))
        let startOfFirst = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 3)))
        let startAfterLast = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 6)))

        let bounds = AnalyticsDateRange.custom(from: first, to: last).bounds(now: now, calendar: calendar)
        #expect(bounds.lower == startOfFirst)
        #expect(bounds.upper == startAfterLast)
        // The two days may be given in either order.
        let reversed = AnalyticsDateRange.custom(from: last, to: first).bounds(now: now, calendar: calendar)
        #expect(reversed.lower == startOfFirst)
        #expect(reversed.upper == startAfterLast)

        let inside: [GenerationRecord] = [
            .sample(at: startOfFirst),
            .sample(at: last.addingTimeInterval(8 * 3600)),
            .sample(at: startAfterLast.addingTimeInterval(-0.001)),
        ]
        let outside: [GenerationRecord] = [
            .sample(at: startOfFirst.addingTimeInterval(-0.001)),
            .sample(at: startAfterLast),
        ]
        let filter = AnalyticsFilter(range: .custom(from: first, to: last))
        #expect(filter.apply(to: outside + inside, now: now, calendar: calendar).map(\.id) == inside.map(\.id))
    }

    @Test("A single custom day is that whole day in the calendar's time zone")
    func customDayFollowsTheCalendar() throws {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let noon = try #require(tokyo.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 12)))
        let bounds = AnalyticsDateRange.custom(from: noon, to: noon).bounds(now: now, calendar: tokyo)
        #expect(bounds.lower == tokyo.date(from: DateComponents(year: 2026, month: 11, day: 3)))
        #expect(bounds.upper == tokyo.date(from: DateComponents(year: 2026, month: 11, day: 4)))
        // Midnight in Tokyo is 15:00 the day before in UTC.
        #expect(bounds.lower == utc.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 15)))
    }

    @Test("A day that is 25 hours long is still one day")
    func daylightSaving() throws {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        // Clocks go back on 1 November 2026.
        let day = try #require(newYork.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12)))
        let bounds = AnalyticsDateRange.custom(from: day, to: day).bounds(now: now, calendar: newYork)
        let lower = try #require(bounds.lower)
        let upper = try #require(bounds.upper)
        #expect(upper.timeIntervalSince(lower) == 25 * 3600)
        #expect(upper == newYork.date(from: DateComponents(year: 2026, month: 11, day: 2)))
    }

    @Test("The model filter keeps one model, and combines with the date range")
    func modelFilter() {
        let records: [GenerationRecord] = [
            .sample("org/a@r1", at: ago(3 * Self.day)),
            .sample("org/a@r1", at: ago(100)),
            .sample("org/a@r2", at: ago(100)),
            .sample("org/b@r1", at: ago(100)),
        ]
        let everything = AnalyticsFilter()
        #expect(everything.apply(to: records, now: now, calendar: utc) == records)

        let oneModel = AnalyticsFilter(modelRef: "org/a@r1")
        #expect(oneModel.apply(to: records, now: now, calendar: utc) == Array(records.prefix(2)))

        let recentOneModel = AnalyticsFilter(range: .last24Hours, modelRef: "org/a@r1")
        #expect(recentOneModel.apply(to: records, now: now, calendar: utc) == [records[1]])

        let unknown = AnalyticsFilter(modelRef: "org/none")
        #expect(unknown.apply(to: records, now: now, calendar: utc).isEmpty)
    }

    @Test("The origin filter keeps the responses asked in one place, and combines with the others")
    func originFilter() {
        let records: [GenerationRecord] = [
            .sample("org/a@r1", at: ago(3 * Self.day), origin: .quickAsk),
            .sample("org/a@r1", at: ago(100)),
            .sample("org/a@r1", at: ago(90), origin: .quickAsk),
            .sample("org/b@r1", at: ago(80), origin: .quickAsk),
            .sample("org/b@r1", at: ago(70)),
        ]
        #expect(AnalyticsFilter().origin == nil)
        #expect(AnalyticsFilter().apply(to: records, now: now, calendar: utc) == records)

        let windows = AnalyticsFilter(origin: .window)
        #expect(windows.apply(to: records, now: now, calendar: utc) == [records[1], records[4]])

        let quick = AnalyticsFilter(origin: .quickAsk)
        #expect(quick.apply(to: records, now: now, calendar: utc) == [records[0], records[2], records[3]])

        let recentQuickOfOneModel = AnalyticsFilter(range: .last24Hours, modelRef: "org/a@r1", origin: .quickAsk)
        #expect(recentQuickOfOneModel.apply(to: records, now: now, calendar: utc) == [records[2]])
        #expect(recentQuickOfOneModel != AnalyticsFilter(range: .last24Hours, modelRef: "org/a@r1"))
    }

    @Test("Every preset has a label and its own identity")
    func presetLabels() {
        #expect(
            AnalyticsRangePreset.allCases.map(\.label)
                == ["Last 24 Hours", "Last 7 Days", "Last 30 Days", "All Time", "Custom Range"]
        )
        #expect(Set(AnalyticsRangePreset.allCases.map(\.id)).count == 5)
    }
}
