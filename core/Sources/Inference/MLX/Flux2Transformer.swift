import Foundation
import MLX
import MLXNN

// The FLUX.2 [klein] transformer: the network that, given noisy latents, a prompt's features
// and how much noise is left, predicts the direction from noise to image.
//
// This is a port of the reference implementation in mflux (github.com/filipstrand/mflux,
// MIT: `src/mflux/models/flux2/model/flux2_transformer/` and `AttentionUtils`), the MLX
// implementation that runs the released model, cross-read with diffusers'
// `Flux2Transformer2DModel` and Black Forest Labs' `flux2/model.py` (both Apache-2.0).
// Module and parameter names are those of the published checkpoint, so weights load by
// name. There is no guidance embedding (the distilled model has none), and no key-value
// cache for the tokens of pictures a new image starts from: those follow the image's tokens
// in, as any image tokens do, and are computed again at every step, as the reference does for
// this model (`Flux2KleinModel.velocity`).
//
// What it is:
//
// - **Two kinds of block.** The first keep text and image in two streams with weights of
//   their own, joined only in attention, where every token attends to every token of both.
//   The rest run text and image as one sequence, and fuse the attention's projections with
//   the feed-forward layer's (a "parallel" block): one matrix in, one matrix out.
// - **Position by rotation.** Each token has four coordinates (time, row, column, and place
//   in the prompt). Queries and keys are rotated by angles that depend on them.
// - **The timestep sets every normalization.** A layer normalization has no weights; its
//   scale and shift come from the embedding of the timestep, as does a gate on each
//   block's output.
//
// Rounding. The released weights are bfloat16 and the model computes in bfloat16, except
// where the reference widens to 32 bits: the timestep's embedding, the normalization of
// queries and keys, and their rotation. Each of those is rounded back at the reference's
// point. The timestep itself is rounded to bfloat16 before it is embedded, which makes it a
// multiple of 4 between 512 and 1000; that is the reference's arithmetic too.

/// Arithmetic shared by the blocks.
enum Flux2 {
    /// Layer normalization with no weights of its own.
    static func layerNorm(_ x: MLXArray, eps: Float) -> MLXArray {
        MLXFast.layerNorm(x, weight: nil, bias: nil, eps: eps)
    }

    /// `[batch, tokens, heads * width]` as `[batch, heads, tokens, width]`.
    static func heads(_ x: MLXArray, count: Int) -> MLXArray {
        x.reshaped(x.dim(0), x.dim(1), count, -1).transposed(0, 2, 1, 3)
    }

    /// Normalizes queries or keys in 32 bits and rounds them back.
    static func normalized(_ x: MLXArray, by norm: RMSNorm, as dtype: DType) -> MLXArray {
        norm(x.asType(.float32)).asType(dtype)
    }

    /// Rotates each pair of a head's dimensions by its token's angle, in 32 bits.
    ///
    /// - Parameter rotation: The cosines and sines, `[tokens, width / 2]`.
    static func rotated(_ x: MLXArray, by rotation: Flux2Rotation) -> MLXArray {
        let pairs = x.asType(.float32).reshaped(x.dim(0), x.dim(1), x.dim(2), -1, 2)
        let real = pairs[.ellipsis, 0]
        let imaginary = pairs[.ellipsis, 1]
        let cosines = rotation.cosines.reshaped(1, 1, rotation.cosines.dim(0), rotation.cosines.dim(1))
        let sines = rotation.sines.reshaped(1, 1, rotation.sines.dim(0), rotation.sines.dim(1))
        let first = real * cosines + (-imaginary) * sines
        let second = imaginary * cosines + real * sines
        return stacked([first, second], axis: -1).reshaped(x.shape).asType(x.dtype)
    }

    /// Attention over `[batch, heads, tokens, width]`, as `[batch, tokens, heads * width]`.
    static func attention(queries: MLXArray, keys: MLXArray, values: MLXArray, scale: Float) -> MLXArray {
        let output = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: scale,
            mask: nil
        )
        return output.transposed(0, 2, 1, 3).reshaped(queries.dim(0), queries.dim(2), -1)
    }

    /// One over the square root of a head's width, computed as the reference computes it:
    /// by MLX, in 32 bits.
    static func attentionScale(width: Int) -> Float {
        (1 / MLX.sqrt(MLXArray(Int32(width)))).item(Float.self)
    }

    /// The gated half of a feed-forward layer: the first half of the channels, through a
    /// SiLU, times the second half.
    static func gated(_ x: MLXArray) -> MLXArray {
        let halves = split(x, parts: 2, axis: -1)
        return silu(halves[0]) * halves[1]
    }
}

/// The cosines and sines queries and keys are rotated by, a row for each token.
struct Flux2Rotation {
    var cosines: MLXArray
    var sines: MLXArray

    /// - Parameters:
    ///   - positions: Four coordinates a token (`Flux2Geometry`).
    ///   - axes: How many of a head's dimensions each coordinate rotates.
    init(positions: [Int32], axes: [Int], theta: Float) {
        let coordinates = MLXArray(positions, [positions.count / axes.count, axes.count]).asType(.float32)
        var cosines: [MLXArray] = []
        var sines: [MLXArray] = []
        for (axis, width) in axes.enumerated() {
            let scale = MLXArray(stride(from: 0, to: width, by: 2).map { Float($0) }) / Float(width)
            let frequencies = 1.0 / MLX.pow(MLXArray(theta), scale)
            let angles =
                coordinates[0..., axis].expandedDimensions(axis: -1) * frequencies.expandedDimensions(axis: 0)
            cosines.append(MLX.cos(angles))
            sines.append(MLX.sin(angles))
        }
        self.cosines = concatenated(cosines, axis: -1)
        self.sines = concatenated(sines, axis: -1)
    }

    init(cosines: MLXArray, sines: MLXArray) {
        self.cosines = cosines
        self.sines = sines
    }

    /// The rotations of two runs of tokens, one after the other.
    static func + (first: Flux2Rotation, second: Flux2Rotation) -> Flux2Rotation {
        Flux2Rotation(
            cosines: concatenated([first.cosines, second.cosines], axis: 0),
            sines: concatenated([first.sines, second.sines], axis: 0)
        )
    }
}

/// A shift, a scale and a gate for one normalization and the layer after it.
struct Flux2Modulated {
    var shift: MLXArray
    var scale: MLXArray
    var gate: MLXArray

    /// A normalized input, scaled and shifted for the timestep.
    func callAsFunction(_ normalized: MLXArray) -> MLXArray {
        (1 + scale) * normalized + shift
    }
}

/// Makes the shifts, scales and gates of a kind of block from the timestep's embedding.
final class Flux2Modulation: Module {
    let linear: Linear
    let sets: Int

    init(dimensions: Int, sets: Int) {
        self.sets = sets
        linear = Linear(dimensions, dimensions * 3 * sets, bias: false)
    }

    func callAsFunction(_ embedding: MLXArray) -> [Flux2Modulated] {
        let parts = split(linear(silu(embedding)).expandedDimensions(axis: 1), parts: 3 * sets, axis: -1)
        return (0..<sets).map {
            Flux2Modulated(shift: parts[3 * $0], scale: parts[3 * $0 + 1], gate: parts[3 * $0 + 2])
        }
    }
}

final class Flux2TimestepEmbedder: Module {
    @ModuleInfo(key: "linear_1") var first: Linear
    @ModuleInfo(key: "linear_2") var second: Linear

    init(channels: Int, dimensions: Int) {
        _first.wrappedValue = Linear(channels, dimensions, bias: false)
        _second.wrappedValue = Linear(dimensions, dimensions, bias: false)
    }
}

/// The timestep as a vector: sines and cosines of it at a range of frequencies, through two
/// layers.
final class Flux2TimeEmbedding: Module {
    @ModuleInfo(key: "timestep_embedder") var embedder: Flux2TimestepEmbedder
    let channels: Int

    init(channels: Int, dimensions: Int) {
        self.channels = channels
        _embedder.wrappedValue = Flux2TimestepEmbedder(channels: channels, dimensions: dimensions)
    }

    /// - Parameter timestep: `[batch]`, between 0 and 1000.
    func callAsFunction(_ timestep: MLXArray) -> MLXArray {
        let half = channels / 2
        let frequencies = MLX.exp(
            MLXArray(Float(-Foundation.log(10000.0))) * MLXArray((0..<half).map { Float($0) }) / Float(half)
        )
        let angles =
            timestep.asType(.float32).expandedDimensions(axis: 1) * frequencies.expandedDimensions(axis: 0)
        // Cosines first: the reference makes sines and cosines and swaps the halves.
        let sinusoid = concatenated([MLX.cos(angles), MLX.sin(angles)], axis: -1)
        return embedder.second(silu(embedder.first(sinusoid)))
    }
}

final class Flux2FeedForward: Module {
    @ModuleInfo(key: "linear_in") var input: Linear
    @ModuleInfo(key: "linear_out") var output: Linear

    init(dimensions: Int, hidden: Int) {
        _input.wrappedValue = Linear(dimensions, hidden * 2, bias: false)
        _output.wrappedValue = Linear(hidden, dimensions, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        output(Flux2.gated(input(x)))
    }
}

/// Attention of a two-stream block: text and image have projections of their own, and
/// attend as one sequence, the text first.
final class Flux2JointAttention: Module {
    @ModuleInfo(key: "to_q") var toQueries: Linear
    @ModuleInfo(key: "to_k") var toKeys: Linear
    @ModuleInfo(key: "to_v") var toValues: Linear
    @ModuleInfo(key: "norm_q") var queryNorm: RMSNorm
    @ModuleInfo(key: "norm_k") var keyNorm: RMSNorm
    /// A list in the checkpoint, of the projection and a dropout that has no weights.
    @ModuleInfo(key: "to_out") var toOutput: [Linear]
    @ModuleInfo(key: "add_q_proj") var textToQueries: Linear
    @ModuleInfo(key: "add_k_proj") var textToKeys: Linear
    @ModuleInfo(key: "add_v_proj") var textToValues: Linear
    @ModuleInfo(key: "norm_added_q") var textQueryNorm: RMSNorm
    @ModuleInfo(key: "norm_added_k") var textKeyNorm: RMSNorm
    @ModuleInfo(key: "to_add_out") var textToOutput: Linear

    let heads: Int
    let scale: Float

    init(dimensions: Int, heads: Int, headDimensions: Int, queryKeyEpsilon: Float) {
        self.heads = heads
        scale = Flux2.attentionScale(width: headDimensions)
        func projection() -> Linear { Linear(dimensions, dimensions, bias: false) }
        func norm() -> RMSNorm { RMSNorm(dimensions: headDimensions, eps: queryKeyEpsilon) }
        _toQueries.wrappedValue = projection()
        _toKeys.wrappedValue = projection()
        _toValues.wrappedValue = projection()
        _queryNorm.wrappedValue = norm()
        _keyNorm.wrappedValue = norm()
        _toOutput.wrappedValue = [projection()]
        _textToQueries.wrappedValue = projection()
        _textToKeys.wrappedValue = projection()
        _textToValues.wrappedValue = projection()
        _textQueryNorm.wrappedValue = norm()
        _textKeyNorm.wrappedValue = norm()
        _textToOutput.wrappedValue = projection()
    }

    func callAsFunction(image: MLXArray, text: MLXArray, rotation: Flux2Rotation) -> (image: MLXArray, text: MLXArray) {
        let imageQueries = Flux2.heads(toQueries(image), count: heads)
        let imageKeys = Flux2.heads(toKeys(image), count: heads)
        let textQueries = Flux2.heads(textToQueries(text), count: heads)
        let textKeys = Flux2.heads(textToKeys(text), count: heads)
        let queries = concatenated(
            [
                Flux2.normalized(textQueries, by: textQueryNorm, as: textQueries.dtype),
                Flux2.normalized(imageQueries, by: queryNorm, as: imageQueries.dtype),
            ],
            axis: 2
        )
        let keys = concatenated(
            [
                Flux2.normalized(textKeys, by: textKeyNorm, as: textKeys.dtype),
                Flux2.normalized(imageKeys, by: keyNorm, as: imageKeys.dtype),
            ],
            axis: 2
        )
        let values = concatenated(
            [Flux2.heads(textToValues(text), count: heads), Flux2.heads(toValues(image), count: heads)],
            axis: 2
        )
        let attended = Flux2.attention(
            queries: Flux2.rotated(queries, by: rotation),
            keys: Flux2.rotated(keys, by: rotation),
            values: values,
            scale: scale
        )
        let textTokens = text.dim(1)
        return (toOutput[0](attended[0..., textTokens...]), textToOutput(attended[0..., ..<textTokens]))
    }
}

/// A block that keeps text and image in two streams.
final class Flux2DoubleBlock: Module {
    @ModuleInfo(key: "attn") var attention: Flux2JointAttention
    @ModuleInfo(key: "ff") var feedForward: Flux2FeedForward
    @ModuleInfo(key: "ff_context") var textFeedForward: Flux2FeedForward
    let epsilon: Float

    init(_ configuration: Flux2TransformerConfiguration, queryKeyEpsilon: Float) {
        epsilon = Float(configuration.epsilon)
        _attention.wrappedValue = Flux2JointAttention(
            dimensions: configuration.hiddenSize,
            heads: configuration.heads,
            headDimensions: configuration.headDimensions,
            queryKeyEpsilon: queryKeyEpsilon
        )
        _feedForward.wrappedValue = Flux2FeedForward(
            dimensions: configuration.hiddenSize,
            hidden: configuration.feedForwardSize
        )
        _textFeedForward.wrappedValue = Flux2FeedForward(
            dimensions: configuration.hiddenSize,
            hidden: configuration.feedForwardSize
        )
    }

    /// - Parameters:
    ///   - imageModulation: For the image stream: the attention's, then the feed-forward's.
    ///   - textModulation: The same for the text stream.
    func callAsFunction(
        image: MLXArray,
        text: MLXArray,
        imageModulation: [Flux2Modulated],
        textModulation: [Flux2Modulated],
        rotation: Flux2Rotation
    ) -> (image: MLXArray, text: MLXArray) {
        let attended = attention(
            image: imageModulation[0](Flux2.layerNorm(image, eps: epsilon)),
            text: textModulation[0](Flux2.layerNorm(text, eps: epsilon)),
            rotation: rotation
        )
        var image = image + imageModulation[0].gate * attended.image
        var text = text + textModulation[0].gate * attended.text
        image =
            image + imageModulation[1].gate * feedForward(imageModulation[1](Flux2.layerNorm(image, eps: epsilon)))
        text = text + textModulation[1].gate * textFeedForward(textModulation[1](Flux2.layerNorm(text, eps: epsilon)))
        return (image, text)
    }
}

/// Attention and feed-forward of a one-stream block, sharing one projection in and one out.
final class Flux2ParallelAttention: Module {
    @ModuleInfo(key: "to_qkv_mlp_proj") var input: Linear
    @ModuleInfo(key: "norm_q") var queryNorm: RMSNorm
    @ModuleInfo(key: "norm_k") var keyNorm: RMSNorm
    @ModuleInfo(key: "to_out") var output: Linear

    let heads: Int
    let dimensions: Int
    let scale: Float

    init(_ configuration: Flux2TransformerConfiguration, queryKeyEpsilon: Float) {
        heads = configuration.heads
        dimensions = configuration.hiddenSize
        scale = Flux2.attentionScale(width: configuration.headDimensions)
        let hidden = configuration.feedForwardSize
        _input.wrappedValue = Linear(dimensions, dimensions * 3 + hidden * 2, bias: false)
        _queryNorm.wrappedValue = RMSNorm(dimensions: configuration.headDimensions, eps: queryKeyEpsilon)
        _keyNorm.wrappedValue = RMSNorm(dimensions: configuration.headDimensions, eps: queryKeyEpsilon)
        _output.wrappedValue = Linear(dimensions + hidden, dimensions, bias: false)
    }

    func callAsFunction(_ x: MLXArray, rotation: Flux2Rotation) -> MLXArray {
        let projected = split(input(x), indices: [dimensions * 3], axis: -1)
        let parts = split(projected[0], parts: 3, axis: -1).map { Flux2.heads($0, count: heads) }
        let attended = Flux2.attention(
            queries: Flux2.rotated(Flux2.normalized(parts[0], by: queryNorm, as: x.dtype), by: rotation),
            keys: Flux2.rotated(Flux2.normalized(parts[1], by: keyNorm, as: x.dtype), by: rotation),
            values: parts[2],
            scale: scale
        )
        return output(concatenated([attended, Flux2.gated(projected[1])], axis: -1))
    }
}

/// A block that runs text and image as one sequence.
final class Flux2SingleBlock: Module {
    @ModuleInfo(key: "attn") var attention: Flux2ParallelAttention
    let epsilon: Float

    init(_ configuration: Flux2TransformerConfiguration, queryKeyEpsilon: Float) {
        epsilon = Float(configuration.epsilon)
        _attention.wrappedValue = Flux2ParallelAttention(configuration, queryKeyEpsilon: queryKeyEpsilon)
    }

    func callAsFunction(_ x: MLXArray, modulation: Flux2Modulated, rotation: Flux2Rotation) -> MLXArray {
        x + modulation.gate * attention(modulation(Flux2.layerNorm(x, eps: epsilon)), rotation: rotation)
    }
}

/// The last normalization, whose scale and shift come from the timestep too.
final class Flux2OutputNorm: Module {
    let linear: Linear
    let dimensions: Int
    let epsilon: Float

    init(dimensions: Int, epsilon: Float) {
        self.dimensions = dimensions
        self.epsilon = epsilon
        linear = Linear(dimensions, dimensions * 2, bias: false)
    }

    func callAsFunction(_ x: MLXArray, embedding: MLXArray) -> MLXArray {
        let modulation = linear(silu(embedding))
        // The scale is the first half and the shift the second, as diffusers stores them.
        let scale = modulation[0..., ..<dimensions].expandedDimensions(axis: 1)
        let shift = modulation[0..., dimensions...].expandedDimensions(axis: 1)
        return Flux2.layerNorm(x, eps: epsilon) * (1 + scale) + shift
    }
}

final class Flux2Transformer: Module {
    let configuration: Flux2TransformerConfiguration

    @ModuleInfo(key: "x_embedder") var imageEmbedder: Linear
    @ModuleInfo(key: "context_embedder") var textEmbedder: Linear
    @ModuleInfo(key: "time_guidance_embed") var timeEmbedding: Flux2TimeEmbedding
    @ModuleInfo(key: "double_stream_modulation_img") var imageModulation: Flux2Modulation
    @ModuleInfo(key: "double_stream_modulation_txt") var textModulation: Flux2Modulation
    @ModuleInfo(key: "single_stream_modulation") var singleModulation: Flux2Modulation
    @ModuleInfo(key: "transformer_blocks") var doubleBlocks: [Flux2DoubleBlock]
    @ModuleInfo(key: "single_transformer_blocks") var singleBlocks: [Flux2SingleBlock]
    @ModuleInfo(key: "norm_out") var outputNorm: Flux2OutputNorm
    @ModuleInfo(key: "proj_out") var output: Linear

    /// - Parameter queryKeyEpsilon: The epsilon of the normalization of queries and keys,
    ///   when it is not the config's (`Flux2KleinSettings.queryKeyNormEpsilon`).
    init(_ configuration: Flux2TransformerConfiguration, queryKeyEpsilon: Float? = nil) {
        self.configuration = configuration
        let dimensions = configuration.hiddenSize
        let queryKeyEpsilon = queryKeyEpsilon ?? Float(configuration.epsilon)
        _imageEmbedder.wrappedValue = Linear(configuration.inChannels, dimensions, bias: false)
        _textEmbedder.wrappedValue = Linear(configuration.textDimensions, dimensions, bias: false)
        _timeEmbedding.wrappedValue = Flux2TimeEmbedding(
            channels: configuration.timestepChannels,
            dimensions: dimensions
        )
        _imageModulation.wrappedValue = Flux2Modulation(dimensions: dimensions, sets: 2)
        _textModulation.wrappedValue = Flux2Modulation(dimensions: dimensions, sets: 2)
        _singleModulation.wrappedValue = Flux2Modulation(dimensions: dimensions, sets: 1)
        _doubleBlocks.wrappedValue = (0..<configuration.doubleBlocks).map { _ in
            Flux2DoubleBlock(configuration, queryKeyEpsilon: queryKeyEpsilon)
        }
        _singleBlocks.wrappedValue = (0..<configuration.singleBlocks).map { _ in
            Flux2SingleBlock(configuration, queryKeyEpsilon: queryKeyEpsilon)
        }
        _outputNorm.wrappedValue = Flux2OutputNorm(dimensions: dimensions, epsilon: Float(configuration.epsilon))
        _output.wrappedValue = Linear(dimensions, configuration.outChannels, bias: false)
    }

    /// The predicted velocity for each image token: `[1, image tokens, channels]`.
    ///
    /// - Parameters:
    ///   - latents: The noisy image, `[1, image tokens, channels]`.
    ///   - text: The prompt's features, `[1, text tokens, text width]`.
    ///   - timestep: How much noise is left, from 1000 (all of it) down. A value of 1 or
    ///     less is taken to be a sigma and scaled up, as the reference takes it.
    ///   - imagePositions, textPositions: Four coordinates a token (`Flux2Geometry`).
    func callAsFunction(
        latents: MLXArray,
        text: MLXArray,
        timestep: Float,
        imagePositions: [Int32],
        textPositions: [Int32]
    ) -> MLXArray {
        let dtype = latents.dtype
        // The timestep is rounded to the model's precision before anything is made of it.
        var time = MLXArray([timestep]).asType(dtype)
        time = time * which(time.max() .<= 1.0, Float(1000), Float(1)).asType(dtype)
        let embedding = timeEmbedding(time).asType(dtype)

        var image = imageEmbedder(latents)
        var text = textEmbedder(text)
        let axes = configuration.rotaryAxes
        let theta = Float(configuration.rotaryTheta)
        let rotation =
            Flux2Rotation(positions: textPositions, axes: axes, theta: theta)
            + Flux2Rotation(positions: imagePositions, axes: axes, theta: theta)

        let imageModulation = imageModulation(embedding)
        let textModulation = textModulation(embedding)
        for block in doubleBlocks {
            (image, text) = block(
                image: image,
                text: text,
                imageModulation: imageModulation,
                textModulation: textModulation,
                rotation: rotation
            )
        }

        let textTokens = text.dim(1)
        var joined = concatenated([text, image], axis: 1)
        let modulation = singleModulation(embedding)[0]
        for block in singleBlocks {
            joined = block(joined, modulation: modulation, rotation: rotation)
        }
        return output(outputNorm(joined[0..., textTokens...], embedding: embedding))
    }
}
