import Foundation
import MLX
import MLXNN

// The weights of LTX-2.3's parts, by the names the checkpoint gives them, and the few
// operations every part is built from. See docs/spec/inference.md, "LTX-2.3 (video)".
//
// The parts are written as functions over a dictionary of arrays, as the reference ports
// are (ltx-2-mlx-swift, github.com/xocialize/ltx-2-mlx-swift, Apache-2.0, `Sources/LTX2`;
// ltx-2-mlx, github.com/dgrauet/ltx-2-mlx, MIT, `ltx_core_mlx`), both ports of Lightricks'
// own code (github.com/Lightricks/LTX-2, Apache-2.0). Names are the checkpoint's, so nothing
// is renamed on the way in.

/// Arrays by name, with the 8-bit matrices of the transformer read as they are stored.
///
/// The checkpoint stores most of the transformer's matrices as 8-bit floats (E4M3), each
/// with one 32-bit scale (`<name>.weight_scale`); everything else is bfloat16. An 8-bit
/// matrix stays 8-bit in memory and is widened to bfloat16 and scaled each time it is used,
/// which costs about as much as the multiplication itself saves in reading.
final class LTXWeights: @unchecked Sendable {
    private(set) var arrays: [String: MLXArray]
    /// The scale of each 8-bit matrix, by the name of its layer (`…to_q`).
    private(set) var scales: [String: Float]

    init(arrays: [String: MLXArray], scales: [String: Float] = [:]) {
        self.arrays = arrays
        self.scales = scales
    }

    subscript(_ name: String) -> MLXArray {
        guard let array = arrays[name] else {
            fatalError("LTX-2.3: the weight \(name) was not loaded")
        }
        return array
    }

    func contains(_ name: String) -> Bool { arrays[name] != nil }

    /// `x` times the transposed weight of the linear layer `prefix`, plus its bias when it
    /// has one. An 8-bit weight is widened to `x`'s precision first.
    func linear(_ x: MLXArray, _ prefix: String) -> MLXArray {
        var weight = self["\(prefix).weight"]
        if let scale = scales[prefix] {
            // Widened to bfloat16 and scaled there, as Lightricks' code does, whatever `x` is.
            weight = (fromFP8(weight, dtype: .bfloat16) * MLXArray(scale).asType(.bfloat16)).asType(x.dtype)
        } else if weight.dtype != x.dtype {
            weight = weight.asType(x.dtype)
        }
        // The bias is added in the multiplication, rounded once, as `nn.Linear` does it.
        if let bias = arrays["\(prefix).bias"] {
            return addMM(bias.asType(x.dtype), x, weight.transposed())
        }
        return matmul(x, weight.transposed())
    }

    /// Every array in a precision for computing: bfloat16 stays, 32-bit floats become
    /// `dtype`, 8-bit matrices stay 8-bit.
    func cast(to dtype: DType) {
        for (name, array) in arrays where array.dtype != .uint8 && array.dtype != dtype {
            arrays[name] = array.asType(dtype)
        }
    }

    /// Reads every array into memory now.
    func materialize() {
        eval(Array(arrays.values))
    }

    /// The bytes the arrays take.
    var byteCount: Int { arrays.values.reduce(0) { $0 + $1.nbytes } }
}

/// A root-mean-square normalization with no weight of its own, in 32 bits inside.
func ltxRMSNorm(_ x: MLXArray, epsilon: Float) -> MLXArray {
    MLXFast.rmsNorm(x, weight: MLXArray.ones([x.dim(-1)]).asType(x.dtype), eps: epsilon)
}

/// The rotary position embedding LTX-2 uses everywhere: "split", with frequencies spaced
/// evenly on a log scale and positions given as fractions of a largest position. Port of
/// `RoPE.swift` (ltx-2-mlx-swift) and `rope.py` (ltx-2-mlx).
enum LTXRotary {
    /// The cosines and sines for `positions`, `[batch, tokens, axes]`, each
    /// `[batch, heads, tokens, head width / 2]`.
    static func frequencies(
        positions: MLXArray,
        innerDimensions: Int,
        heads: Int,
        theta: Float,
        maximumPositions: [Int]
    ) -> (cos: MLXArray, sin: MLXArray) {
        let axes = positions.dim(-1)
        let batch = positions.dim(0)
        let tokens = positions.dim(1)
        let count = innerDimensions / (2 * axes)
        let grid = MLXArray(LTXRotaryGrid.frequencies(theta: theta, count: count))
        var fractions: [MLXArray] = []
        for axis in 0..<axes {
            fractions.append(positions[0..., 0..., axis].asType(.float32) / Float(maximumPositions[axis]))
        }
        let fraction = stacked(fractions, axis: -1)
        let scaled = grid * (fraction.expandedDimensions(axis: -1) * 2 - 1)
        var angles = scaled.transposed(0, 1, 3, 2).reshaped(batch, tokens, -1)
        let padding = innerDimensions / 2 - angles.dim(2)
        if padding > 0 {
            angles = concatenated([MLXArray.zeros([batch, tokens, padding]), angles], axis: -1)
        }
        let half = innerDimensions / (2 * heads)
        return (
            MLX.cos(angles).reshaped(batch, tokens, heads, half).transposed(0, 2, 1, 3),
            MLX.sin(angles).reshaped(batch, tokens, heads, half).transposed(0, 2, 1, 3)
        )
    }

    /// `x`, `[batch, heads, tokens, head width]`, turned by the angles: the first half of each
    /// head against the second.
    static func apply(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let cosines = cos.asType(x.dtype)
        let sines = sin.asType(x.dtype)
        let half = x.dim(-1) / 2
        let first = x[.ellipsis, 0..<half]
        let second = x[.ellipsis, half..<(2 * half)]
        return concatenated([first * cosines - second * sines, first * sines + second * cosines], axis: -1)
    }
}
