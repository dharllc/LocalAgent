import Foundation

/// What one generated image is made from. See docs/spec/image-generation.md.
///
/// One request makes one image. The prompt is conversation content: it is never logged and
/// never put in a metrics row.
public struct ImageGenerationRequest: Hashable, Sendable {
    /// The description of the picture, as the chat model wrote it.
    public var prompt: String
    /// Width in pixels. A multiple of 16.
    public var width: Int
    /// Height in pixels. A multiple of 16.
    public var height: Int
    /// Denoising steps, or `nil` for the image model's own number: 4 for FLUX.2 klein, 8
    /// for Z-Image Turbo. Only tests ask for a number.
    public var steps: Int?
    /// Decides the starting noise, so the same request makes the same image.
    public var seed: UInt64
    /// The pictures the new image starts from, in order, each as it is kept: a PNG or a
    /// JPEG, upright and without metadata (an attached image as it was stored, or an image
    /// the tool made). Empty to make the image from the prompt alone. Only an image model
    /// that can change a picture takes any (`ModelDescriptor.editsImages`); each is read at
    /// ``referenceSize(width:height:)``. Conversation content, like the prompt.
    public var references: [Data]

    public init(
        prompt: String,
        width: Int,
        height: Int,
        steps: Int? = nil,
        seed: UInt64,
        references: [Data] = []
    ) {
        self.prompt = prompt
        self.width = width
        self.height = height
        self.steps = steps
        self.seed = seed
        self.references = references
    }

    /// The most pixels a picture a new image starts from is read at: a megapixel, as
    /// FLUX.2 klein's reference pipeline reads one.
    public static let maximumReferencePixels = 1024 * 1024

    /// The size a picture of `width` by `height` pixels is read at when a new image starts
    /// from it, which is also the size the new image is made at when no shape is asked
    /// for: the picture's own proportions, scaled down to at most a megapixel
    /// (``maximumReferencePixels``) and never up, then each side cut down to a multiple of
    /// 16. `nil` for a picture with a side under 16 pixels once scaled.
    ///
    /// As mflux reads a reference (`_Flux2KleinEditHelpers.reference_dims`, mflux 0.24.0):
    /// the scaled sides are rounded half to even, as Python rounds.
    public static func referenceSize(width: Int, height: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0 else { return nil }
        let scaled = referenceScaledSize(width: width, height: height)
        let size = (width: scaled.width - scaled.width % 16, height: scaled.height - scaled.height % 16)
        return size.width > 0 && size.height > 0 ? size : nil
    }

    /// The size a picture of `width` by `height` pixels is scaled to before its sides are
    /// cut down to multiples of 16 (``referenceSize(width:height:)``, which cuts from the
    /// middle): its own proportions at no more than a megapixel, and its own size when it
    /// has no more than that. The sides are rounded half to even, as Python rounds
    /// (`_Flux2KleinEditHelpers.prepare_reference_image`, mflux 0.24.0).
    public static func referenceScaledSize(width: Int, height: Int) -> (width: Int, height: Int) {
        guard width * height > maximumReferencePixels else { return (width, height) }
        let scale = (Double(maximumReferencePixels) / Double(width * height)).squareRoot()
        return (
            Int((Double(width) * scale).rounded(.toNearestOrEven)),
            Int((Double(height) * scale).rounded(.toNearestOrEven))
        )
    }
}

/// The shapes an image can be asked for. Raw values are what the model writes as the
/// `shape` argument of `generate_image`.
///
/// Each is about a megapixel, which is what the image model was trained at and what
/// decides how long an image takes, and each side is a multiple of 16.
public enum ImageShape: String, CaseIterable, Hashable, Sendable {
    case square
    case landscape
    case portrait

    public var width: Int {
        switch self {
        case .square: 1024
        case .landscape: 1344
        case .portrait: 768
        }
    }

    public var height: Int {
        switch self {
        case .square: 1024
        case .landscape: 768
        case .portrait: 1344
        }
    }
}

extension ImageGenerationRequest {
    /// One image of `shape` from `prompt`, at the image model's own number of steps.
    public init(prompt: String, shape: ImageShape, seed: UInt64) {
        self.init(prompt: prompt, width: shape.width, height: shape.height, steps: nil, seed: seed)
    }
}

/// The pixels an image engine made: 8-bit RGB, three bytes a pixel, rows from the top, no
/// padding. `rgb.count` is `width * height * 3`.
public struct GeneratedPixels: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var rgb: Data

    public init(width: Int, height: Int, rgb: Data) {
        self.width = width
        self.height = height
        self.rgb = rgb
    }
}

/// Where an image generation has got to.
public enum ImageGenerationProgress: Hashable, Sendable {
    /// The image model's weights are being read into memory. 0...1.
    case loading(Double)
    /// The prompt is being read by the image model's text encoder.
    case encodingPrompt
    /// The pictures the image starts from (`ImageGenerationRequest.references`) are being
    /// read by the image model's encoder. Only for a request that has any.
    case encodingImages
    /// Denoising step `step` of `of` has begun, counting from 1.
    case denoising(step: Int, of: Int)
    /// The finished latent is being turned into pixels.
    case decoding
}
