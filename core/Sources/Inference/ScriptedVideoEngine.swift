import AppCore
import Foundation

/// A fake video engine with no weights, for tests. It makes a video of one colour with silent
/// sound, of the size and length it was asked for, and records every call made to it.
///
/// ```swift
/// let videos = ScriptedVideoEngine()
/// let service = InferenceService(engine: ScriptedEngine(), videoEngine: videos)
/// let video = try await service.generateVideo(request, using: model) { _ in }
/// #expect(await videos.requests == [request])
/// ```
///
/// It reports the progress a real engine does: the prompt being read, each denoising step,
/// and the decode. To interleave a test with a video being made, set a hook with
/// `setStepHook(_:)`: it runs before every step, and can wait or cancel. Cancelling the
/// calling task stops the video at its next step, as a real engine's does.
public actor ScriptedVideoEngine: VideoEngine {
    /// One call to `load`: the video model's folder, and its text encoder's.
    public struct Load: Hashable, Sendable {
        public var directory: URL
        public var textEncoder: URL

        public init(directory: URL, textEncoder: URL) {
            self.directory = directory
            self.textEncoder = textEncoder
        }
    }

    /// What `load` was called with, in order.
    public private(set) var loads: [Load] = []
    public private(set) var unloadCount = 0
    /// Every request `generate` was given, in order.
    public private(set) var requests: [VideoGenerationRequest] = []
    public private(set) var isLoaded = false

    /// The steps of a request that names none: LTX-2.3's twelve, nine at half size and
    /// three at full size.
    public static let standardSteps = 12

    /// The colour every pixel of every frame has: red, green, blue.
    private let colour: [UInt8]
    private var loadFailure: (any Error)?
    private var generateFailure: (any Error)?
    private var stepHook: (@Sendable (Int) async -> Void)?
    private var peak: Int64?

    /// - Parameter colour: Red, green and blue of every pixel the engine makes.
    public init(colour: (red: UInt8, green: UInt8, blue: UInt8) = (40, 120, 200)) {
        self.colour = [colour.red, colour.green, colour.blue]
    }

    /// Every later `load` throws `error`. `nil` lets loading work again.
    public func setLoadFailure(_ error: (any Error)?) {
        loadFailure = error
    }

    /// Every later `generate` throws `error` once the prompt has been read.
    public func setGenerateFailure(_ error: (any Error)?) {
        generateFailure = error
    }

    /// Runs before each denoising step, with the step's number from 1.
    public func setStepHook(_ hook: (@Sendable (Int) async -> Void)?) {
        stepHook = hook
    }

    /// What `peakMemoryBytes` reports.
    public func setPeakMemory(_ bytes: Int64?) {
        peak = bytes
    }

    public func load(_ directory: URL, textEncoder: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        loads.append(Load(directory: directory, textEncoder: textEncoder))
        isLoaded = false
        progress(0.5)
        if let loadFailure { throw loadFailure }
        progress(1)
        isLoaded = true
    }

    public func unload() {
        unloadCount += 1
        isLoaded = false
    }

    public func generate(
        _ request: VideoGenerationRequest,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> GeneratedVideo {
        requests.append(request)
        guard isLoaded else { throw InferenceError.generationFailed(detail: "no video model is loaded") }
        progress(.encodingPrompt)
        if let generateFailure { throw generateFailure }
        let steps = request.steps ?? Self.standardSteps
        for step in 1...max(steps, 1) {
            await stepHook?(step)
            try Task.checkCancellation()
            progress(.denoising(step: step, of: steps))
        }
        progress(.decoding)
        let moments = Int((request.seconds * Double(Self.soundSampleRate)).rounded())
        return GeneratedVideo(
            width: request.width,
            height: request.height,
            frameCount: request.frameCount,
            framesPerSecond: request.framesPerSecond,
            rgb: Self.filled(colour, pixels: request.width * request.height * request.frameCount),
            sound: GeneratedSound(
                sampleRate: Self.soundSampleRate,
                channels: 2,
                samples: Data(count: max(moments, 0) * 8)
            )
        )
    }

    /// The sound every video has: silence, 48 kHz stereo, as long as the frames play.
    public static let soundSampleRate = 48_000

    public func peakMemoryBytes() -> Int64? {
        peak
    }

    public func resetPeakMemory() {
        peak = nil
    }

    /// `count` pixels of `colour`, three bytes each. The first pixel is written, and what
    /// has been written is copied after itself until the end, so that the hundred million
    /// bytes of five seconds of video are made in a moment.
    static func filled(_ colour: [UInt8], pixels count: Int) -> Data {
        var data = Data(count: max(count, 0) * 3)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 3 else { return }
            base.update(from: colour, count: 3)
            var written = 3
            while written < raw.count {
                let length = min(written, raw.count - written)
                (base + written).update(from: base, count: length)
                written += length
            }
        }
        return data
    }
}
