import Foundation

/// How the dashboard's model table is ordered: by any column, in either direction.
///
/// It is the table's `SortComparator`, so clicking a column header hands one of these to
/// the view model, and the ordering itself is tested without a view.
///
/// - A model with no value in the sorted column (no response long enough for a median)
///   goes last in both directions: reversing the order should not put the blanks on top.
/// - Ties are broken by name and then by the full reference, always ascending, so the order
///   is the same every time.
struct ModelTableSort: SortComparator, Hashable, Sendable {
    enum Column: String, CaseIterable, Sendable {
        case name
        case generationSpeed
        case promptSpeed
        case timeToFirstToken
        case responses
        case outputTokens
        case generationTime
        /// The time to first token of the responses whose prompt had images. The "With
        /// Images" column, which also shows their prompt speed, sorts by this.
        case imageTimeToFirstToken
        /// The share of the tool calls a model wrote that the engine refused.
        case toolRejectionRate
    }

    var column: Column
    var order: SortOrder = .forward

    /// The order a column takes when its header is first clicked: names from A, time to
    /// first token from the quickest, the rejection rate from the most reliable, everything
    /// else from the largest.
    static func initial(_ column: Column) -> ModelTableSort {
        switch column {
        case .name, .timeToFirstToken, .imageTimeToFirstToken, .toolRejectionRate:
            ModelTableSort(column: column, order: .forward)
        case .generationSpeed, .promptSpeed, .responses, .outputTokens, .generationTime:
            ModelTableSort(column: column, order: .reverse)
        }
    }

    func compare(_ lhs: ModelSummary, _ rhs: ModelSummary) -> ComparisonResult {
        let result =
            switch column {
            case .name: directed(lhs.name.localizedStandardCompare(rhs.name))
            case .generationSpeed: values(lhs.medianGenerationTPS, rhs.medianGenerationTPS)
            case .promptSpeed: values(lhs.medianPromptTPS, rhs.medianPromptTPS)
            case .timeToFirstToken: values(lhs.medianTTFTMs, rhs.medianTTFTMs)
            case .responses: values(Double(lhs.responses), Double(rhs.responses))
            case .outputTokens: values(Double(lhs.outputTokens), Double(rhs.outputTokens))
            case .generationTime: values(lhs.generationMs, rhs.generationMs)
            case .imageTimeToFirstToken: values(lhs.medianImageTTFTMs, rhs.medianImageTTFTMs)
            case .toolRejectionRate: values(lhs.toolRejectionRate, rhs.toolRejectionRate)
            }
        if result != .orderedSame { return result }
        let byName = lhs.name.localizedStandardCompare(rhs.name)
        if byName != .orderedSame { return byName }
        return Self.ascending(lhs.modelRef, rhs.modelRef)
    }

    /// Missing values last whatever the direction; present values in the chosen direction.
    private func values(_ lhs: Double?, _ rhs: Double?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedDescending
        case (_, nil): .orderedAscending
        case (let lhs?, let rhs?): directed(Self.ascending(lhs, rhs))
        }
    }

    private func directed(_ result: ComparisonResult) -> ComparisonResult {
        guard order == .reverse else { return result }
        switch result {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }

    private static func ascending<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> ComparisonResult {
        if lhs < rhs { return .orderedAscending }
        if lhs > rhs { return .orderedDescending }
        return .orderedSame
    }
}
