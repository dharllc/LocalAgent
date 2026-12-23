import AppCore
import Foundation
import Testing

@testable import Inference

/// The numbers the app runs LTX-2.3 with, and the arithmetic of its latent space:
/// docs/spec/video-generation.md, "The video model".
struct LTXVideoConfigurationTests {
    // MARK: Settings

    @Test func theReleasedSettingsAreTheDistillationsOwn() {
        let settings = LTXVideoSettings.released
        #expect(settings.firstPassSigmas == [1.0, 0.955, 0.893, 0.812, 0.715, 0.603, 0.482, 0.241, 0.121, 0.0])
        #expect(settings.secondPassSigmas == [0.92, 0.725, 0.421875, 0.0])
        #expect(settings.guidanceScale == 3.5)
        #expect(settings.promptTokens == 1024)
        #expect(settings.stepCount == 12)
        #expect(settings.negativePrompt.hasPrefix("blurry, out of focus, overexposed"))
        #expect(settings.negativePrompt.hasSuffix("stylized filters, or AI artifacts."))
        #expect(settings.negativePrompt == LTXVideoSettings.defaultNegativePrompt)
    }

    @Test func fewerStepsKeepTheFirstAndLastLevelsOfEachPass() {
        let settings = LTXVideoSettings.released
        // Asked for nothing, or for as many or more, nothing changes.
        #expect(settings.shortened(to: nil) == settings)
        #expect(settings.shortened(to: 12) == settings)
        #expect(settings.shortened(to: 40) == settings)

        let four = settings.shortened(to: 4)
        #expect(four.firstPassSigmas == [1.0, 0.241, 0.121, 0.0])
        #expect(four.secondPassSigmas == [0.421875, 0.0])
        #expect(four.stepCount == 4)

        let eight = settings.shortened(to: 8)
        #expect(eight.firstPassSigmas == [1.0, 0.715, 0.603, 0.482, 0.241, 0.121, 0.0])
        #expect(eight.secondPassSigmas == [0.725, 0.421875, 0.0])
        #expect(eight.stepCount == 8)

        // At least one step in each pass, whatever is asked.
        for steps in [0, 1, 2] {
            let two = settings.shortened(to: steps)
            #expect(two.firstPassSigmas == [1.0, 0.0])
            #expect(two.secondPassSigmas == [0.421875, 0.0])
        }
    }

    // MARK: Geometry

    static func request(width: Int = 896, height: Int = 512, frames: Int = 121, fps: Int = 24) -> VideoGenerationRequest
    {
        VideoGenerationRequest(
            prompt: "p",
            width: width,
            height: height,
            frameCount: frames,
            framesPerSecond: fps,
            seed: 1
        )
    }

    @Test func aVideoIsMeasuredInLatentFramesPixelsAndTokens() throws {
        let geometry = try LTXVideoGeometry(of: Self.request())
        #expect(geometry.latentFrames == 16)
        #expect(geometry.latentHeight == 16)
        #expect(geometry.latentWidth == 28)
        #expect(geometry.halfLatentHeight == 8)
        #expect(geometry.halfLatentWidth == 14)
        // 121 frames at 24 a second is 5.04 seconds: 126 sound tokens, 242,000 moments.
        #expect(geometry.audioTokens == 126)
        #expect(geometry.audioSamples == 242_000)
        let one = try LTXVideoGeometry(of: Self.request(width: 640, height: 640, frames: 25))
        #expect(one.latentFrames == 4)
        #expect(one.audioTokens == 26)
        #expect(one.audioSamples == 50_000)
        // Every shape the tool asks for is one the model makes.
        for shape in VideoShape.allCases {
            #expect(throws: Never.self) {
                try LTXVideoGeometry(of: VideoGenerationRequest(prompt: "p", shape: shape, seconds: 3, seed: 1))
            }
        }
    }

    @Test(arguments: [(800, 512), (896, 480), (0, 512), (896, -64)])
    func aSideThatIsNotAMultipleOf64IsRefused(width: Int, height: Int) {
        #expect(
            throws: InferenceError.generationFailed(
                detail: "\(width)x\(height) is not a size the video model makes: each side must be a positive multiple"
                    + " of 64"
            )
        ) {
            try LTXVideoGeometry(of: Self.request(width: width, height: height))
        }
    }

    @Test(arguments: [0, 2, 120, 117])
    func framesThatAreNotOneMoreThanAMultipleOf8AreRefused(frames: Int) {
        #expect(
            throws: InferenceError.generationFailed(
                detail:
                    "\(frames) frames is not a length the video model makes: it must be one more than a multiple of 8"
            )
        ) {
            try LTXVideoGeometry(of: Self.request(frames: frames))
        }
    }

    @Test func aFrameRateMustBePositive() {
        #expect(throws: InferenceError.generationFailed(detail: "0 frames a second is not a frame rate")) {
            try LTXVideoGeometry(of: Self.request(fps: 0))
        }
    }

    // MARK: Positions

    @Test func videoTokensAreAtTheMiddleOfTheirSpanInTimeAndOfTheirSquare() {
        let positions = LTXVideoPositions.video(frames: 2, height: 1, width: 2, framesPerSecond: 24)
        #expect(positions.count == 2 * 1 * 2 * 3)
        // Latent frame 0 is frame 0 alone: its middle is half a frame. Latent frame 1 is
        // frames 1 to 8: its middle is frame 5.
        let early: Float = 0.5 / 24
        let later: Float = 5.0 / 24
        let expected: [Float] = [early, 16, 16, early, 16, 48, later, 16, 16, later, 16, 48]
        #expect(positions == expected)
        #expect(LTXVideoPositions.video(frames: 0, height: 4, width: 4, framesPerSecond: 24).isEmpty)
    }

    @Test func soundTokensAreAtTheMiddleOfTheirSpanInSeconds() {
        // Token 0 is one mel frame of 10 ms; each later one is four.
        let positions = LTXVideoPositions.audio(tokens: 3)
        #expect(positions.count == 3)
        #expect(abs(positions[0] - 0.005) < 1e-6)
        #expect(abs(positions[1] - 0.03) < 1e-6)
        #expect(abs(positions[2] - 0.07) < 1e-6)
        #expect(LTXVideoPositions.audio(tokens: 0).isEmpty)
    }

    // MARK: The prompt

    @Test func aPromptIsKeptWholeOrByItsEnd() {
        #expect(LTXTextEncoding.kept([1, 2, 3], limit: 1024) == [1, 2, 3])
        #expect(LTXTextEncoding.kept([1, 2, 3, 4, 5], limit: 3) == [3, 4, 5])
        #expect(LTXTextEncoding.kept([1, 2], limit: 0) == [2])
        #expect(LTXTextEncoding.gemmaWidth == 3840)
        #expect(LTXTextEncoding.gemmaLayers == 48)
        #expect(LTXTextEncoding.videoWidth == 4096)
        #expect(LTXTextEncoding.audioWidth == 2048)
    }

    // MARK: Decoding in windows

    /// Every frame of the video is kept once, in order, whatever the runs.
    static func check(_ windows: [LTXDecodeWindow], latentFrames count: Int) {
        var covered = 0
        for window in windows {
            // A window's frames: 8 for each latent frame but its first, which is one.
            let decoded = 8 * (window.latentFrames.count - 1) + 1
            #expect(window.keptFrames.lowerBound >= 0)
            #expect(window.keptFrames.upperBound <= decoded)
            covered += window.keptFrames.count
        }
        let frames = 8 * (count - 1) + 1
        #expect(covered == frames)
        #expect(windows.first?.latentFrames.lowerBound == 0)
        #expect(windows.last?.latentFrames.upperBound == count)
    }

    @Test func aLatentIsDecodedInWindowsThatKeepEveryFrameOnce() {
        let windows = LTXDecodeWindow.plan(latentFrames: 16, run: 6, margin: 3)
        #expect(
            windows == [
                LTXDecodeWindow(latentFrames: 0..<9, keptFrames: 0..<41),
                LTXDecodeWindow(latentFrames: 3..<15, keptFrames: 17..<65),
                LTXDecodeWindow(latentFrames: 9..<16, keptFrames: 17..<49),
            ]
        )
        Self.check(windows, latentFrames: 16)
        for (count, run, margin) in [(1, 6, 3), (4, 6, 3), (31, 6, 3), (16, 1, 1), (16, 16, 4), (7, 2, 0), (5, 0, 2)] {
            Self.check(LTXDecodeWindow.plan(latentFrames: count, run: run, margin: margin), latentFrames: count)
        }
        // A margin of nothing is one: a window's first latent frame is one frame, not eight.
        #expect(LTXDecodeWindow.plan(latentFrames: 4, run: 2, margin: 0)[1].latentFrames == 1..<4)
        #expect(LTXDecodeWindow.plan(latentFrames: 0, run: 6, margin: 3).isEmpty)
    }

    // MARK: Rotary frequencies

    @Test func theRotaryFrequenciesRunFromOneToThetaTimesAQuarterTurn() {
        let grid = LTXRotaryGrid.frequencies(theta: 10_000, count: 5)
        let expected: [Double] = [1, 10, 100, 1000, 10_000].map { $0 * Double.pi / 2 }
        for (value, wanted) in zip(grid, expected) {
            #expect(abs(Double(value) - wanted) <= wanted * 1e-7)
        }
        // One frequency is the first, and none is none. Computed in 64 bits and rounded to the
        // nearest 32-bit float, as the reference does: one bit above `Float.pi / 2`, which Swift
        // rounds toward zero.
        #expect(LTXRotaryGrid.frequencies(theta: 10_000, count: 1) == [Float(Double.pi / 2)])
        #expect(LTXRotaryGrid.frequencies(theta: 10_000, count: 0).isEmpty)
    }
}
