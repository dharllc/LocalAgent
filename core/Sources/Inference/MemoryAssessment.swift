import AppCore
import Foundation

/// How a model's size compares with the Mac's memory.
public enum MemoryFit: String, Hashable, Sendable, CaseIterable {
    /// Comfortable, or the size is not known.
    case fits
    /// Above the warning threshold. It will probably load, and may slow the Mac down.
    case tight
    /// It clearly cannot fit. Loading is refused unless the request overrides the check.
    case tooLarge
}

/// The memory check made before a model is loaded. See docs/spec/inference.md, "Memory
/// check before loading".
///
/// The model's size on disk stands in for the memory its weights will take, which is close
/// for MLX: the weight files are read into memory as they are. The exception is a model
/// that keeps part of itself on disk, for which the catalog gives the part that is loaded
/// (`ModelDescriptor.memoryBytes`). It is compared with the Mac's physical memory, not with what happens to be free, because macOS hands memory
/// back from caches and other apps on demand and "free" says little about what will fit.
///
/// - **Tight** above `tightPercent` (70%) of physical memory.
/// - **Too large** when the weights would leave less than `reserve(ofPhysicalMemory:)` for
///   everything else: a tenth of physical memory, and never less than 2 GB. That reserve is
///   the only allowance made for macOS, other apps, and the conversation's prompt cache.
///   The prompt cache is not estimated separately: its size depends on how long the
///   conversation gets, which is not known when the model is loaded.
public struct MemoryAssessment: Hashable, Sendable {
    /// A model above this percentage of physical memory gets a warning.
    public static let tightPercent: Int64 = 70
    /// One part in this many of physical memory must stay free of weights.
    public static let reservedDivisor: Int64 = 10
    /// The least memory that must stay free of weights, whatever the Mac's size.
    public static let minimumReservedBytes: Int64 = 2 << 30

    public var fit: MemoryFit
    /// The memory the model's weights take: its size on disk, or the part of it that is
    /// loaded when the model keeps the rest on disk.
    public var modelBytes: Int64
    /// The Mac's physical memory.
    public var physicalMemoryBytes: Int64

    /// - Parameters:
    ///   - modelBytes: The memory the model's weights take. Zero or less means unknown,
    ///     which fits.
    ///   - physicalMemoryBytes: The Mac's physical memory.
    public init(modelBytes: Int64, physicalMemoryBytes: Int64) {
        self.modelBytes = modelBytes
        self.physicalMemoryBytes = physicalMemoryBytes
        if modelBytes <= 0 {
            fit = .fits
        } else if modelBytes > physicalMemoryBytes - Self.reserve(ofPhysicalMemory: physicalMemoryBytes) {
            fit = .tooLarge
        } else if modelBytes * 100 > physicalMemoryBytes * Self.tightPercent {
            fit = .tight
        } else {
            fit = .fits
        }
    }

    public init(model: ModelDescriptor, physicalMemoryBytes: Int64) {
        self.init(modelBytes: model.memoryBytes ?? model.sizeOnDisk, physicalMemoryBytes: physicalMemoryBytes)
    }

    /// Memory that must stay free of weights on a Mac with this much physical memory.
    public static func reserve(ofPhysicalMemory bytes: Int64) -> Int64 {
        max(bytes / reservedDivisor, minimumReservedBytes)
    }

    /// The Mac's physical memory, as the system reports it. Tests inject a fixed value.
    public static let systemPhysicalMemory: @Sendable () -> Int64 = {
        Int64(clamping: ProcessInfo.processInfo.physicalMemory)
    }
}
