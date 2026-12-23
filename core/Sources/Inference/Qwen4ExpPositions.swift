import Foundation

/// The positions of a Qwen4-Exp prompt's tokens once it holds images.
///
/// The model's rotary position encoding has three planes: time, height and width. A token
/// of text has the same number on all three, and with nothing but text that number is the
/// token's index, which is all the text path ever needed. An image is laid out in two
/// dimensions: every token of an image that starts at position `p` has `p` for time, `p`
/// plus its row for height and `p` plus its column for width. The image then takes up only
/// as many positions as its longer side has tokens, so the text after it starts at
/// `p + max(rows, columns)`, and from there on a token's position is no longer its index.
///
/// This is the arithmetic of `get_rope_index` in the reference (mlx-vlm's
/// `models/qwen3_5/language.py`, which oMLX's `qwen4_exp` inherits), for one sequence,
/// continued from wherever an earlier call left off. The reference works the positions out
/// for a whole prompt at once; started from `start`, this gives the same numbers for any
/// later part of it.
struct Qwen4ExpPositions: Equatable, Sendable {
    /// One position per token on each plane.
    var time: [Int32] = []
    var height: [Int32] = []
    var width: [Int32] = []
    /// The position of the token that comes after these.
    var next: Int

    /// The image's size in image tokens.
    typealias Grid = (rows: Int, columns: Int)

    /// The positions of `tokens`, the first of which is at `start`.
    ///
    /// - Parameters:
    ///   - imageToken: The token that stands for one image token.
    ///   - grids: The size of each image in `tokens`, in order. Each must be found as an
    ///     unbroken run of `rows * columns` image tokens.
    static func index(tokens: [Int], imageToken: Int, grids: [Grid], start: Int) throws -> Qwen4ExpPositions {
        var positions = Qwen4ExpPositions(next: start)
        var image = 0
        var cursor = 0
        while cursor < tokens.count {
            guard tokens[cursor] == imageToken else {
                positions.append(time: positions.next, row: 0, column: 0)
                positions.next += 1
                cursor += 1
                continue
            }
            let found = tokens[cursor...].prefix { $0 == imageToken }.count
            guard image < grids.count, found >= grids[image].rows * grids[image].columns else {
                // An image token no image accounts for, or a run cut short.
                throw Qwen4ExpImageError.placeholders(expected: grids.count, found: image)
            }
            let grid = grids[image]
            for row in 0..<grid.rows {
                for column in 0..<grid.columns {
                    positions.append(time: positions.next, row: row, column: column)
                }
            }
            positions.next += max(grid.rows, grid.columns)
            cursor += grid.rows * grid.columns
            image += 1
        }
        guard image == grids.count else {
            throw Qwen4ExpImageError.placeholders(expected: grids.count, found: image)
        }
        return positions
    }

    private mutating func append(time position: Int, row: Int, column: Int) {
        time.append(Int32(position))
        height.append(Int32(position + row))
        width.append(Int32(position + column))
    }

    /// Which plane each rotary frequency takes its position from: 0 for time, 1 for
    /// height, 2 for width.
    ///
    /// The planes are interleaved: frequency 1, 4, 7 and so on belong to height, as far
    /// as three times the height section's length, and frequency 2, 5, 8 to width
    /// likewise. Every other frequency belongs to time. (`_interleaved_position_selector`
    /// in mlx-vlm's `rope_utils.py`.)
    ///
    /// - Parameters:
    ///   - sections: `mrope_section` in the model's config: frequencies per plane.
    ///   - frequencies: How many frequencies the encoding has: half the rotated width.
    static func planes(sections: [Int], frequencies: Int) -> [Int] {
        var planes = [Int](repeating: 0, count: frequencies)
        for plane in 1...2 where plane < sections.count {
            for index in stride(from: plane, to: min(sections[plane] * 3, frequencies), by: 3) {
                planes[index] = plane
            }
        }
        return planes
    }
}
