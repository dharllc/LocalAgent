import Foundation

/// What one generated video is made from. See docs/spec/video-generation.md.
///
/// One request makes one video. The prompt is conversation content: it is never logged and
/// never put in a metrics row.
public struct VideoGenerationRequest: Hashable, Sendable {
    /// The description of the video, as the chat model wrote it.
    public var prompt: String
    /// Width in pixels. A multiple of ``VideoGeometry/sideMultiple``.
    public var width: Int
    /// Height in pixels. A multiple of ``VideoGeometry/sideMultiple``.
    public var height: Int
    /// How many frames the video has: one more than a multiple of eight
    /// (``VideoLength/frameCount(seconds:)``), as the video model makes them.
    public var frameCount: Int
    /// How many frames a second the video plays at: the video model's own,
    /// ``VideoLength/framesPerSecond``.
    public var framesPerSecond: Int
    /// Denoising steps in all, or `nil` for the video model's own number: 12 for LTX-2.3, nine
    /// at half size and three at full size. Only tests ask for a number.
    public var steps: Int?
    /// Decides the starting noise and the noise between steps, so the same request makes the
    /// same video.
    public var seed: UInt64

    public init(
        prompt: String,
        width: Int,
        height: Int,
        frameCount: Int,
        framesPerSecond: Int = VideoLength.framesPerSecond,
        steps: Int? = nil,
        seed: UInt64
    ) {
        self.prompt = prompt
        self.width = width
        self.height = height
        self.frameCount = frameCount
        self.framesPerSecond = framesPerSecond
        self.steps = steps
        self.seed = seed
    }

    /// One video of `shape`, `seconds` long, from `prompt`, at the video model's own number
    /// of steps.
    public init(prompt: String, shape: VideoShape, seconds: Double, seed: UInt64) {
        self.init(
            prompt: prompt,
            width: shape.width,
            height: shape.height,
            frameCount: VideoLength.frameCount(seconds: seconds),
            seed: seed
        )
    }

    /// How long the video plays, in seconds: its frames at its frame rate.
    public var seconds: Double {
        VideoLength.seconds(frameCount: frameCount, framesPerSecond: framesPerSecond)
    }
}

/// The sizes a video's sides can be: the video model compresses 32 pixels to one latent pixel
/// and makes the video first at half its size, so each side is a multiple of 64.
public enum VideoGeometry {
    public static let sideMultiple = 64
}

/// The shapes a video can be asked for. Raw values are what the model writes as the `shape`
/// argument of `generate_video`.
///
/// Each side is a multiple of ``VideoGeometry/sideMultiple``. The sizes are about 0.4
/// megapixels: smaller than the 1280 by 720 the video model's makers advise, which takes about
/// three times as long (docs/spec/video-generation.md, "The video model").
public enum VideoShape: String, CaseIterable, Hashable, Sendable {
    case landscape
    case portrait
    case square

    /// The shape of a call that names none.
    public static let standard = VideoShape.landscape

    public var width: Int {
        switch self {
        case .landscape: 896
        case .portrait: 512
        case .square: 640
        }
    }

    public var height: Int {
        switch self {
        case .landscape: 512
        case .portrait: 896
        case .square: 640
        }
    }
}

/// How long a video is: its frames, and what the `seconds` argument of `generate_video`
/// may ask for.
public enum VideoLength {
    /// The video model's frame rate: LTX-2.3 makes 24 frames a second.
    public static let framesPerSecond = 24
    /// The length of a call that names none: 121 frames.
    public static let standardSeconds = 5.0
    /// The shortest video that can be asked for.
    public static let minimumSeconds = 1.0
    /// The longest video that can be asked for: twice the standard length, and about three
    /// times the work.
    public static let maximumSeconds = 10.0

    /// The frames of a video `seconds` long: the nearest whole number of the video model's
    /// eight-frame groups at ``framesPerSecond``, plus the first frame, which has a latent
    /// frame of its own (`8n + 1`). `seconds` is first held to ``minimumSeconds`` ...
    /// ``maximumSeconds``. Five seconds is 121 frames.
    public static func frameCount(seconds: Double) -> Int {
        let held = min(max(seconds.isFinite ? seconds : standardSeconds, minimumSeconds), maximumSeconds)
        let groups = (held * Double(framesPerSecond) / 8).rounded(.toNearestOrEven)
        return Int(groups) * 8 + 1
    }

    /// How long `frameCount` frames play at `framesPerSecond`, in seconds.
    public static func seconds(frameCount: Int, framesPerSecond: Int = framesPerSecond) -> Double {
        guard framesPerSecond > 0 else { return 0 }
        return Double(frameCount) / Double(framesPerSecond)
    }
}

/// The frames a video engine made: 8-bit RGB, three bytes a pixel, rows from the top, no
/// padding, one frame after another. `rgb.count` is `width * height * 3 * frameCount`. With
/// the sound made with them, when the video model makes sound.
public struct GeneratedVideo: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var frameCount: Int
    public var framesPerSecond: Int
    public var rgb: Data
    /// The video's sound, as long as its frames play. `nil` for a silent video.
    public var sound: GeneratedSound?

    public init(width: Int, height: Int, frameCount: Int, framesPerSecond: Int, rgb: Data, sound: GeneratedSound? = nil)
    {
        self.width = width
        self.height = height
        self.frameCount = frameCount
        self.framesPerSecond = framesPerSecond
        self.rgb = rgb
        self.sound = sound
    }

    /// The bytes of one frame.
    public var bytesPerFrame: Int { width * height * 3 }

    /// How long the video plays, in seconds.
    public var seconds: Double { VideoLength.seconds(frameCount: frameCount, framesPerSecond: framesPerSecond) }
}

/// Sound a video engine made: 32-bit floats in -1...1, the channels of each moment side by
/// side (left, right), little-endian. `samples.count` is `4 * channels * frames`.
public struct GeneratedSound: Hashable, Sendable {
    public var sampleRate: Int
    public var channels: Int
    public var samples: Data

    public init(sampleRate: Int, channels: Int, samples: Data) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.samples = samples
    }

    /// How many moments the sound has: each is one sample of every channel.
    public var frameCount: Int { channels > 0 ? samples.count / (4 * channels) : 0 }

    /// How long the sound plays, in seconds.
    public var seconds: Double { sampleRate > 0 ? Double(frameCount) / Double(sampleRate) : 0 }
}

/// Where a video generation has got to.
public enum VideoGenerationProgress: Hashable, Sendable {
    /// The video model's weights are being read into memory. 0...1.
    case loading(Double)
    /// The prompt is being read by the video model's text encoder.
    case encodingPrompt
    /// Denoising step `step` of `of` has begun, counting from 1.
    case denoising(step: Int, of: Int)
    /// The finished latent video is being turned into frames.
    case decoding
}
