import AppCore
import Foundation

/// The date ranges the dashboard offers. The presets are rolling windows that end now; a
/// custom range is whole days, both ends included.
enum AnalyticsDateRange: Hashable, Sendable {
    case last24Hours
    case last7Days
    case last30Days
    case allTime
    /// From the start of one day to the end of another, in the user's calendar. The two
    /// days may be given in either order.
    case custom(from: Date, to: Date)

    /// The dates a response's time must fall between: `lower` included, `upper` excluded.
    /// `nil` means unbounded on that side.
    func bounds(now: Date, calendar: Calendar) -> (lower: Date?, upper: Date?) {
        switch self {
        case .last24Hours: (now.addingTimeInterval(-Self.day), nil)
        case .last7Days: (now.addingTimeInterval(-7 * Self.day), nil)
        case .last30Days: (now.addingTimeInterval(-30 * Self.day), nil)
        case .allTime: (nil, nil)
        case .custom(let from, let to):
            (
                calendar.startOfDay(for: min(from, to)),
                // The start of the day after the last one. Stepping by a calendar day, not
                // by 86,400 seconds, keeps this right across a daylight-saving change.
                calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: max(from, to)))
            )
        }
    }

    private static let day: TimeInterval = 86_400
}

/// The choices in the dashboard's date menu.
enum AnalyticsRangePreset: String, CaseIterable, Identifiable, Sendable {
    case last24Hours
    case last7Days
    case last30Days
    case allTime
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .last24Hours: "Last 24 Hours"
        case .last7Days: "Last 7 Days"
        case .last30Days: "Last 30 Days"
        case .allTime: "All Time"
        case .custom: "Custom Range"
        }
    }
}

/// What the dashboard is showing: a date range and, optionally, one model and one place the
/// responses were asked for.
struct AnalyticsFilter: Hashable, Sendable {
    var range: AnalyticsDateRange = .allTime
    /// `GenerationRecord.modelRef` of the only model to show. `nil` shows every model.
    var modelRef: String?
    /// Show only the responses asked for from this origin.
    /// `nil` shows both.
    var origin: GenerationOrigin?

    /// The records the filter lets through, in the order given.
    func apply(to records: [GenerationRecord], now: Date, calendar: Calendar) -> [GenerationRecord] {
        let (lower, upper) = range.bounds(now: now, calendar: calendar)
        return records.filter { record in
            if let modelRef, record.modelRef != modelRef { return false }
            if let origin, record.metrics.origin != origin { return false }
            if let lower, record.createdAt < lower { return false }
            if let upper, record.createdAt >= upper { return false }
            return true
        }
    }
}
