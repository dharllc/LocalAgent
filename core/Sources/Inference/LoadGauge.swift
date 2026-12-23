import AppCore

/// How far a model load has got, read from how much of the model is in memory.
///
/// The engine library says nothing while it loads a model. But loading a model is reading
/// its weights into memory, the engine knows how much memory its arrays hold at any moment,
/// and how much the model will hold once loaded is known beforehand: the size the memory
/// check before loading uses (`ModelDescriptor.memoryBytes`, or the size on disk). The
/// first divided by the second is the progress. Measured on the three test models, memory
/// rises all through a load and ends within a hundredth of a percent of that size
/// (docs/spec/inference.md, "Load progress").
///
/// The engine asks this for a new reading several times a second while it loads.
struct LoadGauge: Sendable {
    /// How often the engine takes a reading.
    static let interval: Duration = .milliseconds(100)
    /// The most that is reported while the load is still running. Memory can reach the
    /// expected size, or pass it for a moment, before the load is over; only the engine's
    /// own last report says it is done.
    static let ceiling = 0.99

    /// The bytes the model's weights hold in memory once loaded.
    let expectedBytes: Int64
    /// The bytes the engine's arrays held before the load began.
    let baselineBytes: Int64
    /// The last fraction reported. It never goes back.
    private(set) var fraction = 0.0

    /// - Returns: `nil` when the model's size is not known, in which case there is nothing
    ///   to measure against and the load reports only its end.
    init?(expectedBytes: Int64, baselineBytes: Int64) {
        guard expectedBytes > 0 else { return nil }
        self.expectedBytes = expectedBytes
        self.baselineBytes = baselineBytes
    }

    /// A gauge for loading `model`, begun with `activeBytes` in memory.
    init?(for model: ModelDescriptor, activeBytes: Int64) {
        self.init(expectedBytes: model.memoryBytes ?? model.sizeOnDisk, baselineBytes: activeBytes)
    }

    /// Takes a reading.
    ///
    /// - Parameter activeBytes: The bytes the engine's arrays hold now.
    /// - Returns: The fraction to report, or `nil` when the load has not moved forward
    ///   since the last reading.
    mutating func advance(toActiveBytes activeBytes: Int64) -> Double? {
        let loaded = Double(max(activeBytes - baselineBytes, 0))
        let reading = min(loaded / Double(expectedBytes), Self.ceiling)
        guard reading > fraction else { return nil }
        fraction = reading
        return reading
    }
}
