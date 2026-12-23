import Foundation

/// The one definition of "median" used for speeds, so the model picker and the analytics
/// dashboard cannot disagree. See docs/spec/analytics.md, "Definitions".
public enum Statistics {
    /// The middle value, or the mean of the two middle values when there is an even number.
    /// Values that are not finite numbers are ignored. `nil` when nothing is left.
    public static func median(_ values: some Sequence<Double>) -> Double? {
        let sorted = values.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return nil }
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            // Halved before adding, so two very large values cannot overflow.
            return sorted[middle - 1] / 2 + sorted[middle] / 2
        }
        return sorted[middle]
    }
}
