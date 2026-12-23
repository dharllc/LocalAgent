import AppCore
import CoreImage
import Foundation
import ImageIO
import MLX
import Testing

@testable import Inference

/// What the reference makes of the pictures in `Fixtures/Flux2Klein/references`.
///
/// `make_fixtures.py` writes the pictures as PNG files and, with mflux's own code, what it
/// reads each as: `loaded.<name>`, the colours `ImageUtil.load_image` gives (laid over white
/// where the picture is not opaque), and `prepared.<name>`, the picture once scaled to at
/// most a megapixel and cut to multiples of 16 (`prepare_reference_image`). `sizes.json` is
/// how the reference scales and cuts pictures of twenty sizes.
enum Flux2ReferenceFixture {
    static let directory = Bundle.module.url(
        forResource: "references",
        withExtension: nil,
        subdirectory: "Fixtures/Flux2Klein"
    )

    static func url(_ name: String) throws -> URL {
        try #require(directory).appending(path: "\(name).png")
    }

    static func expected() throws -> [String: MLXArray] {
        ModelTests.locateMetalLibrary()
        return try loadArrays(url: try #require(directory).appending(path: "expected.safetensors"))
    }

    /// Pixels the reference made, height by width by 3.
    static func pixels(_ name: String) throws -> Inkling2Pixels {
        let array = try #require(try expected()[name])
        return Inkling2Pixels(width: array.dim(1), height: array.dim(0), rgb: array.asArray(UInt8.self))
    }

    struct Sizes: Decodable {
        struct Case: Decodable {
            var width: Int
            var height: Int
            /// What the picture is scaled to, read at, and where it is cut from: `nil` for a
            /// picture the reference refuses as too small.
            var scaled: [Int]?
            var read: [Int]?
            var cut: [Int]?
        }

        var cases: [Case]
    }

    static func sizes() throws -> Sizes {
        try JSONDecoder().decode(
            Sizes.self,
            from: try Data(contentsOf: try #require(directory).appending(path: "sizes.json"))
        )
    }
}

/// Reading a picture a FLUX.2 [klein] image starts from, as the reference reads one.
@Suite(.serialized) struct Flux2ReferenceImageTests {
    /// Each picture's colours, laid over white where it is not opaque, are the reference's to
    /// the byte, at every opacity; and so are the pixels it is read as, cut to multiples of 16.
    @Test(arguments: ["portrait", "wide", "grey"])
    func readsAPictureAsTheReferenceDoes(name: String) throws {
        let raster = try Inkling2ImageReader.raster(contentsOf: try Flux2ReferenceFixture.url(name))
        let loaded = Flux2ReferenceImage.overWhite(raster)
        #expect(loaded == (try Flux2ReferenceFixture.pixels("loaded.\(name)")))
        let prepared = try Flux2ReferenceImage.prepared(loaded)
        #expect(prepared == (try Flux2ReferenceFixture.pixels("prepared.\(name)")))

        let picture = try Flux2ReferenceImage(data: try Data(contentsOf: try Flux2ReferenceFixture.url(name)))
        #expect(picture == Flux2ReferenceImage(prepared))
        #expect(picture.width * picture.height * 3 == picture.values.count)
    }

    /// The colours become what the reference's `to_array` makes of them, number for number,
    /// in 32-bit floats: the pictures the fixture's edits start from.
    @Test func scalesTheColoursAsTheReferenceDoes() throws {
        let answers = try Flux2Fixture.answers(precision: .float32)
        for (index, name) in ["portrait", "wide"].enumerated() {
            let picture = try Flux2ReferenceImage(data: try Data(contentsOf: try Flux2ReferenceFixture.url(name)))
            // The reference's is channels first.
            let reference = try #require(answers["reference.input_\(index)"]).transposed(0, 2, 3, 1)
            #expect(reference.shape == [1, picture.height, picture.width, 3])
            #expect(picture.values == reference.asArray(Float.self), "\(name)")
        }
        let ends = Flux2ReferenceImage(Inkling2Pixels(width: 1, height: 1, rgb: [0, 255, 0]))
        #expect(ends.values == [-1, 1, -1])
    }

    /// A picture of more than a megapixel is scaled down by the reference's Lanczos filter
    /// before it is cut: 1030 by 1020 pixels to 1029 by 1019, then to 1024 by 1008. The
    /// fixture keeps every 61st byte of the reference's, and the sum of all of them.
    @Test func scalesALargePictureAsTheReferenceDoes() throws {
        let expected = try Flux2ReferenceFixture.expected()
        let raster = try Inkling2ImageReader.raster(contentsOf: try Flux2ReferenceFixture.url("large"))
        #expect(raster.width == 1030 && raster.height == 1020)
        let prepared = try Flux2ReferenceImage.prepared(Flux2ReferenceImage.overWhite(raster))
        let shape = try #require(expected["prepared.large.shape"]).asArray(Int32.self).map { Int($0) }
        #expect([prepared.height, prepared.width, 3] == shape)
        let sample = stride(from: 0, to: prepared.rgb.count, by: 61).map { prepared.rgb[$0] }
        #expect(sample == (try #require(expected["prepared.large.every_61st"])).asArray(UInt8.self))
        let sum = prepared.rgb.reduce(Int64(0)) { $0 + Int64($1) }
        #expect(sum == (try #require(expected["prepared.large.sum"])).asArray(Int64.self).first)
    }

    /// For twenty sizes, from 16 by 16 to 8000 by 6000 and a strip too thin to read: the
    /// size the reference scales a picture to, the size it reads it at, and where it cuts it.
    @Test func cutsEverySizeWhereTheReferenceDoes() throws {
        let sizes = try Flux2ReferenceFixture.sizes()
        #expect(sizes.cases.count == 20)
        for size in sizes.cases {
            let read = ImageGenerationRequest.referenceSize(width: size.width, height: size.height)
            guard let scaled = size.scaled, let expected = size.read, let cut = size.cut, let read else {
                #expect(read == nil && size.read == nil, "\(size.width) by \(size.height)")
                continue
            }
            let scaledSize = ImageGenerationRequest.referenceScaledSize(width: size.width, height: size.height)
            #expect([scaledSize.width, scaledSize.height] == scaled, "\(size.width) by \(size.height)")
            #expect([read.width, read.height] == expected, "\(size.width) by \(size.height)")
            // A picture of the scaled size whose every pixel says where it is: the cut's first
            // pixel and its last say where it was cut.
            let picture = Self.coordinates(width: scaled[0], height: scaled[1])
            let kept = Flux2ReferenceImage.cut(picture, to: read)
            #expect(kept.width == read.width && kept.height == read.height)
            #expect(Self.position(of: 0, in: kept) == (cut[0], cut[1]), "\(size.width) by \(size.height)")
            #expect(
                Self.position(of: kept.width * kept.height - 1, in: kept)
                    == (cut[0] + read.width - 1, cut[1] + read.height - 1)
            )
        }
    }

    /// A picture with every pixel's place in its colours: red and green the column and row
    /// below 256, blue how many 256s each has (up to 4,096 by 4,096 pixels).
    static func coordinates(width: Int, height: Int) -> Inkling2Pixels {
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for row in 0..<height {
            for column in 0..<width {
                let pixel = (row * width + column) * 3
                rgb[pixel] = UInt8(column % 256)
                rgb[pixel + 1] = UInt8(row % 256)
                rgb[pixel + 2] = UInt8(truncatingIfNeeded: column / 256 + 16 * (row / 256))
            }
        }
        return Inkling2Pixels(width: width, height: height, rgb: rgb)
    }

    static func position(of pixel: Int, in picture: Inkling2Pixels) -> (Int, Int) {
        let (red, green, blue) = (
            Int(picture.rgb[pixel * 3]), Int(picture.rgb[pixel * 3 + 1]), Int(picture.rgb[pixel * 3 + 2])
        )
        return (red + 256 * (blue % 16), green + 256 * (blue / 16))
    }

    /// A picture already a multiple of 16 on each side, and within a megapixel, is read as
    /// it is.
    @Test func leavesAPictureThatFitsAsItIs() throws {
        let picture = Self.coordinates(width: 48, height: 32)
        #expect(try Flux2ReferenceImage.prepared(picture) == picture)
        #expect(Flux2ReferenceImage.cut(picture, to: (48, 32)) == picture)
        // Over a megapixel by one pixel, it scales back to its own size, and is not filtered:
        // only cut.
        let thin = Self.coordinates(width: 17, height: 61_681)
        let read = try Flux2ReferenceImage.prepared(thin)
        #expect(read.width == 16 && read.height == 61_680)
        #expect(read == Flux2ReferenceImage.cut(thin, to: (16, 61_680)))
        #expect(Self.position(of: 0, in: read) == (0, 0))
    }

    /// An opaque pixel keeps its colours; one with no opacity is white; one between is mixed
    /// with white and rounded, as Pillow's `alpha_composite` rounds.
    @Test func laysAPictureOverWhite() {
        let raster = Inkling2Raster(
            width: 4,
            height: 1,
            rgba: [10, 200, 30, 255, 10, 200, 30, 0, 0, 100, 255, 128, 77, 77, 77, 1]
        )
        #expect(
            Flux2ReferenceImage.overWhite(raster).rgb == [10, 200, 30, 255, 255, 255, 127, 177, 255, 254, 254, 254]
        )
    }

    /// A picture turned by its orientation is read as it is to be seen, as the reference
    /// reads one (`ImageUtil.load_image` applies the orientation first).
    @Test func turnsAPictureAsItsOrientationSays() throws {
        let wide = Self.coordinates(width: 48, height: 16)
        let provider = try #require(CGDataProvider(data: Data(wide.rgb) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(
            CGImage(
                width: 48,
                height: 16,
                bitsPerComponent: 8,
                bitsPerPixel: 24,
                bytesPerRow: 48 * 3,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        // Turned a quarter clockwise to be seen.
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let picture = try Flux2ReferenceImage(data: data as Data)
        #expect(picture.width == 16 && picture.height == 48)
    }

    /// What cannot be read is refused, and the error says nothing of what the picture shows.
    @Test func refusesWhatItCannotRead() throws {
        #expect(throws: Flux2ReferenceImage.unreadable) {
            try Flux2ReferenceImage(data: Data("not a picture".utf8))
        }
        #expect(
            Flux2ReferenceImage.unreadable
                == InferenceError.generationFailed(detail: "a picture to start from could not be read")
        )
        #expect(throws: Flux2ReferenceImage.unreadable) {
            try Flux2ReferenceImage(image: CIImage.empty())
        }
        let huge = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 20_000, height: 10_000))
        #expect(
            throws: InferenceError.generationFailed(
                detail: "a picture to start from may have at most 178956970 pixels; got 200000000"
            )
        ) {
            try Flux2ReferenceImage(image: huge)
        }
        // A side under 16 pixels, once scaled to a megapixel.
        #expect(
            throws: InferenceError.generationFailed(
                detail: "a picture to start from must be at least 16 pixels on each side once scaled to a megapixel; "
                    + "got 100 by 15"
            )
        ) {
            try Flux2ReferenceImage.prepared(Self.coordinates(width: 100, height: 15))
        }
    }
}
