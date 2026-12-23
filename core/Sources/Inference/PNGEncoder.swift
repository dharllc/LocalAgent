import AppCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes the pixels an image engine made as a PNG. See docs/spec/image-generation.md,
/// "What is kept".
///
/// The file holds the picture and nothing else: 8-bit sRGB, no alpha, no text chunk, no
/// date, no name of the software or the model, and nothing of the prompt. The one thing
/// the system adds is a note of the picture's size and colour space. Everything happens in
/// memory, with Core Graphics and ImageIO.
public enum PNGEncoder {
    /// The PNG for `pixels`, or `nil` when they are not what they say they are (the bytes
    /// are not `width * height * 3`, or a side is not positive) or the system cannot
    /// encode them.
    public static func encode(_ pixels: GeneratedPixels) -> Data? {
        guard pixels.width > 0, pixels.height > 0, pixels.rgb.count == pixels.width * pixels.height * 3,
            let provider = CGDataProvider(data: pixels.rgb as CFData),
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let image = CGImage(
                width: pixels.width,
                height: pixels.height,
                bitsPerComponent: 8,
                bitsPerPixel: 24,
                bytesPerRow: pixels.width * 3,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
