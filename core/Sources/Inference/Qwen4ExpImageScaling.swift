import Foundation

/// Resizes an image exactly as the reference's processor does.
///
/// The reference (mlx-vlm's `Qwen3VLImageProcessor`, which oMLX runs for this model) hands
/// each image to Pillow: `image.resize((width, height), BICUBIC)`. What the model sees of
/// an image is therefore Pillow's arithmetic, and this is that arithmetic for an opaque
/// image of 8-bit colours, written from Pillow 13's source (`Resample.c` in `libImaging`;
/// Pillow is under the MIT-CMU licence). The results are the same byte for byte: whole
/// numbers throughout, with the filter's weights rounded to 22 bits, one pass along the
/// rows and one along the columns, each rounded to whole colour values.
///
/// Pillow reads only the rows the second pass needs in the first. This filters every row,
/// which gives the same pixels.
enum Qwen4ExpImageScaling {
    /// The image at `size`, or the image itself when it already has that size.
    static func resized(_ image: Qwen4ExpPixels, to size: (width: Int, height: Int)) -> Qwen4ExpPixels {
        guard size.width != image.width || size.height != image.height else { return image }
        let across = size.width != image.width ? taps(inSize: image.width, outSize: size.width) : nil
        let down = size.height != image.height ? taps(inSize: image.height, outSize: size.height) : nil
        // The rows first, unless the height shrinks more than twice as far as the width:
        // then the columns first leave the other pass less to do. The order matters,
        // because each pass rounds.
        let shrinkage = image.height - size.height
        let rowsFirst = !(shrinkage > 0 && shrinkage > (image.width - size.width) * 2)
        var result = image
        if rowsFirst, let across { result = horizontalPass(result, taps: across) }
        if let down { result = verticalPass(result, taps: down) }
        if !rowsFirst, let across { result = horizontalPass(result, taps: across) }
        return result
    }

    // MARK: - The filter

    /// The bits a filter weight is rounded to.
    private static let precision = 22
    /// A half, in those bits: what a sum starts from, so that cutting it rounds it.
    private static let half = 1 << (precision - 1)

    /// For each pixel of the result along one axis: the first source pixel it is made
    /// from, and the weight of that pixel and of those after it.
    struct Taps: Equatable {
        var first: [Int]
        var weights: [[Int]]
    }

    /// The bicubic filter Pillow uses (Keys, with a of -0.5).
    static func bicubic(_ x: Double) -> Double {
        let x = abs(x)
        if x < 1 { return ((-0.5 + 2) * x - (-0.5 + 3)) * x * x + 1 }
        if x < 2 { return (((x - 5) * x + 8) * x - 4) * -0.5 }
        return 0
    }

    /// The weights that make `outSize` pixels from `inSize`. When the image shrinks the
    /// filter is stretched by as much, so that every source pixel counts.
    static func taps(inSize: Int, outSize: Int) -> Taps {
        let scale = Double(inSize) / Double(outSize)
        let filterScale = max(scale, 1)
        let support = 2 * filterScale
        let inverse = 1 / filterScale
        var taps = Taps(first: [], weights: [])
        taps.first.reserveCapacity(outSize)
        taps.weights.reserveCapacity(outSize)
        for out in 0..<outSize {
            let center = (Double(out) + 0.5) * scale
            let first = max(Int(center - support + 0.5), 0)
            let count = min(Int(center + support + 0.5), inSize) - first
            let weights = (0..<count).map { bicubic((Double($0 + first) - center + 0.5) * inverse) }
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

    /// The image at a new width.
    static func horizontalPass(_ image: Qwen4ExpPixels, taps: Taps) -> Qwen4ExpPixels {
        let width = taps.first.count
        var rgb = [UInt8](repeating: 0, count: image.height * width * 3)
        image.rgb.withUnsafeBufferPointer { source in
            rgb.withUnsafeMutableBufferPointer { target in
                for x in 0..<width {
                    let weights = taps.weights[x]
                    let first = taps.first[x] * 3
                    for y in 0..<image.height {
                        var (red, green, blue) = (half, half, half)
                        var pixel = y * image.width * 3 + first
                        for weight in weights {
                            red += Int(source[pixel]) * weight
                            green += Int(source[pixel + 1]) * weight
                            blue += Int(source[pixel + 2]) * weight
                            pixel += 3
                        }
                        let result = (y * width + x) * 3
                        target[result] = colour(red)
                        target[result + 1] = colour(green)
                        target[result + 2] = colour(blue)
                    }
                }
            }
        }
        return Qwen4ExpPixels(width: width, height: image.height, rgb: rgb)
    }

    /// The image at a new height.
    static func verticalPass(_ image: Qwen4ExpPixels, taps: Taps) -> Qwen4ExpPixels {
        let height = taps.first.count
        let stride = image.width * 3
        var rgb = [UInt8](repeating: 0, count: height * stride)
        image.rgb.withUnsafeBufferPointer { source in
            rgb.withUnsafeMutableBufferPointer { target in
                for y in 0..<height {
                    let weights = taps.weights[y]
                    let first = taps.first[y] * stride
                    for value in 0..<stride {
                        var sum = half
                        var pixel = first + value
                        for weight in weights {
                            sum += Int(source[pixel]) * weight
                            pixel += stride
                        }
                        target[y * stride + value] = colour(sum)
                    }
                }
            }
        }
        return Qwen4ExpPixels(width: image.width, height: height, rgb: rgb)
    }
}
