import Foundation

/// Reduces an image that is larger than a model's limit, exactly as the reference does.
///
/// The reference server (oMLX, `omlx/utils/image.py`) hands an image with a side longer than
/// its limit to Pillow: `image.thumbnail((limit, limit), LANCZOS)`. What a model sees of a
/// large image is therefore Pillow's arithmetic, and this is that arithmetic for an opaque
/// image of 8-bit colours, written from Pillow 13's source (`Image.thumbnail` and
/// `Image.resize` in `PIL/Image.py`, `Resample.c` and `Reduce.c` in `libImaging`; Pillow is
/// under the MIT-CMU licence). The results are the same byte for byte: whole numbers
/// throughout, with the filter's weights rounded to 22 bits.
///
/// Two things the server does are not reproduced, because they happen while a file is
/// decoded and this starts from pixels. A JPEG several times over the limit is decoded at a
/// reduced size to begin with, and every JPEG is decoded by another decoder than a Mac's,
/// whose colours differ from it by a unit or two here and there.
enum Inkling2ImageScaling {
    /// The size an image is reduced to so that neither side is longer than `limit`, or
    /// `nil` when it already fits. The longer side becomes `limit`; the other is rounded to
    /// whichever whole number keeps the shape best, and is at least 1.
    static func fittedSize(width: Int, height: Int, limit: Int) -> (width: Int, height: Int)? {
        guard width > limit || height > limit else { return nil }
        let aspect = Double(width) / Double(height)
        /// The nearer of the whole numbers on either side of `number`, by `distance`; the
        /// lower one when they are equally near.
        func rounded(_ number: Double, distance: (Double) -> Double) -> Int {
            let (down, up) = (number.rounded(.down), number.rounded(.up))
            return max(Int(distance(down) <= distance(up) ? down : up), 1)
        }
        if aspect <= 1 {
            let limit = Double(limit)
            return (rounded(limit * aspect) { abs(aspect - $0 / limit) }, Int(limit))
        }
        let side = Double(limit)
        return (limit, rounded(side / aspect) { $0 == 0 ? 0 : abs(aspect - side / $0) })
    }

    /// The image reduced to fit `limit`, or the image itself when it already does.
    static func fitted(_ image: Inkling2Pixels, limit: Int) -> Inkling2Pixels {
        guard let size = fittedSize(width: image.width, height: image.height, limit: limit) else { return image }
        // More than four times too large: whole pixels are averaged first, which leaves the
        // filter at least a halving to do.
        let across = max(Int(Double(image.width) / Double(size.width) / 2), 1)
        let down = max(Int(Double(image.height) / Double(size.height) / 2), 1)
        guard across > 1 || down > 1 else {
            return resampled(image, to: size, from: (Float(image.width), Float(image.height)))
        }
        // The averaged image stands for the whole of the original, a last column or row of
        // fewer pixels included, so the filter is told how much of it that is.
        let extent = (Float(Double(image.width) / Double(across)), Float(Double(image.height) / Double(down)))
        return resampled(averaged(image, across: across, down: down), to: size, from: extent)
    }

    // MARK: - Averaging

    /// Every `across` by `down` pixels averaged into one, rounding halves up. Pixels left
    /// over at the right and at the bottom make a last column and row of their own.
    static func averaged(_ image: Inkling2Pixels, across: Int, down: Int) -> Inkling2Pixels {
        let width = (image.width - 1) / across + 1
        let height = (image.height - 1) / down + 1
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        image.rgb.withUnsafeBufferPointer { source in
            for y in 0..<height {
                let rows = (y * down)..<min(image.height, (y + 1) * down)
                for x in 0..<width {
                    let cols = (x * across)..<min(image.width, (x + 1) * across)
                    let count = rows.count * cols.count
                    // Division by multiplying: 2^32 over 256 times the count, worked out in
                    // 32-bit floats and cut to a whole number, as Pillow does.
                    let multiplier = UInt64(Float(4_294_967_296.0) / Float(256 * count))
                    var (red, green, blue) = (UInt64(count / 2), UInt64(count / 2), UInt64(count / 2))
                    for row in rows {
                        for col in cols {
                            let pixel = (row * image.width + col) * 3
                            red += UInt64(source[pixel])
                            green += UInt64(source[pixel + 1])
                            blue += UInt64(source[pixel + 2])
                        }
                    }
                    let pixel = (y * width + x) * 3
                    rgb[pixel] = UInt8((red * multiplier) >> 24)
                    rgb[pixel + 1] = UInt8((green * multiplier) >> 24)
                    rgb[pixel + 2] = UInt8((blue * multiplier) >> 24)
                }
            }
        }
        return Inkling2Pixels(width: width, height: height, rgb: rgb)
    }

    // MARK: - The filter

    /// The bits a filter weight is rounded to.
    private static let precision = 22
    /// A half, in those bits: what a sum starts from, so that cutting it rounds it.
    private static let half = 1 << (precision - 1)

    /// For each pixel of the result along one axis: the first source pixel it is made
    /// from, and the weight of that pixel and of those after it.
    struct Taps {
        var first: [Int]
        var weights: [[Int]]
    }

    private static func sinc(_ x: Double) -> Double {
        x == 0 ? 1 : sin(x * Double.pi) / (x * Double.pi)
    }

    /// The Lanczos filter of three lobes.
    private static func lanczos(_ x: Double) -> Double {
        x >= -3 && x < 3 ? sinc(x) * sinc(x / 3) : 0
    }

    /// The weights that make `outSize` pixels from the first `extent` of `inSize` pixels.
    static func taps(inSize: Int, extent: Float, outSize: Int) -> Taps {
        let scale = Double(extent) / Double(outSize)
        let filterScale = max(scale, 1)
        let support = 3 * filterScale
        var taps = Taps(first: [], weights: [])
        for out in 0..<outSize {
            let center = (Double(out) + 0.5) * scale
            let first = max(Int(center - support + 0.5), 0)
            let count = min(Int(center + support + 0.5), inSize) - first
            let weights = (0..<count).map { lanczos((Double($0 + first) - center + 0.5) * (1 / filterScale)) }
            let total = weights.reduce(0, +)
            taps.first.append(first)
            taps.weights.append(
                weights.map { weight in
                    let share = total == 0 ? weight : weight / total
                    return Int((share < 0 ? -0.5 : 0.5) + share * Double(1 << precision))
                }
            )
        }
        return taps
    }

    /// A weighted sum as a colour value.
    private static func colour(_ sum: Int) -> UInt8 {
        UInt8(min(max(sum >> precision, 0), 255))
    }

    /// The rows `rows` of the image at a new width.
    static func horizontalPass(_ image: Inkling2Pixels, taps: Taps, rows: Range<Int>) -> Inkling2Pixels {
        let width = taps.first.count
        var rgb = [UInt8](repeating: 0, count: rows.count * width * 3)
        image.rgb.withUnsafeBufferPointer { source in
            for (y, row) in rows.enumerated() {
                for x in 0..<width {
                    var (red, green, blue) = (half, half, half)
                    var pixel = (row * image.width + taps.first[x]) * 3
                    for weight in taps.weights[x] {
                        red += Int(source[pixel]) * weight
                        green += Int(source[pixel + 1]) * weight
                        blue += Int(source[pixel + 2]) * weight
                        pixel += 3
                    }
                    let result = (y * width + x) * 3
                    (rgb[result], rgb[result + 1], rgb[result + 2]) = (colour(red), colour(green), colour(blue))
                }
            }
        }
        return Inkling2Pixels(width: width, height: rows.count, rgb: rgb)
    }

    /// The image at a new height. `rowOffset` is the row of the original that the image's
    /// first row is, when only some rows were kept.
    static func verticalPass(_ image: Inkling2Pixels, taps: Taps, rowOffset: Int) -> Inkling2Pixels {
        let height = taps.first.count
        let stride = image.width * 3
        var rgb = [UInt8](repeating: 0, count: height * stride)
        image.rgb.withUnsafeBufferPointer { source in
            for y in 0..<height {
                for x in 0..<image.width {
                    var (red, green, blue) = (half, half, half)
                    var pixel = (taps.first[y] - rowOffset) * stride + x * 3
                    for weight in taps.weights[y] {
                        red += Int(source[pixel]) * weight
                        green += Int(source[pixel + 1]) * weight
                        blue += Int(source[pixel + 2]) * weight
                        pixel += stride
                    }
                    let result = y * stride + x * 3
                    (rgb[result], rgb[result + 1], rgb[result + 2]) = (colour(red), colour(green), colour(blue))
                }
            }
        }
        return Inkling2Pixels(width: image.width, height: height, rgb: rgb)
    }

    /// The first `extent` of the image, across and down, filtered to `size`: one pass
    /// along the rows and one along the columns, each rounded to whole colour values.
    static func resampled(
        _ image: Inkling2Pixels,
        to size: (width: Int, height: Int),
        from extent: (width: Float, height: Float)
    ) -> Inkling2Pixels {
        let changesWidth = size.width != image.width || extent.width != Float(size.width)
        let changesHeight = size.height != image.height || extent.height != Float(size.height)
        let down = taps(inSize: image.height, extent: extent.height, outSize: size.height)
        // The rows first, unless the height shrinks more than twice as far as the width:
        // then the columns first leave the other pass less to do.
        let shrinkage = image.height - size.height
        guard shrinkage > 0, shrinkage > (image.width - size.width) * 2 else {
            var result = image
            var rowOffset = 0
            if changesWidth {
                // Only the rows the second pass reads.
                rowOffset = down.first[0]
                let rows = rowOffset..<(down.first[size.height - 1] + down.weights[size.height - 1].count)
                let across = taps(inSize: image.width, extent: extent.width, outSize: size.width)
                result = horizontalPass(image, taps: across, rows: rows)
            }
            return changesHeight ? verticalPass(result, taps: down, rowOffset: rowOffset) : result
        }
        let result = verticalPass(image, taps: down, rowOffset: 0)
        guard changesWidth else { return result }
        let across = taps(inSize: image.width, extent: extent.width, outSize: size.width)
        return horizontalPass(result, taps: across, rows: 0..<result.height)
    }
}
