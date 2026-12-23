import Foundation
import MLX
import MLXNN

// The text encoder of FLUX.2 [klein]: a Qwen3 language model (Qwen3-4B in the released
// checkpoint) read for what its layers make of the prompt, not for what it would say next.
//
// This is a port of the reference implementation in mflux (github.com/filipstrand/mflux,
// MIT: `Qwen3TextEncoder`, `Qwen3TextRotaryEmbedding` and the `Qwen3VL*` decoder layer under
// `src/mflux/models/`), cross-read with diffusers'
// `Flux2KleinPipeline._get_qwen3_prompt_embeds` (Apache-2.0). Parameter names are the
// checkpoint's, without its `model.` prefix.
//
// `mlx-swift-lm` has a Qwen3 model, but it returns only what comes out of the last layer,
// and its blocks are not public. The prompt's features are the outputs of three layers part
// of the way up (9, 18 and 27 of 36), so the stack is written here, and stops at the last
// of the three: the blocks after it, the final normalization and the output head are never
// built or loaded.
//
// Rounding is the reference's: the model computes in the precision of its weights
// (bfloat16), each normalization and the attention itself in 32 bits, and the rotation of
// queries and keys in bfloat16 with cosines and sines that are rounded to it first.

/// A root-mean-square normalization, computed in 32 bits.
final class Flux2TextNorm: Module {
    let weight: MLXArray
    let epsilon: Float

    init(dimensions: Int, epsilon: Float) {
        weight = MLXArray.ones([dimensions])
        self.epsilon = epsilon
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let wide = x.asType(.float32)
        let variance = (wide * wide).mean(axis: -1, keepDims: true)
        return (weight.asType(.float32) * (wide * rsqrt(variance + epsilon))).asType(x.dtype)
    }
}

final class Flux2TextAttention: Module {
    @ModuleInfo(key: "q_proj") var toQueries: Linear
    @ModuleInfo(key: "k_proj") var toKeys: Linear
    @ModuleInfo(key: "v_proj") var toValues: Linear
    @ModuleInfo(key: "o_proj") var toOutput: Linear
    @ModuleInfo(key: "q_norm") var queryNorm: Flux2TextNorm
    @ModuleInfo(key: "k_norm") var keyNorm: Flux2TextNorm

    let heads: Int
    let keyValueHeads: Int
    let headDimensions: Int
    let scale: Float

    init(_ configuration: Flux2TextEncoderConfiguration) {
        heads = configuration.heads
        keyValueHeads = configuration.keyValueHeads
        headDimensions = configuration.headDimensions
        scale = Float(1 / Double(headDimensions).squareRoot())
        let epsilon = Float(configuration.rmsNormEpsilon)
        _toQueries.wrappedValue = Linear(configuration.hiddenSize, heads * headDimensions, bias: false)
        _toKeys.wrappedValue = Linear(configuration.hiddenSize, keyValueHeads * headDimensions, bias: false)
        _toValues.wrappedValue = Linear(configuration.hiddenSize, keyValueHeads * headDimensions, bias: false)
        _toOutput.wrappedValue = Linear(heads * headDimensions, configuration.hiddenSize, bias: false)
        _queryNorm.wrappedValue = Flux2TextNorm(dimensions: headDimensions, epsilon: epsilon)
        _keyNorm.wrappedValue = Flux2TextNorm(dimensions: headDimensions, epsilon: epsilon)
    }

    /// - Parameters:
    ///   - bias: Added to the scores: `[1, 1, tokens, tokens]` (`Flux2Prompt.attentionBias`).
    ///   - cosines, sines: Of each token's angles, `[1, 1, tokens, head width]`.
    func callAsFunction(_ x: MLXArray, bias: MLXArray, cosines: MLXArray, sines: MLXArray) -> MLXArray {
        let (batch, tokens) = (x.dim(0), x.dim(1))
        func rotated(_ states: MLXArray) -> MLXArray {
            let half = headDimensions / 2
            let turned = concatenated([-states[.ellipsis, half...], states[.ellipsis, ..<half]], axis: -1)
            return states * cosines + turned * sines
        }
        /// Each key-value head stands for several query heads, one after the other.
        func shared(_ states: MLXArray) -> MLXArray {
            guard keyValueHeads != heads else { return states }
            let repeats = heads / keyValueHeads
            return broadcast(
                states.expandedDimensions(axis: 2),
                to: [batch, keyValueHeads, repeats, tokens, headDimensions]
            ).reshaped(batch, heads, tokens, headDimensions)
        }
        let queries = rotated(
            queryNorm(toQueries(x).reshaped(batch, tokens, heads, headDimensions)).transposed(0, 2, 1, 3)
        )
        let keys = rotated(
            keyNorm(toKeys(x).reshaped(batch, tokens, keyValueHeads, headDimensions)).transposed(0, 2, 1, 3)
        )
        let values = toValues(x).reshaped(batch, tokens, keyValueHeads, headDimensions).transposed(0, 2, 1, 3)
        let attended = MLXFast.scaledDotProductAttention(
            queries: queries.asType(.float32),
            keys: shared(keys).asType(.float32),
            values: shared(values).asType(.float32),
            scale: scale,
            mask: bias
        )
        return toOutput(attended.asType(queries.dtype).transposed(0, 2, 1, 3).reshaped(batch, tokens, -1))
    }
}

final class Flux2TextMLP: Module {
    @ModuleInfo(key: "gate_proj") var gate: Linear
    @ModuleInfo(key: "up_proj") var up: Linear
    @ModuleInfo(key: "down_proj") var down: Linear

    init(_ configuration: Flux2TextEncoderConfiguration) {
        _gate.wrappedValue = Linear(configuration.hiddenSize, configuration.intermediateSize, bias: false)
        _up.wrappedValue = Linear(configuration.hiddenSize, configuration.intermediateSize, bias: false)
        _down.wrappedValue = Linear(configuration.intermediateSize, configuration.hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        down(silu(gate(x)) * up(x))
    }
}

final class Flux2TextBlock: Module {
    @ModuleInfo(key: "input_layernorm") var attentionNorm: Flux2TextNorm
    @ModuleInfo(key: "self_attn") var attention: Flux2TextAttention
    @ModuleInfo(key: "post_attention_layernorm") var mlpNorm: Flux2TextNorm
    let mlp: Flux2TextMLP

    init(_ configuration: Flux2TextEncoderConfiguration) {
        let epsilon = Float(configuration.rmsNormEpsilon)
        _attentionNorm.wrappedValue = Flux2TextNorm(dimensions: configuration.hiddenSize, epsilon: epsilon)
        _attention.wrappedValue = Flux2TextAttention(configuration)
        _mlpNorm.wrappedValue = Flux2TextNorm(dimensions: configuration.hiddenSize, epsilon: epsilon)
        mlp = Flux2TextMLP(configuration)
    }

    func callAsFunction(_ x: MLXArray, bias: MLXArray, cosines: MLXArray, sines: MLXArray) -> MLXArray {
        let attended = x + attention(attentionNorm(x), bias: bias, cosines: cosines, sines: sines)
        return attended + mlp(mlpNorm(attended))
    }
}

final class Flux2TextEncoder: Module {
    @ModuleInfo(key: "embed_tokens") var embedding: Embedding
    let layers: [Flux2TextBlock]

    let configuration: Flux2TextEncoderConfiguration
    /// The hidden layers whose outputs are the prompt's features, in the order they are
    /// put side by side. Layer 0 is the embedding.
    let hiddenLayers: [Int]

    /// Builds the blocks up to the last hidden layer that is used, and no further.
    init(_ configuration: Flux2TextEncoderConfiguration, hiddenLayers: [Int]) {
        self.configuration = configuration
        self.hiddenLayers = hiddenLayers
        _embedding.wrappedValue = Embedding(
            embeddingCount: configuration.vocabularySize,
            dimensions: configuration.hiddenSize
        )
        layers = (0..<(hiddenLayers.max() ?? 0)).map { _ in Flux2TextBlock(configuration) }
    }

    /// The prompt's features: `[1, tokens, hidden layers * width]`.
    ///
    /// - Parameter precision: What the layers compute in, when it is not the precision of
    ///   the weights. Every layer computes in the precision of what it is given, so
    ///   embeddings widened to 32 bits here run the bfloat16 weights in 32 bits: the
    ///   reference's `dtype` argument, used to see what bfloat16 arithmetic costs.
    func callAsFunction(_ tokens: Flux2Prompt.Tokens, precision: DType? = nil) -> MLXArray {
        let count = tokens.ids.count
        var hidden = embedding(MLXArray(tokens.ids, [1, count]))
        if let precision { hidden = hidden.asType(precision) }
        let dtype = hidden.dtype
        let bias = MLXArray(Flux2Prompt.attentionBias(isReal: tokens.isReal), [1, 1, count, count]).asType(dtype)

        let width = configuration.headDimensions
        let frequencies =
            1.0
            / MLX.pow(
                MLXArray(Float(configuration.rotaryTheta)),
                MLXArray(stride(from: 0, to: width, by: 2).map { Float($0) }) / Float(width)
            )
        let positions = MLXArray((0..<count).map { Float($0) }).reshaped(1, count, 1)
        let turns = positions * frequencies.reshaped(1, 1, -1)
        let angles = concatenated([turns, turns], axis: -1).expandedDimensions(axis: 1)
        let cosines = MLX.cos(angles).asType(dtype)
        let sines = MLX.sin(angles).asType(dtype)

        var states: [Int: MLXArray] = [0: hidden]
        for (index, layer) in layers.enumerated() {
            hidden = layer(hidden, bias: bias, cosines: cosines, sines: sines)
            states[index + 1] = hidden
        }
        return concatenated(hiddenLayers.compactMap { states[$0] }, axis: -1)
    }
}
