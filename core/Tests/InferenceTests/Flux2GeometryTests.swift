import AppCore
import Foundation
import Testing

@testable import Inference

/// The shapes of a FLUX.2 [klein] generation: sizes, token positions, the decoder's strips
/// and the finished bytes. The positions are set beside the reference's in
/// `Flux2ReferenceTests`.
struct Flux2GeometryTests {
    @Test func anImageIsAGridOfTokens() throws {
        let geometry = try Flux2Geometry(width: 1024, height: 1024)
        #expect(geometry.rows == 64)
        #expect(geometry.columns == 64)
        #expect(geometry.imageTokens == 4096)

        let wide = try Flux2Geometry(width: 64, height: 48)
        #expect(wide.rows == 3)
        #expect(wide.columns == 4)
        #expect(wide.imageTokens == 12)
        // Row by row: (0, row, column, 0).
        #expect(
            wide.imagePositions == [
                0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0,
                0, 1, 0, 0, 0, 1, 1, 0, 0, 1, 2, 0, 0, 1, 3, 0,
                0, 2, 0, 0, 0, 2, 1, 0, 0, 2, 2, 0, 0, 2, 3, 0,
            ]
        )
        #expect(Flux2Geometry.textPositions(count: 3) == [0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2])
        #expect(Flux2Geometry.textPositions(count: 0).isEmpty)
    }

    /// A picture a new image starts from is a grid of its own, at a time of its own: 10 for
    /// the first, 20 for the second. Set beside the reference's in `Flux2ReferenceTests`.
    @Test func aPictureToStartFromIsAGridOfItsOwn() throws {
        #expect(Flux2Geometry.referenceTime(0) == 10)
        #expect(Flux2Geometry.referenceTime(1) == 20)
        #expect(Flux2Geometry.referenceTime(4) == 50)
        let portrait = try Flux2Geometry(width: 48, height: 64)
        let positions = portrait.positions(time: Flux2Geometry.referenceTime(1))
        #expect(positions.count == 12 * 4)
        #expect(Array(positions.prefix(8)) == [20, 0, 0, 0, 20, 0, 1, 0])
        #expect(Array(positions.suffix(4)) == [20, 3, 2, 0])
        #expect(portrait.positions(time: 0) == portrait.imagePositions)
    }

    @Test func sizesTheModelCannotMakeAreRefused() throws {
        func failure(_ width: Int, _ height: Int) -> String? {
            do {
                _ = try Flux2Geometry(width: width, height: height)
                return nil
            } catch InferenceError.generationFailed(let detail) {
                return detail
            } catch {
                return "another error"
            }
        }
        #expect(failure(16, 16) == nil)
        #expect(failure(2048, 2048) == nil)
        #expect(failure(4096, 1024) == nil)
        #expect(failure(1000, 1024) == "an image's width and height must be multiples of 16; got 1000 by 1024")
        #expect(failure(1024, 1000) == "an image's width and height must be multiples of 16; got 1024 by 1000")
        #expect(failure(0, 1024) == "an image's width and height must be multiples of 16; got 0 by 1024")
        #expect(failure(1024, -16) == "an image's width and height must be multiples of 16; got 1024 by -16")
        #expect(failure(2048, 2064) == "an image may have at most 2048 by 2048 pixels; got 2048 by 2064")
        #expect(failure(Int.max - 15, 16) == "an image may have at most 2048 by 2048 pixels; got \(Int.max - 15) by 16")
    }

    /// A request's size and steps are checked together, and the error never has the prompt.
    @Test func requestsAreChecked() throws {
        var request = ImageGenerationRequest(prompt: "a secret", width: 512, height: 768, steps: 4, seed: 1)
        #expect(try Flux2Geometry(of: request) == (try Flux2Geometry(width: 512, height: 768)))
        request.steps = 200
        #expect(try Flux2Geometry(of: request).imageTokens == 32 * 48)
        for steps in [0, -1, 201] {
            request.steps = steps
            #expect(
                throws: InferenceError.generationFailed(detail: "an image takes between 1 and 200 steps; got \(steps)")
            ) {
                try Flux2Geometry(of: request)
            }
        }
        request.steps = 4
        request.width = 500
        #expect(
            throws: InferenceError.generationFailed(
                detail: "an image's width and height must be multiples of 16; got 500 by 768"
            )
        ) {
            try Flux2Geometry(of: request)
        }
    }

    // MARK: The decoder's strips

    @Test func aLayerIsComputedInStrips() {
        #expect(Flux2DecoderRows.strips(height: 12, rows: 5) == [0..<5, 5..<10, 10..<12])
        #expect(Flux2DecoderRows.strips(height: 10, rows: 5) == [0..<5, 5..<10])
        #expect(Flux2DecoderRows.strips(height: 48, rows: 128) == [0..<48])
        #expect(Flux2DecoderRows.strips(height: 1024, rows: 128).count == 8)
    }

    /// A convolution reads a row past each end of its strip, and zeros past the image's.
    @Test func aStripReadsARowBeyondEachEnd() {
        let top = Flux2DecoderRows.halo(of: 0..<5, height: 12)
        #expect(top.rows == 0..<6)
        #expect(top.zerosAbove == 1)
        #expect(top.zerosBelow == 0)
        let middle = Flux2DecoderRows.halo(of: 5..<10, height: 12)
        #expect(middle.rows == 4..<11)
        #expect(middle.zerosAbove == 0)
        #expect(middle.zerosBelow == 0)
        let bottom = Flux2DecoderRows.halo(of: 10..<12, height: 12)
        #expect(bottom.rows == 9..<12)
        #expect(bottom.zerosAbove == 0)
        #expect(bottom.zerosBelow == 1)
        let whole = Flux2DecoderRows.halo(of: 0..<12, height: 12)
        #expect(whole.rows == 0..<12)
        #expect(whole.zerosAbove == 1)
        #expect(whole.zerosBelow == 1)
    }

    /// Rows of a doubled image come from half as many rows; a range that starts or ends on
    /// an odd row takes only one of a row's two copies.
    @Test func doubledRowsComeFromHalfAsMany() {
        let even = Flux2DecoderRows.doubled(0..<6)
        #expect(even.rows == 0..<3)
        #expect(even.skip == 0)
        let odd = Flux2DecoderRows.doubled(5..<10)
        #expect(odd.rows == 2..<5)
        #expect(odd.skip == 1)
        let ragged = Flux2DecoderRows.doubled(4..<7)
        #expect(ragged.rows == 2..<4)
        #expect(ragged.skip == 0)
    }

    // MARK: Pixels

    @Test func coloursBecomeBytes() {
        let bytes = Flux2Pixels.bytes([0, 1, 0.5, 0.25, 0.75, 1.0 / 255, -0.5, 1.5, .nan, .infinity])
        // 0.5 is 127.5, which rounds to the even 128; 0.25 is 63.75 and 0.75 is 191.25.
        #expect(Array(bytes) == [0, 255, 128, 64, 191, 1, 0, 255, 0, 255])
        #expect(Flux2Pixels.bytes([]).isEmpty)
    }
}
