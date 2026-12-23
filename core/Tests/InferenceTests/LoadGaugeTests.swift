import AppCore
import Foundation
import Testing

@testable import Inference

@Suite("Load progress")
struct LoadGaugeTests {
    static let gigabyte: Int64 = 1 << 30

    @Test("Progress is the share of the model that is in memory")
    func fraction() throws {
        var gauge = try #require(LoadGauge(expectedBytes: 8 * Self.gigabyte, baselineBytes: 0))
        #expect(gauge.fraction == 0)
        #expect(gauge.advance(toActiveBytes: 2 * Self.gigabyte) == 0.25)
        #expect(gauge.advance(toActiveBytes: 4 * Self.gigabyte) == 0.5)
        #expect(gauge.advance(toActiveBytes: 6 * Self.gigabyte) == 0.75)
        #expect(gauge.fraction == 0.75)
    }

    @Test("What was in memory before the load began does not count")
    func baseline() throws {
        var gauge = try #require(LoadGauge(expectedBytes: 4 * Self.gigabyte, baselineBytes: Self.gigabyte))
        #expect(gauge.advance(toActiveBytes: Self.gigabyte) == nil)
        #expect(gauge.advance(toActiveBytes: 2 * Self.gigabyte) == 0.25)
        // Memory below where it began is no progress, not negative progress.
        var freed = try #require(LoadGauge(expectedBytes: 4 * Self.gigabyte, baselineBytes: Self.gigabyte))
        #expect(freed.advance(toActiveBytes: 0) == nil)
        #expect(freed.fraction == 0)
    }

    @Test("Only a step forward is reported, and the bar never goes back")
    func neverGoesBack() throws {
        var gauge = try #require(LoadGauge(expectedBytes: 10 * Self.gigabyte, baselineBytes: 0))
        #expect(gauge.advance(toActiveBytes: 0) == nil, "nothing loaded yet is not news")
        #expect(gauge.advance(toActiveBytes: 5 * Self.gigabyte) == 0.5)
        #expect(gauge.advance(toActiveBytes: 5 * Self.gigabyte) == nil)
        #expect(gauge.advance(toActiveBytes: 3 * Self.gigabyte) == nil)
        #expect(gauge.fraction == 0.5)
        #expect(gauge.advance(toActiveBytes: 6 * Self.gigabyte) == 0.6)
    }

    @Test("Memory reaching the model's size, or passing it, is not yet the end of the load")
    func ceiling() throws {
        #expect(LoadGauge.ceiling < 1)
        var gauge = try #require(LoadGauge(expectedBytes: 4 * Self.gigabyte, baselineBytes: 0))
        #expect(gauge.advance(toActiveBytes: 4 * Self.gigabyte) == LoadGauge.ceiling)
        #expect(gauge.advance(toActiveBytes: 5 * Self.gigabyte) == nil)
        #expect(gauge.fraction == LoadGauge.ceiling)
    }

    @Test("A model of unknown size has no gauge")
    func unknownSize() {
        #expect(LoadGauge(expectedBytes: 0, baselineBytes: 0) == nil)
        #expect(LoadGauge(expectedBytes: -1, baselineBytes: 0) == nil)
        #expect(LoadGauge(for: Self.model(), activeBytes: 0) == nil)
    }

    @Test("The size measured against is the one the memory check uses")
    func expectedSize() throws {
        let onDisk = try #require(LoadGauge(for: Self.model(sizeOnDisk: 7 * Self.gigabyte), activeBytes: 12))
        #expect(onDisk.expectedBytes == 7 * Self.gigabyte)
        #expect(onDisk.baselineBytes == 12)
        // A model that keeps part of itself on disk is loaded when the rest is in memory.
        let partial = Self.model(sizeOnDisk: 90 * Self.gigabyte, memoryBytes: 60 * Self.gigabyte)
        #expect(LoadGauge(for: partial, activeBytes: 0)?.expectedBytes == 60 * Self.gigabyte)
        #expect(
            MemoryAssessment(model: partial, physicalMemoryBytes: 128 * Self.gigabyte).modelBytes == 60 * Self.gigabyte
        )
        #expect(LoadGauge.interval == .milliseconds(100))
    }

    static func model(sizeOnDisk: Int64 = 0, memoryBytes: Int64? = nil) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/model", revision: "abc"),
            directory: URL(fileURLWithPath: "/models/org/model"),
            format: .mlx,
            availability: .available,
            sizeOnDisk: sizeOnDisk,
            memoryBytes: memoryBytes
        )
    }
}
