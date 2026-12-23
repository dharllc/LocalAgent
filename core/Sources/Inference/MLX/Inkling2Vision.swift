import Foundation
import MLX
import MLXNN

// The vision tower of Inkling 2: what turns an image into the embeddings that take the
// place of its image tokens in a prompt.
//
// This is a port of the reference implementation in oMLX (github.com/jundot/omlx,
// Apache-2.0: `omlx/patches/inkling2/vision.py`). Module and parameter names are those of an
// MLX conversion of the checkpoint (`vision_tower.*`), so weights load by name.
//
// The tower is a vision transformer with a few turns of its own:
//
// - **Patches arrive block by block.** An image comes cut into square blocks, one per image
//   token (`Inkling2ImageSettings`). Each block is `mergeSize` by `mergeSize` patches, which
//   the tower embeds one by one and keeps in that order: all of a block's patches, then the
//   next block's. A linear layer embeds a patch; there is no convolution.
// - **Position twice over.** A patch is given an entry of a learned table of 32 by 32
//   positions, interpolated to where the patch sits in its own image's grid, and inside
//   every attention layer its queries and keys are rotated by its column and its row.
// - **A class token** leads the sequence, at row 0 and column 0 (patches count from 1). It
//   takes part in attention and is dropped at the end.
// - **Scaled residuals.** Each of a layer's two branches is multiplied by a learned vector
//   before it is added.
// - **Merging.** After the last layer a block's patches are laid side by side and projected,
//   through one hidden layer, to the language model's width: one embedding per block.
//
// One image is one sequence: every image goes through the tower on its own, so what the
// tower makes of an image does not depend on the images beside it. The arithmetic is
// checked against the reference number for number on small random models
// (`Inkling2VisionReferenceTests`), and on the released weights (docs/spec/inference.md).

/// Patches into embeddings, with the class token in front.
final class Inkling2VisionEmbeddings: Module {
    let configuration: Inkling2VisionConfiguration

    @ModuleInfo(key: "patch_embedding") var patchEmbedding: Linear
    @ParameterInfo(key: "position_embedding") var positionEmbedding: MLXArray
    @ParameterInfo(key: "class_embedding") var classEmbedding: MLXArray
    @ParameterInfo(key: "cls_position_embedding") var classPositionEmbedding: MLXArray

    init(_ configuration: Inkling2VisionConfiguration) {
        self.configuration = configuration
        let hidden = configuration.hiddenSize
        _patchEmbedding.wrappedValue = Linear(configuration.patchWidth, hidden, bias: false)
        let side = configuration.positionGridSize
        _positionEmbedding.wrappedValue = MLXArray.zeros([side * side, hidden])
        _classEmbedding.wrappedValue = MLXArray.zeros([hidden])
        _classPositionEmbedding.wrappedValue = MLXArray.zeros([hidden])
        super.init()
    }

    /// - Parameter blocks: One image's blocks, `[blocks, side, side, channels]`, row by row.
    /// - Returns: `[1 + patches, hidden]`: the class token, then the patches block by block.
    func callAsFunction(_ blocks: MLXArray, layout: Inkling2PatchLayout) -> MLXArray {
        let (merge, patch, channels) = (configuration.mergeSize, configuration.patchSize, configuration.channelCount)
        let patches = blocks.reshaped(-1, merge, patch, merge, patch, channels)
            .transposed(0, 1, 3, 2, 4, 5)
            .reshaped(-1, configuration.patchWidth)
        var hidden = patchEmbedding(patches.asType(patchEmbedding.weight.dtype))

        // Each patch's place in the table: four entries around it, weighted by nearness.
        let taps = layout.positionTaps(side: configuration.positionGridSize)
        let entries = positionEmbedding[MLXArray(taps.entries, [layout.patchCount, 4])].asType(.float32)
        let position = (entries * MLXArray(taps.weights, [layout.patchCount, 4, 1])).sum(axis: 1)
        hidden = hidden + position.asType(hidden.dtype)

        let classToken = (classEmbedding + classPositionEmbedding).asType(hidden.dtype)
        return concatenated([classToken.expandedDimensions(axis: 0), hidden], axis: 0)
    }
}

final class Inkling2VisionAttention: Module {
    let heads: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(_ configuration: Inkling2VisionConfiguration) {
        heads = configuration.headCount
        scale = Foundation.pow(Float(configuration.headDim), -0.5)
        let hidden = configuration.hiddenSize
        _qProj.wrappedValue = Linear(hidden, hidden)
        _kProj.wrappedValue = Linear(hidden, hidden)
        _vProj.wrappedValue = Linear(hidden, hidden)
        _outProj.wrappedValue = Linear(hidden, hidden)
        super.init()
    }

    /// Each pair of neighbouring channels turned by its angle: `(a, b)` becomes
    /// `(a cos - b sin, b cos + a sin)`. In 32-bit floats, as in the reference.
    static func rotated(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let wide = x.asType(.float32)
        let pairs = wide.reshaped(wide.shape.dropLast() + [-1, 2])
        let quarterTurn = stacked([-pairs[.ellipsis, 1], pairs[.ellipsis, 0]], axis: -1).reshaped(wide.shape)
        return (wide * cos + quarterTurn * sin).asType(x.dtype)
    }

    /// - Parameters:
    ///   - x: `[length, hidden]`.
    ///   - cos, sin: `[length, 1, headDim]`.
    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let length = x.dim(0)
        let queries = Self.rotated(qProj(x).reshaped(length, heads, -1), cos: cos, sin: sin)
        let keys = Self.rotated(kProj(x).reshaped(length, heads, -1), cos: cos, sin: sin)
        let values = vProj(x).reshaped(length, heads, -1)
        let attended = MLXFast.scaledDotProductAttention(
            queries: queries.transposed(1, 0, 2).expandedDimensions(axis: 0),
            keys: keys.transposed(1, 0, 2).expandedDimensions(axis: 0),
            values: values.transposed(1, 0, 2).expandedDimensions(axis: 0),
            scale: scale,
            mask: nil
        )
        return outProj(attended[0].transposed(1, 0, 2).reshaped(length, -1))
    }
}

final class Inkling2VisionMLP: Module {
    @ModuleInfo(key: "c_fc") var inward: Linear
    @ModuleInfo(key: "c_proj") var outward: Linear

    init(_ configuration: Inkling2VisionConfiguration) {
        _inward.wrappedValue = Linear(configuration.hiddenSize, configuration.mlpSize)
        _outward.wrappedValue = Linear(configuration.mlpSize, configuration.hiddenSize)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        outward(gelu(inward(x)))
    }
}

/// The learned vector a branch is multiplied by before it joins the stream.
final class Inkling2VisionLayerScale: Module {
    let gamma: MLXArray

    init(dimensions: Int) {
        gamma = MLXArray.ones([dimensions])
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        x * gamma
    }
}

final class Inkling2VisionLayer: Module {
    @ModuleInfo(key: "ln_1") var attentionNorm: LayerNorm
    @ModuleInfo(key: "ln_2") var mlpNorm: LayerNorm
    @ModuleInfo(key: "self_attn") var attention: Inkling2VisionAttention
    @ModuleInfo(key: "mlp") var mlp: Inkling2VisionMLP
    @ModuleInfo(key: "ls_1") var attentionScale: Inkling2VisionLayerScale
    @ModuleInfo(key: "ls_2") var mlpScale: Inkling2VisionLayerScale

    init(_ configuration: Inkling2VisionConfiguration) {
        let (hidden, eps) = (configuration.hiddenSize, configuration.layerNormEps)
        _attentionNorm.wrappedValue = LayerNorm(dimensions: hidden, eps: eps)
        _mlpNorm.wrappedValue = LayerNorm(dimensions: hidden, eps: eps)
        _attention.wrappedValue = Inkling2VisionAttention(configuration)
        _mlp.wrappedValue = Inkling2VisionMLP(configuration)
        _attentionScale.wrappedValue = Inkling2VisionLayerScale(dimensions: hidden)
        _mlpScale.wrappedValue = Inkling2VisionLayerScale(dimensions: hidden)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let attended = x + attentionScale(attention(attentionNorm(x), cos: cos, sin: sin))
        return attended + mlpScale(mlp(mlpNorm(attended)))
    }
}

final class Inkling2VisionBackbone: Module {
    @ModuleInfo(key: "embeddings") var embeddings: Inkling2VisionEmbeddings
    @ModuleInfo(key: "ln_pre") var inputNorm: LayerNorm
    let layers: [Inkling2VisionLayer]

    init(_ configuration: Inkling2VisionConfiguration) {
        _embeddings.wrappedValue = Inkling2VisionEmbeddings(configuration)
        _inputNorm.wrappedValue = LayerNorm(dimensions: configuration.hiddenSize, eps: configuration.layerNormEps)
        layers = (0..<configuration.layerCount).map { _ in Inkling2VisionLayer(configuration) }
        super.init()
    }
}

final class Inkling2VisionTower: Module {
    let configuration: Inkling2VisionConfiguration

    @ModuleInfo(key: "backbone") var backbone: Inkling2VisionBackbone
    @ModuleInfo(key: "proj_in") var projectionIn: Linear
    @ModuleInfo(key: "proj_out") var projectionOut: Linear

    init(_ configuration: Inkling2VisionConfiguration, textHiddenSize: Int) {
        self.configuration = configuration
        _backbone.wrappedValue = Inkling2VisionBackbone(configuration)
        let bias = configuration.hasProjectorBias
        _projectionIn.wrappedValue = Linear(configuration.mergedWidth, configuration.projectionSize, bias: bias)
        _projectionOut.wrappedValue = Linear(configuration.projectionSize, textHiddenSize, bias: bias)
        super.init()
    }

    /// One image's embeddings.
    ///
    /// - Parameter blocks: `[rows * cols, side, side, channels]`, the image's blocks row by row.
    /// - Returns: `[rows * cols, text hidden]`: one embedding per block.
    func callAsFunction(_ blocks: MLXArray, rows: Int, cols: Int) -> MLXArray {
        let layout = Inkling2PatchLayout(rows: rows, cols: cols, mergeSize: configuration.mergeSize)
        var hidden = backbone.inputNorm(backbone.embeddings(blocks, layout: layout))
        let headDim = configuration.headDim
        let rotation = layout.rotation(headDim: headDim, base: configuration.rotaryBase)
        let cos = MLXArray(rotation.cos, [layout.patchCount + 1, 1, headDim])
        let sin = MLXArray(rotation.sin, [layout.patchCount + 1, 1, headDim])
        for layer in backbone.layers {
            hidden = layer(hidden, cos: cos, sin: sin)
        }
        // The class token is dropped, and each block's patches are laid side by side.
        let merged = hidden[1...].reshaped(layout.tokenCount, configuration.mergedWidth)
        return projectionOut(gelu(projectionIn(merged)))
    }

    /// The embeddings of several images, one after the other.
    ///
    /// - Parameters:
    ///   - blocks: The images' blocks in order, `[blocks, side, side, channels]`.
    ///   - grids: Each image's blocks down and across.
    func callAsFunction(_ blocks: MLXArray, grids: [(rows: Int, cols: Int)]) -> MLXArray {
        var features: [MLXArray] = []
        var start = 0
        for grid in grids {
            let count = grid.rows * grid.cols
            features.append(self(blocks[start..<(start + count)], rows: grid.rows, cols: grid.cols))
            start += count
        }
        return features.count == 1 ? features[0] : concatenated(features, axis: 0)
    }
}
