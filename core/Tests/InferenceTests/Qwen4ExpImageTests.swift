import CoreImage
import Foundation
import MLX
import Testing

@testable import Inference

/// What the reference makes of the fixture images, read once.
///
/// `Fixtures/Qwen4Exp/images` holds eight small images as PNG files and
/// `expected.safetensors`, written by `make_vision_fixtures.py` with the reference's own
/// code (mlx-vlm's `Qwen3VLImageProcessor`, and Pillow under it): the pixels Pillow reads,
/// the pixels its bicubic resize makes at the size the processor chooses, the processor's
/// whole output for two of them, and a table of sizes under the released model's limits.
enum Qwen4ExpImageFixture {
    static let directory: URL = {
        Bundle.module.url(forResource: "images", withExtension: nil, subdirectory: "Fixtures/Qwen4Exp")!
    }()

    static func expected() throws -> [String: MLXArray] {
        ModelTests.locateMetalLibrary()
        return try loadArrays(url: directory.appending(path: "expected.safetensors"))
    }

    /// The image processor's settings in the fixture models' folders: small limits, so
    /// that small images cross them.
    static let settings: Qwen4ExpImageSettings = {
        var settings = Qwen4ExpImageSettings()
        settings.minPixels = 1024
        settings.maxPixels = 16384
        return settings
    }()

    /// Pixels the reference saved: an array of height by width by 3.
    static func pixels(_ name: String) throws -> Qwen4ExpPixels {
        let array = try #require(try expected()[name])
        return Qwen4ExpPixels(width: array.dim(1), height: array.dim(0), rgb: array.asArray(UInt8.self))
    }

    /// An image file of the fixtures as the app reads one.
    static func raster(_ name: String) throws -> Inkling2Raster {
        let image = try #require(CIImage(contentsOf: directory.appending(path: "\(name).png")))
        return try Inkling2ImageReader.raster(of: image)
    }

    static func read(_ name: String) throws -> Qwen4ExpPixels {
        Qwen4ExpPixels(droppingTransparencyOf: try raster(name))
    }
}

@Suite struct Qwen4ExpImageTests {
    typealias Fixture = Qwen4ExpImageFixture

    // MARK: - Reading

    /// The colours the app reads from a PNG are the ones Pillow reads: in colour, and in
    /// grey, where one channel becomes three.
    @Test(arguments: ["a", "small", "grey"])
    func readsThePixelsPillowReads(name: String) throws {
        #expect(try Fixture.read(name) == (try Fixture.pixels("\(name).rgb")))
    }

    /// Transparency is dropped and the colours kept as they are, not blended with
    /// anything, as Pillow's `convert("RGB")` does: every pixel has the colour Pillow
    /// reads, those under wholly transparent pixels (a quarter of this image) included.
    @Test func dropsTransparencyKeepingTheColours() throws {
        let raster = try Fixture.raster("alpha")
        #expect(raster.rgba.enumerated().count { $0.offset % 4 == 3 && $0.element == 0 } >= 1024)
        #expect(raster.rgba.enumerated().count { $0.offset % 4 == 3 && $0.element < 255 } > 3000)
        #expect(Qwen4ExpPixels(droppingTransparencyOf: raster) == (try Fixture.pixels("alpha.rgb")))
    }

    // MARK: - Sizes

    /// The size each fixture image is given, under the fixtures' small limits: kept,
    /// rounded to whole image tokens, scaled up to the lower limit, scaled down to the
    /// upper one.
    @Test(arguments: [
        ("a", 96, 64), ("b", 96, 128), ("small", 64, 32), ("large", 128, 96), ("tall", 32, 288),
        // 2.5 and 1.5 tokens: a half goes to the even number, as Python rounds.
        ("half", 64, 64), ("alpha", 64, 64), ("grey", 64, 32),
    ])
    func givesAnImageTheReferencesSize(name: String, width: Int, height: Int) throws {
        let image = try Fixture.read(name)
        let size = try Qwen4ExpImageProcessing.resizedSize(
            width: image.width,
            height: image.height,
            settings: Fixture.settings
        )
        #expect(size.width == width && size.height == height)
        let resized = try Fixture.pixels("\(name).resized")
        #expect(resized.width == width && resized.height == height)
    }

    /// 112 sizes under the released model's limits (65,536 to 16,777,216 pixels), from
    /// 1 by 500 to 6,000 by 4,000, against the reference's own function.
    @Test func givesTheReferencesSizesUnderTheReleasedLimits() throws {
        var settings = Qwen4ExpImageSettings()
        settings.minPixels = 65536
        settings.maxPixels = 16_777_216
        let table = try #require(try Fixture.expected()["released_sizes"]).asArray(Int32.self).map { Int($0) }
        #expect(table.count == 112 * 4)
        for row in stride(from: 0, to: table.count, by: 4) {
            let size = try Qwen4ExpImageProcessing.resizedSize(
                width: table[row + 1],
                height: table[row],
                settings: settings
            )
            #expect(
                size.height == table[row + 2] && size.width == table[row + 3],
                "\(table[row + 1]) by \(table[row])"
            )
        }
        // An image the app has bounded at 2,048 pixels a side is never over the upper
        // limit: the largest takes 64 by 64 image tokens.
        let largest = try Qwen4ExpImageProcessing.resizedSize(width: 2048, height: 2048, settings: settings)
        #expect(largest.width == 2048 && largest.height == 2048)
    }

    @Test func refusesAnImageWithNoPixelsOrOfAnImpossibleShape() {
        #expect(throws: Qwen4ExpImageError.unreadable) {
            try Qwen4ExpImageProcessing.resizedSize(width: 0, height: 10, settings: Fixture.settings)
        }
        #expect(throws: Qwen4ExpImageError.unreadable) {
            try Qwen4ExpImageProcessing.resizedSize(width: 10, height: 0, settings: Fixture.settings)
        }
        #expect(throws: Qwen4ExpImageError.tooElongated) {
            try Qwen4ExpImageProcessing.resizedSize(width: 2011, height: 10, settings: Fixture.settings)
        }
        #expect(throws: Never.self) {
            try Qwen4ExpImageProcessing.resizedSize(width: 2000, height: 10, settings: Fixture.settings)
        }
        #expect(throws: Qwen4ExpImageError.unreadable) {
            try Qwen4ExpImageProcessing.prepare(
                Qwen4ExpPixels(width: 4, height: 4, rgb: [1, 2, 3]),
                settings: Fixture.settings
            )
        }
    }

    // MARK: - Resizing

    /// Pillow's bicubic resize, byte for byte: scaling down a little, down a lot, up, with
    /// the columns filtered first (`tall`), and not at all (`a`).
    @Test(arguments: ["a", "b", "small", "large", "tall", "half", "grey"])
    func resizesAnImageAsPillowDoes(name: String) throws {
        let image = try Fixture.read(name)
        let expected = try Fixture.pixels("\(name).resized")
        let resized = Qwen4ExpImageScaling.resized(image, to: (expected.width, expected.height))
        #expect(resized.width == expected.width && resized.height == expected.height)
        let different = zip(resized.rgb, expected.rgb).count { $0 != $1 }
        #expect(different == 0, "\(different) of \(expected.rgb.count) values differ")
    }

    @Test func changesOnlyTheSidesThatDiffer() throws {
        let image = try Fixture.read("a")
        #expect(Qwen4ExpImageScaling.resized(image, to: (96, 64)) == image)
        let wider = Qwen4ExpImageScaling.resized(image, to: (128, 64))
        #expect(wider.width == 128 && wider.height == 64 && wider.rgb.count == 128 * 64 * 3)
        let taller = Qwen4ExpImageScaling.resized(image, to: (96, 32))
        #expect(taller.width == 96 && taller.height == 32 && taller.rgb.count == 96 * 32 * 3)
    }

    /// The filter itself: 1 at the pixel, 0 at the others, negative lobes between one and
    /// two pixels away, nothing beyond.
    @Test func theFilterIsPillowsBicubic() {
        #expect(Qwen4ExpImageScaling.bicubic(0) == 1)
        #expect(Qwen4ExpImageScaling.bicubic(1) == 0 && Qwen4ExpImageScaling.bicubic(-1) == 0)
        #expect(Qwen4ExpImageScaling.bicubic(0.5) == 0.5625 && Qwen4ExpImageScaling.bicubic(-0.5) == 0.5625)
        #expect(Qwen4ExpImageScaling.bicubic(1.5) == -0.0625)
        #expect(Qwen4ExpImageScaling.bicubic(2) == 0 && Qwen4ExpImageScaling.bicubic(3.5) == 0)
        // Weights are whole numbers of 22 bits that add up to one, give or take rounding.
        let taps = Qwen4ExpImageScaling.taps(inSize: 100, outSize: 96)
        #expect(taps.first.count == 96 && taps.first[0] == 0)
        #expect(taps.weights.allSatisfy { abs($0.reduce(0, +) - (1 << 22)) <= 4 })
    }

    // MARK: - Patches

    /// The values handed to the tower for the two images the fixture models are shown,
    /// from the files: exactly the reference processor's, in its order.
    @Test(arguments: [("a", 4, 6), ("b", 8, 6)])
    func laysOutThePatchesAsTheReferenceDoes(name: String, rows: Int, columns: Int) throws {
        let prepared = try Qwen4ExpImageProcessing.prepare(try Fixture.read(name), settings: Fixture.settings)
        #expect(prepared.patchRows == rows && prepared.patchColumns == columns)
        let reference = try #require(try Fixture.expected()["\(name).pixel_values"])
        #expect(reference.shape == [rows * columns, 1536])
        #expect(prepared.values == reference.asArray(Float.self))
        #expect(
            try #require(try Fixture.expected()["\(name).grid_thw"]).asArray(Int32.self) == [
                1, Int32(rows), Int32(columns),
            ]
        )
    }

    // MARK: - Tokens

    @Test func repeatsEachImagesPlaceholderForEveryTokenItTakes() throws {
        let expanded = try Qwen4ExpImageTokens.expanded(
            [5, 94, 96, 95, 6, 94, 96, 95],
            placeholder: 96,
            counts: [3, 2]
        )
        #expect(expanded == [5, 94, 96, 96, 96, 95, 6, 94, 96, 96, 95])
        #expect(try Qwen4ExpImageTokens.expanded([5, 6], placeholder: 96, counts: []) == [5, 6])
        #expect(throws: Qwen4ExpImageError.placeholders(expected: 2, found: 1)) {
            try Qwen4ExpImageTokens.expanded([5, 96], placeholder: 96, counts: [3, 2])
        }
        #expect(throws: Qwen4ExpImageError.placeholders(expected: 0, found: 1)) {
            try Qwen4ExpImageTokens.expanded([5, 96], placeholder: 96, counts: [])
        }
    }

    /// Which images belong to the part of a prompt that the prompt cache does not hold.
    @Test func findsTheImagesAfterACut() {
        // Two images, of 3 and 2 tokens, at 2..<5 and 8..<10.
        let tokens = [5, 94, 96, 96, 96, 95, 6, 94, 96, 96, 95, 7]
        func first(_ prefix: Int, _ tokens: [Int] = tokens, counts: [Int] = [3, 2]) -> Int? {
            Qwen4ExpImageTokens.firstImage(after: prefix, in: tokens, placeholder: 96, counts: counts)
        }
        #expect(first(0) == 0 && first(2) == 0)
        // Inside the first image.
        #expect(first(3) == nil && first(4) == nil)
        #expect(first(5) == 1 && first(8) == 1)
        // Inside the second.
        #expect(first(9) == nil)
        // After both: no image is left.
        #expect(first(10) == 2 && first(12) == 2)
        // Placeholders that are not the runs the images take.
        #expect(first(0, counts: [3, 3]) == nil)
        #expect(first(0, counts: [3]) == nil)
        #expect(first(0, counts: [3, 2, 1]) == nil)
        #expect(first(0, [5, 96, 96], counts: [3]) == nil)
        #expect(first(1, [5, 6], counts: []) == 0)
    }

    @Test func describesItsErrorsWithoutTheConversation() {
        let errors: [Qwen4ExpImageError] = [
            .unreadable, .tooElongated, .placeholders(expected: 2, found: 3), .noVisionTower,
        ]
        #expect(
            errors.map(\.localizedDescription) == [
                "an image could not be read",
                "an image is more than 200 times longer than it is wide, or wider than it is long",
                "the prompt has 3 image placeholders for 2 images",
                "this model's files have no vision tower",
            ]
        )
    }
}

@Suite struct Qwen4ExpPositionsTests {
    /// The fixture models' prompt: two images, of 2 by 3 and 4 by 3 tokens.
    static func reference() throws -> (tokens: [Int], positions: [Int32], delta: Int) {
        ModelTests.locateMetalLibrary()
        let directory = try #require(
            Bundle.module.url(forResource: "vision-f32", withExtension: nil, subdirectory: "Fixtures/Qwen4Exp")
        )
        let expected = try loadArrays(url: directory.appending(path: "expected.safetensors"))
        return (
            try #require(expected["input_ids"]).asArray(Int32.self).prefix(40).map { Int($0) },
            try #require(expected["position_ids"]).asArray(Int32.self),
            Int(try #require(expected["rope_delta"]).item(Int32.self))
        )
    }

    static let grids: [Qwen4ExpPositions.Grid] = [(2, 3), (4, 3)]

    /// Every token's position on the three planes, as the reference works them out for
    /// the whole prompt.
    @Test func givesTheReferencesPositions() throws {
        let (tokens, reference, delta) = try Self.reference()
        let positions = try Qwen4ExpPositions.index(tokens: tokens, imageToken: 96, grids: Self.grids, start: 0)
        #expect(positions.time + positions.height + positions.width == reference)
        // The two images take 3 and 4 positions for their 6 and 12 tokens.
        #expect(positions.next - tokens.count == delta && delta == -11)
        // Inside an image the planes part: the second row, third column of image A.
        #expect(positions.time[9] == 4 && positions.height[9] == 5 && positions.width[9] == 6)
    }

    /// Continued from where an earlier call stopped, the positions are those of the whole
    /// prompt, wherever it is cut between images. That is what lets a later turn bring an
    /// image to a conversation the prompt cache already holds.
    @Test(arguments: [0, 3, 11, 16, 30, 39])
    func continuesFromAnEarlierCall(cut: Int) throws {
        let (tokens, reference, _) = try Self.reference()
        // Image A is tokens 4 to 9, image B tokens 17 to 28.
        let before = (cut >= 10 ? 1 : 0) + (cut >= 29 ? 1 : 0)
        let head = try Qwen4ExpPositions.index(
            tokens: Array(tokens[..<cut]),
            imageToken: 96,
            grids: Array(Self.grids[..<before]),
            start: 0
        )
        let tail = try Qwen4ExpPositions.index(
            tokens: Array(tokens[cut...]),
            imageToken: 96,
            grids: Array(Self.grids[before...]),
            start: head.next
        )
        #expect(head.time + tail.time == Array(reference[0..<40]))
        #expect(head.height + tail.height == Array(reference[40..<80]))
        #expect(head.width + tail.width == Array(reference[80..<120]))
    }

    @Test func textAloneCountsUpFromWhereItStarts() throws {
        let positions = try Qwen4ExpPositions.index(tokens: [5, 6, 7], imageToken: 96, grids: [], start: 20)
        #expect(
            positions.time == [20, 21, 22] && positions.height == positions.time && positions.width == positions.time
        )
        #expect(positions.next == 23)
    }

    @Test func refusesImageTokensThatAreNotTheImages() {
        // An image token with no image to account for it.
        #expect(throws: Qwen4ExpImageError.placeholders(expected: 0, found: 0)) {
            try Qwen4ExpPositions.index(tokens: [5, 96], imageToken: 96, grids: [], start: 0)
        }
        // A run shorter than the image.
        #expect(throws: Qwen4ExpImageError.placeholders(expected: 1, found: 0)) {
            try Qwen4ExpPositions.index(tokens: [96, 96, 5], imageToken: 96, grids: [(2, 2)], start: 0)
        }
        // An image with no tokens.
        #expect(throws: Qwen4ExpImageError.placeholders(expected: 2, found: 1)) {
            try Qwen4ExpPositions.index(tokens: [96, 96, 5], imageToken: 96, grids: [(1, 2), (1, 1)], start: 0)
        }
    }

    /// Which plane each rotary frequency reads. The released model has 32 frequencies,
    /// shared out 11, 11 and 10; the fixtures have 4.
    @Test func interleavesThePlanesOverTheFrequencies() {
        let released = Qwen4ExpPositions.planes(sections: [11, 11, 10], frequencies: 32)
        #expect(Array(released[..<8]) == [0, 1, 2, 0, 1, 2, 0, 1])
        #expect(
            released.count { $0 == 0 } == 11 && released.count { $0 == 1 } == 11 && released.count { $0 == 2 } == 10
        )
        #expect(released[29] == 2 && released[30] == 0 && released[31] == 1)
        // A section shorter than the pattern's reach ends it: the rest is time's.
        #expect(Qwen4ExpPositions.planes(sections: [6, 1, 1], frequencies: 8) == [0, 1, 2, 0, 0, 0, 0, 0])
        #expect(Qwen4ExpPositions.planes(sections: [2, 1, 1], frequencies: 4) == [0, 1, 2, 0])
        #expect(Qwen4ExpPositions.planes(sections: [4], frequencies: 4) == [0, 0, 0, 0])
    }
}
