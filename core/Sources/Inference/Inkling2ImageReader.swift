import CoreImage
import Foundation

/// Reads the pixels of an image for an Inkling 2 model, in memory.
///
/// The model is shown the colour values an image file holds, as they are: the reference
/// (Pillow, in oMLX) takes no notice of a colour profile, so none is applied here either. An
/// image tagged Display P3 is read as the same numbers as one tagged sRGB. Checked against
/// Pillow for PNGs of every kind (colour, grey, with and without transparency, tagged with a
/// profile): the same bytes. A JPEG comes out a unit or two different in places, because a
/// Mac decodes it with another decoder.
///
/// Nothing is written anywhere: the image is drawn into a buffer.
enum Inkling2ImageReader {
    /// The most pixels one image may have: Pillow's limit, past which the reference
    /// refuses an image as a decompression bomb.
    static let largestArea = 178_956_970

    /// Draws without colour management, in 32-bit floats so that a transparent image's
    /// colours come back exactly, and on the CPU so that every Mac gives the same bytes.
    private static let context = CIContext(options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull(),
        .workingFormat: CIFormat.RGBAf,
        .useSoftwareRenderer: true,
        .cacheIntermediates: false,
    ])

    /// The image's pixels, row by row from the top, with its transparency kept apart from
    /// its colours. An image is taken as it is: it is not turned to follow an orientation
    /// its file may have recorded, so whoever decodes a file has to apply that.
    static func raster(of image: CIImage) throws -> Inkling2Raster {
        let extent = image.extent.integral
        guard !extent.isInfinite, extent.width >= 1, extent.height >= 1 else { throw Inkling2ImageError.unreadable }
        let (width, height) = (Int(extent.width), Int(extent.height))
        guard width * height <= largestArea else { throw Inkling2ImageError.tooLarge(pixels: width * height) }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        rgba.withUnsafeMutableBytes { buffer in
            if let address = buffer.baseAddress {
                context.render(
                    image.unpremultiplyingAlpha(),
                    toBitmap: address,
                    rowBytes: width * 4,
                    bounds: extent,
                    format: .RGBA8,
                    colorSpace: nil
                )
            }
        }
        return Inkling2Raster(width: width, height: height, rgba: rgba)
    }

    /// The image in a file, turned the way the file says it should be shown. Only a file on
    /// this Mac is read: the app makes no network requests, so an address anywhere else is
    /// refused, not fetched.
    static func raster(contentsOf url: URL) throws -> Inkling2Raster {
        guard url.isFileURL, let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw Inkling2ImageError.unreadable
        }
        return try raster(of: image)
    }
}
