import Foundation
import MLX
@_spi(GemmaEncoder) import MLXLLM
import MLXLMCommon
import MLXNN

// What LTX-2.3 makes of a prompt: Gemma 3 12B reads it, and the output of every one of its
// layers, 49 with the embedding, is normalized, projected to the transformer's two widths
// and passed through two small transformers (the connectors), one for the video and one for
// the sound.
//
// Port of `GemmaEncoder.swift`, `Gemma3+AllHiddenStates.swift` and `Connector.swift` in
// ltx-2-mlx-swift (github.com/xocialize/ltx-2-mlx-swift, Apache-2.0), themselves ports of
// `ltx_core_mlx/text_encoders/gemma` in ltx-2-mlx (github.com/dgrauet/ltx-2-mlx, MIT). The
// Gemma 3 layers are mlx-swift-lm's own (`Gemma3TextModel`), driven through the
// `GemmaEncoder` SPI it exposes for this use: one causal mask for every layer, as LTX-2's
// reference encoder has, rather than Gemma's own windows.
//
// **No prompt in any error or log.**

/// Gemma 3 read for its layers. Loaded for a generation and freed before denoising.
final class LTXGemma {
    let model: Gemma3TextModel
    let tokenizer: any MLXLMCommon.Tokenizer

    init(model: Gemma3TextModel, tokenizer: any MLXLMCommon.Tokenizer) {
        self.model = model
        self.tokenizer = tokenizer
    }

    /// Reads the Gemma 3 model in `directory`: an MLX conversion, quantized or not, of a
    /// Gemma 3 12B (`text_config.hidden_size` 3840, 48 layers). The tokenizer is read once,
    /// with the video model (`tokenizer(in:)`).
    static func load(from directory: URL, tokenizer: any MLXLMCommon.Tokenizer) throws -> LTXGemma {
        let configJSON = try Data(contentsOf: directory.appending(path: "config.json"))
        let configuration = try JSONDecoder().decode(Gemma3TextConfiguration.self, from: configJSON)
        let base = try JSONDecoder().decode(BaseConfiguration.self, from: configJSON)
        guard configuration.hiddenSize == LTXTextEncoding.gemmaWidth,
            configuration.hiddenLayers == LTXTextEncoding.gemmaLayers
        else {
            throw LTXVideoLoadError.wrongTextEncoder(
                width: configuration.hiddenSize,
                layers: configuration.hiddenLayers
            )
        }
        let model = Gemma3TextModel(configuration)
        try loadWeights(
            modelDirectory: directory,
            model: model,
            perLayerQuantization: base.perLayerQuantization
        )
        return LTXGemma(model: model, tokenizer: tokenizer)
    }

    /// The tokenizer of the Gemma 3 model in `directory`, read from its own files.
    static func tokenizer(in directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        try await LocalTokenizerLoader().load(from: directory)
    }

    /// The outputs of the embedding and of every layer for the prompt's tokens, each
    /// `[1, tokens, 3840]`, at most `limit` tokens: the last of them when there are more.
    ///
    /// LTX-2's reference reads the prompt padded on the left to `limit` tokens behind a mask
    /// that keeps every token from the padding, then zeroes the padding's outputs. Reading
    /// the real tokens alone gives the same outputs for them, since rotary positions count
    /// only distances, and is a few times quicker.
    func hiddenStates(of prompt: String, limit: Int) throws -> [MLXArray] {
        let encoded = tokenizer.encode(text: prompt.trimmingCharacters(in: .whitespacesAndNewlines))
        let ids = LTXTextEncoding.kept(encoded, limit: limit).map(Int32.init)
        let inner = model.model
        var hidden = inner.embedTokens(MLXArray(ids).reshaped(1, ids.count))
        hidden = hidden * MLXArray(Float(inner.config.hiddenSize).squareRoot(), dtype: .bfloat16).asType(hidden.dtype)
        var states = [hidden]
        for layer in inner.layers {
            try Task.checkCancellation()
            hidden = layer(hidden, mask: .causal, cache: nil)
            // A command buffer per layer keeps each under the GPU's time limit.
            eval(hidden)
            states.append(hidden)
        }
        return states
    }
}

/// The projection from Gemma's layers to the transformer's widths, and the two connectors.
/// Their weights are in the checkpoint (`text_embedding_projection.*`,
/// `model.diffusion_model.{video,audio}_embeddings_connector.*`). Computed in 32 bits, as the
/// reference ports do: the projection reads 188,160 numbers a token.
struct LTXTextConnector {
    let weights: LTXWeights
    /// The width of each head of the two connectors' attention.
    var videoHeadWidth = 128
    var audioHeadWidth = 64

    /// One prompt as the transformer reads it, from Gemma's layers for its real tokens: each
    /// `[1, 1024, width]`, the prompt's tokens first and the learned registers after them.
    func callAsFunction(states: [MLXArray], tokens: Int) throws -> LTXPromptEmbedding {
        // Each layer's output normalized per token, then all of them side by side, layer
        // fastest: `[1, real tokens, 3840 * 49]`.
        let stacked = MLX.stacked(states.map { $0.asType(.float32) }, axis: -1)
        let variance = mean(stacked * stacked, axis: 2, keepDims: true)
        let normed = stacked * rsqrt(variance + 1e-6)
        let (batch, real, width, layers) = (normed.dim(0), normed.dim(1), normed.dim(2), normed.dim(3))
        let features = normed.reshaped(batch, real, width * layers)
        eval(features)

        let video = try project(features, "text_embedding_projection.video_aggregate_embed")
        let audio = try project(features, "text_embedding_projection.audio_aggregate_embed")
        return LTXPromptEmbedding(
            video: try connect(video, tokens: tokens, prefix: "video_embeddings_connector", headWidth: videoHeadWidth),
            audio: try connect(audio, tokens: tokens, prefix: "audio_embeddings_connector", headWidth: audioHeadWidth)
        )
    }

    /// The features through one of the two projections, scaled to its width first, a few
    /// tokens at a time so that no command buffer runs long.
    private func project(_ features: MLXArray, _ prefix: String) throws -> MLXArray {
        let weight = weights["\(prefix).weight"].asType(.float32).transposed()
        let bias = weights["\(prefix).bias"].asType(.float32)
        // Scaled by the square root of the projection's width over Gemma 3 12B's, whatever
        // the features' own width, as the reference does.
        let scale = (Float(weight.dim(1)) / Float(LTXTextEncoding.gemmaWidth)).squareRoot()
        var parts: [MLXArray] = []
        var start = 0
        while start < features.dim(1) {
            try Task.checkCancellation()
            let end = min(start + 128, features.dim(1))
            let part = matmul(features[0..., start..<end, 0...] * scale, weight) + bias
            eval(part)
            parts.append(part)
            start = end
        }
        return concatenated(parts, axis: 1)
    }

    /// An embeddings connector: the prompt's tokens, then learned registers up to `tokens`
    /// where the reference has padding, eight blocks of attention and feed-forward with rotary
    /// positions, and a last normalization.
    private func connect(_ hidden: MLXArray, tokens: Int, prefix: String, headWidth: Int) throws -> MLXArray {
        let (real, width) = (hidden.dim(1), hidden.dim(2))
        let heads = width / headWidth
        let registers = weights["\(prefix).learnable_registers"].asType(.float32)
        let registerRows = tiled(registers, repetitions: [tokens / registers.dim(0), 1])
        var h = hidden
        if real < tokens {
            h = concatenated([hidden, registerRows[real...].expandedDimensions(axis: 0)], axis: 1)
        }

        let positions = MLXArray(0..<tokens).asType(.float32).reshaped(1, tokens, 1)
        let rope = LTXRotary.frequencies(
            positions: positions,
            innerDimensions: width,
            heads: heads,
            theta: 10_000,
            maximumPositions: [4096]
        )
        var index = 0
        while weights.contains("\(prefix).transformer_1d_blocks.\(index).attn1.to_q.weight") {
            try Task.checkCancellation()
            let p = "\(prefix).transformer_1d_blocks.\(index)"
            h = h + attention(ltxRMSNorm(h, epsilon: 1e-6), "\(p).attn1", heads: heads, width: headWidth, rope: rope)
            h =
                h
                + linear(
                    geluApproximate(linear(ltxRMSNorm(h, epsilon: 1e-6), "\(p).ff.net.0.proj")),
                    "\(p).ff.net.2"
                )
            eval(h)
            index += 1
        }
        return ltxRMSNorm(h, epsilon: 1e-6)
    }

    private func attention(
        _ x: MLXArray,
        _ prefix: String,
        heads: Int,
        width: Int,
        rope: (cos: MLXArray, sin: MLXArray)
    ) -> MLXArray {
        let (batch, tokens) = (x.dim(0), x.dim(1))
        let queries = MLXFast.rmsNorm(
            linear(x, "\(prefix).to_q"),
            weight: weights["\(prefix).q_norm.weight"].asType(.float32),
            eps: 1e-5
        )
        let keys = MLXFast.rmsNorm(
            linear(x, "\(prefix).to_k"),
            weight: weights["\(prefix).k_norm.weight"].asType(.float32),
            eps: 1e-5
        )
        func split(_ y: MLXArray) -> MLXArray {
            y.reshaped(batch, tokens, heads, width).transposed(0, 2, 1, 3)
        }
        var out = MLXFast.scaledDotProductAttention(
            queries: LTXRotary.apply(split(queries), cos: rope.cos, sin: rope.sin),
            keys: LTXRotary.apply(split(keys), cos: rope.cos, sin: rope.sin),
            values: split(linear(x, "\(prefix).to_v")),
            scale: 1 / Float(width).squareRoot(),
            mask: .none
        )
        let gates = 2 * sigmoid(linear(x, "\(prefix).to_gate_logits"))
        out = out * gates.transposed(0, 2, 1).expandedDimensions(axis: -1)
        return linear(out.transposed(0, 2, 1, 3).reshaped(batch, tokens, heads * width), "\(prefix).to_out.0")
    }

    private func linear(_ x: MLXArray, _ prefix: String) -> MLXArray {
        weights.linear(x, prefix)
    }
}
