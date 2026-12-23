import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Makes the copy of an image that the app keeps. See docs/spec/attachments.md, "Images".
///
/// An attached image is never kept as the file it came from. It is decoded, turned upright,
/// scaled down if its longer side is over the limit, drawn into plain 8-bit sRGB, and
/// encoded again from those pixels alone. What comes out holds the picture and nothing
/// else: no location, no camera or software names, no dates, no comments, no embedded
/// thumbnail, and no colour profile other than sRGB. That copy is what is stored, shown
/// and handed to a model.
///
/// Everything happens in memory, with ImageIO and Core Graphics. Nothing is written
/// anywhere, in either privacy mode.
public struct ImageNormalizer: Sendable {
    public var limits: AttachmentLimits

    public init(limits: AttachmentLimits = .standard) {
        self.limits = limits
    }

    /// The formats that are attached, by what the bytes are and not by the file's name.
    /// For a format with several pictures in it (an animated GIF, a multi-page TIFF) the
    /// first is taken.
    public static let acceptedTypes: [UTType] = [.png, .jpeg, .heic, .heif, .tiff, .gif, .webP, avif, .bmp]

    /// AVIF, which the system decodes and `UTType` has no constant for.
    public static let avif = UTType(importedAs: "public.avif")

    /// The formats whose pixels are exact. An image from one of them is stored as a PNG,
    /// as long as that is not too large. The others (JPEG, HEIC, WebP, AVIF) were already
    /// compressed with loss, and are stored as JPEG.
    public static let losslessTypes: [UTType] = [.png, .tiff, .gif, .bmp]

    /// The quality stored JPEGs are written at.
    public static let jpegQuality = 0.9

    /// The copy that is kept.
    public struct Stored: Hashable, Sendable {
        public var data: Data
        /// `image/png` or `image/jpeg`.
        public var mediaType: String
        /// `png` or `jpg`, for naming an image that has no file.
        public var fileExtension: String
        public var width: Int
        public var height: Int
    }

    public enum Failure: Error, Hashable, Sendable {
        /// The bytes are not an image of any format the system knows.
        case notAnImage
        /// An image, in a format that is not attached. The format's name, when the system
        /// has one.
        case format(String?)
        /// An image of an accepted format that could not be decoded.
        case unreadable
        /// More pixels than are opened.
        case tooLarge(pixels: Int)
    }

    /// The format the system recognises the bytes as an image of, or `nil` when it
    /// recognises none. Only the first bytes are looked at.
    public static func imageType(of data: Data) -> UTType? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let identifier = CGImageSourceGetType(source)
        else { return nil }
        return UTType(identifier as String)
    }

    /// The copy of the image in `data` that is kept, or why there is none.
    public func normalize(_ data: Data) -> Result<Stored, Failure> {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String)
        else { return .failure(.notAnImage) }
        guard Self.acceptedTypes.contains(type) else { return .failure(.format(type.localizedDescription)) }

        // The size is read from the file's header, before any pixel is decoded, so that an
        // image too large to open is refused without being opened.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let width = properties?[kCGImagePropertyPixelWidth] as? Int,
            let height = properties?[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { return .failure(.unreadable) }
        guard width <= limits.maxImagePixels / height else { return .failure(.tooLarge(pixels: width * height)) }

        // Decoded at no more than the size that is kept, and upright: the orientation a
        // camera notes beside the pixels is applied to them, because the note is not kept.
        // The system decodes what it can of a file that is cut short, as Preview does, so
        // a damaged image whose beginning is whole is attached as far as it goes.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(limits.maxImageSide, max(width, height)),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        let stored = decoded.map { store(Self.pixels(of: $0), exact: Self.losslessTypes.contains(type)) }
        // No file is known to get this far and then give no image at all; if one does, it
        // is refused as damaged, not taken for granted.
        return stored == nil ? .failure(.unreadable) : .success(stored!)
    }

    /// Encodes the pixels as the copy that is kept: a PNG when the source's pixels were
    /// exact or any of them is transparent, unless an opaque image would be over the limit
    /// for a PNG; a JPEG otherwise.
    func store(_ pixels: Pixels, exact: Bool) -> Stored {
        let wantsPNG = exact || !pixels.isOpaque
        if wantsPNG, let png = Self.encode(pixels, as: .png),
            png.count <= limits.maxLosslessImageBytes || !pixels.isOpaque
        {
            return pixels.stored(png, mediaType: "image/png", fileExtension: "png")
        }
        // `encode` fails only when the system has no encoder for the type. It has one for PNG
        // and for JPEG, so the bytes are there.
        let jpeg = Self.encode(pixels, as: .jpeg)!
        return pixels.stored(jpeg, mediaType: "image/jpeg", fileExtension: "jpg")
    }

    /// A decoded image for showing: the stored bytes, decoded at no more than `maxSide`
    /// pixels on the longer side. `nil` when the bytes are not an image.
    public static func image(from data: Data, maxSide: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        return CGImageSourceCreateWithData(data as CFData, nil).flatMap {
            CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary)
        }
    }

    // MARK: - Pixels

    /// An image as plain pixels: 8 bits each of red, green, blue and alpha, in sRGB.
    struct Pixels {
        var width: Int
        var height: Int
        /// Four bytes a pixel, rows from the top, alpha last and already multiplied in.
        var bytes: Data
        /// Whether every pixel is fully opaque.
        var isOpaque: Bool

        func stored(_ data: Data, mediaType: String, fileExtension: String) -> Stored {
            Stored(data: data, mediaType: mediaType, fileExtension: fileExtension, width: width, height: height)
        }

        /// The pixels as an image that owns nothing but them: no metadata, no profile
        /// beyond sRGB, and no alpha channel when every pixel is opaque.
        var image: CGImage? {
            let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
            return CGDataProvider(data: bytes as CFData).flatMap { provider in
                CGImage(
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: width * 4,
                    space: ImageNormalizer.sRGB,
                    bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: true,
                    intent: .defaultIntent
                )
            }
        }
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Draws `image` into 8-bit sRGB, whatever it was in (wide colour, CMYK, grey, 16 bits
    /// a channel), and takes the pixels. A bitmap of this plain kind can always be made for
    /// an image that was decoded, which has at least one pixel.
    static func pixels(of image: CGImage) -> Pixels {
        let (width, height) = (image.width, image.height)
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = Data(bytes: context.data!, count: width * height * 4)
        // An image with an alpha channel is often opaque all the same, as a screenshot is.
        let hadAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let isOpaque = !hadAlpha || stride(from: 3, to: bytes.count, by: 4).allSatisfy { bytes[$0] == 255 }
        return Pixels(width: width, height: height, bytes: bytes, isOpaque: isOpaque)
    }

    /// Encodes the pixels, and only the pixels: nothing is passed to the encoder but the
    /// image and, for a JPEG, its quality.
    static func encode(_ pixels: Pixels, as type: UTType) -> Data? {
        let output = NSMutableData()
        guard let image = pixels.image,
            let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)
        else { return nil }
        let quality: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: jpegQuality] : [:]
        CGImageDestinationAddImage(destination, image, quality as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
