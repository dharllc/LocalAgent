import AppCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures made in memory for the image tests, and ways of looking at what the app made of
/// them. Nothing here reads a picture from the repository: every one is drawn or written out
/// byte for byte.
///
/// A library of its own, like `MCPTestSupport`, because the tests of more than one module
/// make pictures: `AppCore` (the copy that is kept of an image), `AppUI` (attachments) and
/// `ScreenshotOrganizer` (the screenshots it files).
public enum TestImage {
    /// How a picture is filled.
    public enum Fill {
        /// Four coloured quarters: red at the top left, green at the top right, blue at the
        /// bottom left, white at the bottom right. Compresses to almost nothing.
        case quarters
        /// The quarters, with the bottom half see-through.
        case partlyTransparent
        /// Every byte different from its neighbours, from a fixed seed. Does not compress,
        /// which is what a photograph is like to a PNG encoder.
        case noise(seed: UInt64)
    }

    public static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// A picture of the given size. With `alpha` it has an alpha channel, opaque unless the
    /// fill says otherwise.
    public static func picture(width: Int, height: Int, fill: Fill = .quarters, alpha: Bool = false) -> CGImage {
        var isTransparent = false
        if case .partlyTransparent = fill { isTransparent = true }
        let info: CGImageAlphaInfo = alpha || isTransparent ? .premultipliedLast : .noneSkipLast
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGB,
            bitmapInfo: info.rawValue
        )!
        switch fill {
        case .quarters, .partlyTransparent:
            // Core Graphics counts rows from the bottom.
            let quarters: [(CGFloat, CGFloat, [CGFloat])] = [
                (0, 0.5, [1, 0, 0]), (0.5, 0.5, [0, 1, 0]), (0, 0, [0, 0, 1]), (0.5, 0, [1, 1, 1]),
            ]
            for (x, y, colour) in quarters {
                let opacity: CGFloat = isTransparent && y == 0 ? 0 : 1
                context.setFillColor(CGColor(srgbRed: colour[0], green: colour[1], blue: colour[2], alpha: opacity))
                context.fill(
                    CGRect(
                        x: x * CGFloat(width),
                        y: y * CGFloat(height),
                        width: CGFloat(width) / 2,
                        height: CGFloat(height) / 2
                    )
                )
            }
        case .noise(var seed):
            let bytes = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
            for index in 0..<(width * height * 4) {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes[index] = index % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: seed >> 33)
            }
        }
        return context.makeImage()!
    }

    /// A picture encoded as a file of `type` would hold it, with `properties` written into
    /// the file beside the pixels (metadata, orientation).
    public static func file(
        _ type: UTType,
        width: Int = 40,
        height: Int = 20,
        fill: Fill = .quarters,
        alpha: Bool = false,
        properties: [CFString: Any] = [:]
    ) -> Data {
        encode(picture(width: width, height: height, fill: fill, alpha: alpha), as: type, properties: properties)
    }

    public static func encode(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) -> Data {
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        precondition(CGImageDestinationFinalize(destination), "The system could not encode \(type.identifier)")
        return output as Data
    }

    /// A WebP picture of one transparent pixel, written out by hand: the system reads WebP
    /// and does not write it.
    public static let webP = Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==")!

    /// Markers that the metadata below carries. None of them may be in what the app keeps.
    public static let metadataMarkers = [
        "MARKER-EXIF-COMMENT-Q7Z", "MARKER-CAMERA-MAKE-Q7Z", "MARKER-SOFTWARE-Q7Z", "MARKER-IPTC-CAPTION-Q7Z",
        "MARKER-ARTIST-Q7Z",
    ]

    /// Metadata of every kind a photograph carries: where it was taken, with what, when,
    /// by whom, and a comment.
    public static var metadata: [CFString: Any] {
        let exif: [CFString: Any] = [
            kCGImagePropertyExifUserComment: metadataMarkers[0],
            kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:05",
            kCGImagePropertyExifLensModel: "MARKER-LENS",
        ]
        let place: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: 43.2567,
            kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 76.9286,
            kCGImagePropertyGPSLongitudeRef: "E",
        ]
        let tiff: [CFString: Any] = [
            kCGImagePropertyTIFFMake: metadataMarkers[1],
            kCGImagePropertyTIFFSoftware: metadataMarkers[2],
            kCGImagePropertyTIFFArtist: metadataMarkers[4],
            kCGImagePropertyTIFFDateTime: "2026:01:02 03:04:05",
        ]
        return [
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyGPSDictionary: place,
            kCGImagePropertyTIFFDictionary: tiff,
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: metadataMarkers[3]],
        ]
    }

    /// A photograph with all of that metadata in it.
    public static func photographWithMetadata(_ type: UTType = .jpeg, width: Int = 64, height: Int = 48) -> Data {
        file(type, width: width, height: height, properties: metadata)
    }

    // MARK: Looking at an image

    /// The properties the system reads from an image's bytes: its size, and every piece of
    /// metadata, each kind under a key of its own (`{Exif}`, `{GPS}`, `{TIFF}`, `{IPTC}`).
    public static func properties(of data: Data) -> [String: Any] {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
    }

    public static func type(of data: Data) -> UTType? {
        ImageNormalizer.imageType(of: data)
    }

    public static func size(of data: Data) -> [Int] {
        let properties = properties(of: data)
        return [properties["PixelWidth"] as? Int ?? 0, properties["PixelHeight"] as? Int ?? 0]
    }

    /// The colour of one pixel, as red, green, blue and alpha from 0 to 255, counting rows
    /// from the top.
    public static func pixel(of data: Data, x: Int, y: Int) -> [Int] {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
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
        let bytes = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let offset = (y * width + x) * 4
        return (0..<4).map { Int(bytes[offset + $0]) }
    }

    /// Whether a colour is within a little of another: a JPEG does not keep colours exactly.
    public static func isClose(_ colour: [Int], to other: [Int], within tolerance: Int = 40) -> Bool {
        zip(colour, other).allSatisfy { abs($0 - $1) <= tolerance }
    }

    /// A run of bytes from the middle of a stored image, long enough to be found nowhere by
    /// chance: what a privacy test searches files for.
    public static func signature(of data: Data, length: Int = 48) -> Data {
        let start = data.startIndex + max(0, data.count / 2 - length / 2)
        return data[start..<min(data.endIndex, start + length)]
    }
}
