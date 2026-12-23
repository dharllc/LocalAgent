import CoreGraphics
import Foundation
import ImageIO
import ImageTestSupport
import Testing
import UniformTypeIdentifiers

@testable import AppCore

/// The copy the app keeps of an attached image: which formats are taken, how it is bounded,
/// and that nothing of the file but its picture is in it. See docs/spec/attachments.md,
/// "Images".
@Suite("ImageNormalizer", .timeLimit(.minutes(10)))
struct ImageNormalizerTests {
    static let red = [255, 0, 0, 255]
    static let green = [0, 255, 0, 255]
    static let blue = [0, 0, 255, 255]
    static let white = [255, 255, 255, 255]

    private func limits(
        side: Int = 2048,
        pixels: Int = 100_000_000,
        lossless: Int = 2_000_000
    ) -> AttachmentLimits {
        AttachmentLimits(
            maxFileBytes: 50_000_000,
            maxTextBytes: 1_000_000,
            maxAttachmentsPerMessage: 10,
            maxImageSide: side,
            maxImagePixels: pixels,
            maxLosslessImageBytes: lossless
        )
    }

    private func failure(_ data: Data, _ limits: AttachmentLimits = .standard) -> ImageNormalizer.Failure? {
        if case .failure(let failure) = ImageNormalizer(limits: limits).normalize(data) { failure } else { nil }
    }

    // MARK: Formats

    @Test("The limits the app uses")
    func standardLimits() {
        #expect(AttachmentLimits.standard.maxImageSide == 2048)
        #expect(AttachmentLimits.standard.maxImagePixels == 100_000_000)
        #expect(AttachmentLimits.standard.maxLosslessImageBytes == 2_000_000)
        #expect(ImageNormalizer().limits == .standard)
        #expect(ImageNormalizer.jpegQuality == 0.9)
    }

    @Test(
        "Every accepted format is taken, and stored as PNG when its pixels were exact and as JPEG otherwise",
        arguments: [
            (UTType.png, "image/png"), (.tiff, "image/png"), (.gif, "image/png"), (.bmp, "image/png"),
            (.jpeg, "image/jpeg"), (.heic, "image/jpeg"), (ImageNormalizer.avif, "image/jpeg"),
        ]
    )
    func acceptedFormat(type: UTType, storedAs mediaType: String) throws {
        let source = TestImage.file(type)
        #expect(TestImage.type(of: source) == type, "The test's own file is what it says it is")

        let stored = try ImageNormalizer().normalize(source).get()

        #expect(stored.mediaType == mediaType)
        #expect(stored.fileExtension == (mediaType == "image/png" ? "png" : "jpg"))
        #expect(TestImage.type(of: stored.data) == (mediaType == "image/png" ? .png : .jpeg))
        #expect(stored.size == [40, 20])
        #expect(TestImage.size(of: stored.data) == [40, 20])
        // The picture is the same picture, the right way up.
        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 4, y: 3), to: Self.red))
        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 35, y: 3), to: Self.green))
        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 4, y: 16), to: Self.blue))
        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 35, y: 16), to: Self.white))
    }

    @Test("A WebP image is taken, and one with transparency is stored as a PNG")
    func webP() throws {
        #expect(TestImage.type(of: TestImage.webP) == .webP)
        let stored = try ImageNormalizer().normalize(TestImage.webP).get()
        #expect(stored.mediaType == "image/png")
        #expect(stored.size == [1, 1])
        #expect(TestImage.pixel(of: stored.data, x: 0, y: 0)[3] == 0, "The pixel is still see-through")
    }

    @Test("The accepted formats are the documented ones")
    func acceptedTypes() {
        #expect(
            ImageNormalizer.acceptedTypes.map(\.identifier) == [
                "public.png", "public.jpeg", "public.heic", "public.heif", "public.tiff", "com.compuserve.gif",
                "org.webmproject.webp", "public.avif", "com.microsoft.bmp",
            ]
        )
        #expect(ImageNormalizer.losslessTypes == [.png, .tiff, .gif, .bmp])
    }

    @Test("Only the first picture of an animated GIF is taken")
    func animatedGIF() throws {
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.gif.identifier as CFString, 2, nil)!
        CGImageDestinationAddImage(destination, TestImage.picture(width: 40, height: 20), nil)
        CGImageDestinationAddImage(destination, TestImage.picture(width: 40, height: 20, fill: .noise(seed: 3)), nil)
        #expect(CGImageDestinationFinalize(destination))

        let stored = try ImageNormalizer().normalize(output as Data).get()

        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 4, y: 3), to: Self.red))
        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 35, y: 16), to: Self.white))
    }

    @Test(
        "An image in another format is refused, with the format's name",
        arguments: ["public.jpeg-2000", "com.adobe.photoshop-image"]
    )
    func refusedFormat(identifier: String) throws {
        let type = try #require(UTType(identifier))
        let source = TestImage.file(type)
        #expect(ImageNormalizer.imageType(of: source) == type)

        #expect(failure(source) == .format(type.localizedDescription))
        #expect(type.localizedDescription?.isEmpty == false)
    }

    @Test("Bytes that are not an image are not one")
    func notAnImage() {
        for bytes in [Data([1, 2, 3, 4, 5, 6, 7, 8]), Data(), Data("plain words".utf8)] {
            #expect(failure(bytes) == .notAnImage)
            #expect(ImageNormalizer.imageType(of: bytes) == nil)
            #expect(ImageNormalizer.image(from: bytes, maxSide: 64) == nil)
        }
    }

    @Test("A damaged image that cannot be decoded is refused")
    func corrupt() {
        // A JPEG's first bytes with nothing usable after them, and a GIF cut off in its header.
        let jpeg = TestImage.file(.jpeg, width: 200, height: 100).prefix(300) + Data(repeating: 7, count: 3000)
        #expect(ImageNormalizer.imageType(of: jpeg) == .jpeg)
        #expect(failure(jpeg) == .unreadable)
        #expect(failure(TestImage.file(.gif).prefix(20)) == .unreadable)
        // The header of a PNG and nothing more.
        #expect(failure(TestImage.file(.png, width: 200, height: 100).prefix(40)) == .unreadable)
    }

    @Test("An image cut short part-way is taken as far as it could be decoded, at its own size")
    func cutShort() throws {
        let whole = TestImage.file(.png, width: 200, height: 100, fill: .noise(seed: 5))
        let stored = try ImageNormalizer().normalize(whole.prefix(whole.count / 2)).get()
        #expect(stored.size == [200, 100])
    }

    // MARK: Size

    @Test("An image whose longer side is over the limit is scaled down to it, keeping its shape")
    func scaling() throws {
        let normalizer = ImageNormalizer(limits: limits(side: 64))

        let wide = try normalizer.normalize(TestImage.file(.png, width: 400, height: 100)).get()
        #expect(wide.size == [64, 16])
        #expect(TestImage.size(of: wide.data) == [64, 16])
        #expect(TestImage.isClose(TestImage.pixel(of: wide.data, x: 5, y: 2), to: Self.red))
        #expect(TestImage.isClose(TestImage.pixel(of: wide.data, x: 58, y: 13), to: Self.white))

        let tall = try normalizer.normalize(TestImage.file(.jpeg, width: 100, height: 400)).get()
        #expect(tall.size == [16, 64])

        // At the limit, and under it, nothing is scaled. An image is never scaled up.
        let exact = try normalizer.normalize(TestImage.file(.png, width: 64, height: 64)).get()
        #expect(exact.size == [64, 64])
        let small = try normalizer.normalize(TestImage.file(.png, width: 10, height: 6)).get()
        #expect(small.size == [10, 6])
    }

    @Test("A twelve-megapixel image comes out 2,048 pixels on its longer side")
    func largeImage() throws {
        let source = TestImage.file(.jpeg, width: 4000, height: 3000)
        let stored = try ImageNormalizer().normalize(source).get()
        #expect(stored.size == [2048, 1536])
        #expect(stored.mediaType == "image/jpeg")
    }

    @Test("An image with more pixels than the limit is refused before it is decoded")
    func huge() throws {
        let source = TestImage.file(.png, width: 40, height: 20)
        #expect(failure(source, limits(pixels: 799)) == .tooLarge(pixels: 800))
        #expect(failure(source, limits(pixels: 1)) == .tooLarge(pixels: 800))
        let stored = try ImageNormalizer(limits: limits(pixels: 800)).normalize(source).get()
        #expect(stored.size == [40, 20])
    }

    @Test("The orientation a camera noted is applied to the pixels, and the note is not kept")
    func orientation() throws {
        // Orientation 6: the picture is to be shown turned a quarter clockwise.
        let source = TestImage.file(.jpeg, width: 40, height: 20, properties: [kCGImagePropertyOrientation: 6])
        #expect(TestImage.properties(of: source)["Orientation"] as? Int == 6)

        let stored = try ImageNormalizer().normalize(source).get()

        #expect(stored.size == [20, 40])
        // Turned: what was at the bottom left is now at the top left.
        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 3, y: 4), to: Self.blue))
        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 16, y: 4), to: Self.red))
        #expect(TestImage.isClose(TestImage.pixel(of: stored.data, x: 16, y: 35), to: Self.green))
        #expect((TestImage.properties(of: stored.data)["Orientation"] as? Int ?? 1) == 1)
    }

    // MARK: Stored format

    @Test("An opaque image too large as a PNG is stored as a JPEG; one with transparency stays a PNG")
    func losslessLimit() throws {
        let noisy = TestImage.file(.png, width: 128, height: 128, fill: .noise(seed: 11))
        #expect(noisy.count > 20_000)
        let tight = ImageNormalizer(limits: limits(lossless: 20_000))

        #expect(try tight.normalize(noisy).get().mediaType == "image/jpeg")
        #expect(try ImageNormalizer().normalize(noisy).get().mediaType == "image/png")

        // An alpha channel that is opaque everywhere, as a screenshot's is, does not count.
        let opaque = TestImage.file(.png, width: 128, height: 128, fill: .noise(seed: 11), alpha: true)
        #expect(TestImage.properties(of: opaque)["HasAlpha"] as? Bool == true)
        #expect(try tight.normalize(opaque).get().mediaType == "image/jpeg")

        // Transparency cannot be kept in a JPEG, so the PNG is kept whatever its size.
        let clear = TestImage.file(.png, width: 128, height: 128, fill: .partlyTransparent)
        let stored = try ImageNormalizer(limits: limits(lossless: 1)).normalize(clear).get()
        #expect(stored.mediaType == "image/png")
        #expect(TestImage.pixel(of: stored.data, x: 10, y: 120)[3] == 0)
        #expect(TestImage.pixel(of: stored.data, x: 10, y: 10) == Self.red)
    }

    @Test("A lossy image with transparency is stored as a PNG")
    func lossyWithAlpha() throws {
        let source = TestImage.file(.heic, width: 64, height: 64, fill: .partlyTransparent)
        let stored = try ImageNormalizer().normalize(source).get()
        #expect(stored.mediaType == "image/png")
    }

    @Test("Whatever the image was in, the copy is 8-bit sRGB")
    func colour() throws {
        // A grey image, and a 16-bit one in a wide colour space.
        let grey = CGContext(
            data: nil,
            width: 20,
            height: 10,
            bitsPerComponent: 8,
            bytesPerRow: 20,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        grey.setFillColor(gray: 0.5, alpha: 1)
        grey.fill(CGRect(x: 0, y: 0, width: 20, height: 10))
        let wide = CGContext(
            data: nil,
            width: 20,
            height: 10,
            bitsPerComponent: 16,
            bytesPerRow: 20 * 8,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        wide.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        wide.fill(CGRect(x: 0, y: 0, width: 20, height: 10))

        for (context, type) in [(grey, UTType.png), (wide, .tiff)] {
            let source = TestImage.encode(context.makeImage()!, as: type)
            let stored = try ImageNormalizer().normalize(source).get()
            let properties = TestImage.properties(of: stored.data)
            #expect(properties["ColorModel"] as? String == "RGB")
            #expect(properties["Depth"] as? Int == 8)
            #expect((properties["ProfileName"] as? String)?.contains("sRGB") == true)
            #expect(properties["HasAlpha"] as? Bool != true, "An opaque image is stored without an alpha channel")
        }
        #expect(TestImage.properties(of: TestImage.encode(wide.makeImage()!, as: .tiff))["Depth"] as? Int == 16)
    }

    // MARK: Metadata

    @Test(
        "No metadata of the file is in the copy: no place, camera, software, author, date or comment",
        arguments: [UTType.jpeg, .png, .heic, .tiff]
    )
    func metadataIsGone(type: UTType) throws {
        let source = TestImage.photographWithMetadata(type)
        // The file really carries it, and the search below can find it.
        let before = TestImage.properties(of: source)
        #expect(before["{GPS}"] != nil)
        #expect(before["{IPTC}"] != nil)
        #expect((before["{Exif}"] as? [String: Any])?["UserComment"] as? String == TestImage.metadataMarkers[0])
        #expect((before["{TIFF}"] as? [String: Any])?["Make"] as? String == TestImage.metadataMarkers[1])
        for marker in TestImage.metadataMarkers + ["2026:01:02"] {
            #expect(source.range(of: Data(marker.utf8)) != nil, "\(marker) is in the \(type.identifier) file")
        }

        let stored = try ImageNormalizer().normalize(source).get()

        for marker in TestImage.metadataMarkers + ["2026:01:02", "MARKER"] {
            #expect(stored.data.range(of: Data(marker.utf8)) == nil, "\(marker) is not in the copy")
        }
        let after = TestImage.properties(of: stored.data)
        #expect(after["{GPS}"] == nil)
        #expect(after["{IPTC}"] == nil)
        let exif = after["{Exif}"] as? [String: Any] ?? [:]
        #expect(Set(exif.keys).isDisjoint(with: ["UserComment", "DateTimeOriginal", "LensModel", "DateTimeDigitized"]))
        let tiff = after["{TIFF}"] as? [String: Any] ?? [:]
        #expect(Set(tiff.keys).isDisjoint(with: ["Make", "Model", "Software", "Artist", "DateTime"]))
        // What is left describes the pixels and nothing else.
        let known: Set = [
            "ColorModel", "Depth", "PixelWidth", "PixelHeight", "ProfileName", "HasAlpha", "Orientation",
            "DPIWidth", "DPIHeight", "{PNG}", "{JFIF}", "{Exif}", "{TIFF}",
        ]
        #expect(Set(after.keys).isSubset(of: known), "\(after.keys.sorted())")
        #expect(Set(exif.keys).isSubset(of: ["PixelXDimension", "PixelYDimension", "ColorSpace"]), "\(exif.keys)")
        #expect(Set(tiff.keys).isSubset(of: ["Orientation", "XResolution", "YResolution", "ResolutionUnit"]))
    }

    // MARK: Pieces

    @Test("Encoding gives nothing for a type the system cannot write")
    func encoding() {
        let pixels = ImageNormalizer.pixels(of: TestImage.picture(width: 8, height: 4))
        #expect(pixels.isOpaque)
        #expect(pixels.bytes.count == 8 * 4 * 4)
        #expect(ImageNormalizer.encode(pixels, as: .plainText) == nil)
        #expect(ImageNormalizer.encode(pixels, as: .webP) == nil)
        #expect(ImageNormalizer.encode(pixels, as: .png) != nil)
        #expect(!ImageNormalizer.pixels(of: TestImage.picture(width: 8, height: 4, fill: .partlyTransparent)).isOpaque)
    }

    @Test("A stored image is decoded for showing at no more than the size asked for")
    func showing() throws {
        let stored = try ImageNormalizer().normalize(TestImage.file(.png, width: 400, height: 100)).get()
        let small = try #require(ImageNormalizer.image(from: stored.data, maxSide: 96))
        #expect(small.size == [96, 24])
        let whole = try #require(ImageNormalizer.image(from: stored.data, maxSide: 4096))
        #expect(whole.size == [400, 100])
    }
}

extension ImageNormalizer.Stored {
    /// Width and height, for comparing in one go.
    fileprivate var size: [Int] { [width, height] }
}

extension CGImage {
    fileprivate var size: [Int] { [width, height] }
}
