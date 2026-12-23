import AppCore
import CoreImage
import Foundation

// A picture a FLUX.2 [klein] image starts from, read as the reference reads one, up to the
// numbers the autoencoder's encoder is given. Kept free of MLX so it can be tested without
// it; the encoding is `Flux2VAEEncoder`.
//
// This is how mflux reads a reference picture (github.com/filipstrand/mflux, MIT, 0.24.0:
// `_Flux2KleinEditHelpers.prepare_reference_image_conditioning` and
// `prepare_reference_image`, `ImageUtil.load_image` and `ImageUtil.to_array`), which follows
// diffusers' `Flux2KleinPipeline` (Apache-2.0):
//
// 1. The file is decoded to 8-bit colours, turned as its orientation says, and laid over
//    white wherever it is not opaque (`load_image`: Pillow's `alpha_composite` over white,
//    then `convert("RGB")`). No colour profile is applied, as Pillow applies none.
// 2. A picture of more than a megapixel is scaled down to one, keeping its proportions, by
//    Pillow's Lanczos filter (`Image.resize(size, LANCZOS)`), whose arithmetic
//    `Inkling2ImageScaling` reproduces.
// 3. Each side is cut down to a multiple of 16, the same number of pixels off each end, or
//    one more off the right or the bottom (`Image.crop`, at half of what is cut, rounded
//    down).
// 4. The colours are scaled from 0...255 to -1...1 in 32-bit floats (`to_array`).
//
// Where the pixels can differ from the reference's: a JPEG is decoded by the Mac's decoder,
// not libjpeg, and comes out a unit or two different in places; the rest is the same
// arithmetic, byte for byte (`Flux2ReferenceImageTests`).

/// A picture a new image starts from, as the encoder reads it.
struct Flux2ReferenceImage: Equatable, Sendable {
    /// The size it is read at: `ImageGenerationRequest.referenceSize` of its own.
    let width: Int
    let height: Int
    /// Red, green and blue of each pixel, row by row from the top, between -1 and 1.
    let values: [Float]

    /// Reads a picture as `ImageGenerationRequest.references` holds one: a PNG or a JPEG.
    ///
    /// Throws `InferenceError.generationFailed` for data that is not a picture, or one too
    /// large or too small to read. The error says nothing of what the picture shows.
    init(data: Data) throws {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw Self.unreadable
        }
        try self.init(image: image)
    }

    /// Reads a decoded picture, turned the way it is to be seen.
    init(image: CIImage) throws {
        let raster: Inkling2Raster
        do {
            raster = try Inkling2ImageReader.raster(of: image)
        } catch Inkling2ImageError.tooLarge(let pixels) {
            throw InferenceError.generationFailed(
                detail: "a picture to start from may have at most \(Inkling2ImageReader.largestArea) pixels; "
                    + "got \(pixels)"
            )
        } catch {
            throw Self.unreadable
        }
        self.init(try Self.prepared(Self.overWhite(raster)))
    }

    /// The colours of pixels read at their size, scaled to -1...1.
    init(_ pixels: Inkling2Pixels) {
        width = pixels.width
        height = pixels.height
        // As numpy and MLX compute it in 32-bit floats: divided by 255, then twice that less one.
        values = pixels.rgb.map { 2 * (Float($0) / 255) - 1 }
    }

    static let unreadable = InferenceError.generationFailed(detail: "a picture to start from could not be read")

    /// The picture laid over opaque white wherever it is not opaque: Pillow's
    /// `alpha_composite` over white, which rounds `(colour × opacity + 255 × (255 −
    /// opacity)) / 255` to the nearest whole number. An opaque pixel keeps its colours.
    static func overWhite(_ raster: Inkling2Raster) -> Inkling2Pixels {
        var rgb = [UInt8](repeating: 0, count: raster.width * raster.height * 3)
        for pixel in 0..<(raster.width * raster.height) {
            let opacity = Int(raster.rgba[pixel * 4 + 3])
            for channel in 0..<3 {
                let colour = Int(raster.rgba[pixel * 4 + channel])
                rgb[pixel * 3 + channel] = UInt8((colour * opacity + 255 * (255 - opacity) + 127) / 255)
            }
        }
        return Inkling2Pixels(width: raster.width, height: raster.height, rgb: rgb)
    }

    /// The pixels a picture is read as: scaled down to a megapixel when it has more, then
    /// cut to `ImageGenerationRequest.referenceSize`. Throws `InferenceError.generationFailed`
    /// for a picture with a side under 16 pixels once scaled.
    static func prepared(_ pixels: Inkling2Pixels) throws -> Inkling2Pixels {
        guard let size = ImageGenerationRequest.referenceSize(width: pixels.width, height: pixels.height) else {
            throw InferenceError.generationFailed(
                detail: "a picture to start from must be at least 16 pixels on each side once scaled to a megapixel; "
                    + "got \(pixels.width) by \(pixels.height)"
            )
        }
        let scaled = ImageGenerationRequest.referenceScaledSize(width: pixels.width, height: pixels.height)
        let image =
            scaled == (pixels.width, pixels.height)
            ? pixels
            : Inkling2ImageScaling.resampled(
                pixels,
                to: scaled,
                from: (Float(pixels.width), Float(pixels.height))
            )
        return cut(image, to: size)
    }

    /// The middle of a picture, `size` of it: as many pixels off the left as off the right,
    /// or one fewer, and the same top and bottom.
    static func cut(_ pixels: Inkling2Pixels, to size: (width: Int, height: Int)) -> Inkling2Pixels {
        guard (pixels.width, pixels.height) != size else { return pixels }
        let (left, top) = ((pixels.width - size.width) / 2, (pixels.height - size.height) / 2)
        var rgb: [UInt8] = []
        rgb.reserveCapacity(size.width * size.height * 3)
        for row in top..<(top + size.height) {
            let start = (row * pixels.width + left) * 3
            rgb += pixels.rgb[start..<(start + size.width * 3)]
        }
        return Inkling2Pixels(width: size.width, height: size.height, rgb: rgb)
    }
}
