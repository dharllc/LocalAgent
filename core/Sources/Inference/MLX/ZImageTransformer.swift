import Foundation
import MLX
import MLXNN

// The Z-Image transformer: the network that, given a noisy latent image, a prompt's features
// and how far denoising has got, predicts the direction from noise to image.
//
// This is a port of mflux's (github.com/filipstrand/mflux, MIT: `ZImageTransformer`,
// `ZImageTransformerBlock`, `ZImageContextBlock`, `ZImageAttention`, `FeedForward`,
// `FinalLayer`, `TimestepEmbedder` and `RopeEmbedder` under
// `src/mflux/models/z_image/model/z_image_transformer/`), the MLX implementation that runs the
// released model, cross-read with diffusers' `ZImageTransformer2DModel` (Apache-2.0), which the
// fixtures check mflux against (`Fixtures/ZImage/make_fixtures.py`). Parameter names are
// diffusers' where they can be (`ZImageCheckpoint.targets` says where not). Only what making
// an image from text needs is here: no image inputs (the Omni model's) and no ControlNet.
//
// What it is (a "single-stream" transformer, S3-DiT in its paper):
//
// - **Refiners first.** The image's tokens go through two blocks of their own, which know
//   the time, and the caption's through two of their own, which do not.
// - **Then one sequence.** Image and caption tokens, joined, image first, go through the
//   thirty main blocks, every token attending to every token.
// - **Position by rotation.** Each token has three coordinates (`ZImageSequence`); queries
//   and keys are rotated by angles that depend on them.
// - **The time scales and gates.** In the blocks that know it, root-mean-square
//   normalizations are scaled, and each half of a block gated, by numbers made from the
//   time's embedding. The last layer's normalization is scaled by it too.
//
// Rounding. The weights are bfloat16 and the model computes in bfloat16, except where the
// reference widens to 32 bits: the time's embedding, which is rounded to bfloat16 once made,
// and the rotation of queries and keys, rounded back once rotated. The normalizations compute
// in 32 bits inside MLX's kernels.

/// Attention over one sequence, with its queries and keys normalized and rotated.
final class ZImageAttention: Module {
    @ModuleInfo(key: "to_q") var toQueries: Linear
    @ModuleInfo(key: "to_k") var toKeys: Linear
    @ModuleInfo(key: "to_v") var toValues: Linear
    /// A list in the checkpoint, of the projection and a dropout that has no weights.
    @ModuleInfo(key: "to_out") var toOutput: [Linear]
    @ModuleInfo(key: "norm_q") var queryNorm: RMSNorm
    @ModuleInfo(key: "norm_k") var keyNorm: RMSNorm

    let heads: Int
    let scale: Float

    init(dimensions: Int, heads: Int, queryKeyEpsilon: Float) {
        self.heads = heads
        let width = dimensions / heads
        scale = Float(1 / Double(width).squareRoot())
        _toQueries.wrappedValue = Linear(dimensions, dimensions, bias: false)
        _toKeys.wrappedValue = Linear(dimensions, dimensions, bias: false)
        _toValues.wrappedValue = Linear(dimensions, dimensions, bias: false)
        _toOutput.wrappedValue = [Linear(dimensions, dimensions, bias: false)]
        _queryNorm.wrappedValue = RMSNorm(dimensions: width, eps: queryKeyEpsilon)
        _keyNorm.wrappedValue = RMSNorm(dimensions: width, eps: queryKeyEpsilon)
    }

    func callAsFunction(_ x: MLXArray, rotation: Flux2Rotation) -> MLXArray {
        let (batch, tokens) = (x.dim(0), x.dim(1))
        /// `[batch, tokens, heads * width]` as `[batch, tokens, heads, width]`.
        func perHead(_ y: MLXArray) -> MLXArray { y.reshaped(batch, tokens, heads, -1) }
        let queries = Flux2.rotated(queryNorm(perHead(toQueries(x))).transposed(0, 2, 1, 3), by: rotation)
        let keys = Flux2.rotated(keyNorm(perHead(toKeys(x))).transposed(0, 2, 1, 3), by: rotation)
        let values = perHead(toValues(x)).transposed(0, 2, 1, 3)
        return toOutput[0](Flux2.attention(queries: queries, keys: keys, values: values, scale: scale))
    }
}

/// The feed-forward layer of a block: a gated SiLU.
final class ZImageFeedForward: Module {
    let w1: Linear
    let w2: Linear
    let w3: Linear

    init(dimensions: Int, hidden: Int) {
        w1 = Linear(dimensions, hidden, bias: false)
        w2 = Linear(hidden, dimensions, bias: false)
        w3 = Linear(dimensions, hidden, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        w2(silu(w1(x)) * w3(x))
    }
}

/// A block: attention, then feed-forward, each between two normalizations. A block that
/// knows the time (the noise refiners' and the main ones) has a modulation, which scales the
/// first normalization of each half and gates its output; a caption refiner has none.
final class ZImageBlock: Module {
    let attention: ZImageAttention
    @ModuleInfo(key: "feed_forward") var feedForward: ZImageFeedForward
    @ModuleInfo(key: "attention_norm1") var attentionNorm: RMSNorm
    @ModuleInfo(key: "attention_norm2") var attentionOutputNorm: RMSNorm
    @ModuleInfo(key: "ffn_norm1") var feedForwardNorm: RMSNorm
    @ModuleInfo(key: "ffn_norm2") var feedForwardOutputNorm: RMSNorm
    /// One layer, or none in a caption refiner. A list in the checkpoint.
    @ModuleInfo(key: "adaLN_modulation") var modulation: [Linear]

    init(_ configuration: ZImageTransformerConfiguration, queryKeyEpsilon: Float, knowsTime: Bool) {
        let dimensions = configuration.dimensions
        let epsilon = Float(configuration.epsilon)
        attention = ZImageAttention(
            dimensions: dimensions,
            heads: configuration.heads,
            queryKeyEpsilon: queryKeyEpsilon
        )
        _feedForward.wrappedValue = ZImageFeedForward(dimensions: dimensions, hidden: configuration.feedForwardSize)
        _attentionNorm.wrappedValue = RMSNorm(dimensions: dimensions, eps: epsilon)
        _attentionOutputNorm.wrappedValue = RMSNorm(dimensions: dimensions, eps: epsilon)
        _feedForwardNorm.wrappedValue = RMSNorm(dimensions: dimensions, eps: epsilon)
        _feedForwardOutputNorm.wrappedValue = RMSNorm(dimensions: dimensions, eps: epsilon)
        _modulation.wrappedValue = knowsTime ? [Linear(configuration.timeDimensions, 4 * dimensions)] : []
    }

    /// - Parameter time: The time's embedding, `[1, time width]`, for a block that knows it.
    func callAsFunction(_ x: MLXArray, rotation: Flux2Rotation, time: MLXArray) -> MLXArray {
        guard let modulation = modulation.first else {
            let attended = x + attentionOutputNorm(attention(attentionNorm(x), rotation: rotation))
            return attended + feedForwardOutputNorm(feedForward(feedForwardNorm(attended)))
        }
        let parts = split(modulation(time).expandedDimensions(axis: 1), parts: 4, axis: -1)
        let (attentionScale, attentionGate) = (1 + parts[0], tanh(parts[1]))
        let (feedForwardScale, feedForwardGate) = (1 + parts[2], tanh(parts[3]))
        let attended =
            x
            + attentionGate
            * attentionOutputNorm(attention(attentionNorm(x) * attentionScale, rotation: rotation))
        return attended
            + feedForwardGate * feedForwardOutputNorm(feedForward(feedForwardNorm(attended) * feedForwardScale))
    }
}

/// The time as a vector: cosines and sines of it at a range of frequencies, through two
/// layers.
final class ZImageTimeEmbedding: Module {
    @ModuleInfo(key: "linear_1") var first: Linear
    @ModuleInfo(key: "linear_2") var second: Linear

    /// The width of the sinusoids. 256 in diffusers (`frequency_embedding_size`).
    static let frequencies = 256
    /// The width between the two layers. 1024 in diffusers (`mid_size`).
    static let hidden = 1024

    init(dimensions: Int) {
        _first.wrappedValue = Linear(Self.frequencies, Self.hidden)
        _second.wrappedValue = Linear(Self.hidden, dimensions)
    }

    /// - Parameter time: `[1]`, already multiplied by the config's `t_scale`.
    func callAsFunction(_ time: MLXArray) -> MLXArray {
        let half = Self.frequencies / 2
        let frequencies = MLX.exp(
            MLXArray(Float(-Foundation.log(10000.0))) * MLXArray((0..<half).map { Float($0) }) / Float(half)
        )
        let angles = time.asType(.float32).expandedDimensions(axis: 1) * frequencies.expandedDimensions(axis: 0)
        let sinusoid = concatenated([MLX.cos(angles), MLX.sin(angles)], axis: -1)
        return second(silu(first(sinusoid)))
    }
}

/// The caption's features in the model's width: normalized, then projected.
final class ZImageCaptionEmbedder: Module {
    let norm: RMSNorm
    let linear: Linear

    init(_ configuration: ZImageTransformerConfiguration) {
        norm = RMSNorm(dimensions: configuration.captionDimensions, eps: Float(configuration.epsilon))
        linear = Linear(configuration.captionDimensions, configuration.dimensions)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        linear(norm(x))
    }
}

/// The last layer: a normalization scaled for the time, then a projection to a token's
/// patch of latent pixels.
final class ZImageFinalLayer: Module {
    let linear: Linear
    let modulation: Linear

    init(_ configuration: ZImageTransformerConfiguration) {
        linear = Linear(configuration.dimensions, configuration.patchChannels)
        modulation = Linear(configuration.timeDimensions, configuration.dimensions)
    }

    func callAsFunction(_ x: MLXArray, time: MLXArray) -> MLXArray {
        let scale = (1 + modulation(silu(time))).expandedDimensions(axis: 1)
        return linear(Flux2.layerNorm(x, eps: 1e-6) * scale)
    }
}

final class ZImageTransformer: Module {
    let configuration: ZImageTransformerConfiguration
    let sequenceMultiple: Int

    @ModuleInfo(key: "x_embedder") var imageEmbedder: Linear
    @ModuleInfo(key: "cap_embedder") var captionEmbedder: ZImageCaptionEmbedder
    @ModuleInfo(key: "t_embedder") var timeEmbedding: ZImageTimeEmbedding
    @ModuleInfo(key: "noise_refiner") var imageRefiners: [ZImageBlock]
    @ModuleInfo(key: "context_refiner") var captionRefiners: [ZImageBlock]
    @ModuleInfo(key: "layers") var blocks: [ZImageBlock]
    @ModuleInfo(key: "final_layer") var finalLayer: ZImageFinalLayer
    /// What stands in the place of a padding token of the image, and of the caption.
    @ParameterInfo(key: "x_pad_token") var imagePadding: MLXArray
    @ParameterInfo(key: "cap_pad_token") var captionPadding: MLXArray

    init(_ configuration: ZImageTransformerConfiguration, settings: ZImageSettings = .released) {
        self.configuration = configuration
        sequenceMultiple = settings.sequenceMultiple
        let dimensions = configuration.dimensions
        let epsilon = settings.queryKeyNormEpsilon
        _imageEmbedder.wrappedValue = Linear(configuration.patchChannels, dimensions)
        _captionEmbedder.wrappedValue = ZImageCaptionEmbedder(configuration)
        _timeEmbedding.wrappedValue = ZImageTimeEmbedding(dimensions: configuration.timeDimensions)
        _imageRefiners.wrappedValue = (0..<configuration.refinerLayers).map { _ in
            ZImageBlock(configuration, queryKeyEpsilon: epsilon, knowsTime: true)
        }
        _captionRefiners.wrappedValue = (0..<configuration.refinerLayers).map { _ in
            ZImageBlock(configuration, queryKeyEpsilon: epsilon, knowsTime: false)
        }
        _blocks.wrappedValue = (0..<configuration.layers).map { _ in
            ZImageBlock(configuration, queryKeyEpsilon: epsilon, knowsTime: true)
        }
        _finalLayer.wrappedValue = ZImageFinalLayer(configuration)
        _imagePadding.wrappedValue = MLXArray.zeros([1, dimensions])
        _captionPadding.wrappedValue = MLXArray.zeros([1, dimensions])
    }

    /// The velocity for a latent image: `[channels, height, width]`, as `latents` is.
    ///
    /// - Parameters:
    ///   - latents: The noisy latent image, `[channels, height, width]`, in the model's
    ///     precision. Height and width are even.
    ///   - caption: The prompt's features, `[tokens, caption width]`.
    ///   - time: How far denoising has got: 0 for pure noise, 1 for none
    ///     (`ZImageSchedule.time`).
    func callAsFunction(latents: MLXArray, caption: MLXArray, time: Float) -> MLXArray {
        let dtype = latents.dtype
        let (channels, height, width) = (latents.dim(0), latents.dim(1), latents.dim(2))
        let sequence = ZImageSequence(
            captionTokens: caption.dim(0),
            rows: height / 2,
            columns: width / 2,
            multiple: sequenceMultiple
        )
        let embedding = timeEmbedding(MLXArray([time]) * Float(configuration.timeScale)).asType(dtype)
        let axes = configuration.rotaryAxes
        let theta = Float(configuration.rotaryTheta)

        var image = padded(
            imageEmbedder(patched(latents)),
            with: imagePadding,
            by: sequence.padding(of: sequence.imageTokens)
        )
        let imageRotation = Flux2Rotation(positions: sequence.imagePositions, axes: axes, theta: theta)
        for block in imageRefiners {
            image = block(image, rotation: imageRotation, time: embedding)
        }

        var text = padded(
            captionEmbedder(caption.expandedDimensions(axis: 0)),
            with: captionPadding,
            by: sequence.padding(of: sequence.captionTokens)
        )
        let captionRotation = Flux2Rotation(positions: sequence.captionPositions, axes: axes, theta: theta)
        for block in captionRefiners {
            text = block(text, rotation: captionRotation, time: embedding)
        }

        var joined = concatenated([image, text], axis: 1)
        let rotation = imageRotation + captionRotation
        for block in blocks {
            joined = block(joined, rotation: rotation, time: embedding)
        }
        let output = finalLayer(joined, time: embedding)[0, ..<sequence.imageTokens]
        // A token's channels are its four latent pixels (top left, top right, bottom left,
        // bottom right), each with every latent channel.
        let unpatched = output.reshaped(height / 2, width / 2, 2, 2, channels)
            .transposed(4, 0, 2, 1, 3)
            .reshaped(channels, height, width)
        return -unpatched
    }

    /// A latent image as tokens: `[1, tokens, 4 * channels]`, row by row.
    private func patched(_ latents: MLXArray) -> MLXArray {
        let (channels, height, width) = (latents.dim(0), latents.dim(1), latents.dim(2))
        return latents.reshaped(channels, height / 2, 2, width / 2, 2)
            .transposed(1, 3, 2, 4, 0)
            .reshaped(1, height / 2 * (width / 2), 4 * channels)
    }

    /// `tokens` with `count` copies of `padding` after them.
    private func padded(_ tokens: MLXArray, with padding: MLXArray, by count: Int) -> MLXArray {
        guard count > 0 else { return tokens }
        let fill = broadcast(padding.asType(tokens.dtype), to: [count, tokens.dim(-1)])
        return concatenated([tokens, fill.expandedDimensions(axis: 0)], axis: 1)
    }
}
