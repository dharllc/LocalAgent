import Foundation

/// An image as a Qwen4-Exp model's processor works on it: 8-bit colours, row by row from
/// the top, three values a pixel.
struct Qwen4ExpPixels: Equatable, Sendable {
    var width: Int
    var height: Int
    var rgb: [UInt8]
}

extension Qwen4ExpPixels {
    /// The colours of an image as it was read (`Inkling2ImageReader`, which reads an image
    /// in memory with no colour management, for either architecture), without its
    /// transparency.
    ///
    /// The reference hands Pillow's `convert("RGB")` every image, which drops transparency
    /// and keeps the colours as they are, blending them with nothing: a pixel that is
    /// half transparent, or wholly, counts with its full colour. The same is done here,
    /// and for a PNG the colours are Pillow's to the byte (`Qwen4ExpImageTests`).
    init(droppingTransparencyOf raster: Inkling2Raster) {
        var rgb = [UInt8](repeating: 0, count: raster.width * raster.height * 3)
        for pixel in 0..<raster.width * raster.height {
            rgb[pixel * 3] = raster.rgba[pixel * 4]
            rgb[pixel * 3 + 1] = raster.rgba[pixel * 4 + 1]
            rgb[pixel * 3 + 2] = raster.rgba[pixel * 4 + 2]
        }
        self.init(width: raster.width, height: raster.height, rgb: rgb)
    }
}

/// Why an image cannot be shown to a Qwen4-Exp model. The messages say nothing of the
/// conversation or of the image's content.
enum Qwen4ExpImageError: Error, Equatable, LocalizedError {
    /// The image has no pixels, or they could not be read.
    case unreadable
    /// One side is more than 200 times the other, which the model's processor refuses.
    case tooElongated
    /// The prompt's image placeholders are not one for each image.
    case placeholders(expected: Int, found: Int)
    /// The model's files have no vision tower.
    case noVisionTower

    var errorDescription: String? {
        switch self {
        case .unreadable: "an image could not be read"
        case .tooElongated: "an image is more than 200 times longer than it is wide, or wider than it is long"
        case .placeholders(let expected, let found):
            "the prompt has \(found) image placeholders for \(expected) images"
        case .noVisionTower: "this model's files have no vision tower"
        }
    }
}

/// The arithmetic of a Qwen4-Exp model's image processor: what size an image is given,
/// how many tokens it takes, and the values the vision tower is handed for it.
///
/// A port of the reference's processor for this model, mlx-vlm's `Qwen3VLImageProcessor`
/// (`models/qwen3_vl/processing_qwen3_vl.py`, MIT, itself after Hugging Face's Qwen2-VL
/// processor), which oMLX runs. Checked against it value for value
/// (`Qwen4ExpImageTests`).
enum Qwen4ExpImageProcessing {
    /// The size an image is resized to: each side a whole number of image tokens, the area
    /// within the settings' limits, the shape kept as nearly as that allows.
    ///
    /// The reference's `_smart_resize_image`. Sides are first rounded to the nearest
    /// number of tokens, a half going to the even number as Python rounds. Too many pixels
    /// and both sides are scaled down and rounded down; too few and they are scaled up and
    /// rounded up.
    static func resizedSize(
        width: Int,
        height: Int,
        settings: Qwen4ExpImageSettings
    ) throws -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { throw Qwen4ExpImageError.unreadable }
        guard Double(max(width, height)) / Double(min(width, height)) <= 200 else {
            throw Qwen4ExpImageError.tooElongated
        }
        let factor = Double(settings.tokenSide)
        let (h, w) = (Double(height), Double(width))
        var resizedHeight = (h / factor).rounded(.toNearestOrEven) * factor
        var resizedWidth = (w / factor).rounded(.toNearestOrEven) * factor
        if resizedHeight * resizedWidth > Double(settings.maxPixels) {
            let beta = (Double(height * width) / Double(settings.maxPixels)).squareRoot()
            resizedHeight = max(factor, (h / beta / factor).rounded(.down) * factor)
            resizedWidth = max(factor, (w / beta / factor).rounded(.down) * factor)
        } else if resizedHeight * resizedWidth < Double(settings.minPixels) {
            let beta = (Double(settings.minPixels) / Double(height * width)).squareRoot()
            resizedHeight = (h * beta / factor).rounded(.up) * factor
            resizedWidth = (w * beta / factor).rounded(.up) * factor
        }
        return (Int(resizedWidth), Int(resizedHeight))
    }

    /// An image ready for the tower.
    struct Prepared: Equatable, Sendable {
        /// The image's patches down and across.
        var patchRows: Int
        var patchColumns: Int
        /// One row of `patchValues` numbers per patch, in the order the tower takes them.
        var values: [Float]
    }

    /// Resizes an image and lays its pixels out as the tower takes them.
    ///
    /// Each colour value becomes `(value / 255 - mean) / std`, in 32-bit floats as the
    /// reference computes it. Patches come in the order of the image tokens they are
    /// merged into, row by row, and within one token row by row again. A patch's values
    /// are ordered by channel, then frame (a still image fills every frame), then row,
    /// then column.
    static func prepare(_ image: Qwen4ExpPixels, settings: Qwen4ExpImageSettings) throws -> Prepared {
        guard image.rgb.count == image.width * image.height * 3 else { throw Qwen4ExpImageError.unreadable }
        let size = try resizedSize(width: image.width, height: image.height, settings: settings)
        let resized = Qwen4ExpImageScaling.resized(image, to: size)
        return patches(of: resized, settings: settings)
    }

    /// The patches of an image whose sides are already whole numbers of image tokens.
    static func patches(of image: Qwen4ExpPixels, settings: Qwen4ExpImageSettings) -> Prepared {
        let (patch, merge, frames) = (settings.patchSize, settings.mergeSize, settings.temporalPatchSize)
        let rows = image.height / patch
        let columns = image.width / patch
        let rescale = Float(1.0 / 255.0)
        // What each of the 256 colour values becomes, per channel.
        let tables = (0..<3).map { channel in
            (0..<256).map { (Float($0) * rescale - settings.mean[channel]) / settings.std[channel] }
        }
        let patchValues = 3 * frames * patch * patch
        var values = [Float](repeating: 0, count: rows * columns * patchValues)
        image.rgb.withUnsafeBufferPointer { source in
            values.withUnsafeMutableBufferPointer { target in
                var cursor = 0
                for tokenRow in 0..<rows / merge {
                    for tokenColumn in 0..<columns / merge {
                        for innerRow in 0..<merge {
                            for innerColumn in 0..<merge {
                                let top = (tokenRow * merge + innerRow) * patch
                                let left = (tokenColumn * merge + innerColumn) * patch
                                for channel in 0..<3 {
                                    let table = tables[channel]
                                    for _ in 0..<frames {
                                        for y in 0..<patch {
                                            var pixel = ((top + y) * image.width + left) * 3 + channel
                                            for _ in 0..<patch {
                                                target[cursor] = table[Int(source[pixel])]
                                                cursor += 1
                                                pixel += 3
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return Prepared(patchRows: rows, patchColumns: columns, values: values)
    }
}

/// Where a prompt's images are among its tokens.
///
/// The chat template writes one placeholder token for an image. The processor repeats it
/// for every token the image takes, as the reference's does, and the model later puts the
/// tower's output in those places.
enum Qwen4ExpImageTokens {
    /// `tokens` with the placeholder of each image repeated `counts[image]` times.
    static func expanded(_ tokens: [Int], placeholder: Int, counts: [Int]) throws -> [Int] {
        let found = tokens.count { $0 == placeholder }
        guard found == counts.count else {
            throw Qwen4ExpImageError.placeholders(expected: counts.count, found: found)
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

    /// Which images of a prompt lie wholly after its first `prefix` tokens: the index of
    /// the first of them (`counts.count` when none does).
    ///
    /// `nil` when the cut falls inside an image, or the prompt's placeholders are not the
    /// runs `counts` describes. Used to hand a model only the new part of a conversation
    /// whose earlier part its prompt cache already holds.
    static func firstImage(after prefix: Int, in tokens: [Int], placeholder: Int, counts: [Int]) -> Int? {
        var cursor = 0
        var first: Int?
        for (image, count) in counts.enumerated() {
            guard let start = tokens[cursor...].firstIndex(of: placeholder), start + count <= tokens.count,
                tokens[start..<start + count].allSatisfy({ $0 == placeholder })
            else { return nil }
            if first == nil {
                if prefix <= start {
                    first = image
                } else if prefix < start + count {
                    return nil
                }
            }
            cursor = start + count
        }
        guard !tokens[cursor...].contains(placeholder) else { return nil }
        return first ?? counts.count
    }
}
