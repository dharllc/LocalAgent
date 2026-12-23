import AppCore
import Foundation

// The numbers the app runs LTX-2.3 with, and the arithmetic of its latent space: what does not
// need MLX, so that it is tested on its own. See docs/spec/video-generation.md, "The video
// model", and docs/spec/inference.md, "LTX-2.3 (video)".

/// How a video is made: two passes, the first at half the width and height from pure noise,
/// the second at full size from the first's video, enlarged and partly noised again, with the
/// first's sound kept as it is.
struct LTXVideoSettings: Equatable, Sendable {
    /// The noise levels of the first pass, from pure noise to none: one step between each two.
    var firstPassSigmas: [Float]
    /// The noise levels of the second pass. The first is how much noise the enlarged latent
    /// is given again.
    var secondPassSigmas: [Float]
    /// Classifier-free guidance in the first pass: how far each step goes from what the
    /// negative prompt would make towards what the prompt makes. 1 turns it off, which halves
    /// the pass's work.
    var guidanceScale: Float
    /// What the first pass steers away from.
    var negativePrompt: String
    /// The prompt's window: at most this many of its tokens are read, and the connectors
    /// fill the rest of it with learned registers.
    var promptTokens: Int

    /// The settings for an LTX-2.3 checkpoint with DMD
    /// distillation: nine steps on the DMD distillation's own first-pass levels, three on its
    /// levels for upscaling, and guidance of 3.5 in the first pass, as its model card advises
    /// (docs/spec/video-generation.md, "The video model").
    static let released = LTXVideoSettings(
        firstPassSigmas: [1.0, 0.955, 0.893, 0.812, 0.715, 0.603, 0.482, 0.241, 0.121, 0.0],
        secondPassSigmas: [0.92, 0.725, 0.421875, 0.0],
        guidanceScale: 3.5,
        negativePrompt: LTXVideoSettings.defaultNegativePrompt,
        promptTokens: 1024
    )

    /// Lightricks' default negative prompt for guided generation (`DEFAULT_NEGATIVE_PROMPT` in
    /// `ltx-pipelines`), verbatim.
    static let defaultNegativePrompt =
        "blurry, out of focus, overexposed, underexposed, low contrast, washed out colors, excessive noise, "
        + "grainy texture, poor lighting, flickering, motion blur, distorted proportions, unnatural skin tones, "
        + "deformed facial features, asymmetrical face, missing facial features, extra limbs, disfigured hands, "
        + "wrong hand count, artifacts around text, inconsistent perspective, camera shake, incorrect depth of "
        + "field, background too sharp, background clutter, distracting reflections, harsh shadows, inconsistent "
        + "lighting direction, color banding, cartoonish rendering, 3D CGI look, unrealistic materials, uncanny "
        + "valley effect, incorrect ethnicity, wrong gender, exaggerated expressions, wrong gaze direction, "
        + "mismatched lip sync, silent or muted audio, distorted voice, robotic voice, echo, background noise, "
        + "off-sync audio, incorrect dialogue, added dialogue, repetitive speech, jittery movement, awkward "
        + "pauses, incorrect timing, unnatural transitions, inconsistent framing, tilted camera, flat lighting, "
        + "inconsistent tone, cinematic oversaturation, stylized filters, or AI artifacts."

    /// The steps of both passes together.
    var stepCount: Int { firstPassSigmas.count + secondPassSigmas.count - 2 }

    /// With `steps` steps in all, when a test asks for fewer: the first pass keeps its first
    /// level and its last `steps - 1 - secondSteps` levels, the second its last levels, at
    /// least one step each. `nil` asks for the settings as they are.
    func shortened(to steps: Int?) -> LTXVideoSettings {
        guard let steps, steps < stepCount else { return self }
        let total = max(steps, 2)
        let second = max(1, min(secondPassSigmas.count - 1, total / 4))
        let first = total - second
        var copy = self
        copy.firstPassSigmas = [firstPassSigmas[0]] + Array(firstPassSigmas.suffix(first))
        copy.secondPassSigmas = Array(secondPassSigmas.suffix(second + 1))
        return copy
    }
}

/// The video's size in the latent space and in tokens.
struct LTXVideoGeometry: Equatable, Sendable {
    /// One latent pixel is 32 by 32 pixels, and the first pass runs at half size, so each side
    /// is a multiple of 64.
    static let sideMultiple = 64
    /// One latent frame is 8 frames, but the first is one frame alone.
    static let framesPerLatentFrame = 8
    /// The sound's latent has 25 tokens a second: 16 kHz, 160 samples a mel frame, 4 mel
    /// frames a token.
    static let audioTokensPerSecond = 25.0
    /// The decoded sound: 48 kHz stereo.
    static let audioSampleRate = 48_000
    static let audioChannels = 2

    var width: Int
    var height: Int
    var frameCount: Int
    var framesPerSecond: Int

    /// The geometry of `request`. Throws when a side is not a positive multiple of 64, the
    /// frames are not one more than a multiple of 8, or the frame rate is not positive.
    init(of request: VideoGenerationRequest) throws {
        guard request.width > 0, request.height > 0, request.width % Self.sideMultiple == 0,
            request.height % Self.sideMultiple == 0
        else {
            throw InferenceError.generationFailed(
                detail: "\(request.width)x\(request.height) is not a size the video model makes: "
                    + "each side must be a positive multiple of \(Self.sideMultiple)"
            )
        }
        guard request.frameCount > 0, (request.frameCount - 1) % Self.framesPerLatentFrame == 0 else {
            throw InferenceError.generationFailed(
                detail: "\(request.frameCount) frames is not a length the video model makes: it must be one more "
                    + "than a multiple of \(Self.framesPerLatentFrame)"
            )
        }
        guard request.framesPerSecond > 0 else {
            throw InferenceError.generationFailed(
                detail: "\(request.framesPerSecond) frames a second is not a frame rate"
            )
        }
        width = request.width
        height = request.height
        frameCount = request.frameCount
        framesPerSecond = request.framesPerSecond
    }

    var latentFrames: Int { (frameCount - 1) / Self.framesPerLatentFrame + 1 }
    /// The latent's height and width in the second pass, at full size.
    var latentHeight: Int { height / 32 }
    var latentWidth: Int { width / 32 }
    /// The latent's height and width in the first pass, at half size.
    var halfLatentHeight: Int { latentHeight / 2 }
    var halfLatentWidth: Int { latentWidth / 2 }

    /// The sound's tokens: as long as the video.
    var audioTokens: Int {
        Int((Double(frameCount) / Double(framesPerSecond) * Self.audioTokensPerSecond).rounded())
    }

    /// The samples of each channel of the decoded sound that belong to the video: as long as
    /// its frames play.
    var audioSamples: Int {
        Int((Double(frameCount) / Double(framesPerSecond) * Double(Self.audioSampleRate)).rounded())
    }
}

/// Where each token is, for the rotary position embedding: time in seconds, and for the
/// video the centre of its 32-pixel square, in pixels.
enum LTXVideoPositions {
    /// `[frames * height * width, 3]`, flattened: seconds, pixels down, pixels across. Latent
    /// frame `f` stands for frames `8f - 7 ... 8f` (frame 0 for the first), and its time is
    /// the middle of that span.
    static func video(frames: Int, height: Int, width: Int, framesPerSecond: Int) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(frames * height * width * 3)
        let scale = Float(LTXVideoGeometry.framesPerLatentFrame)
        for frame in 0..<frames {
            let start = max(Float(frame) * scale + 1 - scale, 0)
            let end = max(Float(frame + 1) * scale + 1 - scale, 0)
            let time = (start + end) / 2 / Float(framesPerSecond)
            for row in 0..<height {
                for column in 0..<width {
                    out += [time, Float(row) * 32 + 16, Float(column) * 32 + 16]
                }
            }
        }
        return out
    }

    /// `[tokens]`: the middle of the span of sound each token stands for, in seconds. A token
    /// is 4 mel frames of 10 ms, and the first stands for one alone.
    static func audio(tokens: Int) -> [Float] {
        (0..<tokens).map { index in
            let start = max(Float(index) * 4 + 1 - 4, 0) * 0.01
            let end = max(Float(index + 1) * 4 + 1 - 4, 0) * 0.01
            return (start + end) / 2
        }
    }
}

/// The prompt as tokens for the text encoder.
enum LTXTextEncoding {
    /// Gemma 3 12B: the text encoder LTX-2.3 reads prompts with.
    static let gemmaWidth = 3840
    static let gemmaLayers = 48
    /// The widths of the prompt as the transformer reads it, for the video and for the sound.
    static let videoWidth = 4096
    static let audioWidth = 2048

    /// The tokens the prompt is read as: all of them, or the last `limit` when there are
    /// more, as the reference keeps the end of a prompt too long for its window.
    static func kept(_ tokens: [Int], limit: Int) -> [Int] {
        Array(tokens.suffix(max(limit, 1)))
    }
}

/// A run of latent frames decoded together, with the frames around it it needs to see.
///
/// The decoder looks at neighbouring frames, so a video decoded in runs matches one decoded
/// whole only if each run is given some frames on either side, decoded and then dropped.
struct LTXDecodeWindow: Equatable, Sendable {
    /// The latent frames decoded, the margin included.
    var latentFrames: Range<Int>
    /// Of the frames decoded, those kept: the frames of the run itself.
    var keptFrames: Range<Int>

    /// The windows for a latent of `count` frames, in runs of `run` with `margin` frames of
    /// context on each side (at least 1). Together they keep every frame of the video once,
    /// in order: `8 * (count - 1) + 1` frames.
    static func plan(latentFrames count: Int, run: Int, margin: Int) -> [LTXDecodeWindow] {
        let run = max(1, run)
        let margin = max(1, margin)
        var windows: [LTXDecodeWindow] = []
        var start = 0
        while start < count {
            let end = min(start + run, count)
            let first = max(0, start - margin)
            let last = min(count, end + margin)
            // Decoded alone, a window's first latent frame is one frame and every other
            // eight; frame `8k - 7 ... 8k` of the video is latent frame `k`'s.
            let offset = first == 0 ? 0 : 8 * first
            let from = start == 0 ? 0 : 8 * start - 7
            let length = start == 0 ? 8 * (end - start - 1) + 1 : 8 * (end - start)
            windows.append(
                LTXDecodeWindow(latentFrames: first..<last, keptFrames: (from - offset)..<(from - offset + length))
            )
            start = end
        }
        return windows
    }
}

/// The frequencies of LTX-2's rotary position embedding: `count` of them spaced evenly on a
/// log scale from 1 to `theta`, times π/2. Worked out in 64 bits and rounded to 32, as the
/// checkpoint asks (`frequencies_precision: float64`) and the reference ports do.
enum LTXRotaryGrid {
    static func frequencies(theta: Float, count: Int) -> [Float] {
        let spacing = Double(max(count - 1, 1))
        return (0..<count).map { Float(Foundation.pow(Double(theta), Double($0) / spacing) * Double.pi / 2) }
    }
}
