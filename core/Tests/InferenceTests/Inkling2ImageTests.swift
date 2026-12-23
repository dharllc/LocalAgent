import CoreImage
import Foundation
import MLX
import Testing

@testable import Inference

/// What the reference makes of the fixture images, read once.
///
/// `Fixtures/Inkling2/images` holds three small images as PNG files and
/// `expected.safetensors`, written by `make_vision_fixtures.py` with the reference's own
/// code: the pixels Pillow decodes, what the model's image processor flattens them to, and
/// what the server reduces larger images to.
enum Inkling2ImageFixture {
    static let directory: URL = {
        Bundle.module.url(forResource: "images", withExtension: nil, subdirectory: "Fixtures/Inkling2")!
    }()

    static func expected() throws -> [String: MLXArray] {
        ModelTests.locateMetalLibrary()
        return try loadArrays(url: directory.appending(path: "expected.safetensors"))
    }

    static func bytes(_ name: String) throws -> (shape: [Int], values: [UInt8]) {
        let array = try #require(try expected()[name])
        return (array.shape, array.asType(.uint8).asArray(UInt8.self))
    }

    /// An image of the fixtures as the reference read it: an array of height by width by
    /// 3 or 4 values.
    static func raster(_ name: String) throws -> Inkling2Raster {
        let (shape, values) = try bytes(name)
        let channels = shape[2]
        var rgba = [UInt8]()
        for pixel in stride(from: 0, to: values.count, by: channels) {
            rgba += values[pixel..<(pixel + 3)]
            rgba.append(channels == 4 ? values[pixel + 3] : 255)
        }
        return Inkling2Raster(width: shape[1], height: shape[0], rgba: rgba)
    }

    static func pixels(_ name: String) throws -> Inkling2Pixels {
        let (shape, values) = try bytes(name)
        return Inkling2Pixels(width: shape[1], height: shape[0], rgb: values)
    }
}

@Suite struct Inkling2ImageSettingsTests {
    /// `processor_config.json` as the released checkpoints have it.
    static let released = """
        {
          "image_processor": {
            "do_convert_rgb": true, "do_normalize": true, "do_rescale": true,
            "image_mean": [0.5, 0.5, 0.5],
            "image_processor_type": "Inkling2ImageProcessor",
            "image_std": [0.5, 0.5, 0.5],
            "rescale_factor": 0.00392156862745098,
            "size": {"height": 40, "width": 40}
          },
          "image_token": "<|unused_200054|>",
          "processor_class": "Inkling2Processor"
        }
        """

    @Test func readsTheReleasedSettingsWhichAreTheDefaults() throws {
        let settings = try Inkling2ImageSettings(processorConfigJSON: Data(Self.released.utf8))
        #expect(settings.blockHeight == 40 && settings.blockWidth == 40)
        #expect(settings.mean == [0.5, 0.5, 0.5] && settings.std == [0.5, 0.5, 0.5])
        #expect(settings.rescaleFactor == Float(1.0 / 255.0))
        #expect(settings.imageToken == "<|unused_200054|>")
        // A checkpoint without the file, or with an empty one, gets the same.
        #expect(try Inkling2ImageSettings(processorConfigJSON: nil) == settings)
        #expect(try Inkling2ImageSettings(processorConfigJSON: Data("{}".utf8)) == settings)
        #expect(Inkling2ImageSettings() == settings)
    }

    @Test func readsOtherSettings() throws {
        let json = """
            {"image_processor": {"image_mean": [0.1, 0.2, 0.3], "image_std": [1, 2, 4], "rescale_factor": 0.5,
             "size": {"height": 8, "width": 16}}, "image_token": "<|img|>"}
            """
        let settings = try Inkling2ImageSettings(processorConfigJSON: Data(json.utf8))
        #expect(settings.blockHeight == 8 && settings.blockWidth == 16)
        #expect(settings.mean == [0.1, 0.2, 0.3] && settings.std == [1, 2, 4])
        #expect(settings.rescaleFactor == 0.5)
        #expect(settings.imageToken == "<|img|>")
    }

    @Test(arguments: [
        "[1, 2]",
        #"{"image_processor": {"size": {"height": 0, "width": 40}}}"#,
        #"{"image_processor": {"size": {"height": 40, "width": -1}}}"#,
        #"{"image_processor": {"image_mean": [0.5]}}"#,
        #"{"image_processor": {"image_std": [0.5, 0.5]}}"#,
        #"{"image_processor": {"image_std": [0.5, 0, 0.5]}}"#,
        #"{"image_token": ""}"#,
    ])
    func refusesSettingsThatCannotBeUsed(json: String) {
        #expect {
            try Inkling2ImageSettings(processorConfigJSON: Data(json.utf8))
        } throws: { error in
            if case Inkling2ConfigurationError.invalid = error { true } else { false }
        }
    }

    /// One token for every block of 40 by 40 pixels an image covers, a block begun counting
    /// as whole; an image with a side over 2,048 pixels is reduced first.
    @Test func countsTheTokensOfAnImage() {
        let settings = Inkling2ImageSettings()
        #expect(settings.tokenCount(width: 40, height: 40) == 1)
        #expect(settings.tokenCount(width: 41, height: 40) == 2)
        #expect(settings.tokenCount(width: 1, height: 1) == 1)
        #expect(settings.tokenCount(width: 640, height: 480) == 16 * 12)
        #expect(settings.tokenCount(width: 1920, height: 1080) == 48 * 27)
        #expect(settings.tokenCount(width: 2048, height: 2048) == 52 * 52)
        // 4,032 by 3,024 becomes 2,048 by 1,536.
        #expect(settings.tokenCount(width: 4032, height: 3024) == 52 * 39)
        #expect(settings.tokenCount(width: 4032, height: 3024, longestSide: 1024) == 26 * 20)
    }

    /// The blocks of a 5 by 3 image with blocks of 4 by 2: two rows of two blocks, the
    /// right-hand and the bottom ones part padding. The colours are scaled to between -1
    /// and 1, and the padding is just below -1.
    @Test func cutsAnImageIntoPaddedBlocks() throws {
        var settings = Inkling2ImageSettings()
        (settings.blockHeight, settings.blockWidth) = (2, 4)
        let image = Inkling2Pixels(
            width: 5,
            height: 3,
            rgb: (0..<15).flatMap { [UInt8($0 * 17), 0, 255] }
        )
        let blocks = settings.blocks(of: image)
        #expect(blocks.rows == 2 && blocks.cols == 2 && blocks.tokenCount == 4)
        #expect(blocks.values.count == 4 * 2 * 4 * 3)

        func value(block: Int, y: Int, x: Int, channel: Int) -> Float {
            blocks.values[((block * 2 + y) * 4 + x) * 3 + channel]
        }
        let padding = (Float(-1) * Float(1.0 / 255.0) - 0.5) / 0.5
        #expect(padding < -1 && padding > -1.01)
        // The first block is the image's top left: pixel 0 is black in red, full in blue.
        #expect(value(block: 0, y: 0, x: 0, channel: 0) == -1)
        #expect(value(block: 0, y: 0, x: 0, channel: 2) == 1)
        // Pixel 6 (row 1, column 1) has red 102: 0.4 on the scale of 0 to 1, -0.2 scaled.
        #expect(abs(value(block: 0, y: 1, x: 1, channel: 0) - (-0.2)) < 1e-6)
        // The second block starts at column 4: one column of image, three of padding.
        #expect(abs(value(block: 1, y: 0, x: 0, channel: 0) - (Float(4 * 17) / 255 * 2 - 1)) < 1e-6)
        #expect(value(block: 1, y: 0, x: 1, channel: 0) == padding)
        #expect(value(block: 1, y: 1, x: 3, channel: 2) == padding)
        // The third block is row 2 of the image and a row of padding.
        #expect(abs(value(block: 2, y: 0, x: 0, channel: 0) - (Float(10 * 17) / 255 * 2 - 1)) < 1e-6)
        #expect(value(block: 2, y: 1, x: 0, channel: 1) == padding)
        // The fourth has one pixel of the image.
        #expect(abs(value(block: 3, y: 0, x: 0, channel: 0) - (Float(14 * 17) / 255 * 2 - 1)) < 1e-6)
        #expect(value(block: 3, y: 0, x: 1, channel: 0) == padding)
    }
}

/// The image processor of the reference, on the fixture images.
@Suite(.serialized) struct Inkling2ImageReferenceTests {
    /// An image with transparency is laid over a checkerboard exactly as the reference's
    /// processor lays it, and an opaque one is left as it is.
    @Test(arguments: ["a", "b", "c"])
    func flattensAnImageAsTheReferenceDoes(name: String) throws {
        let raster = try Inkling2ImageFixture.raster("image_\(name)")
        #expect(raster.flattened() == (try Inkling2ImageFixture.pixels("flattened_\(name)")))
    }

    /// The checkerboard by hand: squares of 8 pixels, light where row and column squares
    /// add up to an even number. Half-opaque red over the light grey is their average,
    /// rounded.
    @Test func laysTransparencyOverACheckerboard() {
        var raster = Inkling2Raster(width: 16, height: 9, rgba: [UInt8](repeating: 0, count: 16 * 9 * 4))
        raster.rgba[0..<4] = [255, 0, 0, 128]
        let flat = raster.flattened()
        func pixel(_ row: Int, _ col: Int) -> [UInt8] { Array(flat.rgb[((row * 16 + col) * 3)...].prefix(3)) }
        #expect(pixel(0, 0) == [230, 102, 102])  // (255 * 128 + 204 * 127 + 127) / 255, and (204 * 127 + 127) / 255
        #expect(pixel(0, 7) == [204, 204, 204])
        #expect(pixel(0, 8) == [153, 153, 153])
        #expect(pixel(8, 0) == [153, 153, 153])
        #expect(pixel(8, 8) == [204, 204, 204])
    }

    /// The pixels the tower is given, for the three images in turn: the reference's
    /// `pixel_values`, to the last bit.
    @Test func cutsTheImagesIntoTheReferencesBlocks() throws {
        let directory = try #require(
            Bundle.module.url(forResource: "vision-f32", withExtension: nil, subdirectory: "Fixtures/Inkling2")
        )
        let settings = try Inkling2ImageSettings(
            processorConfigJSON: Data(contentsOf: directory.appending(path: "processor_config.json"))
        )
        #expect(settings.blockHeight == 8 && settings.blockWidth == 8 && settings.imageToken == "<|img|>")
        let expected = try loadArrays(url: directory.appending(path: "expected.safetensors"))
        let reference = try #require(expected["pixel_values"])
        let grids = try #require(expected["image_grid_thw"]).asArray(Int32.self)

        var values: [Float] = []
        for (index, name) in ["a", "b", "c"].enumerated() {
            let blocks = settings.prepare(try Inkling2ImageFixture.raster("image_\(name)"))
            let grid: [Int32] = [1, Int32(blocks.rows), Int32(blocks.cols)]
            #expect(grid == Array(grids[(index * 3)..<(index * 3 + 3)]))
            values += blocks.values
        }
        #expect(reference.shape == [14, 8, 8, 3])
        #expect(values == reference.asArray(Float.self))
        #expect(settings.tokenCount(width: 19, height: 13) == 6)
    }

    /// An image larger than the limit is reduced to the very bytes the reference server
    /// reduces it to: nine images that between them take every path of the reduction.
    @Test func reducesALargeImageAsTheReferenceServerDoes() throws {
        let limits = try #require(try Inkling2ImageFixture.expected()["large_limits"]).asArray(Int32.self)
        #expect(limits.count == 9)
        for (index, limit) in limits.enumerated() {
            let large = try Inkling2ImageFixture.pixels("large_\(index)")
            let expected = try Inkling2ImageFixture.pixels("reduced_\(index)")
            let reduced = Inkling2ImageScaling.fitted(large, limit: Int(limit))
            #expect(reduced.width == expected.width && reduced.height == expected.height, "image \(index)")
            #expect(reduced == expected, "image \(index)")
        }
    }

    /// An image that fits is not touched.
    @Test func leavesAnImageThatFitsAlone() throws {
        let image = try Inkling2ImageFixture.pixels("large_0")
        #expect(Inkling2ImageScaling.fitted(image, limit: 100) == image)
        #expect(Inkling2ImageScaling.fittedSize(width: 100, height: 64, limit: 100) == nil)
    }

    /// The size an image is reduced to at the reference server's own limit of 2,048, for
    /// fifteen sizes: the longer side becomes 2,048 and the other keeps the shape.
    @Test func reducesToTheSizesTheReferenceServerDoes() throws {
        let sizes = try #require(try Inkling2ImageFixture.expected()["sizes"]).asArray(Int32.self).map { Int($0) }
        #expect(sizes.count == 15 * 4)
        for row in stride(from: 0, to: sizes.count, by: 4) {
            let (width, height) = (sizes[row], sizes[row + 1])
            let fitted = Inkling2ImageScaling.fittedSize(width: width, height: height, limit: 2048)
            let reduced: [Int] = [fitted?.width ?? width, fitted?.height ?? height]
            #expect(reduced == Array(sizes[(row + 2)..<(row + 4)]), "\(width) x \(height)")
        }
        #expect(Inkling2ImageSettings.longestSide == 2048)
    }
}

/// Reading an image's pixels through Core Image.
@Suite(.serialized) struct Inkling2ImageReaderTests {
    /// The fixture PNGs decode to the bytes Pillow decodes them to, transparency included:
    /// colours under no opacity at all are the one thing a decoded image does not keep.
    @Test(arguments: ["a", "b", "c"])
    func readsThePixelsPillowReads(name: String) throws {
        let expected = try Inkling2ImageFixture.raster("image_\(name)")
        let url = Inkling2ImageFixture.directory.appending(path: "\(name).png")
        for raster in [
            try Inkling2ImageReader.raster(contentsOf: url),
            try Inkling2ImageReader.raster(of: try #require(CIImage(contentsOf: url))),
        ] {
            #expect(raster.width == expected.width && raster.height == expected.height)
            var differing = 0
            for pixel in stride(from: 0, to: expected.rgba.count, by: 4) {
                let opacity = expected.rgba[pixel + 3]
                let compared = opacity == 0 ? (pixel + 3)..<(pixel + 4) : pixel..<(pixel + 4)
                if raster.rgba[compared] != expected.rgba[compared] { differing += 1 }
            }
            #expect(differing == 0)
            // So the model is shown the same thing: where nothing shows, the checkerboard.
            #expect(raster.flattened() == expected.flattened())
        }
    }

    /// An image made in memory, as a decoded PNG is held (its colours not multiplied by its
    /// opacity): every colour value, at every opacity but none, comes back exactly.
    @Test func keepsColoursExactAtEveryOpacity() throws {
        var rgba: [UInt8] = []
        for opacity in 1...255 {
            for value in 0...255 {
                rgba += [UInt8(value), UInt8(255 - value), UInt8((value * 7) % 256), UInt8(opacity)]
            }
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
        let image = try #require(
            CGImage(
                width: 256,
                height: 255,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: 256 * 4,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        let raster = try Inkling2ImageReader.raster(of: CIImage(cgImage: image))
        #expect(raster.width == 256 && raster.height == 255)
        #expect(raster.rgba == rgba)
    }

    /// A colour profile is not applied: the reference reads the numbers in the file.
    @Test func takesNoNoticeOfAColourProfile() throws {
        let values: [UInt8] = [200, 30, 90, 255, 10, 250, 128, 255]
        let wide = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let image = CIImage(
            bitmapData: Data(values),
            bytesPerRow: 8,
            size: CGSize(width: 2, height: 1),
            format: .RGBA8,
            colorSpace: wide
        )
        #expect(try Inkling2ImageReader.raster(of: image).rgba == values)
    }

    @Test func refusesWhatHasNoPixels() throws {
        // A colour without end.
        #expect(throws: Inkling2ImageError.unreadable) {
            try Inkling2ImageReader.raster(of: CIImage(color: .red))
        }
        #expect(throws: Inkling2ImageError.unreadable) {
            try Inkling2ImageReader.raster(of: CIImage.empty())
        }
        // A file that is not an image, and one that is not there.
        let folder = FileManager.default.temporaryDirectory.appending(path: "inkling-reader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = folder.appending(path: "notes.png")
        try Data("not an image".utf8).write(to: text)
        #expect(throws: Inkling2ImageError.unreadable) { try Inkling2ImageReader.raster(contentsOf: text) }
        #expect(throws: Inkling2ImageError.unreadable) {
            try Inkling2ImageReader.raster(contentsOf: folder.appending(path: "missing.png"))
        }
        // An address that is not a file on this Mac is not fetched.
        let remote = try #require(URL(string: "https://example.invalid/picture.png"))
        #expect(throws: Inkling2ImageError.unreadable) { try Inkling2ImageReader.raster(contentsOf: remote) }
    }

    /// More pixels than the reference accepts are refused before anything is drawn.
    @Test func refusesAnImageBeyondTheReferencesLimit() {
        let huge = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 20_000, height: 10_000))
        #expect(throws: Inkling2ImageError.tooLarge(pixels: 200_000_000)) {
            try Inkling2ImageReader.raster(of: huge)
        }
        #expect(Inkling2ImageReader.largestArea == 178_956_970)
    }

    @Test func describesWhatIsWrongWithoutSayingWhatAnImageShows() {
        #expect(Inkling2ImageError.unreadable.errorDescription == "An attached image could not be read.")
        #expect(
            Inkling2ImageError.tooLarge(pixels: 200_000_000).errorDescription
                == "An attached image is too large: 200000000 pixels."
        )
        #expect(
            Inkling2ImageError.placeholderMismatch(images: 1, placeholders: 2).errorDescription
                == "The prompt marks 2 images and the request has 1."
        )
        #expect(Inkling2ImageError.noVisionTower.errorDescription == "This model cannot be shown images.")
    }
}

@Suite struct Inkling2ImageTokenTests {
    /// The placeholder the chat template writes for an image is repeated for every token
    /// the image takes, in the order of the images.
    @Test func repeatsEachPlaceholderForItsImage() throws {
        let expanded = try Inkling2ImageTokens.expanded([5, 9, 6, 9, 7], placeholder: 9, counts: [3, 1])
        #expect(expanded == [5, 9, 9, 9, 6, 9, 7])
        #expect(try Inkling2ImageTokens.expanded([1, 2], placeholder: 9, counts: []) == [1, 2])
    }

    /// A prompt that marks more or fewer images than the request carries is refused: this
    /// is what a message that holds the placeholder in its own text comes to.
    @Test func refusesAPromptWhosePlaceholdersAreNotItsImages() {
        #expect(throws: Inkling2ImageError.placeholderMismatch(images: 1, placeholders: 2)) {
            try Inkling2ImageTokens.expanded([9, 4, 9], placeholder: 9, counts: [6])
        }
        #expect(throws: Inkling2ImageError.placeholderMismatch(images: 2, placeholders: 1)) {
            try Inkling2ImageTokens.expanded([9, 4], placeholder: 9, counts: [6, 6])
        }
    }

    /// Where a prompt can be divided between what a cache holds and what is new: anywhere
    /// outside an image.
    @Test func findsTheImagesAPrefixHolds() {
        // Text, an image of 3 tokens, text, an image of 2, text.
        let tokens = [1, 9, 9, 9, 2, 3, 9, 9, 4]
        func held(_ prefix: Int, counts: [Int] = [3, 2]) -> Int? {
            Inkling2ImageTokens.imagesHeld(inFirst: prefix, of: tokens, placeholder: 9, counts: counts)
        }
        #expect(held(1) == 0)
        #expect(held(4) == 1)
        #expect(held(5) == 1)
        #expect(held(6) == 1)
        #expect(held(8) == 2)
        // Inside an image there is no dividing.
        #expect(held(2) == nil)
        #expect(held(3) == nil)
        #expect(held(7) == nil)
        // Nor at either end, nor when the images do not account for the placeholders.
        #expect(held(0) == nil)
        #expect(held(9) == nil)
        #expect(held(4, counts: [3]) == nil)
        #expect(held(4, counts: [3, 2, 1]) == nil)
        #expect(held(4, counts: [5, 0]) == nil)
    }
}
