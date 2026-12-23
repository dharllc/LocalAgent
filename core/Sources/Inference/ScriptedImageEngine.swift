import AppCore
import Foundation

/// A fake image engine with no weights, for tests. It makes an image of one colour, of the
/// size it was asked for, and records every call made to it.
///
/// ```swift
/// let images = ScriptedImageEngine()
/// let service = InferenceService(engine: ScriptedEngine(), imageEngine: images)
/// let pixels = try await service.generateImage(request, using: model) { _ in }
/// #expect(await images.requests == [request])
/// ```
///
/// It reports the progress a real engine does: the prompt being read, each denoising step,
/// and the decode. To interleave a test with an image being made, set a hook with
/// `setStepHook(_:)`: it runs before every step, and can wait or cancel. Cancelling the
/// calling task stops the image at its next step, as a real engine's does.
public actor ScriptedImageEngine: ImageEngine {
    /// The folders `load` was called with, in order.
    public private(set) var loads: [URL] = []
    public private(set) var unloadCount = 0
    /// Every request `generate` was given, in order.
    public private(set) var requests: [ImageGenerationRequest] = []
    public private(set) var isLoaded = false

    /// The steps of a request that names none: those of a model distilled to four, as FLUX.2
    /// klein is.
    public static let standardSteps = 4

    /// The colour every pixel of an image has: red, green, blue.
    private let colour: [UInt8]
    private var loadFailure: (any Error)?
    private var generateFailure: (any Error)?
    private var stepHook: (@Sendable (Int) async -> Void)?
    private var peak: Int64?

    /// - Parameter colour: Red, green and blue of every pixel the engine makes.
    public init(colour: (red: UInt8, green: UInt8, blue: UInt8) = (200, 80, 40)) {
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

    public func load(_ directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        loads.append(directory)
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
        _ request: ImageGenerationRequest,
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws -> GeneratedPixels {
        requests.append(request)
        guard isLoaded else { throw InferenceError.generationFailed(detail: "no image model is loaded") }
        progress(.encodingPrompt)
        if !request.references.isEmpty { progress(.encodingImages) }
        if let generateFailure { throw generateFailure }
        let steps = request.steps ?? Self.standardSteps
        for step in 1...max(steps, 1) {
            await stepHook?(step)
            try Task.checkCancellation()
            progress(.denoising(step: step, of: steps))
        }
        progress(.decoding)
        let count = request.width * request.height
        var rgb = Data(capacity: count * 3)
        for _ in 0..<count { rgb.append(contentsOf: colour) }
        return GeneratedPixels(width: request.width, height: request.height, rgb: rgb)
    }

    public func peakMemoryBytes() -> Int64? {
        peak
    }

    public func resetPeakMemory() {
        peak = nil
    }
}
