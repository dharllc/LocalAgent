import Testing

@testable import Inference

@Suite struct PromptReadingGaugeTests {
    @Test func eachReportStandsForTheChunkBeforeIt() {
        let gauge = PromptReadingGauge()
        // Four chunks of a 2,000-position prompt, the last position left for the first token.
        #expect(gauge.read(processed: 500, total: 2_000) == nil, "Nothing is known to be read yet")
        #expect(gauge.read(processed: 1_000, total: 2_000) == 500)
        #expect(gauge.read(processed: 1_500, total: 2_000) == 1_000)
        #expect(gauge.read(processed: 1_999, total: 2_000) == 1_500)
        // The library's report of the whole prompt comes once it has all been read.
        #expect(gauge.read(processed: 2_000, total: 2_000) == 2_000)
    }

    @Test func aPromptReadInOnePassIsReportedOnceAtItsEnd() {
        let gauge = PromptReadingGauge()
        #expect(gauge.read(processed: 300, total: 300) == 300)
    }

    @Test func whatIsReadNeverGoesBack() {
        let gauge = PromptReadingGauge()
        _ = gauge.read(processed: 400, total: 1_000)
        #expect(gauge.read(processed: 800, total: 1_000) == 400)
        #expect(gauge.read(processed: 1_000, total: 1_000) == 1_000)
        // A second pass over the prompt says nothing new.
        #expect(gauge.read(processed: 400, total: 1_000) == nil)
        #expect(gauge.read(processed: 800, total: 1_000) == nil)
        #expect(gauge.read(processed: 1_000, total: 1_000) == nil)
    }

    @Test func anEmptyPromptSaysNothing() {
        let gauge = PromptReadingGauge()
        #expect(gauge.read(processed: 0, total: 0) == nil)
    }

    @Test func aReportPastTheEndCountsAsTheWholePrompt() {
        let gauge = PromptReadingGauge()
        #expect(gauge.read(processed: 1_200, total: 1_000) == 1_000)
    }
}
