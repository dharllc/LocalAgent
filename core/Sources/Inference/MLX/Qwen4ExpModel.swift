import AppCore
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN

// Qwen3.8-Flash-Next (`qwen4_exp`) and Qwen4-35B-A3B (`qwen4_moe`) share this
// language model. oMLX at e8c1977 registers both types with its Qwen4-Exp model.
//
// This is a port of the text path of the reference implementation in oMLX
// (github.com/jundot/omlx, Apache-2.0, `mlx_vlm/models/qwen4_exp/language.py`),
// built on the pieces `mlx-swift-lm` (MIT) shares with its own
// Qwen3.5 model: the Gated DeltaNet update, the expert-switching layer and the caches.
// Module and parameter names are the checkpoint's, so weights load by name.
//
// What the architecture adds to Qwen3.5:
//
// - **Hyper-connections.** The residual stream is `hc_count` parallel copies of the hidden
//   state. Before each block a small gated mixer (`Qwen4ExpGatedResidual`) reads all of
//   them into one input and decides how much of the block's output each copy receives.
//   There are no per-layer norms and no final norm: a last mixer feeds the output head.
// - **An n-gram embedding ("PLE") layer** that adds an embedding of each token's last two
//   or three tokens to the stream, looked up in a hashed table of tens of billions of
//   parameters. The table stays on disk (`NGramTableReader`, `Qwen4ExpNGramHasher`).
// - **Sparse attention.** Once a full-attention layer has more than `indexer_budget`
//   earlier tokens, a small indexer scores blocks of them against each query and the
//   query attends to the best blocks only, plus the unfinished block it is in.
// - RMSNorm weights are stored as an offset from 1, and the linear-attention layers
//   normalize their keys by plain L2 norm.
//
// Images: the vision tower is `Qwen4ExpVisionTower`, in its own file. What the language
// model does with an image is here: the tower's output takes the place of the image
// tokens' embeddings, and positions get three planes (`Qwen4ExpPositions`), which the
// rotary encoding of the full-attention layers and of their indexers reads. The n-gram
// layer is not told about images: it hashes the image tokens like any others, as the
// reference does. With no image in a conversation every position is the token's index and
// nothing here differs from the text path.
//
// Left out: video. The arithmetic matches the reference's general path and is checked
// against it number for number on small random models (`Qwen4ExpReferenceTests`,
// `Qwen4ExpVisionReferenceTests`), with fused Metal kernels, zero-copy projection fusion,
// true sparse K/V gather, optional GPU-resident n-gram lookup, and bundled MTP
// speculative decoding (`Qwen4ExpMTP.swift`).

// MARK: - Fused ops & derived caches

/// Holds derived GPU arrays or fused projections outside `Module.parameters()` so weight
/// verification and parameter trees stay identical to the checkpoint.
final class Qwen4ExpDerivedBox<Value>: @unchecked Sendable {
    var value: Value?
}

/// Concatenates bias-free `Linear` or `QuantizedLinear` projections that share an input
/// and identical quantization settings into one matmul, replacing the originals with
/// zero-copy slices so total weight memory does not increase.
enum Qwen4ExpLinearFusion {
    static func fuse(_ linears: [Linear]) -> (fused: Linear, slices: [Linear])? {
        guard linears.count >= 2, linears.allSatisfy({ $0.bias == nil }) else { return nil }
        if let first = linears.first as? QuantizedLinear {
            let quantized = linears.compactMap { $0 as? QuantizedLinear }
            guard quantized.count == linears.count,
                quantized.allSatisfy({
                    $0.groupSize == first.groupSize && $0.bits == first.bits && $0.mode == first.mode
                        && $0.globalScale == nil && ($0.biases != nil) == (first.biases != nil)
                })
            else { return nil }
            let catW = concatenated(quantized.map(\.weight), axis: 0)
            let catS = concatenated(quantized.map(\.scales), axis: 0)
            let catB = first.biases != nil ? concatenated(quantized.compactMap(\.biases), axis: 0) : nil
            if let catB { eval(catW, catS, catB) } else { eval(catW, catS) }
            let fused = QuantizedLinear(
                weight: catW,
                bias: nil,
                scales: catS,
                biases: catB,
                groupSize: first.groupSize,
                bits: first.bits,
                mode: first.mode
            )
            var slices: [Linear] = []
            var offset = 0
            for q in quantized {
                let rows = q.weight.dim(0)
                let end = offset + rows
                slices.append(
                    QuantizedLinear(
                        weight: catW[offset..<end],
                        bias: nil,
                        scales: catS[offset..<end],
                        biases: catB.map { $0[offset..<end] },
                        groupSize: first.groupSize,
                        bits: first.bits,
                        mode: first.mode
                    )
                )
                offset = end
            }
            return (fused, slices)
        }
        guard linears.allSatisfy({ !($0 is QuantizedLinear) }) else { return nil }
        let catW = concatenated(linears.map(\.weight), axis: 0)
        eval(catW)
        let fused = Linear(weight: catW, bias: nil)
        var slices: [Linear] = []
        var offset = 0
        for linear in linears {
            let rows = linear.weight.dim(0)
            let end = offset + rows
            slices.append(Linear(weight: catW[offset..<end], bias: nil))
            offset = end
        }
        return (fused, slices)
    }
}

/// Fused Metal kernels and compiled elementwise graphs for hot Qwen4-Exp operations.
enum Qwen4ExpKernels {
    /// Grouped RMSNorm in one dispatch: normalizes each group of `GROUP_SIZE` values in
    /// float32, multiplies by the precomputed float32 scale (`1 + weight`), and writes `T`.
    static let groupedRMSNorm = MLXFast.metalKernel(
        name: "qwen4_grouped_rmsnorm",
        inputNames: ["x", "scale", "eps"],
        outputNames: ["out"],
        source: """
            uint tid = thread_position_in_threadgroup.x;
            uint rg = threadgroup_position_in_grid.y;
            uint row = rg / uint(NUM_GROUPS);
            uint grp = rg % uint(NUM_GROUPS);
            size_t base = size_t(row) * size_t(NUM_GROUPS * GROUP_SIZE) + size_t(grp * GROUP_SIZE);
            uint scale_base = grp * uint(GROUP_SIZE);
            float sum_sq = 0.0f;
            for (uint i = tid; i < uint(GROUP_SIZE); i += 256) {
                float v = float(x[base + i]);
                sum_sq += v * v;
            }
            sum_sq = simd_sum(sum_sq);
            threadgroup float shared[8];
            if ((tid & 31) == 0) { shared[tid >> 5] = sum_sq; }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (tid < 32) {
                float s = (tid < 8) ? shared[tid] : 0.0f;
                s = simd_sum(s);
                if (tid == 0) { shared[0] = metal::rsqrt(s / float(GROUP_SIZE) + eps[0]); }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float inv_rms = shared[0];
            for (uint i = tid; i < uint(GROUP_SIZE); i += 256) {
                out[base + i] = T(float(x[base + i]) * inv_rms * scale[scale_base + i]);
            }
            """
    )

    /// Fuses `sigmoid(mix_logits)` * `normalized` averaged across `S` hyper-connection streams.
    static let hcMixMean = compile(shapeless: true) { (mixLogits: MLXArray, normalized: MLXArray) -> MLXArray in
        (sigmoid(mixLogits) * normalized).mean(axis: -2)
    }

    /// Fuses `streams + branch * (2 * sigmoid(inject_logits / S))` across all `S` streams.
    static let hcWrite = MLXFast.metalKernel(
        name: "qwen4_hc_write",
        inputNames: ["streams", "branch", "inject_logits"],
        outputNames: ["out"],
        source: """
            uint h = thread_position_in_grid.x;
            uint row = thread_position_in_grid.y;
            if (h >= uint(H)) return;
            float b = float(branch[size_t(row) * size_t(H) + size_t(h)]);
            size_t s_base = size_t(row) * size_t(S * H) + size_t(h);
            size_t w_base = size_t(row) * size_t(S);
            for (int s = 0; s < S; ++s) {
                float logit = float(inject_logits[w_base + size_t(s)]) * (1.0f / float(S));
                float w = 2.0f / (1.0f + metal::exp(-logit));
                size_t idx = s_base + size_t(s * H);
                out[idx] = T(float(streams[idx]) + b * w);
            }
            """
    )

    /// Single-token depthwise Conv1d + SiLU + state shift for `Qwen4ExpGatedDeltaNet`.
    static let conv1dSiluStep = MLXFast.metalKernel(
        name: "qwen4_conv1d_silu_step",
        inputNames: ["state", "qkv", "weight"],
        outputNames: ["out", "new_state"],
        source: """
            uint c = thread_position_in_grid.x;
            if (c >= uint(C)) return;
            float acc = 0.0f;
            for (int k = 0; k < K - 1; ++k) {
                T v = state[size_t(k) * size_t(C) + size_t(c)];
                acc += float(v) * float(weight[size_t(c) * size_t(K) + size_t(k)]);
                if (k > 0) {
                    new_state[size_t(k - 1) * size_t(C) + size_t(c)] = v;
                }
            }
            T cur = qkv[size_t(c)];
            acc += float(cur) * float(weight[size_t(c) * size_t(K) + size_t(K - 1)]);
            new_state[size_t(K - 2) * size_t(C) + size_t(c)] = cur;
            float y = float(T(acc));
            out[size_t(c)] = T(y / (1.0f + metal::exp(-y)));
            """
    )

    static let siluDiv = compile(shapeless: true) { (x: MLXArray, divisor: MLXArray) -> MLXArray in
        silu(x / divisor)
    }

    static let siluMul = compile(shapeless: true) { (gate: MLXArray, up: MLXArray) -> MLXArray in
        silu(gate) * up
    }

    static let sigmoidMul = compile(shapeless: true) { (x: MLXArray, gate: MLXArray) -> MLXArray in
        x * sigmoid(gate)
    }

    static let moeCombine = compile(shapeless: true) {
        (routedExperts: MLXArray, scores: MLXArray, sharedGate: MLXArray, sharedOut: MLXArray) -> MLXArray in
        let routed = (routedExperts * scores.expandedDimensions(axis: -1)).sum(axis: -2)
        return routed + sigmoid(sharedGate) * sharedOut
    }

    static let l2Norm = compile(shapeless: true) { (x: MLXArray) -> MLXArray in
        x * rsqrt((x * x).sum(axis: -1, keepDims: true) + 1e-6)
    }

    static let l2NormScaled = compile(shapeless: true) { (x: MLXArray, scale: MLXArray) -> MLXArray in
        x * rsqrt((x * x).sum(axis: -1, keepDims: true) + 1e-6) * scale
    }

    static let rmsNormGatedSigmoid = compile(shapeless: true) {
        (x: MLXArray, weight: MLXArray, gate: MLXArray) -> MLXArray in
        let n = MLXFast.rmsNorm(x, weight: weight, eps: 1e-6).asType(.float32)
        return (n * sigmoid(gate.asType(.float32))).asType(x.dtype)
    }

    static let rmsNormGatedSilu = compile(shapeless: true) {
        (x: MLXArray, weight: MLXArray, gate: MLXArray) -> MLXArray in
        let n = MLXFast.rmsNorm(x, weight: weight, eps: 1e-6).asType(.float32)
        return (n * silu(gate.asType(.float32))).asType(x.dtype)
    }
}

// MARK: - Normalization

/// RMSNorm whose weight is stored as an offset from 1.
///
/// With `groupSize`, the input is normalized in groups of that many values along its last
/// axis, each with its own stretch of the weight; that is how the `hc_count` copies of the
/// residual stream are normalized separately.
final class Qwen4ExpRMSNorm: Module {
    let weight: MLXArray
    let eps: Float
    let groupSize: Int?
    private let epsArray: Qwen4ExpDerivedBox<MLXArray> = Qwen4ExpDerivedBox()
    private let cachedScale: Qwen4ExpDerivedBox<MLXArray> = Qwen4ExpDerivedBox()

    init(dimensions: Int, groupSize: Int? = nil, eps: Float) {
        self.weight = MLXArray.zeros([dimensions])
        self.eps = eps
        self.groupSize = groupSize
        super.init()
    }

    /// Precomputes `1 + weight.asType(.float32)` once after weights are loaded.
    func prepare() {
        let scale = 1 + weight.asType(.float32)
        let epsArr = MLXArray([eps], [1])
        eval(scale, epsArr)
        cachedScale.value = scale
        epsArray.value = epsArr
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let scale = cachedScale.value ?? (1 + weight.asType(.float32))
        guard let groupSize else {
            return MLXFast.rmsNorm(x, weight: scale, eps: eps).asType(x.dtype)
        }
        let lastDim = x.dim(-1)
        let numGroups = lastDim / groupSize
        let rows = x.size / lastDim
        let epsArr = epsArray.value ?? MLXArray([eps], [1])
        let out = Qwen4ExpKernels.groupedRMSNorm(
            [x.reshaped(rows, lastDim), scale, epsArr],
            template: [("T", x.dtype), ("GROUP_SIZE", groupSize), ("NUM_GROUPS", numGroups)],
            grid: (256, rows * numGroups, 1),
            threadGroup: (256, 1, 1),
            outputShapes: [[rows, lastDim]],
            outputDTypes: [x.dtype]
        )[0]
        return out.reshaped(x.shape)
    }
}

/// The output norm of a linear-attention layer: RMSNorm, then a gate.
final class Qwen4ExpRMSNormGated: Module {
    let weight: MLXArray
    let eps: Float
    let usesSigmoid: Bool

    init(dimensions: Int, eps: Float, gateType: String) {
        self.weight = MLXArray.ones([dimensions])
        self.eps = eps
        self.usesSigmoid = gateType == "sigmoid"
        super.init()
    }

    func callAsFunction(_ x: MLXArray, gate: MLXArray) -> MLXArray {
        if eps == 1e-6 {
            return usesSigmoid
                ? Qwen4ExpKernels.rmsNormGatedSigmoid(x, weight, gate)
                : Qwen4ExpKernels.rmsNormGatedSilu(x, weight, gate)
        }
        let normalized = MLXFast.rmsNorm(x, weight: weight, eps: eps).asType(.float32)
        let gate = gate.asType(.float32)
        return (normalized * (usesSigmoid ? sigmoid(gate) : silu(gate))).asType(x.dtype)
    }
}

// MARK: - Rotary positions

/// Rotary position encoding over the first `dimensions` values of each vector, pairing
/// value `i` with value `i + dimensions / 2`. The rest pass through unchanged.
///
/// The model's positions have three planes (time, height, width), which differ for the
/// tokens of an image, and each frequency reads one of them (`Qwen4ExpPositions.planes`).
/// For text all three are the same number, which allows using `MLXFast.RoPE` directly.
struct Qwen4ExpRotary {
    let dimensions: Int
    let base: Float
    let inverseFrequencies: MLXArray
    /// The plane each frequency reads its position from.
    let planes: MLXArray

    init(dimensions: Int, base: Float, sections: [Int]) {
        self.dimensions = dimensions
        self.base = base
        let exponents = MLXArray(stride(from: 0, to: dimensions, by: 2).map { Float($0) / Float(dimensions) })
        inverseFrequencies = 1 / pow(MLXArray(base), exponents)
        planes = MLXArray(
            Qwen4ExpPositions.planes(sections: sections, frequencies: exponents.size).map { Int32($0) }
        )
        eval(inverseFrequencies, planes)
    }

    /// Fast sequential text-only rotary path via fused `MLXFast.RoPE`.
    func applySequential(_ x: MLXArray, offset: Int) -> MLXArray {
        MLXFast.RoPE(x, dimensions: dimensions, traditional: false, base: base, scale: 1.0, offset: offset)
    }

    /// - Parameters:
    ///   - x: `[batch, heads, length, width]`.
    ///   - positions: The position of each of the `length` vectors: `[length]`, or
    ///     `[3, length]` when the planes are given apart.
    func callAsFunction(_ x: MLXArray, positions: MLXArray) -> MLXArray {
        let angles =
            if positions.ndim == 2 {
                // One row per frequency, from the plane it reads: `[length, frequencies]`.
                take(positions.asType(.float32), planes, axis: 0).transposed() * inverseFrequencies
            } else {
                positions.asType(.float32).expandedDimensions(axis: -1) * inverseFrequencies
            }
        let doubled = concatenated([angles, angles], axis: -1)
        let cosines = cos(doubled).asType(x.dtype)
        let sines = sin(doubled).asType(x.dtype)
        let rotating = x[.ellipsis, ..<dimensions]
        let half = dimensions / 2
        let swapped = concatenated([-rotating[.ellipsis, half...], rotating[.ellipsis, ..<half]], axis: -1)
        let rotated = rotating * cosines + swapped * sines
        guard x.dim(-1) > dimensions else { return rotated }
        return concatenated([rotated, x[.ellipsis, dimensions...]], axis: -1)
    }
}

// MARK: - Hyper-connections

/// The mixer in front of a block: reads the `hc_count` copies of the residual stream into
/// one block input, and (except for the model's last mixer) says how strongly the block's
/// output is written back to each copy.
final class Qwen4ExpGatedResidual: Module {
    let streamCount: Int
    let hiddenSize: Int
    let mixRank: Int
    private let streamCountArray = Qwen4ExpDerivedBox<MLXArray>()
    private let fusedDownInject = Qwen4ExpDerivedBox<Linear>()

    @ModuleInfo(key: "hc_norm") var norm: Qwen4ExpRMSNorm
    @ModuleInfo(key: "input_mix_weight_down") var mixDown: Linear
    @ModuleInfo(key: "input_mix_weight_up") var mixUp: Linear
    @ModuleInfo(key: "block_inject_weight") var inject: Linear?

    init(_ config: Qwen4ExpConfiguration, writesBack: Bool = true) {
        streamCount = config.streamCount
        hiddenSize = config.hiddenSize
        mixRank = config.streamMixRank
        let width = config.streamCount * config.hiddenSize
        _norm.wrappedValue = Qwen4ExpRMSNorm(dimensions: width, groupSize: config.hiddenSize, eps: config.rmsNormEps)
        _mixDown.wrappedValue = Linear(width, config.streamMixRank, bias: false)
        _mixUp.wrappedValue = Linear(config.streamMixRank, width, bias: false)
        if writesBack {
            _inject.wrappedValue = Linear(width, config.streamCount, bias: false)
        }
        super.init()
    }

    func prepare() {
        norm.prepare()
        let count = MLXArray(Float(streamCount))
        eval(count)
        streamCountArray.value = count
        guard let inject, let (fused, slices) = Qwen4ExpLinearFusion.fuse([mixDown, inject]) else { return }
        fusedDownInject.value = fused
        _ = try? update(
            modules: ModuleChildren(values: [
                "input_mix_weight_down": .value(slices[0]),
                "block_inject_weight": .value(slices[1]),
            ]),
            verify: []
        )
    }

    /// - Parameter streams: `[batch, length, hc_count * hidden]`.
    /// - Returns: The block's input, `[batch, length, hidden]`, and the raw write-back
    ///   logits per copy, `[batch, length, hc_count]` (consumed by `write(_:to:logits:)`).
    func callAsFunction(_ streams: MLXArray) -> (input: MLXArray, writeWeights: MLXArray?) {
        let normalized = norm(streams)
        let downOut: MLXArray
        let injectLogits: MLXArray?
        if let fused = fusedDownInject.value {
            let both = fused(normalized)
            downOut = both[.ellipsis, ..<mixRank]
            injectLogits = both[.ellipsis, mixRank...]
        } else {
            downOut = mixDown(normalized)
            injectLogits = inject.map { $0(normalized) }
        }
        let divisor = streamCountArray.value ?? MLXArray(Float(streamCount))
        let mixLogits = mixUp(Qwen4ExpKernels.siluDiv(downOut, divisor.asType(downOut.dtype)))
        let split = Array(streams.shape.dropLast()) + [streamCount, hiddenSize]
        let input = Qwen4ExpKernels.hcMixMean(mixLogits.reshaped(split), normalized.reshaped(split))
        return (input, injectLogits)
    }

    /// Adds a block's output to every copy of the stream, applying `2 * sigmoid(logits / S)`.
    static func write(_ branch: MLXArray, to streams: MLXArray, weights injectLogits: MLXArray) -> MLXArray {
        let hiddenSize = branch.dim(-1)
        let streamCount = streams.dim(-1) / hiddenSize
        let rows = branch.size / hiddenSize
        let outFlat = Qwen4ExpKernels.hcWrite(
            [
                streams.reshaped(rows, streamCount * hiddenSize),
                branch.reshaped(rows, hiddenSize),
                injectLogits.reshaped(rows, streamCount),
            ],
            template: [("T", streams.dtype), ("S", streamCount), ("H", hiddenSize)],
            grid: (hiddenSize, rows, 1),
            threadGroup: (min(hiddenSize, 256), 1, 1),
            outputShapes: [[rows, streamCount * hiddenSize]],
            outputDTypes: [streams.dtype]
        )[0]
        return outFlat.reshaped(streams.shape)
    }
}

// MARK: - Linear attention

/// A Gated DeltaNet layer: attention replaced by a recurrent state of fixed size.
///
/// The same layer as Qwen3.5's, with the keys and queries normalized by L2 norm and a
/// sigmoid output gate. Cache slot 0 is the convolution's last inputs, slot 1 the state.
final class Qwen4ExpGatedDeltaNet: Module {
    let valueHeads: Int
    let keyHeads: Int
    let keyHeadDim: Int
    let valueHeadDim: Int
    let keyDim: Int
    let valueDim: Int
    let convKernel: Int
    let convDim: Int
    private let qScaleArray: Qwen4ExpDerivedBox<MLXArray> = Qwen4ExpDerivedBox()
    private let fusedInProj = Qwen4ExpDerivedBox<Linear>()

    @ModuleInfo(key: "conv1d") var conv1d: Conv1d
    @ModuleInfo(key: "in_proj_qkv") var inProjQKV: Linear
    @ModuleInfo(key: "in_proj_z") var inProjZ: Linear
    @ModuleInfo(key: "in_proj_b") var inProjB: Linear
    @ModuleInfo(key: "in_proj_a") var inProjA: Linear
    @ParameterInfo(key: "dt_bias") var dtBias: MLXArray
    @ParameterInfo(key: "A_log") var aLog: MLXArray
    @ModuleInfo(key: "norm") var norm: Qwen4ExpRMSNormGated
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(_ config: Qwen4ExpConfiguration) {
        valueHeads = config.linearValueHeads
        keyHeads = config.linearKeyHeads
        keyHeadDim = config.linearKeyHeadDim
        valueHeadDim = config.linearValueHeadDim
        keyDim = keyHeadDim * keyHeads
        valueDim = valueHeadDim * valueHeads
        convKernel = config.linearConvKernel
        convDim = keyDim * 2 + valueDim

        _conv1d.wrappedValue = Conv1d(
            inputChannels: convDim,
            outputChannels: convDim,
            kernelSize: convKernel,
            stride: 1,
            padding: 0,
            dilation: 1,
            groups: convDim,
            bias: false
        )
        _inProjQKV.wrappedValue = Linear(config.hiddenSize, convDim, bias: false)
        _inProjZ.wrappedValue = Linear(config.hiddenSize, valueDim, bias: false)
        _inProjB.wrappedValue = Linear(config.hiddenSize, valueHeads, bias: false)
        _inProjA.wrappedValue = Linear(config.hiddenSize, valueHeads, bias: false)
        _dtBias.wrappedValue = MLXArray.ones([valueHeads])
        _aLog.wrappedValue = MLXArray.zeros([valueHeads])
        _norm.wrappedValue = Qwen4ExpRMSNormGated(
            dimensions: valueHeadDim,
            eps: config.rmsNormEps,
            gateType: config.outputGateType
        )
        _outProj.wrappedValue = Linear(valueDim, config.hiddenSize, bias: false)
        super.init()
    }

    func prepare() {
        let scale = MLXArray(Foundation.pow(Float(keyHeadDim), -0.5))
        eval(scale)
        qScaleArray.value = scale
        if let (fused, slices) = Qwen4ExpLinearFusion.fuse([inProjQKV, inProjZ, inProjB, inProjA]) {
            fusedInProj.value = fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "in_proj_qkv": .value(slices[0]),
                    "in_proj_z": .value(slices[1]),
                    "in_proj_b": .value(slices[2]),
                    "in_proj_a": .value(slices[3]),
                ]),
                verify: []
            )
        }
    }

    func callAsFunction(
        _ x: MLXArray,
        cache: ArraysCache?,
        rollback: Qwen4ExpVerifyRollback? = nil,
        layerIndex: Int = 0
    ) -> MLXArray {
        let batch = x.dim(0)
        let length = x.dim(1)
        let qkv: MLXArray
        let z: MLXArray
        let b: MLXArray
        let a: MLXArray
        if let fused = fusedInProj.value {
            let all = fused(x)
            let zEnd = convDim + valueDim
            let bEnd = zEnd + valueHeads
            qkv = all[.ellipsis, ..<convDim]
            z = all[.ellipsis, convDim..<zEnd].reshaped(batch, length, valueHeads, valueHeadDim)
            b = all[.ellipsis, zEnd..<bEnd]
            a = all[.ellipsis, bEnd...]
        } else {
            qkv = inProjQKV(x)
            z = inProjZ(x).reshaped(batch, length, valueHeads, valueHeadDim)
            b = inProjB(x)
            a = inProjA(x)
        }

        let convOut: MLXArray
        var savedConvInput: MLXArray?
        if rollback == nil, batch == 1, length == 1, convKernel >= 2, conv1d.bias == nil,
            let existingState = cache?[0]
        {
            let stepOutputs = Qwen4ExpKernels.conv1dSiluStep(
                [existingState, qkv.reshaped(convDim), conv1d.weight],
                template: [("T", qkv.dtype), ("C", convDim), ("K", convKernel)],
                grid: (convDim, 1, 1),
                threadGroup: (min(convDim, 256), 1, 1),
                outputShapes: [[1, 1, convDim], [1, convKernel - 1, convDim]],
                outputDTypes: [qkv.dtype, qkv.dtype]
            )
            convOut = stepOutputs[0]
            cache?[0] = stepOutputs[1]
        } else {
            let convState = cache?[0] ?? MLXArray.zeros([batch, convKernel - 1, convDim], dtype: qkv.dtype)
            let convInput = concatenated([convState, qkv], axis: 1)
            savedConvInput = convInput
            cache?[0] = convInput[0..., (-(convKernel - 1))..., 0...]
            convOut = silu(conv1d(convInput))
        }

        let parts = MLX.split(convOut, indices: [keyDim, 2 * keyDim], axis: -1)
        var q = parts[0].reshaped(batch, length, keyHeads, keyHeadDim)
        var k = parts[1].reshaped(batch, length, keyHeads, keyHeadDim)
        let v = parts[2].reshaped(batch, length, valueHeads, valueHeadDim)
        let qScale = qScaleArray.value ?? MLXArray(Foundation.pow(Float(keyHeadDim), -0.5))
        q = Qwen4ExpKernels.l2NormScaled(q, qScale.asType(q.dtype))
        k = Qwen4ExpKernels.l2Norm(k)

        let initialSSMState = cache?[1]
        let (out, state) = gatedDeltaUpdate(
            q: q,
            k: k,
            v: v,
            a: a,
            b: b,
            aLog: aLog,
            dtBias: dtBias,
            state: initialSSMState,
            mask: nil,
            useKernel: !training
        )
        if let rollback, let savedConvInput {
            rollback.recordDeltaNet(
                layerIndex: layerIndex,
                convInput: savedConvInput,
                convKernel: convKernel,
                initialSSMState: initialSSMState,
                q: q,
                k: k,
                v: v,
                a: a,
                b: b,
                aLog: aLog,
                dtBias: dtBias,
                useKernel: !training
            )
        }
        cache?[1] = state
        return outProj(norm(out, gate: z).reshaped(batch, length, -1))
    }
}

// MARK: - Sparse attention

/// What `Qwen4ExpSparseIndexer` returns to `Qwen4ExpAttention`.
enum Qwen4ExpSparseSelection {
    /// Prefill (`length > 8`) or `batch > 1`: boolean mask `[batch, 1, length, keyCount]`.
    case mask(MLXArray)
    /// Single-token decode (`batch == 1, length == 1`): winning complete-block indices
    /// `[blocksKept]`. The attention layer gathers only those blocks plus any
    /// unfinished tail block and runs unmasked SDPA.
    case blocks(winners: MLXArray, blockCount: Int, blockSize: Int)
    /// Small multi-token verify (`batch == 1, 2 <= length <= 8`) once already sparse:
    /// per-query winning block indices `[length, blocksKept]`.
    case multiBlocks(winners: MLXArray, blockCount: Int, blockSize: Int, past: Int)
}

/// Chooses which earlier tokens each query attends to, once there are too many for all.
///
/// Every token gets a small "index key". Keys are averaged in blocks of
/// `indexer_compress_ratio` tokens; a query scores every complete block before it and
/// keeps the best `indexer_budget / indexer_compress_ratio`, along with the unfinished
/// block it belongs to. While there are no more complete blocks than that, nothing is
/// left out and there is no mask.
///
/// The cache keeps a step-allocated `float32` buffer of averaged keys of complete blocks
/// (slot 0) and the keys of the tokens after the last complete block (slot 1), so a
/// response costs the same per token however long the conversation is.
final class Qwen4ExpSparseIndexer: Module {
    private static let blockCapacityStep = 256

    let heads: Int
    let headDim: Int
    let blockSize: Int
    let blocksKept: Int

    @ModuleInfo(key: "index_qk_proj") var projection: Linear
    @ModuleInfo(key: "q_layernorm") var queryNorm: Qwen4ExpRMSNorm
    @ModuleInfo(key: "k_layernorm") var keyNorm: Qwen4ExpRMSNorm

    init(_ config: Qwen4ExpConfiguration) {
        heads = config.indexerHeads
        headDim = config.indexerHeadDim
        blockSize = config.indexerCompressRatio
        blocksKept = config.indexerBudget / config.indexerCompressRatio
        _projection.wrappedValue = Linear(config.hiddenSize, (heads + 1) * headDim, bias: false)
        _queryNorm.wrappedValue = Qwen4ExpRMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        _keyNorm.wrappedValue = Qwen4ExpRMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        super.init()
    }

    func prepare() {
        queryNorm.prepare()
        keyNorm.prepare()
    }

    func setProjection(_ slice: Linear) {
        _ = try? update(modules: ModuleChildren(values: ["index_qk_proj": .value(slice)]), verify: [])
    }

    /// - Parameters:
    ///   - x: The layer's input, `[batch, length, hidden]`.
    ///   - precomputedProjection: Optional `[batch, length, (heads + 1) * headDim]` from
    ///     `Qwen4ExpAttention`'s fused input projection.
    ///   - past: How many tokens the layer has already seen.
    ///   - positions: The tokens' positions on their three planes, `[3, length]`, when
    ///     they are not simply the tokens' indices: in and after an image.
    /// - Returns: Which of the `past + length` tokens each query may attend to, or `nil`
    ///   when it is all that came before.
    func callAsFunction(
        _ x: MLXArray,
        precomputedProjection: MLXArray? = nil,
        cache: ArraysCache?,
        past: Int,
        positions: MLXArray?,
        rotary: Qwen4ExpRotary,
        rollback: Qwen4ExpVerifyRollback? = nil,
        layerIndex: Int = 0
    ) -> Qwen4ExpSparseSelection? {
        let batch = x.dim(0)
        let length = x.dim(1)
        let projected = (precomputedProjection ?? projection(x)).reshaped(batch, length, heads + 1, headDim)
        let newKeys = projected[0..., 0..., heads, 0...]

        // Fold the new tokens' keys into complete blocks.
        let waiting = cache?[1]
        let savedWaitingLen = waiting?.dim(1) ?? 0
        let pending = waiting.map { concatenated([$0, newKeys], axis: 1) } ?? newKeys
        let blocksBefore = past / blockSize
        let newBlocks = pending.dim(1) / blockSize
        let totalBlocks = blocksBefore + newBlocks
        // With positions given, the positions of the tokens not yet in a block are kept
        // beside their keys (slot 2). Tokens that were waiting from before there was an
        // image have their indices for positions.
        let pendingPositions = positions.map { positions in
            guard let waiting else { return positions }
            let count = waiting.dim(1)
            let earlier = cache?[2] ?? Qwen4ExpModel.textPositions(from: past - count, count: count)
            return concatenated([earlier, positions], axis: 1)
        }
        if let rollback {
            rollback.recordFullAttention(
                layerIndex: layerIndex,
                pastBefore: past,
                blockSize: blockSize,
                pendingKeys: pending,
                savedWaitingLen: savedWaitingLen,
                pendingPositions: pendingPositions
            )
        }
        var blockBuffer = cache?[0]
        if newBlocks > 0 {
            let complete = pending[0..., ..<(newBlocks * blockSize), 0...]
                .reshaped(batch, newBlocks, blockSize, headDim)
            var pooled = keyNorm(complete.asType(.float32).mean(axis: -2).asType(newKeys.dtype))
            // A block has the position of its first token.
            let blockPositions =
                if let pendingPositions {
                    take(
                        pendingPositions,
                        MLXArray(stride(from: 0, to: newBlocks * blockSize, by: blockSize).map { Int32($0) }),
                        axis: 1
                    )
                } else {
                    MLXArray(
                        stride(
                            from: blocksBefore * blockSize,
                            to: totalBlocks * blockSize,
                            by: blockSize
                        )
                        .map { Int32($0) }
                    )
                }
            pooled = rotary(pooled.expandedDimensions(axis: 1), positions: blockPositions)
                .squeezed(axis: 1)
                .asType(.float32)
            if cache != nil {
                if blockBuffer == nil || totalBlocks > blockBuffer!.dim(1) {
                    let step = Self.blockCapacityStep
                    let newCapacity = ((totalBlocks + step - 1) / step) * step
                    if let existing = blockBuffer {
                        let extra = MLXArray.zeros([batch, newCapacity - existing.dim(1), headDim], dtype: .float32)
                        blockBuffer = concatenated([existing, extra], axis: 1)
                    } else {
                        blockBuffer = MLXArray.zeros([batch, newCapacity, headDim], dtype: .float32)
                    }
                }
                blockBuffer![0..., blocksBefore..<totalBlocks, 0...] = pooled
            } else {
                blockBuffer = pooled
            }
        }
        if let cache {
            cache[0] = blockBuffer
            let remainder = pending[0..., (newBlocks * blockSize)..., 0...]
            cache[1] = remainder.dim(1) > 0 ? remainder : nil
            cache[2] =
                remainder.dim(1) > 0 ? pendingPositions.map { $0[0..., (newBlocks * blockSize)...] } : nil
        }

        let keyCount = past + length
        let blockCount = keyCount / blockSize
        guard blockCount > blocksKept, let blockBuffer else { return nil }

        let activeBlocks = blockBuffer[0..., ..<blockCount, 0...]
        var queries = queryNorm(projected[0..., 0..., ..<heads, 0...]).transposed(0, 2, 1, 3)
        if let positions {
            queries = rotary(queries, positions: positions)
        } else {
            queries = rotary.applySequential(queries, offset: past)
        }

        // Fast decode path: single 2D GEMM `[heads, headDim] @ [headDim, blockCount]` reads
        // the float32 block-key cache ONCE instead of 4x, then returns winning block indices
        // directly for sparse K/V gathering without materializing a `[1, 1, 1, keyCount]` mask.
        if length == 1, batch == 1 {
            let q2d = queries.asType(.float32).reshaped(heads, headDim)
            let k2d = activeBlocks[0]
            let scores = maximum(matmul(q2d, k2d.T), 0).sum(axis: 0)
            let winners = argPartition(scores, kth: blockCount - blocksKept, axis: -1)[
                (blockCount - blocksKept)...
            ]
            return .blocks(winners: winners, blockCount: blockCount, blockSize: blockSize)
        }

        // Fast multi-token sparse verify path (e.g. MTP speculative verify of 2..8 tokens):
        // single 2D GEMM `[length * heads, headDim] @ [headDim, blockCount]` reads the
        // block-key cache once, then gathers only winning blocks per query.
        if batch == 1, length <= 8, blocksBefore > blocksKept {
            let q2d = queries.asType(.float32).transposed(0, 2, 1, 3).reshaped(length * heads, headDim)
            let k2d = activeBlocks[0]
            let scores = maximum(matmul(q2d, k2d.T), 0).reshaped(length, heads, blockCount).sum(axis: 1)
            let minComplete = (past + 1) / blockSize
            if minComplete < blockCount {
                let negInf = MLXArray(-Float.infinity)
                for t in 0..<length {
                    let complete = (past + t + 1) / blockSize
                    if complete < blockCount {
                        scores[t, complete...] = negInf
                    }
                }
            }
            let winners = argPartition(scores, kth: blockCount - blocksKept, axis: -1)[
                0...,
                (blockCount - blocksKept)...
            ]
            return .multiBlocks(winners: winners, blockCount: blockCount, blockSize: blockSize, past: past)
        }

        // Scored in 32-bit floats (`activeBlocks` is already stored as float32).
        let blockKeys = activeBlocks.expandedDimensions(axis: 1).transposed(0, 1, 3, 2)
        var scores = maximum(queries.asType(.float32).matmul(blockKeys), 0).sum(axis: 1)
        scores = scores / Foundation.sqrt(Float(headDim))

        // What each query has behind it: `ends` tokens, of which `completeCounts` blocks.
        let ends = MLXArray(Int32(past + 1)..<Int32(keyCount + 1))
        let completeCounts = ends.floorDivide(Int32(blockSize))
        let blockIndices = MLXArray(Int32(0)..<Int32(blockCount))
        let isBehind =
            blockIndices.expandedDimensions(axes: [0, 1]) .< completeCounts.expandedDimensions(axes: [0, 2])
        scores = MLX.where(isBehind, scores, MLXArray(-Float.infinity))
        let winners = argPartition(scores, kth: blockCount - blocksKept, axis: -1)[
            .ellipsis,
            (blockCount - blocksKept)...
        ]
        let chosenBlocks = putAlong(
            MLXArray.zeros([batch, length, blockCount], dtype: .bool),
            winners,
            values: MLXArray(true),
            axis: -1
        )
        var chosen = repeated(chosenBlocks, count: blockSize, axis: -1)
        if blockCount * blockSize < keyCount {
            let tail = MLXArray.zeros([batch, length, keyCount - blockCount * blockSize], dtype: .bool)
            chosen = concatenated([chosen, tail], axis: -1)
        }

        let tokens = MLXArray(Int32(0)..<Int32(keyCount)).expandedDimensions(axes: [0, 1])
        let rowEnds = ends.expandedDimensions(axes: [0, 2])
        let isCausal = tokens .< rowEnds
        let inOwnBlock = (tokens .>= (completeCounts * Int32(blockSize)).expandedDimensions(axes: [0, 2])) .&& isCausal
        let isSparse = (completeCounts .> Int32(blocksKept)).expandedDimensions(axes: [0, 2])
        return .mask(MLX.where(isSparse, chosen .|| inOwnBlock, isCausal).expandedDimensions(axis: 1))
    }
}

/// A full-attention layer with a gated output and sparse selection of what it attends to.
///
/// Its cache is a `CacheList` of the keys and values (`KVCacheSimple`) and the indexer's
/// state (`ArraysCache` of two slots).
final class Qwen4ExpAttention: Module {
    let heads: Int
    let kvHeads: Int
    let headDim: Int
    let scale: Float
    let rotary: Qwen4ExpRotary
    private let fusedQKVIndexer = Qwen4ExpDerivedBox<Linear>()

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: Qwen4ExpRMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: Qwen4ExpRMSNorm
    @ModuleInfo(key: "indexer") var indexer: Qwen4ExpSparseIndexer

    init(_ config: Qwen4ExpConfiguration) {
        heads = config.attentionHeads
        kvHeads = config.kvHeads
        headDim = config.headDim
        scale = Foundation.pow(Float(config.headDim), -0.5)
        rotary = Qwen4ExpRotary(
            dimensions: config.rotaryDimensions,
            base: config.ropeTheta,
            sections: config.mropeSection
        )
        // The query projection is twice as wide: half is the queries, half the output gate.
        _qProj.wrappedValue = Linear(config.hiddenSize, heads * config.headDim * 2, bias: config.attentionBias)
        _kProj.wrappedValue = Linear(config.hiddenSize, kvHeads * config.headDim, bias: config.attentionBias)
        _vProj.wrappedValue = Linear(config.hiddenSize, kvHeads * config.headDim, bias: config.attentionBias)
        _oProj.wrappedValue = Linear(heads * config.headDim, config.hiddenSize, bias: config.attentionBias)
        _qNorm.wrappedValue = Qwen4ExpRMSNorm(dimensions: config.headDim, eps: config.rmsNormEps)
        _kNorm.wrappedValue = Qwen4ExpRMSNorm(dimensions: config.headDim, eps: config.rmsNormEps)
        _indexer.wrappedValue = Qwen4ExpSparseIndexer(config)
        super.init()
    }

    func prepare() {
        qNorm.prepare()
        kNorm.prepare()
        indexer.prepare()
        if let (fused, slices) = Qwen4ExpLinearFusion.fuse([qProj, kProj, vProj, indexer.projection]) {
            fusedQKVIndexer.value = fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "q_proj": .value(slices[0]),
                    "k_proj": .value(slices[1]),
                    "v_proj": .value(slices[2]),
                ]),
                verify: []
            )
            indexer.setProjection(slices[3])
        }
    }

    /// - Parameter positions: The tokens' positions on their three planes, `[3, length]`,
    ///   or `nil` when each is the token's index, as in a conversation with no image.
    func callAsFunction(
        _ x: MLXArray,
        positions explicit: MLXArray?,
        cache: CacheList?,
        rollback: Qwen4ExpVerifyRollback? = nil,
        layerIndex: Int = 0
    ) -> MLXArray {
        let batch = x.dim(0)
        let length = x.dim(1)
        let store = cache?[0]
        let past = store?.offset ?? 0

        let qRaw: MLXArray
        let kRaw: MLXArray
        let vRaw: MLXArray
        let idxRaw: MLXArray?
        if let fused = fusedQKVIndexer.value {
            let all = fused(x)
            let qDim = heads * headDim * 2
            let kvDim = kvHeads * headDim
            let kEnd = qDim + kvDim
            let vEnd = kEnd + kvDim
            qRaw = all[.ellipsis, ..<qDim]
            kRaw = all[.ellipsis, qDim..<kEnd]
            vRaw = all[.ellipsis, kEnd..<vEnd]
            idxRaw = all[.ellipsis, vEnd...]
        } else {
            qRaw = qProj(x)
            kRaw = kProj(x)
            vRaw = vProj(x)
            idxRaw = nil
        }

        let selection = indexer(
            x,
            precomputedProjection: idxRaw,
            cache: cache?[1] as? ArraysCache,
            past: past,
            positions: explicit,
            rotary: rotary,
            rollback: rollback,
            layerIndex: layerIndex
        )

        let projected = qRaw.reshaped(batch, length, heads, -1).split(parts: 2, axis: -1)
        let gate = projected[1].reshaped(batch, length, -1)
        let qNormed = qNorm(projected[0]).transposed(0, 2, 1, 3)
        let kNormed = kNorm(kRaw.reshaped(batch, length, kvHeads, -1)).transposed(0, 2, 1, 3)
        let queries: MLXArray
        var keys: MLXArray
        if let explicit {
            queries = rotary(qNormed, positions: explicit)
            keys = rotary(kNormed, positions: explicit)
        } else {
            queries = rotary.applySequential(qNormed, offset: past)
            keys = rotary.applySequential(kNormed, offset: past)
        }
        var values = vRaw.reshaped(batch, length, kvHeads, -1).transposed(0, 2, 1, 3)
        if let store {
            (keys, values) = store.update(keys: keys, values: values)
        }

        let attended: MLXArray
        switch selection {
        case nil:
            attended = MLXFast.scaledDotProductAttention(
                queries: queries,
                keys: keys,
                values: values,
                scale: scale,
                mask: length > 1 ? .causal : .none
            )
        case .mask(let mask):
            attended = MLXFast.scaledDotProductAttention(
                queries: queries,
                keys: keys,
                values: values,
                scale: scale,
                mask: .array(mask)
            )
        case .blocks(let winners, let blockCount, let blockSize):
            let completeTokens = blockCount * blockSize
            let winnerIndices = winners.reshaped(-1)
            let completeKeys = keys[0..., 0..., ..<completeTokens, 0...]
                .reshaped(batch, kvHeads, blockCount, blockSize, -1)
            let completeValues = values[0..., 0..., ..<completeTokens, 0...]
                .reshaped(batch, kvHeads, blockCount, blockSize, -1)
            var selectedKeys = take(completeKeys, winnerIndices, axis: 2)
                .reshaped(batch, kvHeads, winnerIndices.dim(0) * blockSize, -1)
            var selectedValues = take(completeValues, winnerIndices, axis: 2)
                .reshaped(batch, kvHeads, winnerIndices.dim(0) * blockSize, -1)
            if completeTokens < keys.dim(2) {
                selectedKeys = concatenated([selectedKeys, keys[0..., 0..., completeTokens..., 0...]], axis: 2)
                selectedValues = concatenated([selectedValues, values[0..., 0..., completeTokens..., 0...]], axis: 2)
            }
            attended = MLXFast.scaledDotProductAttention(
                queries: queries,
                keys: selectedKeys,
                values: selectedValues,
                scale: scale,
                mask: .none
            )
        case .multiBlocks(let winners, let blockCount, let blockSize, let pastBefore):
            let completeTokens = blockCount * blockSize
            let completeKeys = keys[0..., 0..., ..<completeTokens, 0...]
                .reshaped(batch, kvHeads, blockCount, blockSize, -1)
            let completeValues = values[0..., 0..., ..<completeTokens, 0...]
                .reshaped(batch, kvHeads, blockCount, blockSize, -1)
            let blocksPerQuery = winners.dim(1)
            let flatWinners = winners.reshaped(-1)
            let gatheredK = take(completeKeys, flatWinners, axis: 2)
                .reshaped(batch, kvHeads, length, blocksPerQuery * blockSize, -1)
            let gatheredV = take(completeValues, flatWinners, axis: 2)
                .reshaped(batch, kvHeads, length, blocksPerQuery * blockSize, -1)
            var outputs: [MLXArray] = []
            outputs.reserveCapacity(length)
            for t in 0..<length {
                var selK = gatheredK[0..., 0..., t, 0..., 0...]
                var selV = gatheredV[0..., 0..., t, 0..., 0...]
                let end = pastBefore + t + 1
                let ownStart = (end / blockSize) * blockSize
                if ownStart < end {
                    selK = concatenated([selK, keys[0..., 0..., ownStart..<end, 0...]], axis: 2)
                    selV = concatenated([selV, values[0..., 0..., ownStart..<end, 0...]], axis: 2)
                }
                outputs.append(
                    MLXFast.scaledDotProductAttention(
                        queries: queries[0..., 0..., t..<(t + 1), 0...],
                        keys: selK,
                        values: selV,
                        scale: scale,
                        mask: .none
                    )
                )
            }
            attended = concatenated(outputs, axis: 2)
        }
        let merged = attended.transposed(0, 2, 1, 3).reshaped(batch, length, -1)
        return oProj(Qwen4ExpKernels.sigmoidMul(merged, gate))
    }
}

// MARK: - Mixture of experts

final class Qwen4ExpMLP: Module, UnaryLayer {
    let hiddenDimensions: Int
    private let fusedGateUp = Qwen4ExpDerivedBox<Linear>()
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(dimensions: Int, hiddenDimensions: Int) {
        self.hiddenDimensions = hiddenDimensions
        _gateProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        _upProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        _downProj.wrappedValue = Linear(hiddenDimensions, dimensions, bias: false)
        super.init()
    }

    func prepare() {
        if let (fused, slices) = Qwen4ExpLinearFusion.fuse([gateProj, upProj]) {
            fusedGateUp.value = fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "gate_proj": .value(slices[0]),
                    "up_proj": .value(slices[1]),
                ]),
                verify: []
            )
        }
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        if let fused = fusedGateUp.value {
            let both = fused(x)
            return downProj(
                Qwen4ExpKernels.siluMul(
                    both[.ellipsis, ..<hiddenDimensions],
                    both[.ellipsis, hiddenDimensions...]
                )
            )
        }
        return downProj(Qwen4ExpKernels.siluMul(gateProj(x), upProj(x)))
    }
}

/// The feed-forward block: each token is routed to its best few of many small experts,
/// and one shared expert sees every token.
final class Qwen4ExpSparseMoeBlock: Module, UnaryLayer {
    let expertCount: Int
    let expertsPerToken: Int
    let normalizes: Bool
    private let fusedGates = Qwen4ExpDerivedBox<Linear>()

    @ModuleInfo(key: "gate") var gate: Linear
    @ModuleInfo(key: "switch_mlp") var switchMLP: SwitchGLU
    @ModuleInfo(key: "shared_expert") var sharedExpert: Qwen4ExpMLP
    @ModuleInfo(key: "shared_expert_gate") var sharedExpertGate: Linear

    init(_ config: Qwen4ExpConfiguration) {
        expertCount = config.expertCount
        expertsPerToken = config.expertsPerToken
        normalizes = config.normalizesTopExperts
        _gate.wrappedValue = Linear(config.hiddenSize, config.expertCount, bias: false)
        _switchMLP.wrappedValue = SwitchGLU(
            inputDims: config.hiddenSize,
            hiddenDims: config.expertIntermediateSize,
            numExperts: config.expertCount
        )
        _sharedExpert.wrappedValue = Qwen4ExpMLP(
            dimensions: config.hiddenSize,
            hiddenDimensions: config.sharedExpertIntermediateSize
        )
        _sharedExpertGate.wrappedValue = Linear(config.hiddenSize, 1, bias: false)
        super.init()
    }

    func prepare() {
        sharedExpert.prepare()
        if let (fused, slices) = Qwen4ExpLinearFusion.fuse([gate, sharedExpertGate]) {
            fusedGates.value = fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "gate": .value(slices[0]),
                    "shared_expert_gate": .value(slices[1]),
                ]),
                verify: []
            )
        }
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let routerLogits: MLXArray
        let sharedGateLogits: MLXArray
        if let fused = fusedGates.value {
            let both = fused(x)
            routerLogits = both[.ellipsis, ..<expertCount]
            sharedGateLogits = both[.ellipsis, expertCount...]
        } else {
            routerLogits = gate(x)
            sharedGateLogits = sharedExpertGate(x)
        }
        let gates = softmax(routerLogits, axis: -1, precise: true)
        let first = expertCount - expertsPerToken
        let chosen = stopGradient(argPartition(gates, kth: first, axis: -1)[.ellipsis, first...])
        var scores = takeAlong(gates, chosen, axis: -1)
        if normalizes {
            scores = scores / scores.sum(axis: -1, keepDims: true)
        }
        return Qwen4ExpKernels.moeCombine(switchMLP(x, chosen), scores, sharedGateLogits, sharedExpert(x))
    }
}

// MARK: - The n-gram embedding layer

/// Metal kernels and GPU-resident chunks for a Qwen4-Exp n-gram embedding table.
///
/// Kept in its own reference type (not a `Module`) so `Module.parameters()` does not treat
/// the table chunks as checkpoint parameters during `update(parameters:verify:[.all])`.
final class Qwen4ExpNGramGPUStorage: @unchecked Sendable {
    static let maxChunks = 4

    /// Computes exact `uint64_t` n-gram row indices on GPU, matching `Qwen4ExpNGramHasher`
    /// bit-for-bit without syncing tokens back to the CPU.
    private static let hashKernel = MLXFast.metalKernel(
        name: "qwen4_ngram_hash",
        inputNames: ["combined", "multipliers", "head_sizes", "head_offsets", "meta"],
        outputNames: ["rows"],
        source: """
            uint idx = thread_position_in_grid.x;
            uint total = uint(meta[2]);
            if (idx >= total) return;
            int eos_token = meta[0];
            int seq_len = meta[1];
            uint b = idx / uint(seq_len);
            uint p = idx % uint(seq_len);
            constexpr int C = N - 1;
            uint pos = p + uint(C);
            size_t row_base = size_t(b) * size_t(C + seq_len);
            uint64_t tok0 = uint64_t(int64_t(combined[row_base + size_t(pos)]));
            uint64_t mixed = tok0 * multipliers[0];
            bool cut_off = false;
            size_t out_base = size_t(idx) * size_t(H);
            for (int back = 1; back < N; ++back) {
                int src = int(pos) - back;
                int32_t raw = (src < 0) ? eos_token : combined[row_base + size_t(src)];
                if (src < 0 || raw == eos_token) { cut_off = true; }
                int32_t eff = cut_off ? eos_token : raw;
                mixed ^= uint64_t(int64_t(eff)) * multipliers[back];
                int first_head = (back - 1) * HPN;
                for (int h = 0; h < HPN; ++h) {
                    int hi = first_head + h;
                    rows[out_base + size_t(hi)] = uint32_t((mixed % head_sizes[hi]) + head_offsets[hi]);
                }
            }
            """
    )

    /// Gathers `M` rows across up to 4 contiguous table chunks in one GPU dispatch.
    private static let gatherKernel = MLXFast.metalKernel(
        name: "qwen4_ngram_gather4",
        inputNames: ["rows", "offsets", "w0", "w1", "w2", "w3", "count"],
        outputNames: ["out"],
        source: """
            uint col = thread_position_in_grid.x;
            uint i = thread_position_in_grid.y;
            if (col >= uint(COLS) || i >= count[0]) return;
            uint r = rows[i];
            T val;
            if (r >= offsets[3]) {
                val = w3[size_t(r - offsets[3]) * size_t(COLS) + size_t(col)];
            } else if (r >= offsets[2]) {
                val = w2[size_t(r - offsets[2]) * size_t(COLS) + size_t(col)];
            } else if (r >= offsets[1]) {
                val = w1[size_t(r - offsets[1]) * size_t(COLS) + size_t(col)];
            } else {
                val = w0[size_t(r) * size_t(COLS) + size_t(col)];
            }
            out[size_t(i) * size_t(COLS) + size_t(col)] = val;
            """
    )

    let layout: NGramTableReader.Layout
    let weightDType: DType
    let weightCols: Int
    let paramDType: DType?
    let paramCols: Int
    /// Four chunk start offsets (unused slots are `UInt32.max`).
    let chunkOffsets: MLXArray
    /// Always 4 entries (unused slots alias chunk 0).
    let weights: [MLXArray]
    let scales: [MLXArray]?
    let biases: [MLXArray]?

    init(loading reader: NGramTableReader) throws {
        layout = reader.layout
        weightDType = Qwen4ExpNGramTable.dtype(layout.weightDType)
        weightCols = layout.weightRowBytes / weightDType.size
        if let q = layout.quantization {
            let pType = Qwen4ExpNGramTable.dtype(q.parameterDType)
            paramDType = pType
            paramCols = q.parameterRowBytes / pType.size
        } else {
            paramDType = nil
            paramCols = 0
        }

        let count = reader.chunkCount(maxChunks: Self.maxChunks)
        var rawOffsets = [UInt32](repeating: UInt32.max, count: Self.maxChunks)
        var weightChunks: [MLXArray] = []
        var scaleChunks: [MLXArray] = []
        var biasChunks: [MLXArray] = []
        weightChunks.reserveCapacity(Self.maxChunks)

        for i in 0..<count {
            let chunk = try reader.chunk(at: i, of: count)
            rawOffsets[i] = UInt32(chunk.rowOffset)
            let w = MLXArray(chunk.rows.weight, [chunk.rows.count, weightCols], dtype: weightDType)
            if let pType = paramDType, let sData = chunk.rows.scales, let bData = chunk.rows.biases {
                let s = MLXArray(sData, [chunk.rows.count, paramCols], dtype: pType)
                let b = MLXArray(bData, [chunk.rows.count, paramCols], dtype: pType)
                eval(w, s, b)
                weightChunks.append(w)
                scaleChunks.append(s)
                biasChunks.append(b)
            } else {
                eval(w)
                weightChunks.append(w)
            }
        }
        while weightChunks.count < Self.maxChunks {
            weightChunks.append(weightChunks[0])
            if !scaleChunks.isEmpty {
                scaleChunks.append(scaleChunks[0])
                biasChunks.append(biasChunks[0])
            }
        }
        let offsetsArr = MLXArray(rawOffsets, [Self.maxChunks])
        eval(offsetsArr)
        chunkOffsets = offsetsArr
        weights = weightChunks
        scales = scaleChunks.isEmpty ? nil : scaleChunks
        biases = biasChunks.isEmpty ? nil : biasChunks
    }

    func gather(rows: MLXArray, rowCount: Int, weightScale: MLXArray) -> MLXArray {
        let countArr = MLXArray([UInt32(rowCount)])
        let gatheredW = Self.gatherKernel(
            [rows, chunkOffsets, weights[0], weights[1], weights[2], weights[3], countArr],
            template: [("T", weightDType), ("COLS", weightCols)],
            grid: (weightCols, rowCount, 1),
            threadGroup: (min(weightCols, 32), min(rowCount, 16), 1),
            outputShapes: [[rowCount, weightCols]],
            outputDTypes: [weightDType]
        )[0]
        var values = gatheredW
        if let q = layout.quantization, let pType = paramDType, let scales, let biases {
            let gatheredS = Self.gatherKernel(
                [rows, chunkOffsets, scales[0], scales[1], scales[2], scales[3], countArr],
                template: [("T", pType), ("COLS", paramCols)],
                grid: (paramCols, rowCount, 1),
                threadGroup: (min(paramCols, 32), min(rowCount, 16), 1),
                outputShapes: [[rowCount, paramCols]],
                outputDTypes: [pType]
            )[0]
            let gatheredB = Self.gatherKernel(
                [rows, chunkOffsets, biases[0], biases[1], biases[2], biases[3], countArr],
                template: [("T", pType), ("COLS", paramCols)],
                grid: (paramCols, rowCount, 1),
                threadGroup: (min(paramCols, 32), min(rowCount, 16), 1),
                outputShapes: [[rowCount, paramCols]],
                outputDTypes: [pType]
            )[0]
            values = dequantized(
                gatheredW,
                scales: gatheredS,
                biases: gatheredB,
                groupSize: q.groupSize,
                bits: q.bits
            )
        }
        return values.asType(weightScale.dtype) * weightScale
    }

    static func hashRows(
        combined: MLXArray,
        batch: Int,
        length: Int,
        hasher: Qwen4ExpNGramHasher,
        constants: Qwen4ExpHasherGPUConstants
    ) -> MLXArray {
        let total = batch * length
        let meta = MLXArray([Int32(hasher.eosToken), Int32(length), Int32(total)])
        return hashKernel(
            [combined, constants.multipliers, constants.headSizes, constants.headOffsets, meta],
            template: [
                ("N", hasher.ngramSize),
                ("H", hasher.headCount),
                ("HPN", hasher.headsPerNGram),
            ],
            grid: (total, 1, 1),
            threadGroup: (min(total, 64), 1, 1),
            outputShapes: [[total * hasher.headCount]],
            outputDTypes: [.uint32]
        )[0]
    }
}

/// GPU-resident hashing constants kept out of `Module.parameters()`.
struct Qwen4ExpHasherGPUConstants {
    let multipliers: MLXArray
    let headSizes: MLXArray
    let headOffsets: MLXArray

    init(_ hasher: Qwen4ExpNGramHasher) {
        multipliers = MLXArray(hasher.multipliers)
        headSizes = MLXArray(hasher.headSizes.map(UInt64.init))
        headOffsets = MLXArray(hasher.headOffsets.map(UInt64.init))
        eval(multipliers, headSizes, headOffsets)
    }
}

/// The n-gram table: gathered on GPU when loaded into memory, or read row by row from
/// disk when memory is tight.
final class Qwen4ExpNGramTable: Module {
    @ParameterInfo(key: "weight_scale") var weightScale: MLXArray
    private var reader: NGramTableReader?
    private var gpuStorage: Qwen4ExpNGramGPUStorage?

    var isResidentInMemory: Bool { gpuStorage != nil }

    init(reader: NGramTableReader) {
        self.reader = reader
        _weightScale.wrappedValue = MLXArray.ones([1])
        super.init()
    }

    /// Keep reading from disk if any chunk could not be mapped. Only release the file
    /// mappings once the whole table is ready for GPU lookups.
    func loadIntoMemory(
        using load: (NGramTableReader) throws -> Qwen4ExpNGramGPUStorage = Qwen4ExpNGramGPUStorage.init(loading:)
    ) {
        guard gpuStorage == nil, let reader, let storage = try? load(reader) else { return }
        gpuStorage = storage
        self.reader = nil
    }

    /// GPU-resident lookup using GPU-computed row indices, `[rowCount, width]`.
    func lookupGPU(rows: MLXArray, rowCount: Int) -> MLXArray? {
        gpuStorage?.gather(rows: rows, rowCount: rowCount, weightScale: weightScale)
    }

    /// The table's rows at `indices`, `[indices.count, width]`, read from disk.
    func callAsFunction(_ indices: [Int]) -> MLXArray {
        guard let reader else {
            preconditionFailure("SSD n-gram lookup called after moving table to GPU")
        }
        let rows = reader.rows(indices)
        let layout = reader.layout
        var values = MLXArray(
            rows.weight,
            [rows.count, layout.weightRowBytes / Self.dtype(layout.weightDType).size],
            dtype: Self.dtype(layout.weightDType)
        )
        if let quantization = layout.quantization, let scales = rows.scales, let biases = rows.biases {
            let dtype = Self.dtype(quantization.parameterDType)
            let shape = [rows.count, quantization.parameterRowBytes / dtype.size]
            values = dequantized(
                values,
                scales: MLXArray(scales, shape, dtype: dtype),
                biases: MLXArray(biases, shape, dtype: dtype),
                groupSize: quantization.groupSize,
                bits: quantization.bits
            )
        }
        return values.asType(weightScale.dtype) * weightScale
    }

    static func dtype(_ name: String) -> DType {
        switch name {
        case "F16": .float16
        case "BF16": .bfloat16
        case "U32": .uint32
        default: .float32
        }
    }
}

/// Holds the table under the name the checkpoint gives it, and the hashing that says
/// which rows a run of tokens needs.
final class Qwen4ExpNGramEmbedding: Module {
    let hasher: Qwen4ExpNGramHasher
    private let gpuConstants: Qwen4ExpHasherGPUConstants
    @ModuleInfo(key: "ngram_embedding") var table: Qwen4ExpNGramTable

    init(hasher: Qwen4ExpNGramHasher, reader: NGramTableReader) {
        self.hasher = hasher
        self.gpuConstants = Qwen4ExpHasherGPUConstants(hasher)
        _table.wrappedValue = Qwen4ExpNGramTable(reader: reader)
        super.init()
    }

    /// The embedding of each token's recent context, `[batch, length, ple_embed_dim]`.
    ///
    /// Cache slot 3 holds the last tokens seen, as the context of the next call.
    func callAsFunction(
        _ tokens: MLXArray,
        cache: ArraysCache?,
        rollback: Qwen4ExpVerifyRollback? = nil,
        layerIndex: Int = 0
    ) -> MLXArray {
        let batch = tokens.dim(0)
        let length = tokens.dim(1)
        let context = hasher.contextLength
        if table.isResidentInMemory {
            let tokensInt = tokens.asType(.int32)
            let previous =
                cache?[3]?.asType(.int32)
                ?? MLXArray.full([batch, context], values: MLXArray(Int32(hasher.eosToken)))
            let combined = concatenated([previous, tokensInt], axis: 1)
            rollback?.recordPLENgram(layerIndex: layerIndex, combinedTokens: combined, contextLength: context)
            cache?[3] = combined[0..., (-context)...]
            let rows = Qwen4ExpNGramGPUStorage.hashRows(
                combined: combined,
                batch: batch,
                length: length,
                hasher: hasher,
                constants: gpuConstants
            )
            let gathered = table.lookupGPU(rows: rows, rowCount: batch * length * hasher.headCount)!
            return gathered.reshaped(batch, length, -1)
        }
        let new = tokens.asType(.int32).asArray(Int32.self)
        let previous =
            cache?[3]?.asArray(Int32.self) ?? Array(repeating: Int32(hasher.eosToken), count: batch * context)
        if let rollback {
            let tokensInt = tokens.asType(.int32)
            let prevArr =
                cache?[3]?.asType(.int32)
                ?? MLXArray.full([batch, context], values: MLXArray(Int32(hasher.eosToken)))
            rollback.recordPLENgram(
                layerIndex: layerIndex,
                combinedTokens: concatenated([prevArr, tokensInt], axis: 1),
                contextLength: context
            )
        }

        var rows: [Int] = []
        var kept: [Int32] = []
        rows.reserveCapacity(batch * length * hasher.headCount)
        for row in 0..<batch {
            let history =
                previous[row * context..<(row + 1) * context].map(Int.init)
                + new[row * length..<(row + 1) * length].map(Int.init)
            rows += hasher.rows(history: history, count: length)
            kept += history.suffix(context).map(Int32.init)
        }
        cache?[3] = MLXArray(kept, [batch, context])
        return table(rows).reshaped(batch, length, -1)
    }
}

/// Adds an embedding of each token's recent context to the residual stream, gated by how
/// well it matches what the stream already holds, and smoothed over the last few tokens.
///
/// Cache slot 2 is the smoothing convolution's last inputs.
final class Qwen4ExpPLELayer: Module {
    let hiddenSize: Int
    let streamCount: Int
    let convStateLength: Int
    private let fusedKV = Qwen4ExpDerivedBox<Linear>()

    @ModuleInfo(key: "ple_embedding") var embedding: Qwen4ExpNGramEmbedding
    @ModuleInfo(key: "key_proj") var keyProj: Linear
    @ModuleInfo(key: "value_proj") var valueProj: Linear
    @ModuleInfo(key: "norm_key") var normKey: Qwen4ExpRMSNorm
    @ModuleInfo(key: "norm_query") var normQuery: Qwen4ExpRMSNorm
    @ModuleInfo(key: "norm_conv") var normConv: Qwen4ExpRMSNorm
    @ModuleInfo(key: "conv1d") var conv1d: Conv1d

    init(_ config: Qwen4ExpConfiguration, hasher: Qwen4ExpNGramHasher, reader: NGramTableReader) {
        hiddenSize = config.hiddenSize
        streamCount = config.streamCount
        let width = config.streamCount * config.hiddenSize
        convStateLength = (config.pleConvKernel - 1) * config.ngramSize
        _embedding.wrappedValue = Qwen4ExpNGramEmbedding(hasher: hasher, reader: reader)
        _keyProj.wrappedValue = Linear(config.pleEmbeddingSize, width, bias: false)
        _valueProj.wrappedValue = Linear(config.pleEmbeddingSize, config.hiddenSize, bias: false)
        let norm = { Qwen4ExpRMSNorm(dimensions: width, groupSize: config.hiddenSize, eps: config.rmsNormEps) }
        _normKey.wrappedValue = norm()
        _normQuery.wrappedValue = norm()
        _normConv.wrappedValue = norm()
        _conv1d.wrappedValue = Conv1d(
            inputChannels: width,
            outputChannels: width,
            kernelSize: config.pleConvKernel,
            stride: 1,
            padding: 0,
            dilation: config.ngramSize,
            groups: width,
            bias: false
        )
        super.init()
    }

    func prepare() {
        normKey.prepare()
        normQuery.prepare()
        normConv.prepare()
        if let (fused, slices) = Qwen4ExpLinearFusion.fuse([keyProj, valueProj]) {
            fusedKV.value = fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "key_proj": .value(slices[0]),
                    "value_proj": .value(slices[1]),
                ]),
                verify: []
            )
        }
    }

    func callAsFunction(
        _ streams: MLXArray,
        tokens: MLXArray,
        cache: ArraysCache?,
        rollback: Qwen4ExpVerifyRollback? = nil,
        layerIndex: Int = 0
    ) -> MLXArray {
        let split = Array(streams.shape.dropLast()) + [streamCount, hiddenSize]
        let embedded = embedding(tokens, cache: cache, rollback: rollback, layerIndex: layerIndex).asType(streams.dtype)
        let keyRaw: MLXArray
        let values: MLXArray
        if let fused = fusedKV.value {
            let both = fused(embedded)
            let keyWidth = streamCount * hiddenSize
            keyRaw = both[.ellipsis, ..<keyWidth]
            values = both[.ellipsis, keyWidth...]
        } else {
            keyRaw = keyProj(embedded)
            values = valueProj(embedded)
        }
        let keys = normKey(keyRaw).reshaped(split)
        let queries = normQuery(streams).reshaped(split)

        var gate = (keys * queries).sum(axis: -1, keepDims: true) / Foundation.sqrt(Float(hiddenSize))
        gate = sign(gate) * sqrt(maximum(abs(gate), MLXArray(1e-6).asType(gate.dtype)))
        let gated = (sigmoid(gate) * values.expandedDimensions(axis: -2)).reshaped(streams.shape)

        let normalized = normConv(gated)
        let state =
            cache?[2] ?? MLXArray.zeros([streams.dim(0), convStateLength, streams.dim(-1)], dtype: normalized.dtype)
        let convInput = concatenated([state, normalized], axis: 1)
        rollback?.recordPLEConv(layerIndex: layerIndex, convInput: convInput, convStateLength: convStateLength)
        cache?[2] = convInput[0..., (-convStateLength)..., 0...]
        return gated + silu(conv1d(convInput))
    }
}

// MARK: - The model

final class Qwen4ExpDecoderLayer: Module {
    let isLinear: Bool

    @ModuleInfo(key: "linear_attn") var linearAttention: Qwen4ExpGatedDeltaNet?
    @ModuleInfo(key: "self_attn") var attention: Qwen4ExpAttention?
    @ModuleInfo(key: "mlp") var mlp: Qwen4ExpSparseMoeBlock
    @ModuleInfo(key: "ple") var ple: Qwen4ExpPLELayer?
    @ModuleInfo(key: "attn_hyper_connection") var attentionMixer: Qwen4ExpGatedResidual
    @ModuleInfo(key: "mlp_hyper_connection") var mlpMixer: Qwen4ExpGatedResidual

    init(_ config: Qwen4ExpConfiguration, index: Int, ple: Qwen4ExpPLELayer?) {
        isLinear = config.isLinearLayer[index]
        if isLinear {
            _linearAttention.wrappedValue = Qwen4ExpGatedDeltaNet(config)
        } else {
            _attention.wrappedValue = Qwen4ExpAttention(config)
        }
        _mlp.wrappedValue = Qwen4ExpSparseMoeBlock(config)
        _ple.wrappedValue = ple
        _attentionMixer.wrappedValue = Qwen4ExpGatedResidual(config)
        _mlpMixer.wrappedValue = Qwen4ExpGatedResidual(config)
        super.init()
    }

    func prepare() {
        ple?.prepare()
        attentionMixer.prepare()
        linearAttention?.prepare()
        attention?.prepare()
        mlpMixer.prepare()
        mlp.prepare()
    }

    func callAsFunction(
        _ input: MLXArray,
        tokens: MLXArray,
        positions: MLXArray?,
        cache: KVCache?,
        rollback: Qwen4ExpVerifyRollback? = nil,
        layerIndex: Int = 0
    ) -> MLXArray {
        var streams = input
        if let ple {
            streams =
                streams
                + ple(streams, tokens: tokens, cache: cache as? ArraysCache, rollback: rollback, layerIndex: layerIndex)
        }
        let (attentionInput, attentionWeights) = attentionMixer(streams)
        let attended =
            if let linearAttention {
                linearAttention(
                    attentionInput,
                    cache: cache as? ArraysCache,
                    rollback: rollback,
                    layerIndex: layerIndex
                )
            } else {
                attention!(
                    attentionInput,
                    positions: positions,
                    cache: cache as? CacheList,
                    rollback: rollback,
                    layerIndex: layerIndex
                )
            }
        streams = Qwen4ExpGatedResidual.write(attended, to: streams, weights: attentionWeights!)
        let (mlpInput, mlpWeights) = mlpMixer(streams)
        return Qwen4ExpGatedResidual.write(mlp(mlpInput), to: streams, weights: mlpWeights!)
    }
}

final class Qwen4ExpBackbone: Module {
    let streamCount: Int
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    let layers: [Qwen4ExpDecoderLayer]
    @ModuleInfo(key: "hyper_connection_mixer") var outputMixer: Qwen4ExpGatedResidual

    init(_ config: Qwen4ExpConfiguration, directory: URL?) throws {
        streamCount = config.streamCount
        _embedTokens.wrappedValue = Embedding(embeddingCount: config.vocabularySize, dimensions: config.hiddenSize)
        layers = try (0..<config.layerCount).map { index in
            Qwen4ExpDecoderLayer(
                config,
                index: index,
                ple: try Self.pleLayer(config, layer: index, directory: directory)
            )
        }
        _outputMixer.wrappedValue = Qwen4ExpGatedResidual(config, writesBack: false)
        super.init()
    }

    /// The PLE layer of decoder layer `layer`, if the config gives it one.
    private static func pleLayer(
        _ config: Qwen4ExpConfiguration,
        layer: Int,
        directory: URL?
    ) throws -> Qwen4ExpPLELayer? {
        guard let pleIndex = config.pleLayerIDs.firstIndex(of: layer + 1), let eosToken = config.eosToken else {
            return nil
        }
        guard let directory else {
            throw InferenceError.loadFailed(detail: "the model's n-gram table needs its folder")
        }
        let hasher = Qwen4ExpNGramHasher(
            vocabularySize: config.vocabularySize,
            ngramSize: config.ngramSize,
            headsPerNGram: config.headsPerNGram,
            vocabularySizeBase: config.ngramVocabularySizeBase,
            divisor: config.ngramVocabularyDivisor,
            seed: config.seed,
            eosToken: eosToken,
            pleLayerIndex: pleIndex
        )
        let reader = try NGramTableReader(
            directory: directory,
            prefix: "language_model.model.layers.\(layer).ple.ple_embedding.ngram_embedding",
            rowCount: hasher.tableRows,
            width: config.pleEmbeddingSize / hasher.headCount,
            shardCount: config.ngramShardCount
        )
        return Qwen4ExpPLELayer(config, hasher: hasher, reader: reader)
    }

    /// - Parameters:
    ///   - embeddings: The tokens' embeddings, `[batch, length, hidden]`, when they are not
    ///     simply the embedding table's: with a vision tower's output in the place of
    ///     image tokens. The tokens themselves are still what the n-gram layer hashes.
    ///   - positions: The tokens' positions, `[3, length]`, when they are not their indices.
    func callAsFunction(
        _ tokens: MLXArray,
        embeddings: MLXArray? = nil,
        positions: MLXArray? = nil,
        cache: [KVCache]?
    ) -> MLXArray {
        forwardWithStreams(tokens, embeddings: embeddings, positions: positions, cache: cache, rollback: nil).hidden
    }

    /// Runs every decoder layer and returns the raw pre-mixer residual streams `[B, L, S * H]`
    /// without running `outputMixer` (used on non-final prefill chunks).
    func forwardStreamsOnly(
        _ tokens: MLXArray,
        embeddings: MLXArray? = nil,
        positions: MLXArray? = nil,
        cache: [KVCache]?,
        rollback: Qwen4ExpVerifyRollback? = nil
    ) -> MLXArray {
        var streams = tiled(embeddings ?? embedTokens(tokens), repetitions: [1, 1, streamCount])
        for (index, layer) in layers.enumerated() {
            streams = layer(
                streams,
                tokens: tokens,
                positions: positions,
                cache: cache?[index],
                rollback: rollback,
                layerIndex: index
            )
        }
        return streams
    }

    /// Runs every decoder layer and returns both the mixed hidden state `[B, L, H]` and the
    /// raw pre-mixer residual streams `[B, L, S * H]` needed by the MTP draft head.
    func forwardWithStreams(
        _ tokens: MLXArray,
        embeddings: MLXArray? = nil,
        positions: MLXArray? = nil,
        cache: [KVCache]?,
        rollback: Qwen4ExpVerifyRollback? = nil
    ) -> (hidden: MLXArray, streams: MLXArray) {
        let streams = forwardStreamsOnly(
            tokens,
            embeddings: embeddings,
            positions: positions,
            cache: cache,
            rollback: rollback
        )
        return (outputMixer(streams).input, streams)
    }
}

final class Qwen4ExpLanguageModel: Module {
    @ModuleInfo(key: "model") var backbone: Qwen4ExpBackbone
    @ModuleInfo(key: "lm_head") var head: Linear?

    init(_ config: Qwen4ExpConfiguration, directory: URL?) throws {
        _backbone.wrappedValue = try Qwen4ExpBackbone(config, directory: directory)
        if !config.tieWordEmbeddings {
            _head.wrappedValue = Linear(config.hiddenSize, config.vocabularySize, bias: false)
        }
        super.init()
    }

    func callAsFunction(
        _ tokens: MLXArray,
        embeddings: MLXArray? = nil,
        positions: MLXArray? = nil,
        cache: [KVCache]?
    ) -> MLXArray {
        let hidden = backbone(tokens, embeddings: embeddings, positions: positions, cache: cache)
        return head.map { $0(hidden) } ?? backbone.embedTokens.asLinear(hidden)
    }

    func forwardWithStreams(
        _ tokens: MLXArray,
        embeddings: MLXArray? = nil,
        positions: MLXArray? = nil,
        cache: [KVCache]?,
        rollback: Qwen4ExpVerifyRollback? = nil,
        lastLogitOnly: Bool = false
    ) -> (logits: MLXArray, streams: MLXArray) {
        var streams = tiled(embeddings ?? backbone.embedTokens(tokens), repetitions: [1, 1, backbone.streamCount])
        for (index, layer) in backbone.layers.enumerated() {
            streams = layer(
                streams,
                tokens: tokens,
                positions: positions,
                cache: cache?[index],
                rollback: rollback,
                layerIndex: index
            )
        }
        let targetStreams = lastLogitOnly ? streams[0..., (-1)..., 0...] : streams
        let hidden = backbone.outputMixer(targetStreams).input
        let logits = head.map { $0(hidden) } ?? backbone.embedTokens.asLinear(hidden)
        return (logits, streams)
    }
}

/// The model as the library runs it.
///
/// `directory` is the model's folder, where the n-gram table is read from. A config
/// without PLE layers needs none. The model has a vision tower when its config describes
/// one and its weight files hold it.
///
/// **Where a conversation's positions are kept.** After an image a token's position is no
/// longer its index (`Qwen4ExpPositions`), so the difference has to be carried from one
/// call to the next for as long as the prompt cache lives. It is kept in the cache
/// itself, in the indexer's cache of the first full-attention layer (slot 3), so that it
/// cannot outlive the cache or be applied to another one. A cache that has never held an
/// image has nothing there, and every call then takes the text path unchanged.
final class Qwen4ExpModel: Module, LLMModel {
    let configuration: Qwen4ExpConfiguration
    private let mtpHeadBox = Qwen4ExpDerivedBox<Qwen4ExpMTPHead>()
    @ModuleInfo(key: "language_model") var languageModel: Qwen4ExpLanguageModel
    @ModuleInfo(key: "vision_tower") var visionTower: Qwen4ExpVisionTower?

    /// Multi-token prediction draft head when loaded from the checkpoint (kept outside
    /// `Module.parameters()` so weight verification of the main model is unaffected).
    var mtpHead: Qwen4ExpMTPHead? {
        get { mtpHeadBox.value }
        set { mtpHeadBox.value = newValue }
    }

    init(_ configuration: Qwen4ExpConfiguration, directory: URL?) throws {
        self.configuration = configuration
        _languageModel.wrappedValue = try Qwen4ExpLanguageModel(configuration, directory: directory)
        if let vision = configuration.vision, let directory, Qwen4ExpCheckpoint.hasVisionTower(in: directory) {
            _visionTower.wrappedValue = Qwen4ExpVisionTower(vision)
        }
        super.init()
    }

    func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        languageModel(inputs, positions: continuedPositions(count: inputs.dim(-1), cache: cache), cache: cache)
    }

    /// Moves every PLE layer's n-gram table into GPU memory so lookups avoid disk reads
    /// and CPU–GPU synchronization.
    func loadNGramTablesIntoMemory() {
        for layer in languageModel.backbone.layers {
            layer.ple?.embedding.table.loadIntoMemory()
        }
    }

    /// Precomputes cached norm scales and fuses compatible same-input linear projections
    /// across all decoder layers.
    func prepareForInference() {
        for layer in languageModel.backbone.layers {
            layer.prepare()
        }
        languageModel.backbone.outputMixer.prepare()
    }

    func newCache(parameters: GenerateParameters?) throws -> [KVCache] {
        languageModel.backbone.layers.map { layer in
            if layer.isLinear {
                // Convolution inputs and recurrent state, then the PLE layer's two slots.
                ArraysCache(size: layer.ple == nil ? 2 : 4)
            } else {
                // Keys and values; then the indexer's blocks, the keys waiting for a block,
                // their positions, and the conversation's position offset.
                CacheList(KVCacheSimple(), ArraysCache(size: 4))
            }
        }
    }

    func sanitize(weights: [String: MLXArray]) -> [String: MLXArray] {
        Qwen4ExpWeights.sanitized(weights)
    }

    func messageGenerator(tokenizer: any Tokenizer) -> any MessageGenerator {
        Qwen4ExpMessageGenerator()
    }

    var loraLayers: [Module] { languageModel.backbone.layers }
    var toolCallFormat: ToolCallFormat? { .qwen35 }
    var reasoningConfig: ReasoningConfig? { QwenReasoningProtocol.tagged }

    // MARK: - Positions

    /// The slot of the indexer's cache that holds how far positions are from indices.
    private static let offsetSlot = 3

    /// `count` positions from `start`, the same on all three planes: `[3, count]`.
    static func textPositions(from start: Int, count: Int) -> MLXArray {
        broadcast(MLXArray(Int32(start)..<Int32(start + count)).expandedDimensions(axis: 0), to: [3, count])
    }

    /// How many tokens a cache holds, and where it keeps the conversation's position
    /// offset: `nil` without a cache or without a full-attention layer, which is the only
    /// kind that reads positions.
    private func positionState(_ cache: [KVCache]?) -> (held: Int, state: ArraysCache)? {
        guard let cache, let index = languageModel.backbone.layers.firstIndex(where: { !$0.isLinear }),
            index < cache.count, let list = cache[index] as? CacheList, let state = list[1] as? ArraysCache
        else { return nil }
        return (list[0].offset, state)
    }

    /// The positions of the next `count` tokens of a conversation that has held an image,
    /// or `nil` for one that has not, whose positions are its tokens' indices.
    private func continuedPositions(count: Int, cache: [KVCache]?) -> MLXArray? {
        guard let (held, state) = positionState(cache), let offset = state[Self.offsetSlot] else { return nil }
        return Self.textPositions(from: held + Int(offset.item(Int32.self)), count: count)
    }

    // MARK: - Images

    /// What a call with images hands the language model beside its tokens.
    struct ImageInputs {
        /// The tokens' embeddings with the tower's output in the image tokens' places:
        /// `[1, length, hidden]`.
        var embeddings: MLXArray
        /// The tokens' positions, `[3, length]`.
        var positions: MLXArray
        /// How far the position after these tokens is from its index.
        var offset: Int
    }

    /// Runs the vision tower over a call's images and works out its tokens' positions,
    /// continuing from what `cache` holds.
    ///
    /// - Parameters:
    ///   - tokens: `[1, length]`, with one image token for every token of every image.
    ///   - image: Every image's patches, and each image's size in patches.
    func imageInputs(tokens: MLXArray, image: LMInput.ProcessedImage, cache: [KVCache]?) throws -> ImageInputs {
        guard let visionTower, let vision = configuration.vision else { throw Qwen4ExpImageError.noVisionTower }
        let frames = image.frames ?? []
        let merge = vision.mergeSize
        guard image.pixels.ndim == 2, image.pixels.dim(1) == vision.patchValues,
            image.pixels.dim(0) == frames.reduce(0, { $0 + $1.product }),
            frames.allSatisfy({ $0.t == 1 && $0.h > 0 && $0.w > 0 && $0.h % merge == 0 && $0.w % merge == 0 })
        else { throw Qwen4ExpImageError.unreadable }

        let ids = tokens.asArray(Int32.self).map { Int($0) }
        let state = positionState(cache)
        let held = state?.held ?? 0
        let offset = state?.state[Self.offsetSlot].map { Int($0.item(Int32.self)) } ?? 0
        let index = try Qwen4ExpPositions.index(
            tokens: ids,
            imageToken: vision.imageToken,
            grids: frames.map { ($0.h / merge, $0.w / merge) },
            start: held + offset
        )

        // The tower's output takes the place of the image tokens' own embeddings.
        let features = visionTower(image.pixels, grids: frames.map { ($0.h, $0.w) })
        let places = ids.indices.filter { ids[$0] == vision.imageToken }
        let embeddings = languageModel.backbone.embedTokens(tokens)[0]
        embeddings[MLXArray(places.map { Int32($0) })] = features.asType(embeddings.dtype)

        return ImageInputs(
            embeddings: embeddings.expandedDimensions(axis: 0),
            positions: MLXArray(index.time + index.height + index.width, [3, ids.count]),
            offset: index.next - (held + ids.count)
        )
    }

    /// Records, in `cache`, how far positions are from indices from here on.
    func remember(_ inputs: ImageInputs, in cache: [KVCache]?) {
        positionState(cache)?.state[Self.offsetSlot] = MLXArray([Int32(inputs.offset)])
    }

    /// Text is prefilled as for any language model of the library. A call with images
    /// runs the tower once over all of them, and then feeds the language model the same
    /// way, in chunks, with the merged embeddings and the positions cut to each chunk.
    func prepare(
        _ input: LMInput,
        cache: [KVCache],
        state: LMOutput.State?,
        prefill: PrefillParameters
    ) throws -> PrepareResult {
        guard let image = input.image else {
            return try Qwen4ExpTextPath(self).prepare(input, cache: cache, state: state, prefill: prefill)
        }
        let cache: [KVCache]? = cache.isEmpty ? nil : cache
        let tokens = input.text.tokens.reshaped(1, -1)
        let inputs = try imageInputs(tokens: tokens, image: image, cache: cache)
        // Once, here: every chunk below would otherwise run the tower again.
        eval(inputs.embeddings)

        let total = tokens.dim(1)
        let processed = try prefill.forEachChunk(total: total) { range in
            _ = languageModel.backbone(
                tokens[0..., range],
                embeddings: inputs.embeddings[0..., range, 0...],
                positions: inputs.positions[0..., range],
                cache: cache
            )
            if let cache { asyncEval(cache) }
        }
        if processed > 0, let cache { eval(cache) }
        let logits = languageModel(
            tokens[0..., processed...],
            embeddings: inputs.embeddings[0..., processed..., 0...],
            positions: inputs.positions[0..., processed...],
            cache: cache
        )
        remember(inputs, in: cache)
        prefill.progress?(total, total)
        return .logits(LMOutput(logits: logits))
    }
}

/// The model as a language model that is only ever given text, which is how to reach the
/// library's own prefill (`LLMModel.prepare`) from a model that also prepares images.
private final class Qwen4ExpTextPath: Module, LLMModel {
    let model: Qwen4ExpModel

    init(_ model: Qwen4ExpModel) {
        self.model = model
        super.init()
    }

    func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        model(inputs, cache: cache)
    }

    func newCache(parameters: GenerateParameters?) throws -> [KVCache] {
        try model.newCache(parameters: parameters)
    }

    var loraLayers: [Module] { model.loraLayers }
}

/// A conversation whose earlier turns the prompt cache already holds is continued with
/// only its new part: the tokens after the cached ones, and the images that lie among
/// them. The tower looks at each image on its own, so leaving the earlier images out
/// changes nothing about the later ones.
extension Qwen4ExpModel: PreparedInputSplitting {
    func splitPreparedInput(_ input: LMInput, droppingFirst prefixTokenCount: Int) -> LMInput? {
        guard let vision = configuration.vision, let image = input.image, let frames = image.frames,
            input.video == nil, input.audio == nil, input.text.mask == nil, image.pixels.ndim == 2
        else { return nil }
        let tokens = input.text.tokens.asArray(Int32.self).map { Int($0) }
        let merge = vision.mergeSize * vision.mergeSize
        guard prefixTokenCount >= 0, prefixTokenCount < tokens.count,
            let first = Qwen4ExpImageTokens.firstImage(
                after: prefixTokenCount,
                in: tokens,
                placeholder: vision.imageToken,
                counts: frames.map { $0.product / merge }
            )
        else { return nil }
        let suffix = MLXArray(tokens[prefixTokenCount...].map { Int32($0) })
        guard first < frames.count else { return LMInput(tokens: suffix) }
        let dropped = frames[..<first].reduce(0) { $0 + $1.product }
        return LMInput(
            text: .init(tokens: suffix),
            image: .init(pixels: image.pixels[dropped...], frames: Array(frames[first...]))
        )
    }
}
