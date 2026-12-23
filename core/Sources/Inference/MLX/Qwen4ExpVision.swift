import Foundation
import MLX
import MLXNN

// The vision tower of a Qwen4-Exp model: what turns an image's patches into the vectors
// that take the place of its image tokens.
//
// It is the tower of Qwen3-VL and Qwen3.5, which the reference (oMLX's `qwen4_exp`,
// Apache-2.0) takes from mlx-vlm unchanged: `mlx_vlm/models/qwen3_vl/vision.py` (MIT). This
// is a port of that file, operation for operation and type for type, because the released
// tower runs in 16-bit floats and where a value is rounded shows. `mlx-swift-lm` has a
// Swift port of the same tower for its own Qwen models (`Qwen3VLVision`), but it is
// internal to the library, so it cannot be used from here. Module and parameter names are
// the checkpoint's, so weights load by name.
//
// The arithmetic is checked against the reference on small random towers
// (`Qwen4ExpVisionReferenceTests`).

/// Cuts each patch's values into the block a 3-D convolution takes, and applies it. The
/// convolution's kernel is one whole patch, so the result is one vector per patch.
final class Qwen4ExpPatchEmbed: Module {
    let config: Qwen4ExpVisionConfiguration
    @ModuleInfo(key: "proj") var proj: Conv3d

    init(_ config: Qwen4ExpVisionConfiguration) {
        self.config = config
        let kernel = IntOrTriple([config.temporalPatchSize, config.patchSize, config.patchSize])
        _proj.wrappedValue = Conv3d(
            inputChannels: config.channels,
            outputChannels: config.hiddenSize,
            kernelSize: kernel,
            stride: kernel,
            bias: true
        )
        super.init()
    }

    /// - Parameter patches: `[patches, channels * frames * side * side]`.
    func callAsFunction(_ patches: MLXArray) -> MLXArray {
        let blocks = patches.reshaped(
            -1,
            config.channels,
            config.temporalPatchSize,
            config.patchSize,
            config.patchSize
        ).movedAxis(source: 1, destination: 4)
        return proj(blocks).reshaped(-1, config.hiddenSize)
    }
}

/// Rotates queries and keys by their patch's row and column.
///
/// - Parameters:
///   - x: `[1, 1, patches, heads, width]`.
///   - angles: `[patches, width / 2]`: the row's angles, then the column's.
private func qwen4ExpVisionRotary(_ x: MLXArray, angles: MLXArray) -> MLXArray {
    func spread(_ values: MLXArray) -> MLXArray {
        tiled(values.expandedDimensions(axis: 1), repetitions: [1, 1, 2]).expandedDimensions(axis: 0)
    }
    let half = x.dim(-1) / 2
    let swapped = concatenated([-x[.ellipsis, half...], x[.ellipsis, ..<half]], axis: -1)
    return (x * spread(cos(angles)) + swapped * spread(sin(angles))).asType(x.dtype)
}

/// MLX has a fused attention kernel, which never builds the whole table of scores, for
/// heads 64, 80 or 128 wide. The released tower's heads are 72 wide, so they are padded
/// with zeros to 80, which changes no product. The reference does the same
/// (`ensure_fused_sdpa`).
private func qwen4ExpVisionAttention(queries: MLXArray, keys: MLXArray, values: MLXArray, scale: Float) -> MLXArray {
    let width = queries.dim(-1)
    guard let target = [64, 80, 128].first(where: { width <= $0 }), target != width else {
        return MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: scale,
            mask: .none
        )
    }
    let widths: [IntOrPair] = [0, 0, 0, .init((0, target - width))]
    return MLXFast.scaledDotProductAttention(
        queries: padded(queries, widths: widths),
        keys: padded(keys, widths: widths),
        values: padded(values, widths: widths),
        scale: scale,
        mask: .none
    )[.ellipsis, ..<width]
}

final class Qwen4ExpVisionAttention: Module {
    let heads: Int
    let scale: Float

    @ModuleInfo(key: "qkv") var qkv: Linear
    @ModuleInfo(key: "proj") var proj: Linear

    init(_ config: Qwen4ExpVisionConfiguration) {
        heads = config.heads
        scale = Foundation.pow(Float(config.hiddenSize / config.heads), -0.5)
        _qkv.wrappedValue = Linear(config.hiddenSize, config.hiddenSize * 3, bias: true)
        _proj.wrappedValue = Linear(config.hiddenSize, config.hiddenSize)
        super.init()
    }

    /// - Parameters:
    ///   - x: `[patches, hidden]`, the patches of every image one after another.
    ///   - bounds: Where each image's patches start and end. A patch attends to its own
    ///     image only.
    func callAsFunction(_ x: MLXArray, bounds: [Range<Int>], angles: MLXArray) -> MLXArray {
        let count = x.dim(0)
        let parts = split(qkv(x).reshaped(count, 3, heads, -1).transposed(1, 0, 2, 3), parts: 3)
        let queries = qwen4ExpVisionRotary(parts[0].expandedDimensions(axis: 0), angles: angles)[0]
            .transposed(0, 2, 1, 3)
        let keys = qwen4ExpVisionRotary(parts[1].expandedDimensions(axis: 0), angles: angles)[0]
            .transposed(0, 2, 1, 3)
        let values = parts[2].transposed(0, 2, 1, 3)
        let attended = bounds.map { range in
            qwen4ExpVisionAttention(
                queries: queries[0..., 0..., range, 0...],
                keys: keys[0..., 0..., range, 0...],
                values: values[0..., 0..., range, 0...],
                scale: scale
            )
        }
        return proj(concatenated(attended, axis: 2).transposed(0, 2, 1, 3).reshaped(count, -1))
    }
}

final class Qwen4ExpVisionMLP: Module, UnaryLayer {
    @ModuleInfo(key: "linear_fc1") var first: Linear
    @ModuleInfo(key: "linear_fc2") var second: Linear

    init(_ config: Qwen4ExpVisionConfiguration) {
        _first.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: true)
        _second.wrappedValue = Linear(config.intermediateSize, config.hiddenSize, bias: true)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        second(geluApproximate(first(x)))
    }
}

final class Qwen4ExpVisionBlock: Module {
    @ModuleInfo(key: "norm1") var norm1: LayerNorm
    @ModuleInfo(key: "norm2") var norm2: LayerNorm
    @ModuleInfo(key: "attn") var attention: Qwen4ExpVisionAttention
    @ModuleInfo(key: "mlp") var mlp: Qwen4ExpVisionMLP

    init(_ config: Qwen4ExpVisionConfiguration) {
        _norm1.wrappedValue = LayerNorm(dimensions: config.hiddenSize, eps: 1e-6)
        _norm2.wrappedValue = LayerNorm(dimensions: config.hiddenSize, eps: 1e-6)
        _attention.wrappedValue = Qwen4ExpVisionAttention(config)
        _mlp.wrappedValue = Qwen4ExpVisionMLP(config)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, bounds: [Range<Int>], angles: MLXArray) -> MLXArray {
        let attended = x + attention(norm1(x), bounds: bounds, angles: angles)
        return attended + mlp(norm2(attended))
    }
}

/// Joins the patches of each image token into one vector of the language model's width.
final class Qwen4ExpPatchMerger: Module, UnaryLayer {
    let mergedSize: Int
    @ModuleInfo(key: "norm") var norm: LayerNorm
    @ModuleInfo(key: "linear_fc1") var first: Linear
    @ModuleInfo(key: "linear_fc2") var second: Linear

    init(_ config: Qwen4ExpVisionConfiguration) {
        mergedSize = config.hiddenSize * config.mergeSize * config.mergeSize
        _norm.wrappedValue = LayerNorm(dimensions: config.hiddenSize, eps: 1e-6)
        _first.wrappedValue = Linear(mergedSize, mergedSize)
        _second.wrappedValue = Linear(mergedSize, config.outputSize)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        second(gelu(first(norm(x).reshaped(-1, mergedSize))))
    }
}

/// The tower. Its input is every image's patches, one after another, in the order
/// `Qwen4ExpImageProcessing` lays them out: by image token, and within a token by row.
final class Qwen4ExpVisionTower: Module {
    let config: Qwen4ExpVisionConfiguration

    @ModuleInfo(key: "patch_embed") var patchEmbed: Qwen4ExpPatchEmbed
    @ModuleInfo(key: "pos_embed") var positionEmbedding: Embedding
    @ModuleInfo(key: "blocks") var blocks: [Qwen4ExpVisionBlock]
    @ModuleInfo(key: "merger") var merger: Qwen4ExpPatchMerger

    init(_ config: Qwen4ExpVisionConfiguration) {
        self.config = config
        _patchEmbed.wrappedValue = Qwen4ExpPatchEmbed(config)
        _positionEmbedding.wrappedValue = Embedding(
            embeddingCount: config.positionEmbeddings,
            dimensions: config.hiddenSize
        )
        _blocks.wrappedValue = (0..<config.depth).map { _ in Qwen4ExpVisionBlock(config) }
        _merger.wrappedValue = Qwen4ExpPatchMerger(config)
        super.init()
    }

    /// The type the tower computes in: its weights'.
    var dtype: DType { patchEmbed.proj.weight.dtype }

    /// An image's size in patches.
    typealias Grid = (rows: Int, columns: Int)

    /// One vector of the language model's width per image token.
    ///
    /// - Parameters:
    ///   - patches: `[patches, values]` for all the images together.
    ///   - grids: Each image's patches down and across.
    func callAsFunction(_ patches: MLXArray, grids: [Grid]) -> MLXArray {
        var hidden = embedded(patches, grids: grids)
        let angles = rotaryAngles(grids)
        var bounds: [Range<Int>] = []
        var start = 0
        for grid in grids {
            bounds.append(start..<start + grid.rows * grid.columns)
            start += grid.rows * grid.columns
        }
        for block in blocks {
            hidden = block(hidden, bounds: bounds, angles: angles)
        }
        return merger(hidden)
    }

    /// The patches as vectors, each with its place in the image added.
    func embedded(_ patches: MLXArray, grids: [Grid]) -> MLXArray {
        patchEmbed(patches.asType(dtype)) + positionEmbeddings(grids)
    }

    /// The learned position of every patch: the table is a square grid, stretched over
    /// each image by interpolating between its four nearest entries.
    private func positionEmbeddings(_ grids: [Grid]) -> MLXArray {
        let side = config.positionGridSide
        var indices: [[MLXArray]] = [[], [], [], []]
        var weights: [[MLXArray]] = [[], [], [], []]
        for grid in grids {
            let rows = MLX.linspace(Float(0), Float(side - 1), count: grid.rows)
            let columns = MLX.linspace(Float(0), Float(side - 1), count: grid.columns)
            let rowFloor = rows.asType(.int32)
            let columnFloor = columns.asType(.int32)
            let rowCeil = minimum(rowFloor + 1, side - 1)
            let columnCeil = minimum(columnFloor + 1, side - 1)
            let down = (rows - rowFloor.asType(.float32)).expandedDimensions(axis: 1)
            let across = (columns - columnFloor.asType(.float32)).expandedDimensions(axis: 0)
            let base = (rowFloor * side).expandedDimensions(axis: 1)
            let baseCeil = (rowCeil * side).expandedDimensions(axis: 1)
            let left = columnFloor.expandedDimensions(axis: 0)
            let right = columnCeil.expandedDimensions(axis: 0)
            indices[0].append((base + left).flattened())
            indices[1].append((base + right).flattened())
            indices[2].append((baseCeil + left).flattened())
            indices[3].append((baseCeil + right).flattened())
            weights[0].append(((1 - down) * (1 - across)).flattened())
            weights[1].append(((1 - down) * across).flattened())
            weights[2].append((down * (1 - across)).flattened())
            weights[3].append((down * across).flattened())
        }
        let corners = (0..<4).map { corner in
            let rows = positionEmbedding(concatenated(indices[corner]))
            return rows * concatenated(weights[corner]).asType(rows.dtype).expandedDimensions(axis: -1)
        }
        let interpolated = corners[0] + corners[1] + corners[2] + corners[3]

        // Into the order of the patches: by image token, then within the token.
        let merge = config.mergeSize
        var ordered: [MLXArray] = []
        var start = 0
        for grid in grids {
            let count = grid.rows * grid.columns
            ordered.append(
                interpolated[start..<start + count]
                    .reshaped(grid.rows / merge, merge, grid.columns / merge, merge, -1)
                    .transposed(0, 2, 1, 3, 4)
                    .reshaped(count, -1)
            )
            start += count
        }
        return concatenated(ordered)
    }

    /// The angles each patch's queries and keys are rotated by: its row's, then its
    /// column's.
    private func rotaryAngles(_ grids: [Grid]) -> MLXArray {
        let width = config.hiddenSize / config.heads / 2
        let exponents = MLXArray(stride(from: 0, to: width, by: 2).map { Float($0) }) / Float(width)
        let inverseFrequencies = 1 / pow(MLXArray(Float(10000)), exponents)
        let longest = grids.map { max($0.rows, $0.columns) }.max() ?? 0
        let table = outer(MLXArray(0..<Int32(longest)).asType(.float32), inverseFrequencies)
        let merge = config.mergeSize
        var rows: [Int32] = []
        var columns: [Int32] = []
        for grid in grids {
            for tokenRow in 0..<grid.rows / merge {
                for tokenColumn in 0..<grid.columns / merge {
                    for innerRow in 0..<merge {
                        for innerColumn in 0..<merge {
                            rows.append(Int32(tokenRow * merge + innerRow))
                            columns.append(Int32(tokenColumn * merge + innerColumn))
                        }
                    }
                }
            }
        }
        return concatenated([table[MLXArray(rows)], table[MLXArray(columns)]], axis: -1)
    }
}
