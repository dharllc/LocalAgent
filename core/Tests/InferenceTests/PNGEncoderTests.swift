import AppCore
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import Inference

/// The PNG a generated image is kept as: docs/spec/image-generation.md, "What is kept".
@Suite struct PNGEncoderTests {
    /// Decodes a PNG back to 8-bit RGB, row by row.
    private func decoded(_ png: Data) throws -> (width: Int, height: Int, rgb: [UInt8]) {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let (width, height) = (image.width, image.height)
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(
            CGContext(
                data: &buffer,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        )
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var rgb: [UInt8] = []
        for pixel in stride(from: 0, to: buffer.count, by: 4) { rgb += buffer[pixel..<pixel + 3] }
        return (width, height, rgb)
    }

    @Test func thePixelsComeBackAsTheyWere() throws {
        // Red, green on the first row; blue, white on the second.
        let rgb: [UInt8] = [255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]
        let png = try #require(PNGEncoder.encode(GeneratedPixels(width: 2, height: 2, rgb: Data(rgb))))
        #expect(Array(png.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let back = try decoded(png)
        #expect(back.width == 2)
        #expect(back.height == 2)
        #expect(back.rgb == rgb)
    }

    @Test func theFileHoldsThePictureAndNothingAboutHowItWasMade() throws {
        let pixels = GeneratedPixels(width: 4, height: 2, rgb: Data(repeating: 128, count: 24))
        let png = try #require(PNGEncoder.encode(pixels))
        // The file's chunks, by name: the header, the colour space, the pixels and the
        // end, and the note the system adds of the size and the colour space again. No
        // text, no date, no name of any software.
        var chunks: [String] = []
        let bytes = [UInt8](png)
        var offset = 8
        while offset + 8 <= bytes.count {
            let length = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            chunks.append(String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self))
            offset += 12 + length
        }
        #expect(Set(chunks).isSubset(of: ["IHDR", "sRGB", "eXIf", "IDAT", "IEND"]), "\(chunks)")
        #expect(chunks.first == "IHDR")
        #expect(chunks.last == "IEND")

        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        #expect(
            Set(exif.keys.map { $0 as String }).isSubset(of: ["ColorSpace", "PixelXDimension", "PixelYDimension"]),
            "\(exif.keys)"
        )
        #expect(properties[kCGImagePropertyTIFFDictionary] == nil)
        #expect(properties[kCGImagePropertyIPTCDictionary] == nil)
        #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    }

    @Test(arguments: [
        GeneratedPixels(width: 2, height: 2, rgb: Data(repeating: 0, count: 11)),
        GeneratedPixels(width: 0, height: 2, rgb: Data()),
        GeneratedPixels(width: 2, height: 0, rgb: Data()),
        GeneratedPixels(width: -1, height: -1, rgb: Data(repeating: 0, count: 3)),
    ])
    func pixelsThatAreNotWhatTheySayAreNotEncoded(pixels: GeneratedPixels) {
        #expect(PNGEncoder.encode(pixels) == nil)
    }
}
