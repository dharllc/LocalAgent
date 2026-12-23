import AppCore
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN

// The Inkling 2 model (`model_type` `inkling2_loop`): the architecture of Inkling 2 Mini,
// which `mlx-swift-lm` 3.32.3 does not implement.
//
// This is a port of the reference implementation in oMLX (github.com/jundot/omlx,
// Apache-2.0: `omlx/patches/inkling2/model.py` and the general paths of `kernels.py`), the
// only published implementation for MLX. Module and parameter names are those of an MLX
// conversion of the checkpoint, so weights load by name. This file is the language model
// and how images enter it; the vision tower is in `Inkling2Vision.swift`.
//
// What sets the architecture apart:
//
// - **Attention residuals.** There is no single residual stream. Layers add into a partial
//   sum that starts afresh every `n_layers_per_attn_res_block` layers; each finished sum is
//   kept, normalized, as a block. What a layer's attention and its experts read is a
//   mixture of all the blocks so far and the partial sum, weighted by a softmax over
//   learned queries (`Inkling2DepthMixer`).
// - **No rotary positions.** Position comes from short causal convolutions over the last
//   few tokens (on keys, values, and both of a layer's outputs) and from a bias on each
//   attention score that depends on how far back the key is, which the query computes for
//   itself. Every query can also attend to nothing: a "sink" with a score of its own.
// - **Two kinds of layer.** Most attend to a sliding window of the last 1,024 tokens. Every
//   sixth attends to everything, with its own inputs for queries, keys and values, and
//   convolutions whose taps depend on the token.
// - **The loop.** The middle layers run `num_passes` times for each token. Every pass after
//   the first starts again from what entered the loop, and sees the pass before it only
//   through gated messages (`Inkling2.mixMessages`) mixed into its layers' inputs. Each
//   visit of a layer keeps its own cache.
// - **Routed experts packed as the checkpoint has them.** Sigmoid scores, the best few by
//   score plus a learned bias, and soft caps on the activation. The expert weights stay in
//   their packed form (NVFP4, MXFP8 or affine) and MLX multiplies them as they are; NVFP4's
//   per-expert scale is applied afterwards.
//
// - **Images are embeddings.** An image takes the place of a run of image tokens, one for
//   every block of 40 by 40 pixels, and the vision tower's embedding of each block is put
//   where the token's own embedding would be. Nothing else changes: an image token is a
//   position like any other to the convolutions and to the position bias, so an image is
//   a stretch of the sequence as long as its tokens, and the caches hold it as they hold
//   text.
//
// Left out: the multi-token draft head (`mtp.safetensors`, a speed feature), and every
// fused Metal kernel of the reference. The arithmetic is the reference's general path,
// checked against it number for number on small random models (`Inkling2ReferenceTests`,
// `Inkling2VisionReferenceTests`).

/// Arithmetic shared by the layers. Several steps are done in 32-bit floats and rounded to
/// the model's 16 bits at a particular point; the points are the reference's.
enum Inkling2 {
    /// `x` scaled to a root mean square of 1 along its last axis.
    static func unitRMS(_ x: MLXArray) -> MLXArray {
        MLXFast.rmsNorm(x, weight: MLXArray.mlxNone, eps: 1e-6)
    }

    /// Vectors longer than `threshold` scaled down to it, after an optional learned scale.
    static func clipLength(_ x: MLXArray, scale: MLXArray? = nil, threshold: Float) -> MLXArray {
        var wide = x.asType(.float32)
        if let scale { wide = wide * scale }
        let length = sqrt((wide * wide).sum(axis: -1, keepDims: true))
        return (wide * minimum(threshold / (length + 1e-6), 1.0)).asType(x.dtype)
    }

    /// A causal convolution over the last few tokens, one set of taps per channel, added
    /// to its input. The last tap is the current token's.
    ///
    /// - Parameter state: The inputs of the tokens before this call, `taps - 1` of them.
    /// - Returns: The output, and the inputs with `state` in front: the end of that is the
    ///   next call's state.
    static func staticConvolution(
        _ x: MLXArray,
        taps: MLXArray,
        state: MLXArray,
        scale: Float
    ) -> (output: MLXArray, window: MLXArray) {
        let wide = x.asType(.float32)
        let length = wide.dim(1)
        let window = concatenated([state, wide], axis: 1)
        var sum = taps[0..., 0] * window[0..., 0..<length]
        for tap in 1..<taps.dim(-1) {
            sum = sum + taps[0..., tap] * window[0..., tap..<(tap + length)]
        }
        // Rounded to the precision of the taps before the input is added.
        let output = (sum.asType(taps.dtype).asType(.float32) + wide) * scale
        return (output.asType(x.dtype), window)
    }

    /// The same for the keys and values of a global layer, whose taps are a learned part
    /// plus a part each token chooses for each of its heads.
    ///
    /// - Parameters:
    ///   - chosen: `[batch, length, heads * taps]`.
    ///   - fixed: `[taps, channels]`, most recent token first.
    static func dynamicConvolution(
        _ x: MLXArray,
        chosen: MLXArray,
        fixed: MLXArray,
        state: MLXArray,
        heads: Int,
        scale: Float
    ) -> (output: MLXArray, window: MLXArray) {
        let wide = x.asType(.float32)
        let (batch, length, channels) = (wide.dim(0), wide.dim(1), wide.dim(2))
        let taps = fixed.dim(0)
        let window = concatenated([state, wide], axis: 1)
        let chosen = chosen.asType(.float32).reshaped(batch, length, heads, 1, taps)
        var sum: MLXArray?
        for lag in 0..<taps {
            let start = taps - 1 - lag
            let inputs = window[0..., start..<(start + length)].reshaped(batch, length, heads, channels / heads)
            let tap = fixed[lag].reshaped(heads, channels / heads) + chosen[.ellipsis, lag]
            sum = sum.map { $0 + inputs * tap } ?? inputs * tap
        }
        let output = ((sum ?? wide).reshaped(batch, length, channels) + wide) * scale
        return (output.asType(x.dtype), window)
    }

    /// The loop's gates: `(1 - tanh(forget)) * x + tanh(gain) * message`, the gates computed
    /// from both through a low-rank projection.
    ///
    /// - Parameters:
    ///   - x: `[inputs, batch, length, hidden]`, one row per gated input, 32-bit floats.
    ///   - message: The same shape: what the pass before has to say to each.
    ///   - down: `[inputs, 2, hidden, rank]`: the projections of `x` and of `message`.
    ///   - gainForget: `[inputs, rank, 2 * hidden]`.
    static func mixMessages(_ x: MLXArray, _ message: MLXArray, down: MLXArray, gainForget: MLXArray) -> MLXArray {
        let (inputs, batch, length, hidden) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let rows = batch * length
        // The model was trained in 16 bits: the projection takes 16-bit inputs, adds up
        // in 32 bits, and is rounded once.
        let rounded = stacked([unitRMS(x), unitRMS(message)], axis: 1)
            .asType(.bfloat16).asType(.float32)
            .reshaped(2 * inputs, rows, hidden)
        let low = matmul(rounded, down.reshaped(2 * inputs, hidden, -1))
            .reshaped(inputs, 2, rows, -1)
            .sum(axis: 1)
            .asType(.bfloat16).asType(.float32)
        let gates = matmul(low, gainForget).reshaped(inputs, batch, length, 2 * hidden)
        let gain = tanh(gates[.ellipsis, ..<hidden])
        let forget = tanh(gates[.ellipsis, hidden...])
        return (1.0 - forget) * x + gain * message
    }

    // Attention in which each score gets a bias by how far back its key is, and each query
    // may also attend to a sink that contributes nothing. The bias is a projection of a
    // vector the query computes: one column of the projection for each distance back, up
    // to the bias's reach. Keys further back get none.
    //
    // There are two ways through it, for one query (`decodeAttention`) and for several
    // (`maskedAttention`).

    /// The columns of a position projection in reverse order: for the distance furthest
    /// back first, as the keys are.
    static func backward(_ projection: MLXArray) -> MLXArray {
        let reversed = projection[0..., MLXArray((0..<projection.dim(-1)).reversed().map { Int32($0) })]
        eval(reversed)
        return reversed
    }

    /// One query against the keys so far: the bias is the whole mask, and MLX's attention
    /// takes the sink itself.
    ///
    /// - Parameters:
    ///   - queries: `[1, heads, 1, width]`.
    ///   - keys, values: `[1, kvHeads, total, width]`.
    ///   - relative: `[heads, relativeWidth]`: what the query's bias is projected from.
    ///   - backwardProjection: `[relativeWidth, reach]`, from `backward(_:)`.
    ///   - sink: `[heads]`: the sink's score.
    ///   - window: When more than 0, only the last `window` tokens are attended to.
    static func decodeAttention(
        queries: MLXArray,
        keys: MLXArray,
        values: MLXArray,
        relative: MLXArray,
        backwardProjection: MLXArray,
        sink: MLXArray,
        scale: Float,
        window: Int
    ) -> MLXArray {
        let total = keys.dim(2)
        let first = window > 0 ? max(0, total - window) : 0
        let visible = total - first
        let heads = queries.dim(1)
        let reach = backwardProjection.dim(-1)
        let near = min(reach, visible)
        // The last `near` columns of the reversed projection are the distances
        // `near - 1` down to 0: the bias of each visible key, in the keys' own order. The
        // product is a new array, which matters: a reversed *view* must not be handed to
        // MLX's attention. At head widths that have a fused kernel (the released model's
        // 128 is one) MLX 0.32 reads the mask of a single sequence as if it were laid out
        // in order, and gets every key's bias wrong.
        var mask = matmul(relative, backwardProjection[0..., (reach - near)...].asType(relative.dtype))
        if near < visible {
            mask = concatenated([MLXArray.zeros([heads, visible - near], dtype: mask.dtype), mask], axis: -1)
        }
        return MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: first > 0 ? keys[0..., 0..., first...] : keys,
            values: first > 0 ? values[0..., 0..., first...] : values,
            scale: scale,
            mask: mask.reshaped(1, heads, 1, visible).asType(queries.dtype),
            sinks: sink.asType(queries.dtype)
        )
    }

    /// The most values one mask may have: a gigabyte of them in 16 bits.
    static let maskBudget = 1 << 29

    /// Several queries: an additive mask carries the bias, the window and the order of the
    /// tokens, and the sink is a key of zeros in front whose score is its mask value.
    ///
    /// - Parameters:
    ///   - queries: `[batch, heads, length, width]`.
    ///   - keys, values: `[batch, kvHeads, total, width]`; the queries are the last
    ///     `length` of the `total` tokens.
    ///   - bias: `[batch, length, heads, reach]`: the bias for a key 0, 1, 2, ... tokens
    ///     back.
    ///   - sink: `[batch, length, heads]`: the sink's score.
    ///   - window: When more than 0, only the last `window` tokens are attended to.
    ///   - maskBudget: The most values one mask may have. Past about 40,000 tokens of
    ///     context the queries of a call are attended to in pieces, at least 16 at a time,
    ///     each with a mask of its own.
    static func maskedAttention(
        queries: MLXArray,
        keys: MLXArray,
        values: MLXArray,
        bias: MLXArray,
        sink: MLXArray,
        scale: Float,
        window: Int,
        maskBudget: Int = Inkling2.maskBudget
    ) -> MLXArray {
        let (batch, heads, length, width) = (queries.dim(0), queries.dim(1), queries.dim(2), queries.dim(3))
        let total = keys.dim(2)
        let reach = bias.dim(-1)
        let first = window > 0 ? max(0, total - length - window + 1) : 0
        let zero = MLXArray.zeros([batch, keys.dim(1), 1, width], dtype: keys.dtype)
        let keysWithSink = concatenated([zero, keys[0..., 0..., first...]], axis: 2)
        let valuesWithSink = concatenated([zero, values[0..., 0..., first...]], axis: 2)
        let keyCount = total - first
        let step = max(16, min(length, maskBudget / max(1, batch * heads * (keyCount + 1))))
        let dtype = queries.dtype
        let never = MLXArray(-Float.infinity).asType(dtype)

        var outputs: [MLXArray] = []
        for start in stride(from: 0, to: length, by: step) {
            let end = min(length, start + step)
            let count = end - start
            // The positions, among all tokens, of this piece's first query and of the
            // key after its last, and of the first key any of them has a bias for.
            let firstQuery = total - length + start
            let afterLast = total - length + end
            let firstNear = max(first, firstQuery - reach + 1)
            let near = afterLast - firstNear
            let distance =
                Int32(firstQuery - firstNear) + MLXArray(Int32(0)..<Int32(count)).reshaped(count, 1)
                - MLXArray(Int32(0)..<Int32(near)).reshaped(1, near)
            let perQuery = bias[0..., start..<end].transposed(0, 2, 1, 3)
            let index = broadcast(clip(distance, min: 0, max: reach - 1), to: [batch, heads, count, near])
            let biases = takeAlong(perQuery, index, axis: -1)
            var isVisible = distance .>= 0
            if window > 0 { isVisible = isVisible .&& (distance .< window) }
            let nearMask = which(isVisible, which(distance .< reach, biases, 0), never)

            var parts = [sink[0..., start..<end].transposed(0, 2, 1).expandedDimensions(axis: -1).asType(dtype)]
            if firstNear > first {
                // Further back than the bias reaches: outside a window, or unbiased.
                let fill = window > 0 ? never : MLXArray(Float(0)).asType(dtype)
                parts.append(broadcast(fill, to: [batch, heads, count, firstNear - first]))
            }
            parts.append(nearMask.asType(dtype))
            if afterLast < total {
                parts.append(broadcast(never, to: [batch, heads, count, total - afterLast]))
            }
            let output = MLXFast.scaledDotProductAttention(
                queries: queries[0..., 0..., start..<end],
                keys: keysWithSink,
                values: valuesWithSink,
                scale: scale,
                mask: concatenated(parts, axis: -1)
            )
            // Evaluated piece by piece, only one mask is alive at a time.
            if step < length { eval(output) }
            outputs.append(output)
        }
        return outputs.count == 1 ? outputs[0] : concatenated(outputs, axis: 2)
    }
}

// MARK: - Mixing over depth

/// Reads the blocks finished so far and the current partial sum into one or more inputs:
/// for each learned query, a softmax-weighted mixture of them.
final class Inkling2DepthMixer: Module {
    let query: MLXArray
    let scale: Float

    init(hiddenSize: Int, queries: Int) {
        query = MLXArray.zeros([queries, hiddenSize])
        scale = Foundation.pow(Float(hiddenSize), -0.5)
        super.init()
    }

    /// - Parameters:
    ///   - blocks: Each `[batch, length, hidden]`, 32-bit floats with a root mean square of 1.
    ///   - partial: The same for the partial sum.
    /// - Returns: `[batch, length, queries, hidden]`.
    func callAsFunction(_ blocks: [MLXArray], _ partial: MLXArray) -> MLXArray {
        let sources = stacked(blocks + [partial], axis: -2)
        let weights = softmax(matmul(sources, query.T) * scale, axis: -2, precise: true)
        return matmul(weights.swappedAxes(-1, -2), sources)
    }
}

// MARK: - Attention

final class Inkling2Attention: Module {
    let isSliding: Bool
    let heads: Int
    let kvHeads: Int
    let headDim: Int
    let relativeDim: Int
    /// 0 for a layer that attends to everything.
    let window: Int
    let scale: Float
    let queryKeyClip: Float
    let relativeClip: Float
    let logScaling: (floor: Int, alpha: Float)?
    let convolutionScale: Float
    let taps: Int
    /// Where the outputs of the shared projection divide.
    let cuts: [Int]
    /// The position projection with its columns reversed, for decoding.
    let backwardProjection = Inkling2Derived()

    // A sliding layer: queries, keys, values, the position vector, the output gate and the
    // sink score all come from one input through one projection.
    @ModuleInfo(key: "in_proj") var inProj: Linear?
    @ParameterInfo(key: "k_conv") var keyTaps: MLXArray?
    @ParameterInfo(key: "v_conv") var valueTaps: MLXArray?

    // A global layer: queries (with the position vector, gate and sink), keys and values
    // have an input each. The key and value projections also choose convolution taps.
    @ModuleInfo(key: "q_proj") var qProj: Linear?
    @ModuleInfo(key: "k_proj") var kProj: Linear?
    @ModuleInfo(key: "v_proj") var vProj: Linear?
    @ParameterInfo(key: "k_static") var keyFixedTaps: MLXArray?
    @ParameterInfo(key: "v_static") var valueFixedTaps: MLXArray?

    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ParameterInfo(key: "q_scale") var queryScale: MLXArray
    @ParameterInfo(key: "r_scale") var relativeScale: MLXArray
    @ParameterInfo(key: "rel_proj") var relativeProjection: MLXArray

    var kvWidth: Int { kvHeads * headDim }

    init(_ config: Inkling2Configuration, layer: Int) {
        isSliding = config.isSlidingLayer[layer]
        let shape = config.attention(layer: layer)
        heads = shape.heads
        kvHeads = shape.kvHeads
        headDim = shape.headDim
        relativeDim = config.relativeDim
        window = isSliding ? config.slidingWindowSize : 0
        scale = Foundation.pow(Float(shape.headDim), -0.5)
        queryKeyClip = config.queryKeyClip
        relativeClip = config.relativeClip
        logScaling = isSliding ? nil : (config.logScalingFloor, config.logScalingAlpha)
        taps = config.convKernelSize
        let hidden = config.hiddenSize
        let queryWidth = shape.heads * shape.headDim
        let kvWidth = shape.kvHeads * shape.headDim
        let relativeWidth = shape.heads * config.relativeDim
        let widths: [Int]
        if isSliding {
            widths = [queryWidth, kvWidth, kvWidth, relativeWidth, queryWidth, shape.heads]
            _inProj.wrappedValue = Linear(hidden, widths.reduce(0, +), bias: false)
            _keyTaps.wrappedValue = MLXArray.zeros([kvWidth, taps])
            _valueTaps.wrappedValue = MLXArray.zeros([kvWidth, taps])
            convolutionScale = 1 / Float(taps + 1).squareRoot()
        } else {
            widths = [queryWidth, relativeWidth, queryWidth, shape.heads]
            _qProj.wrappedValue = Linear(hidden, widths.reduce(0, +), bias: false)
            _kProj.wrappedValue = Linear(hidden, kvWidth + shape.kvHeads * taps, bias: false)
            _vProj.wrappedValue = Linear(hidden, kvWidth + shape.kvHeads * taps, bias: false)
            _keyFixedTaps.wrappedValue = MLXArray.zeros([taps, kvWidth])
            _valueFixedTaps.wrappedValue = MLXArray.zeros([taps, kvWidth])
            convolutionScale = 1 / Float(2 * taps + 1).squareRoot()
        }
        cuts = widths.dropLast().reduce(into: []) { $0.append(($0.last ?? 0) + $1) }
        _oProj.wrappedValue = Linear(queryWidth, hidden, bias: false)
        _queryScale.wrappedValue = MLXArray.ones([shape.heads, shape.headDim])
        _relativeScale.wrappedValue = MLXArray.ones([shape.heads, config.relativeDim])
        _relativeProjection.wrappedValue = MLXArray.zeros([
            config.relativeDim, isSliding ? config.slidingWindowSize : config.relativeExtent,
        ])
        super.init()
    }

    struct Projected {
        var queries: MLXArray
        var keys: MLXArray
        var values: MLXArray
        /// `[batch, length, heads, relativeDim]`: what each query's position bias is
        /// projected from.
        var relative: MLXArray
        var gate: MLXArray
        var sink: MLXArray
        var keyWindow: MLXArray
        var valueWindow: MLXArray
    }

    /// How much a global layer's queries are scaled up at each of the next `length`
    /// positions, or `nil` when none of them is past the floor.
    func logScale(offset: Int, length: Int) -> MLXArray? {
        guard let logScaling, offset + length > logScaling.floor else { return nil }
        let positions = MLXArray(Int32(offset + 1)..<Int32(offset + length + 1)).asType(.float32)
        let scale = 1.0 + logScaling.alpha * log(maximum(positions / Float(logScaling.floor), 1.0))
        return scale.reshaped(1, length, 1, 1)
    }

    /// Projections, convolutions and clips.
    ///
    /// - Parameters:
    ///   - keyInput, valueInput: `nil` in a sliding layer outside the loop's later passes,
    ///     where keys and values come from the queries' input.
    ///   - keyState, valueState: The convolutions' states.
    func project(
        queryInput: MLXArray,
        keyInput: MLXArray?,
        valueInput: MLXArray?,
        keyState: MLXArray,
        valueState: MLXArray,
        logScale: MLXArray?
    ) -> Projected {
        let (batch, length) = (queryInput.dim(0), queryInput.dim(1))
        var queries: MLXArray
        var keys: MLXArray
        var values: MLXArray
        var relative: MLXArray
        let gate: MLXArray
        let sink: MLXArray
        let keyWindow: MLXArray
        let valueWindow: MLXArray
        if let inProj, let keyTaps, let valueTaps {
            if let keyInput, let valueInput {
                // The loop gave queries, keys and values an input each. One call serves all.
                let all = inProj(concatenated([queryInput, keyInput, valueInput], axis: 0)).split(parts: 3, axis: 0)
                let parts = split(all[0], indices: cuts, axis: -1)
                (queries, relative, gate, sink) = (parts[0], parts[3], parts[4], parts[5])
                keys = all[1][.ellipsis, cuts[0]..<cuts[1]]
                values = all[2][.ellipsis, cuts[1]..<cuts[2]]
            } else {
                let parts = split(inProj(queryInput), indices: cuts, axis: -1)
                (queries, keys, values, relative, gate, sink) = (
                    parts[0], parts[1], parts[2], parts[3], parts[4], parts[5]
                )
            }
            (keys, keyWindow) = Inkling2.staticConvolution(
                keys,
                taps: keyTaps,
                state: keyState,
                scale: convolutionScale
            )
            (values, valueWindow) = Inkling2.staticConvolution(
                values,
                taps: valueTaps,
                state: valueState,
                scale: convolutionScale
            )
        } else if let qProj, let kProj, let vProj, let keyFixedTaps, let valueFixedTaps, let keyInput, let valueInput {
            let parts = split(qProj(queryInput), indices: cuts, axis: -1)
            (queries, relative, gate, sink) = (parts[0], parts[1], parts[2], parts[3])
            let keyParts = kProj(keyInput)
            let valueParts = vProj(valueInput)
            (keys, keyWindow) = Inkling2.dynamicConvolution(
                keyParts[.ellipsis, ..<kvWidth],
                chosen: keyParts[.ellipsis, kvWidth...],
                fixed: keyFixedTaps,
                state: keyState,
                heads: kvHeads,
                scale: convolutionScale
            )
            (values, valueWindow) = Inkling2.dynamicConvolution(
                valueParts[.ellipsis, ..<kvWidth],
                chosen: valueParts[.ellipsis, kvWidth...],
                fixed: valueFixedTaps,
                state: valueState,
                heads: kvHeads,
                scale: convolutionScale
            )
        } else {
            fatalError("an Inkling 2 attention layer is missing its projections")
        }

        queries = Inkling2.clipLength(
            queries.reshaped(batch, length, heads, headDim),
            scale: queryScale,
            threshold: queryKeyClip
        )
        keys = Inkling2.clipLength(keys.reshaped(batch, length, kvHeads, headDim), threshold: queryKeyClip)
        values = Inkling2.unitRMS(values.reshaped(batch, length, kvHeads, headDim).asType(.float32))
            .asType(queryInput.dtype)
        relative = Inkling2.clipLength(
            relative.reshaped(batch, length, heads, relativeDim),
            scale: relativeScale,
            threshold: relativeClip
        )
        if let logScale {
            queries = (queries.asType(.float32) * logScale).asType(queries.dtype)
            relative = (relative.asType(.float32) * logScale).asType(relative.dtype)
        }
        return Projected(
            queries: queries.transposed(0, 2, 1, 3),
            keys: keys.transposed(0, 2, 1, 3),
            values: values.transposed(0, 2, 1, 3),
            relative: relative,
            gate: gate,
            sink: sink,
            keyWindow: keyWindow,
            valueWindow: valueWindow
        )
    }

    func attend(_ projected: Projected, store: KVCache?) -> MLXArray {
        var (keys, values) = (projected.keys, projected.values)
        if let store {
            (keys, values) = store.update(keys: keys, values: values)
        }
        let relative = projected.relative
        if projected.queries.dim(0) == 1, projected.queries.dim(2) == 1 {
            return Inkling2.decodeAttention(
                queries: projected.queries,
                keys: keys,
                values: values,
                relative: relative[0, 0],
                backwardProjection: backwardProjection { Inkling2.backward(relativeProjection) },
                sink: projected.sink[0, 0],
                scale: scale,
                window: window
            )
        }
        return Inkling2.maskedAttention(
            queries: projected.queries,
            keys: keys,
            values: values,
            bias: matmul(relative, relativeProjection.asType(relative.dtype)),
            sink: projected.sink,
            scale: scale,
            window: window
        )
    }

    /// The heads' outputs, gated, through the output projection.
    func output(_ attended: MLXArray, gate: MLXArray) -> MLXArray {
        let merged = attended.transposed(0, 2, 1, 3).reshaped(attended.dim(0), attended.dim(2), -1)
        return oProj((merged.asType(.float32) * sigmoid(gate.asType(.float32))).asType(gate.dtype))
    }
}

// MARK: - Routed experts

/// One projection of every expert, stacked and still packed as the checkpoint stores it.
final class Inkling2ExpertProjection: Module {
    /// The divisor of NVFP4's per-expert scale: the largest values of its two number
    /// formats multiplied (448 and 6).
    static let nvfp4Divisor: Float = 448 * 6

    let packing: Inkling2Configuration.Packing
    let mode: QuantizationMode

    let weight: MLXArray
    let scales: MLXArray
    /// Affine packing only.
    let biases: MLXArray?
    /// NVFP4 only: each expert's largest weight.
    @ParameterInfo(key: "global_scale") var globalScale: MLXArray?

    init(experts: Int, outputs: Int, inputs: Int, packing: Inkling2Configuration.Packing) {
        self.packing = packing
        let groups = inputs / packing.groupSize
        weight = MLXArray.zeros([experts, outputs, packing.packedWidth(inputs: inputs)], dtype: .uint32)
        switch packing.mode {
        case .affine:
            mode = .affine
            scales = MLXArray.zeros([experts, outputs, groups], dtype: .bfloat16)
            biases = MLXArray.zeros([experts, outputs, groups], dtype: .bfloat16)
        case .mxfp8:
            mode = .mxfp8
            scales = MLXArray.zeros([experts, outputs, groups], dtype: .uint8)
            biases = nil
        case .nvfp4:
            mode = .nvfp4
            scales = MLXArray.zeros([experts, outputs, groups], dtype: .uint8)
            biases = nil
            _globalScale.wrappedValue = MLXArray.ones([experts]) * Self.nvfp4Divisor
        }
        super.init()
    }

    /// What the product has to be multiplied by afterwards, for each chosen expert. The
    /// packed weights and their group scales are used as they are, and NVFP4's scale for
    /// the whole expert is applied to the result.
    func scaleAfter(_ experts: MLXArray) -> MLXArray? {
        globalScale.map { $0[experts] * (1 / Self.nvfp4Divisor) }
    }

    func callAsFunction(_ x: MLXArray, experts: MLXArray, sorted: Bool) -> MLXArray {
        gatherQuantizedMM(
            x,
            weight,
            scales: scales,
            biases: biases,
            rhsIndices: experts,
            transpose: true,
            groupSize: packing.groupSize,
            bits: packing.bits,
            mode: mode,
            sortedIndices: sorted
        )
    }
}

/// The experts. `w13` holds each expert's gate and up projections with their rows
/// interleaved; `w2` is its down projection.
final class Inkling2Experts: Module {
    let gateSoftcap: Float
    let upSoftcap: Float
    @ModuleInfo(key: "w13") var inward: Inkling2ExpertProjection
    @ModuleInfo(key: "w2") var outward: Inkling2ExpertProjection

    init(_ config: Inkling2Configuration, layer: Int) {
        gateSoftcap = config.gateSoftcap
        upSoftcap = config.upSoftcap
        let formats = config.expertFormats[layer]
        _inward.wrappedValue = Inkling2ExpertProjection(
            experts: config.expertCount,
            outputs: 2 * config.expertIntermediateSize,
            inputs: config.hiddenSize,
            packing: formats.w13
        )
        _outward.wrappedValue = Inkling2ExpertProjection(
            experts: config.expertCount,
            outputs: config.hiddenSize,
            inputs: config.expertIntermediateSize,
            packing: formats.w2
        )
        super.init()
    }

    /// - Parameters:
    ///   - x: `[tokens, hidden]`.
    ///   - chosen: `[tokens, experts per token]`.
    ///   - weights: The same shape, 32-bit floats.
    func callAsFunction(_ x: MLXArray, chosen: MLXArray, weights: MLXArray) -> MLXArray {
        var input = x.expandedDimensions(axes: [-2, -3])
        var experts = chosen
        // With many tokens the products are done in order of expert, which MLX does faster.
        let sorts = chosen.size >= 64
        var restore: MLXArray?
        if sorts {
            let flat = chosen.flattened()
            let order = argSort(flat)
            restore = argSort(order)
            input = input.flattened(start: 0, end: -3)[order.floorDivide(chosen.dim(-1))]
            experts = flat[order]
        }
        var hidden = inward(input, experts: experts, sorted: sorts)
        if let scale = inward.scaleAfter(experts) {
            hidden = hidden * scale.expandedDimensions(axes: [-1, -2]).asType(hidden.dtype)
        }
        let gate = hidden[.ellipsis, .stride(from: 0, by: 2)].asType(.float32)
        let up = hidden[.ellipsis, .stride(from: 1, by: 2)].asType(.float32)
        let activation =
            (tanh(gate / gateSoftcap) * gateSoftcap * sigmoid(gate) * (tanh(up / upSoftcap) * upSoftcap))
            .asType(hidden.dtype)
        var output = outward(activation, experts: experts, sorted: sorts)
        if let restore {
            output = unflatten(output[restore], axis: 0, shape: chosen.shape)
        }
        output = output.squeezed(axis: -2)
        var weights = weights
        if let scale = outward.scaleAfter(chosen) {
            weights = weights * scale
        }
        return (output.asType(.float32) * weights.expandedDimensions(axis: -1)).sum(axis: -2).asType(x.dtype)
    }
}

/// The feed-forward block: each token goes to its best few experts.
final class Inkling2MoE: Module {
    let expertsPerToken: Int
    let routeScale: Float
    @ParameterInfo(key: "router_weight") var routerWeight: MLXArray
    @ParameterInfo(key: "router_bias") var routerBias: MLXArray
    @ModuleInfo(key: "experts") var experts: Inkling2Experts

    init(_ config: Inkling2Configuration, layer: Int) {
        expertsPerToken = config.expertsPerToken
        routeScale = config.routeScale
        _routerWeight.wrappedValue = MLXArray.zeros([config.expertCount, config.hiddenSize])
        _routerBias.wrappedValue = MLXArray.zeros([config.expertCount])
        _experts.wrappedValue = Inkling2Experts(config, layer: layer)
        super.init()
    }

    /// A sigmoid score for every expert. The best few by score plus bias are chosen, and
    /// weighted by their scores alone, scaled to add up to `routeScale`.
    func route(_ x: MLXArray) -> (chosen: MLXArray, weights: MLXArray) {
        let scores = sigmoid(matmul(x.asType(.float32), routerWeight.T))
        let chosen = stopGradient(
            argPartition(-(scores + routerBias), kth: expertsPerToken - 1, axis: -1)[.ellipsis, ..<expertsPerToken]
        )
        let picked = takeAlong(scores, chosen, axis: -1)
        return (chosen, picked / (picked.sum(axis: -1, keepDims: true) + 1e-20) * routeScale)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let flat = x.reshaped(-1, x.dim(-1))
        let (chosen, weights) = route(flat)
        return experts(flat, chosen: chosen, weights: weights).reshaped(x.shape)
    }
}

// MARK: - A layer

/// What one pass of the loop hands to the next: the blocks it finished, and the partial
/// sum it ended with.
struct Inkling2Bank {
    var blocks: [MLXArray]
    var partial: MLXArray
}

final class Inkling2Layer: Module {
    let index: Int
    let isSliding: Bool
    let startsBlock: Bool
    let taps: Int
    let convolutionScale: Float

    @ModuleInfo(key: "attn_input") var attentionInput: Inkling2DepthMixer?
    @ModuleInfo(key: "mlp_input") var mlpInput: Inkling2DepthMixer
    // The loop's later passes: the messages for the queries', keys', values' and experts'
    // inputs, in that order, and the gates that mix each in.
    @ModuleInfo(key: "loop_message") var loopMessage: Inkling2DepthMixer?
    @ParameterInfo(key: "loop_down") var loopDown: MLXArray?
    @ParameterInfo(key: "loop_gain_forget") var loopGainForget: MLXArray?

    @ModuleInfo(key: "attn") var attention: Inkling2Attention
    @ModuleInfo(key: "mlp") var mlp: Inkling2MoE
    @ModuleInfo(key: "attn_norm") var attentionNorm: RMSNorm?
    @ModuleInfo(key: "q_input_norm") var queryNorm: RMSNorm?
    @ModuleInfo(key: "k_input_norm") var keyNorm: RMSNorm?
    @ModuleInfo(key: "v_input_norm") var valueNorm: RMSNorm?
    @ModuleInfo(key: "mlp_norm") var mlpNorm: RMSNorm
    @ParameterInfo(key: "attn_conv") var attentionTaps: MLXArray
    @ParameterInfo(key: "mlp_conv") var mlpTaps: MLXArray

    init(_ config: Inkling2Configuration, index: Int) {
        self.index = index
        isSliding = config.isSlidingLayer[index]
        startsBlock = config.startsBlock(layer: index)
        taps = config.convKernelSize
        convolutionScale = 1 / Float(config.convKernelSize + 1).squareRoot()
        let hidden = config.hiddenSize
        if index > 0 {
            _attentionInput.wrappedValue = Inkling2DepthMixer(hiddenSize: hidden, queries: isSliding ? 1 : 3)
        }
        _mlpInput.wrappedValue = Inkling2DepthMixer(hiddenSize: hidden, queries: 1)
        if config.isLooped(layer: index) {
            _loopMessage.wrappedValue = Inkling2DepthMixer(hiddenSize: hidden, queries: 4)
            _loopDown.wrappedValue = MLXArray.zeros([4, 2, hidden, config.loop.gateRank])
            _loopGainForget.wrappedValue = MLXArray.zeros([4, config.loop.gateRank, 2 * hidden])
        }
        _attention.wrappedValue = Inkling2Attention(config, layer: index)
        _mlp.wrappedValue = Inkling2MoE(config, layer: index)
        if isSliding {
            _attentionNorm.wrappedValue = RMSNorm(dimensions: hidden, eps: config.rmsNormEps)
        } else {
            _queryNorm.wrappedValue = RMSNorm(dimensions: hidden, eps: config.rmsNormEps)
            _keyNorm.wrappedValue = RMSNorm(dimensions: hidden, eps: config.rmsNormEps)
            _valueNorm.wrappedValue = RMSNorm(dimensions: hidden, eps: config.rmsNormEps)
        }
        _mlpNorm.wrappedValue = RMSNorm(dimensions: hidden, eps: config.rmsNormEps)
        _attentionTaps.wrappedValue = MLXArray.zeros([hidden, taps])
        _mlpTaps.wrappedValue = MLXArray.zeros([hidden, taps])
        super.init()
    }

    /// - Parameters:
    ///   - partial: The partial sum of the current block, `[batch, length, hidden]`.
    ///   - blocks: The blocks finished so far. A layer that starts a block adds one.
    ///   - cache: This visit's keys and values, and the states of its four convolutions.
    ///   - bank: What the loop's last pass left, in a later pass.
    /// - Returns: The partial sum after this layer.
    func callAsFunction(
        _ partial: MLXArray,
        blocks: inout [MLXArray],
        cache: CacheList?,
        bank: Inkling2Bank?
    ) -> MLXArray {
        let (batch, length, hidden) = (partial.dim(0), partial.dim(1), partial.dim(2))
        let dtype = partial.dtype
        let store = cache?[0]
        let states = cache?[1] as? ArraysCache
        func state(_ slot: Int, width: Int) -> MLXArray {
            states?[slot] ?? MLXArray.zeros([batch, taps - 1, width], dtype: .float32)
        }
        let logScale = attention.logScale(offset: store?.offset ?? 0, length: length)
        var messages: MLXArray?
        if let bank, let loopMessage {
            messages = loopMessage(bank.blocks, bank.partial)
        }

        // The inputs of attention: the stream itself in the first layer, afterwards
        // mixtures over depth, which the loop's messages are then mixed into.
        let normalized = Inkling2.unitRMS(partial.asType(.float32))
        var queryInput = partial
        var keyInput = partial
        var valueInput = partial
        if let attentionInput {
            let mixed = attentionInput(blocks, normalized)
            queryInput = mixed[0..., 0..., 0]
            keyInput = isSliding ? queryInput : mixed[0..., 0..., 1]
            valueInput = isSliding ? queryInput : mixed[0..., 0..., 2]
        }
        if let messages, let loopDown, let loopGainForget {
            let gated = Inkling2.mixMessages(
                stacked([queryInput, keyInput, valueInput]),
                messages[0..., 0..., ..<3].transposed(2, 0, 1, 3),
                down: loopDown[..<3],
                gainForget: loopGainForget[..<3]
            )
            (queryInput, keyInput, valueInput) = (gated[0], gated[1], gated[2])
        }
        let projected: Inkling2Attention.Projected
        if let attentionNorm {
            let separate = messages != nil
            projected = attention.project(
                queryInput: attentionNorm(queryInput).asType(dtype),
                keyInput: separate ? attentionNorm(keyInput).asType(dtype) : nil,
                valueInput: separate ? attentionNorm(valueInput).asType(dtype) : nil,
                keyState: state(0, width: attention.kvWidth),
                valueState: state(1, width: attention.kvWidth),
                logScale: logScale
            )
        } else if let queryNorm, let keyNorm, let valueNorm {
            projected = attention.project(
                queryInput: queryNorm(queryInput).asType(dtype),
                keyInput: keyNorm(keyInput).asType(dtype),
                valueInput: valueNorm(valueInput).asType(dtype),
                keyState: state(0, width: attention.kvWidth),
                valueState: state(1, width: attention.kvWidth),
                logScale: logScale
            )
        } else {
            fatalError("an Inkling 2 layer is missing its input norms")
        }

        let attended = attention.attend(projected, store: store)
        if startsBlock {
            blocks.append(normalized)
        }

        // Attention's output either starts the block's sum or adds to it.
        let (attentionOutput, attentionWindow) = Inkling2.staticConvolution(
            attention.output(attended, gate: projected.gate),
            taps: attentionTaps,
            state: state(2, width: hidden),
            scale: convolutionScale
        )
        let residual =
            startsBlock
            ? attentionOutput.asType(.float32)
            : partial.asType(.float32) + attentionOutput.asType(.float32)
        var mlpIn = mlpInput(blocks, Inkling2.unitRMS(residual))[0..., 0..., 0]
        if let messages, let loopDown, let loopGainForget {
            mlpIn =
                Inkling2.mixMessages(
                    mlpIn.expandedDimensions(axis: 0),
                    messages[0..., 0..., 3].expandedDimensions(axis: 0),
                    down: loopDown[3...],
                    gainForget: loopGainForget[3...]
                )[0]
        }
        let (mlpOutput, mlpWindow) = Inkling2.staticConvolution(
            mlp(mlpNorm(mlpIn).asType(dtype)),
            taps: mlpTaps,
            state: state(3, width: hidden),
            scale: convolutionScale
        )

        if let states {
            let windows = [projected.keyWindow, projected.valueWindow, attentionWindow, mlpWindow]
            for (slot, window) in windows.enumerated() {
                // Multiplied to make a small copy, so the state does not keep the whole
                // call's inputs alive.
                states[slot] = window[0..., (-(taps - 1))...] * 1.0
            }
        }
        return (residual + mlpOutput.asType(.float32)).asType(dtype)
    }
}

// MARK: - The model

final class Inkling2Backbone: Module {
    let schedule: [Inkling2Configuration.Visit]
    let loopStart: Int

    @ModuleInfo(key: "embed") var embed: Embedding
    @ModuleInfo(key: "embed_norm") var embedNorm: RMSNorm
    let layers: [Inkling2Layer]
    @ModuleInfo(key: "final_input") var finalInput: Inkling2DepthMixer
    @ModuleInfo(key: "norm") var norm: RMSNorm

    init(_ config: Inkling2Configuration) {
        schedule = config.schedule
        loopStart = config.loop.coreStart
        _embed.wrappedValue = Embedding(embeddingCount: config.vocabularySize, dimensions: config.hiddenSize)
        _embedNorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        layers = (0..<config.layerCount).map { Inkling2Layer(config, index: $0) }
        _finalInput.wrappedValue = Inkling2DepthMixer(hiddenSize: config.hiddenSize, queries: 1)
        _norm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        super.init()
    }

    /// The tokens as the layers take them: embedded and normalized.
    func embeddings(of tokens: MLXArray) -> MLXArray {
        embedNorm(embed(tokens))
    }

    /// - Parameter cache: One entry per layer visit, or `nil` for none.
    func callAsFunction(_ tokens: MLXArray, cache: [KVCache]?) -> MLXArray {
        self(embeddings: embeddings(of: tokens), cache: cache)
    }

    /// - Parameters:
    ///   - embeddings: `[batch, length, hidden]`: what `embeddings(of:)` gives, or that with
    ///     an image's features in place of its tokens' embeddings.
    ///   - cache: One entry per layer visit, or `nil` for none.
    func callAsFunction(embeddings: MLXArray, cache: [KVCache]?) -> MLXArray {
        var partial = embeddings
        var blocks: [MLXArray] = []
        // What entered the loop, and what its last pass left for the next.
        var entry: (partial: MLXArray, blocks: [MLXArray])?
        var bank: Inkling2Bank?
        for (visit, step) in schedule.enumerated() {
            if step.layer == loopStart {
                if let entry {
                    // A later pass starts again from what entered the loop. The blocks the
                    // last pass finished are its messages, except the first of them, which
                    // is what entered the loop and the same in every pass.
                    bank = Inkling2Bank(
                        blocks: Array(blocks[(entry.blocks.count + 1)...]),
                        partial: Inkling2.unitRMS(partial.asType(.float32))
                    )
                    (partial, blocks) = entry
                } else {
                    entry = (partial, blocks)
                }
            }
            partial = layers[step.layer](
                partial,
                blocks: &blocks,
                cache: cache?[visit] as? CacheList,
                bank: step.pass > 0 ? bank : nil
            )
        }
        let mixed = finalInput(blocks, Inkling2.unitRMS(partial.asType(.float32)))[0..., 0..., 0]
        return norm(mixed).asType(partial.dtype)
    }
}

/// A constant of the model that is not one of its weights. Kept out of sight of the
/// module's parameters by being wrapped.
struct Inkling2Constant {
    let value: MLXArray
}

/// An array worked out from a module's weights the first time it is needed, and kept. Like
/// `Inkling2Constant`, it is not one of the module's parameters. It is not worked out again
/// if the weights change, which they do not once a model is loaded.
final class Inkling2Derived: @unchecked Sendable {
    private let lock = NSLock()
    private var value: MLXArray?

    func callAsFunction(_ make: () -> MLXArray) -> MLXArray {
        lock.withLock {
            if let value { return value }
            let made = make()
            value = made
            return made
        }
    }
}

/// The model as the library runs it.
final class Inkling2Model: Module, LLMModel {
    let configuration: Inkling2Configuration
    /// Minus infinity for the output head's entries past the real vocabulary.
    let padding: Inkling2Constant?

    @ModuleInfo(key: "model") var backbone: Inkling2Backbone
    @ModuleInfo(key: "lm_head") var head: Linear
    /// For a checkpoint that has one. Without it the model takes text only.
    @ModuleInfo(key: "vision_tower") var visionTower: Inkling2VisionTower?

    init(_ configuration: Inkling2Configuration) {
        self.configuration = configuration
        _backbone.wrappedValue = Inkling2Backbone(configuration)
        _head.wrappedValue = Linear(configuration.hiddenSize, configuration.vocabularySize, bias: false)
        if let vision = configuration.vision {
            _visionTower.wrappedValue = Inkling2VisionTower(vision, textHiddenSize: configuration.hiddenSize)
        }
        if configuration.unpaddedVocabularySize < configuration.vocabularySize {
            let real = MLXArray(Int32(0)..<Int32(configuration.vocabularySize)) .< configuration.unpaddedVocabularySize
            let bias = which(real, MLXArray(Float(0)), MLXArray(-Float.infinity))
            eval(bias)
            padding = Inkling2Constant(value: bias)
        } else {
            padding = nil
        }
        super.init()
    }

    func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        logits(backbone(inputs, cache: cache))
    }

    /// The scores of every token, from what the last layer left.
    func logits(_ hidden: MLXArray) -> MLXArray {
        let cap = configuration.finalLogitSoftcap
        let logits = tanh(head(hidden).asType(.float32) / cap) * cap
        return padding.map { logits + $0.value } ?? logits
    }

    // MARK: - Images

    /// What the vision tower makes of images: one embedding for each of their blocks, in
    /// order, as wide as the language model.
    ///
    /// - Parameters:
    ///   - blocks: The images' blocks, `[blocks, side, side, 3]` (`Inkling2ImageSettings`).
    ///   - grids: Each image's blocks down and across.
    func imageFeatures(_ blocks: MLXArray, grids: [(rows: Int, cols: Int)]) throws -> MLXArray {
        guard let visionTower else { throw Inkling2ImageError.noVisionTower }
        return visionTower(blocks, grids: grids)
    }

    /// The embeddings of a prompt, with image features where its image tokens are: the
    /// first feature at the first image token, and so on. The features are used as the
    /// tower gives them; only the tokens' own embeddings are normalized.
    ///
    /// - Parameters:
    ///   - tokens: `[batch, length]`.
    ///   - features: `[image tokens, hidden]`.
    func embeddings(of tokens: MLXArray, imageFeatures features: MLXArray) -> MLXArray {
        let embedded = backbone.embeddings(of: tokens)
        let isImage = tokens .== Int32(configuration.imageTokenID)
        let row = maximum(cumsum(isImage.flattened().asType(.int32)) - 1, 0).reshaped(tokens.shape)
        return which(isImage.expandedDimensions(axis: -1), features[row].asType(embedded.dtype), embedded)
    }

    /// The embeddings of a prepared prompt, when it brings images: the tower is run over
    /// them here. `nil` for a prompt of text alone.
    func embeddings(of input: LMInput) throws -> MLXArray? {
        guard let image = input.image else { return nil }
        guard let visionTower else { throw Inkling2ImageError.noVisionTower }
        let tokens = input.text.tokens.reshaped(1, -1)
        let grids = (image.frames ?? []).map { (rows: $0.h, cols: $0.w) }
        let placeholders = tokens.asArray(Int.self).count { $0 == configuration.imageTokenID }
        guard image.pixels.dim(0) == grids.reduce(0, { $0 + $1.rows * $1.cols }), image.pixels.dim(0) == placeholders
        else {
            throw Inkling2ImageError.placeholderMismatch(images: grids.count, placeholders: placeholders)
        }
        let features = visionTower(image.pixels, grids: grids)
        // Settled before the language model starts, so that the tower's working memory is
        // given back first.
        eval(features)
        return embeddings(of: tokens, imageFeatures: features)
    }

    /// Takes a prompt into the cache.
    ///
    /// A prompt of text alone goes exactly as the library's own step for language models
    /// takes it (`LLMModel.prepare` in `mlx-swift-lm` 3.32.3, which a model with a `prepare`
    /// of its own cannot call): one that fits a chunk is left to the token iterator whole,
    /// a longer one is evaluated in chunks of at most 512 tokens, all but its last token.
    /// Re-check it against the library when upgrading.
    ///
    /// A prompt with images is evaluated here to its end, in the same chunks, from its
    /// embeddings: the iterator could only feed it as tokens, and an image token's own
    /// embedding is not its image.
    func prepare(
        _ input: LMInput,
        cache: [KVCache],
        state: LMOutput.State?,
        prefill: PrefillParameters
    ) throws -> PrepareResult {
        let text = input.text
        let total = text.tokens.size
        let stepSize = prefill.resolvedStepSize()
        guard let embeddings = try embeddings(of: input) else {
            guard total > stepSize else { return .tokens(text) }
            var processed = 0
            try withPreparedCache(cache, lengths: text.sequenceLengths) {
                processed = try prefill.forEachChunk(
                    total: total,
                    reserving: prefill.chunking == .remainder ? stepSize : 1
                ) { range in
                    _ = self(text[.newAxis, range], cache: cache.isEmpty ? nil : cache, state: state)
                    asyncEval(cache)
                }
                if processed > 0 { eval(cache) }
            }
            return .tokens(text[processed...])
        }

        let cache = cache.isEmpty ? nil : cache
        let processed = try prefill.forEachChunk(total: total) { range in
            _ = backbone(embeddings: embeddings[0..., range], cache: cache)
            asyncEval(cache ?? [])
        }
        if processed > 0 { eval(cache ?? []) }
        // The rest is one token, or the whole prompt when it is not to be chunked. Only the
        // last position's scores are wanted.
        let hidden = backbone(embeddings: embeddings[0..., processed...], cache: cache)
        prefill.progress?(total, total)
        return .logits(LMOutput(logits: logits(hidden[0..., (-1)...])))
    }

    /// One entry per layer visit: each pass of the loop keeps its own keys and values, and
    /// its own convolution states.
    func newCache(parameters: GenerateParameters?) throws -> [KVCache] {
        configuration.schedule.map { _ in CacheList(KVCacheSimple(), ArraysCache(size: 4)) }
    }

    func sanitize(weights: [String: MLXArray]) -> [String: MLXArray] {
        weights.filter { Inkling2Checkpoint.isLoaded($0.key, hasVisionTower: visionTower != nil) }
    }

    func messageGenerator(tokenizer: any Tokenizer) -> any MessageGenerator {
        Inkling2MessageGenerator()
    }

    var loraLayers: [Module] { backbone.layers }

    /// Inkling 2 has a call syntax of its own, which the library has no parser for. The
    /// engine reads the calls itself (`Inkling2ResponseDecoder`); this names a format whose
    /// markers the model never writes, so that the library passes the text through.
    var toolCallFormat: ToolCallFormat? { .xmlFunction }
    var reasoningConfig: ReasoningConfig? { nil }
}

/// A turn that brings a new image continues a conversation's prompt cache: the library asks
/// the model for the part of a prepared prompt that the cache does not hold yet, with the
/// images that belong to it. The tower takes each image on its own, so leaving out the
/// images the cache already holds changes nothing about the others.
extension Inkling2Model: PreparedInputSplitting {
    func splitPreparedInput(_ input: LMInput, droppingFirst prefixTokenCount: Int) -> LMInput? {
        guard let image = input.image, let frames = image.frames, image.positionIds == nil,
            input.video == nil, input.audio == nil, input.text.mask == nil, input.text.tokens.ndim == 1,
            frames.allSatisfy({ $0.t == 1 })
        else { return nil }
        let tokens = input.text.tokens.asArray(Int.self)
        let counts = frames.map { $0.h * $0.w }
        guard image.pixels.dim(0) == counts.reduce(0, +),
            let held = Inkling2ImageTokens.imagesHeld(
                inFirst: prefixTokenCount,
                of: tokens,
                placeholder: configuration.imageTokenID,
                counts: counts
            )
        else { return nil }
        let rest = LMInput.Text(tokens: MLXArray(Array(tokens[prefixTokenCount...])))
        guard held < frames.count else { return LMInput(text: rest) }
        let blocks = counts[..<held].reduce(0, +)
        return LMInput(
            text: rest,
            image: LMInput.ProcessedImage(pixels: image.pixels[blocks...], frames: Array(frames[held...]))
        )
    }
}
