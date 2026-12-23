import AppCore
import Foundation

// The shapes of a FLUX.2 [klein] generation: the grid of tokens an image is denoised as,
// where each token is, the rows the decoder works through at a time, and the bytes of the
// finished picture.
//
// Derived from mflux (github.com/filipstrand/mflux, MIT: `Flux2LatentCreator`,
// `Flux2PromptEncoder.prepare_text_ids`, `_Flux2KleinEditHelpers`, `VAEBlockDecoder` and
// `ImageUtil` under `src/mflux/`), which follow diffusers' `Flux2KleinPipeline` (Apache-2.0).

/// The size of an image and of the latents it is made from.
///
/// The decoder makes 8 by 8 pixels from each latent pixel, and the transformer works on
/// latent pixels in blocks of 2 by 2, one token each. So a token is 16 by 16 pixels, and
/// both sides of an image are multiples of 16.
struct Flux2Geometry: Equatable, Sendable {
    static let pixelsPerToken = 16

    /// The most pixels an image may have: 2,048 by 2,048. The port's own limit, not the
    /// model's: nothing larger was run, and attention's memory grows with the square of
    /// the size.
    static let maximumPixels = 2048 * 2048

    let width: Int
    let height: Int

    /// Rows of tokens.
    var rows: Int { height / Self.pixelsPerToken }
    /// Tokens in a row.
    var columns: Int { width / Self.pixelsPerToken }
    var imageTokens: Int { rows * columns }

    /// Throws `InferenceError.generationFailed` for a size the model cannot make.
    init(width: Int, height: Int) throws {
        guard width > 0, height > 0, width % Self.pixelsPerToken == 0, height % Self.pixelsPerToken == 0 else {
            throw InferenceError.generationFailed(
                detail: "an image's width and height must be multiples of 16; got \(width) by \(height)"
            )
        }
        guard width <= Self.maximumPixels / height else {
            throw InferenceError.generationFailed(
                detail: "an image may have at most 2048 by 2048 pixels; got \(width) by \(height)"
            )
        }
        self.width = width
        self.height = height
    }

    /// More steps than any schedule for these models uses: FLUX.2 klein takes 4, Z-Image
    /// Turbo 8, a base model some 50. A larger number is a mistake.
    static let maximumSteps = 200

    /// The size of the image a request asks for. Throws `InferenceError.generationFailed`
    /// for a request the model cannot make. The error says nothing of the prompt.
    init(of request: ImageGenerationRequest) throws {
        try self.init(width: request.width, height: request.height)
        if let steps = request.steps, steps <= 0 || steps > Self.maximumSteps {
            throw InferenceError.generationFailed(
                detail: "an image takes between 1 and \(Self.maximumSteps) steps; got \(steps)"
            )
        }
    }

    /// Where each image token is, four numbers a token: a time coordinate (0), its row, its
    /// column, and a layer coordinate (0). Row by row.
    var imagePositions: [Int32] { positions(time: 0) }

    /// Where each token of a grid of this size is, at the time coordinate `time`: the image
    /// being made is at 0, and the pictures it starts from at `referenceTime(_:)`.
    func positions(time: Int32) -> [Int32] {
        var positions: [Int32] = []
        positions.reserveCapacity(imageTokens * 4)
        for row in 0..<rows {
            for column in 0..<columns {
                positions += [time, Int32(row), Int32(column), 0]
            }
        }
        return positions
    }

    /// The time coordinate of the tokens of the `index`th picture a new image starts from,
    /// counting from 0: 10 for the first, 20 for the second, and so on. Each picture is a grid
    /// of its own, as it is read (`Flux2ReferenceImage`), set apart from the image and from
    /// the others in time (mflux's `prepare_reference_image_conditioning`, `t_coord`).
    static func referenceTime(_ index: Int) -> Int32 {
        Int32(10 + 10 * index)
    }

    /// Where each text token is, in the same four coordinates: only the last, its place in
    /// the prompt, is not 0.
    static func textPositions(count: Int) -> [Int32] {
        (0..<count).flatMap { [0, 0, 0, Int32($0)] }
    }
}

/// The rows the decoder computes at a time.
///
/// The decoder's layers are computed a strip of rows at a time, so that the 32-bit copies
/// its normalization needs exist for one strip only. The statistics of the normalization
/// are still those of the whole image, so the strips do not show.
enum Flux2DecoderRows {
    /// The strips a layer of `height` rows is computed in.
    static func strips(height: Int, rows: Int) -> [Range<Int>] {
        stride(from: 0, to: height, by: rows).map { $0..<min($0 + rows, height) }
    }

    /// What a 3 by 3 convolution reads to make the rows of `strip`: one more row above and
    /// below where the image has them, and a row of zeros where it has not.
    static func halo(of strip: Range<Int>, height: Int) -> (rows: Range<Int>, zerosAbove: Int, zerosBelow: Int) {
        (
            max(strip.lowerBound - 1, 0)..<min(strip.upperBound + 1, height),
            strip.lowerBound == 0 ? 1 : 0,
            strip.upperBound == height ? 1 : 0
        )
    }

    /// Where `rows` of an image doubled in height come from: the rows of the image before
    /// doubling that cover them, and how many of those rows' doubles to leave out at the
    /// start.
    static func doubled(_ rows: Range<Int>) -> (rows: Range<Int>, skip: Int) {
        let first = rows.lowerBound / 2
        return (first..<(rows.upperBound + 1) / 2, rows.lowerBound - 2 * first)
    }
}

enum Flux2Pixels {
    /// 8-bit values for colour values between 0 and 1: times 255, rounded to the nearest
    /// whole number and halves to the even one, as the reference's numpy does.
    static func bytes(_ values: [Float]) -> Data {
        var data = Data(count: values.count)
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for (index, value) in values.enumerated() {
                // Not a number is black; it cannot be converted, and must not stop the app.
                let scaled = value.isNaN ? 0 : (value * 255).rounded(.toNearestOrEven)
                buffer[index] = UInt8(min(max(scaled, 0), 255))
            }
        }
        return data
    }
}
