import Foundation

// How an image becomes input for an Inkling 2 model, up to the point where MLX takes over.
// Kept free of MLX so it can be tested without one.
//
// This is the image path of the reference implementation in oMLX (github.com/jundot/omlx,
// Apache-2.0), read from how its server runs the model with an image:
//
// 1. The server decodes the image and, when a side is longer than 2,048 pixels, reduces it
//    to fit (`omlx/utils/image.py`). See `Inkling2ImageScaling`.
// 2. The model's image processor (`omlx/patches/inkling2/processing.py`) does not resize.
//    It pads the image on the right and at the bottom to whole blocks of 40 by 40 pixels,
//    scales the colours to between -1 and 1, and cuts the blocks out row by row.
// 3. Each block becomes one image token. The chat template writes one placeholder token
//    where an image goes, and the processor repeats it once for every block.
//
// One step differs from the server on purpose. The server flattens an image to red, green
// and blue before the model's processor sees it, which drops its transparency and leaves
// whatever colours the file holds underneath. The processor itself, given an image with
// transparency, lays it over a grey checkerboard, and that is what is done here: what is
// underneath cannot be read back from an image once it has been decoded on a Mac.

/// An image as it was decoded: rows of pixels from the top, four bytes each. Red, green,
/// blue, and how opaque the pixel is, which the colours are not multiplied by.
struct Inkling2Raster: Equatable, Sendable {
    var width: Int
    var height: Int
    var rgba: [UInt8]

    /// The colours over a checkerboard of two greys in squares of 8 pixels, wherever the
    /// image is not opaque: `Inkling2ImageProcessor._rgb` of the reference, in the same
    /// whole-number arithmetic. An opaque pixel keeps its colours exactly.
    func flattened() -> Inkling2Pixels {
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for row in 0..<height {
            for col in 0..<width {
                let pixel = (row * width + col) * 4
                let alpha = Int(rgba[pixel + 3])
                let background = (row / 8 + col / 8) % 2 == 0 ? 204 : 153
                for channel in 0..<3 {
                    let mixed = (Int(rgba[pixel + channel]) * alpha + background * (255 - alpha) + 127) / 255
                    rgb[(row * width + col) * 3 + channel] = UInt8(mixed)
                }
            }
        }
        return Inkling2Pixels(width: width, height: height, rgb: rgb)
    }
}

/// An opaque image: rows of pixels from the top, three bytes each.
struct Inkling2Pixels: Equatable, Sendable {
    var width: Int
    var height: Int
    var rgb: [UInt8]
}

/// One image cut into the blocks the vision tower takes, one per image token.
struct Inkling2ImageBlocks: Equatable, Sendable {
    /// Blocks down and across.
    var rows: Int
    var cols: Int
    /// Every block in turn, row by row: its pixels from the top, three values each.
    var values: [Float]

    var tokenCount: Int { rows * cols }
}

/// How a checkpoint wants its images prepared: the `image_processor` and `image_token` of
/// its `processor_config.json`. Names and defaults are the reference's.
struct Inkling2ImageSettings: Equatable, Sendable {
    /// The side an image is reduced to fit when it is longer: the default of the
    /// reference server's `max_image_side_length`. An image of that size is 2,704 tokens.
    static let longestSide = 2048

    /// The height and width in pixels of the block one image token stands for.
    var blockHeight = 40
    var blockWidth = 40
    /// Taken off and divided by, colour by colour, once a value is between 0 and 1.
    var mean: [Float] = [0.5, 0.5, 0.5]
    var std: [Float] = [0.5, 0.5, 0.5]
    /// What a colour value of 0 to 255 is multiplied by first.
    var rescaleFactor = Float(1.0 / 255.0)
    /// What the chat template writes where an image goes.
    var imageToken = "<|unused_200054|>"

    init() {}

    /// Reads `processor_config.json`. A checkpoint without the file gets the defaults, as
    /// in the reference.
    init(processorConfigJSON: Data?) throws {
        guard let processorConfigJSON else { return }
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        guard let file = try? decoder.decode(File.self, from: processorConfigJSON) else {
            throw Inkling2ConfigurationError.invalid("processor_config.json cannot be read")
        }
        let processor = file.imageProcessor
        blockHeight = processor?.size?.height ?? blockHeight
        blockWidth = processor?.size?.width ?? blockWidth
        mean = processor?.mean?.map { Float($0) } ?? mean
        std = processor?.std?.map { Float($0) } ?? std
        rescaleFactor = processor?.rescaleFactor.map { Float($0) } ?? rescaleFactor
        imageToken = file.imageToken ?? imageToken
        guard blockHeight > 0, blockWidth > 0, mean.count == 3, std.count == 3, !std.contains(0), !imageToken.isEmpty
        else {
            throw Inkling2ConfigurationError.invalid("processor_config.json does not describe an image processor")
        }
    }

    private struct File: Decodable {
        var imageProcessor: Processor?
        var imageToken: String?

        private enum CodingKeys: String, CodingKey {
            case imageProcessor = "image_processor"
            case imageToken = "image_token"
        }
    }

    private struct Processor: Decodable {
        var size: Size?
        var mean: [Double]?
        var std: [Double]?
        var rescaleFactor: Double?

        private enum CodingKeys: String, CodingKey {
            case size
            case mean = "image_mean"
            case std = "image_std"
            case rescaleFactor = "rescale_factor"
        }
    }

    private struct Size: Decodable {
        var height: Int?
        var width: Int?
    }

    /// How many tokens an image of this size takes, once it has been reduced to fit
    /// `longestSide`: one for every block it covers, a block begun counting as whole.
    func tokenCount(width: Int, height: Int, longestSide: Int = Inkling2ImageSettings.longestSide) -> Int {
        let fitted = Inkling2ImageScaling.fittedSize(width: width, height: height, limit: longestSide)
        let (width, height) = fitted ?? (width, height)
        return ((height + blockHeight - 1) / blockHeight) * ((width + blockWidth - 1) / blockWidth)
    }

    /// Everything from a decoded image to the tower's input.
    func prepare(_ raster: Inkling2Raster, longestSide: Int = Inkling2ImageSettings.longestSide) -> Inkling2ImageBlocks
    {
        blocks(of: Inkling2ImageScaling.fitted(raster.flattened(), limit: longestSide))
    }

    /// The image padded to whole blocks, its colours scaled, and cut into blocks:
    /// `Inkling2ImageProcessor.preprocess` of the reference, in the same 32-bit floats. The
    /// padding is -1 on the scale of 0 to 255, before the colours are scaled.
    func blocks(of image: Inkling2Pixels) -> Inkling2ImageBlocks {
        let rows = (image.height + blockHeight - 1) / blockHeight
        let cols = (image.width + blockWidth - 1) / blockWidth
        let padding = (0..<3).map { (Float(-1) * rescaleFactor - mean[$0]) / std[$0] }
        var values = [Float](repeating: 0, count: rows * cols * blockHeight * blockWidth * 3)
        var next = 0
        for blockRow in 0..<rows {
            for blockCol in 0..<cols {
                for y in (blockRow * blockHeight)..<((blockRow + 1) * blockHeight) {
                    for x in (blockCol * blockWidth)..<((blockCol + 1) * blockWidth) {
                        let isInside = y < image.height && x < image.width
                        for channel in 0..<3 {
                            values[next] =
                                isInside
                                ? (Float(image.rgb[(y * image.width + x) * 3 + channel]) * rescaleFactor
                                    - mean[channel]) / std[channel]
                                : padding[channel]
                            next += 1
                        }
                    }
                }
            }
        }
        return Inkling2ImageBlocks(rows: rows, cols: cols, values: values)
    }
}

/// What can be wrong with the images of a request. The messages say nothing of what an
/// image shows or what the conversation says.
enum Inkling2ImageError: Error, Equatable, LocalizedError {
    /// The image has no pixels that can be read: no size, or no end.
    case unreadable
    /// More pixels than the reference accepts in one image (178,956,970).
    case tooLarge(pixels: Int)
    /// The prompt marks a different number of images than the request carries. This
    /// happens when a message's own text holds the model's image placeholder.
    case placeholderMismatch(images: Int, placeholders: Int)
    /// The checkpoint has no vision tower.
    case noVisionTower

    var errorDescription: String? {
        switch self {
        case .unreadable:
            "An attached image could not be read."
        case .tooLarge(let pixels):
            "An attached image is too large: \(pixels) pixels."
        case .placeholderMismatch(let images, let placeholders):
            "The prompt marks \(placeholders) images and the request has \(images)."
        case .noVisionTower:
            "This model cannot be shown images."
        }
    }
}

/// The image tokens of a prompt.
enum Inkling2ImageTokens {
    /// The prompt with each image's placeholder repeated once for every token the image
    /// takes. The chat template writes one placeholder per image, in the order of the
    /// images.
    static func expanded(_ tokens: [Int], placeholder: Int, counts: [Int]) throws -> [Int] {
        let placeholders = tokens.count { $0 == placeholder }
        guard placeholders == counts.count else {
            throw Inkling2ImageError.placeholderMismatch(images: counts.count, placeholders: placeholders)
        }
        var expanded: [Int] = []
        expanded.reserveCapacity(tokens.count + counts.reduce(0, +))
        var image = 0
        for token in tokens {
            if token == placeholder {
                expanded.append(contentsOf: repeatElement(placeholder, count: counts[image]))
                image += 1
            } else {
                expanded.append(token)
            }
        }
        return expanded
    }

    /// How many of a prompt's images lie wholly within its first `prefix` tokens, for a
    /// prompt whose placeholders have been expanded. `nil` when the prompt cannot be
    /// divided there: the cut falls inside an image, or the images do not account for the
    /// prompt's placeholders.
    ///
    /// This is what lets a conversation's prompt cache be continued by a turn that brings
    /// a new image: the tokens the cache holds are the prefix, and only the images after it
    /// have to be shown to the model.
    static func imagesHeld(inFirst prefix: Int, of tokens: [Int], placeholder: Int, counts: [Int]) -> Int? {
        guard prefix > 0, prefix < tokens.count, counts.allSatisfy({ $0 > 0 }),
            counts.reduce(0, +) == tokens.count(where: { $0 == placeholder })
        else { return nil }
        let held = tokens[..<prefix].count { $0 == placeholder }
        var images = 0
        var covered = 0
        while covered < held {
            covered += counts[images]
            images += 1
        }
        return covered == held ? images : nil
    }
}
