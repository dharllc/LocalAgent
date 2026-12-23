import AppCore
import Testing

@Suite struct StatisticsTests {
    @Test func theMedianOfNothingIsNil() {
        #expect(Statistics.median([Double]()) == nil)
    }

    @Test func anOddNumberOfValuesGivesTheMiddleOne() {
        #expect(Statistics.median([7]) == 7)
        #expect(Statistics.median([30, 10, 20]) == 20)
        #expect(Statistics.median([5, 1, 4, 2, 3]) == 3)
    }

    @Test func anEvenNumberOfValuesGivesTheMeanOfTheTwoMiddleOnes() {
        #expect(Statistics.median([10, 20]) == 15)
        #expect(Statistics.median([40, 10, 30, 20]) == 25)
    }

    @Test func aFewSlowResponsesDoNotMoveItTheWayTheyMoveAMean() {
        // The reason the dashboard uses medians (docs/spec/analytics.md).
        #expect(Statistics.median([50, 51, 49, 50, 2]) == 50)
    }

    @Test func valuesThatAreNotFiniteAreIgnored() {
        #expect(Statistics.median([.nan, 10, .infinity, 20, -.infinity, 30]) == 20)
        #expect(Statistics.median([.nan, .infinity]) == nil)
    }

    @Test func twoVeryLargeValuesDoNotOverflow() {
        let large = Double.greatestFiniteMagnitude
        #expect(Statistics.median([large, large]) == large)
    }

    @Test func anySequenceOfNumbersWorks() {
        #expect(Statistics.median(stride(from: 1.0, through: 9.0, by: 2.0)) == 5)
        #expect(Statistics.median(Set([1.0, 2.0, 3.0])) == 2)
    }
}
