import Foundation
import MLX
import MLXNN

// The decoder of FLUX.2's autoencoder: finished latents to pixels.
//
// This is a port of the reference implementation in mflux (github.com/filipstrand/mflux,
// MIT: `Flux2VAE.unpack_packed_latents` and `Flux2Decoder` under
// `src/mflux/models/flux2/model/flux2_vae/`, and the decode that mflux actually runs for
// this model, `VAEBlockDecoder` with strips, in `src/mflux/models/common/vae/`), cross-read
// with diffusers' `AutoencoderKLFlux2` (Apache-2.0). Module and parameter names are the
// checkpoint's. The encoder half of the autoencoder, for the pictures a new image starts
// from, is `Flux2VAEEncoder`; their latents are made into tokens here (`packed`), with the
// statistics the decoder holds.
//
// What it does: the latents are un-normalized with the statistics the checkpoint keeps
// (`bn`), each token's 128 channels are laid out as 2 by 2 latent pixels of 32, and a
// convolutional decoder (residual blocks, one attention layer, three doublings) makes 8 by
// 8 pixels from each latent pixel.
//
// Memory. A 1024 by 1024 image is 512 channels at 256 by 256 and 128 channels at full size
// on the way, and group normalization is computed in 32 bits. So each layer is computed a
// strip of 128 rows at a time (`Flux2DecoderRows`): the layer's output is kept whole in
// bfloat16, but its 32-bit copies exist for one strip only. The statistics of the
// normalization are summed over the whole image first, so every strip is normalized as the
// whole image would be. Arrays are kept in MLX's layout (rows, columns, channels)
// throughout; the reference moves between that and channels-first, which changes no number.

final class Flux2ResnetBlock: Module {
    let norm1: GroupNorm
    let conv1: Conv2d
    let norm2: GroupNorm
    let conv2: Conv2d
    /// A 1 by 1 convolution of the block's input, where it changes the channels.
    @ModuleInfo(key: "conv_shortcut") var shortcut: Conv2d?

    init(input: Int, output: Int, groups: Int) {
        let epsilon = Flux2VAEConfiguration.groupNormEpsilon
        norm1 = GroupNorm(groupCount: groups, dimensions: input, eps: epsilon, pytorchCompatible: true)
        conv1 = Conv2d(inputChannels: input, outputChannels: output, kernelSize: 3, padding: 1)
        norm2 = GroupNorm(groupCount: groups, dimensions: output, eps: epsilon, pytorchCompatible: true)
        conv2 = Conv2d(inputChannels: output, outputChannels: output, kernelSize: 3, padding: 1)
        _shortcut.wrappedValue =
            input == output ? nil : Conv2d(inputChannels: input, outputChannels: output, kernelSize: 1)
    }
}

final class Flux2DecoderAttention: Module {
    @ModuleInfo(key: "group_norm") var norm: GroupNorm
    @ModuleInfo(key: "to_q") var toQueries: Linear
    @ModuleInfo(key: "to_k") var toKeys: Linear
    @ModuleInfo(key: "to_v") var toValues: Linear
    /// A list in the checkpoint, of the projection and a dropout that has no weights.
    @ModuleInfo(key: "to_out") var toOutput: [Linear]

    init(channels: Int, groups: Int) {
        _norm.wrappedValue = GroupNorm(
            groupCount: groups,
            dimensions: channels,
            eps: Flux2VAEConfiguration.groupNormEpsilon,
            pytorchCompatible: true
        )
        _toQueries.wrappedValue = Linear(channels, channels)
        _toKeys.wrappedValue = Linear(channels, channels)
        _toValues.wrappedValue = Linear(channels, channels)
        _toOutput.wrappedValue = [Linear(channels, channels)]
    }
}

final class Flux2MidBlock: Module {
    let resnets: [Flux2ResnetBlock]
    let attentions: [Flux2DecoderAttention]

    init(channels: Int, groups: Int) {
        resnets = (0..<2).map { _ in Flux2ResnetBlock(input: channels, output: channels, groups: groups) }
        attentions = [Flux2DecoderAttention(channels: channels, groups: groups)]
    }
}

final class Flux2Upsampler: Module {
    let conv: Conv2d

    init(channels: Int) {
        conv = Conv2d(inputChannels: channels, outputChannels: channels, kernelSize: 3, padding: 1)
    }
}

final class Flux2UpBlock: Module {
    let resnets: [Flux2ResnetBlock]
    /// One, or none in the last level.
    let upsamplers: [Flux2Upsampler]

    init(input: Int, output: Int, layers: Int, groups: Int, doubles: Bool) {
        resnets = (0..<layers).map {
            Flux2ResnetBlock(input: $0 == 0 ? input : output, output: output, groups: groups)
        }
        upsamplers = doubles ? [Flux2Upsampler(channels: output)] : []
    }
}

final class Flux2Decoder: Module {
    @ModuleInfo(key: "conv_in") var input: Conv2d
    @ModuleInfo(key: "mid_block") var middle: Flux2MidBlock
    @ModuleInfo(key: "up_blocks") var levels: [Flux2UpBlock]
    @ModuleInfo(key: "conv_norm_out") var outputNorm: GroupNorm
    @ModuleInfo(key: "conv_out") var output: Conv2d

    init(_ configuration: Flux2VAEConfiguration) {
        // From the coarsest level to the finest.
        let channels = Array(configuration.blockChannels.reversed())
        let groups = configuration.groups
        _input.wrappedValue = Conv2d(
            inputChannels: configuration.latentChannels,
            outputChannels: channels[0],
            kernelSize: 3,
            padding: 1
        )
        _middle.wrappedValue = Flux2MidBlock(channels: channels[0], groups: groups)
        _levels.wrappedValue = channels.indices.map { level in
            Flux2UpBlock(
                input: channels[max(level - 1, 0)],
                output: channels[level],
                layers: configuration.layersPerBlock + 1,
                groups: groups,
                doubles: level < channels.count - 1
            )
        }
        _outputNorm.wrappedValue = GroupNorm(
            groupCount: groups,
            dimensions: channels[channels.count - 1],
            eps: Flux2VAEConfiguration.groupNormEpsilon,
            pytorchCompatible: true
        )
        _output.wrappedValue = Conv2d(
            inputChannels: channels[channels.count - 1],
            outputChannels: configuration.outChannels,
            kernelSize: 3,
            padding: 1
        )
    }
}

/// The mean and variance of each channel of the packed latents, over the data the
/// autoencoder was trained on. The transformer works on latents normalized by them.
final class Flux2LatentStatistics: Module {
    @ParameterInfo(key: "running_mean") var mean: MLXArray
    @ParameterInfo(key: "running_var") var variance: MLXArray

    init(channels: Int) {
        _mean.wrappedValue = MLXArray.zeros([channels])
        _variance.wrappedValue = MLXArray.ones([channels])
    }
}

final class Flux2VAEDecoder: Module {
    let configuration: Flux2VAEConfiguration
    let decoder: Flux2Decoder
    /// FLUX.2's only (`Flux2VAEConfiguration.Latents.packed`).
    @ModuleInfo(key: "post_quant_conv") var postQuantization: Conv2d?
    /// FLUX.2's only.
    @ModuleInfo(key: "bn") var statistics: Flux2LatentStatistics?

    init(_ configuration: Flux2VAEConfiguration) {
        self.configuration = configuration
        decoder = Flux2Decoder(configuration)
        if case .packed = configuration.latents {
            _postQuantization.wrappedValue = Conv2d(
                inputChannels: configuration.latentChannels,
                outputChannels: configuration.latentChannels,
                kernelSize: 1
            )
            _statistics.wrappedValue = Flux2LatentStatistics(channels: 4 * configuration.latentChannels)
        } else {
            _postQuantization.wrappedValue = nil
            _statistics.wrappedValue = nil
        }
    }

    /// Latents as FLUX.2's transformer has them, `[batch, rows, columns, 4 * latent
    /// channels]`, to the latent image the decoder reads: `[batch, 2 * rows, 2 * columns,
    /// latent channels]`. Only for packed latents, whose statistics the checkpoint keeps.
    func unpacked(_ packed: MLXArray) -> MLXArray {
        let latents: MLXArray
        if let statistics, let epsilon = configuration.batchNormEpsilon {
            let deviation = MLX.sqrt(statistics.variance + Float(epsilon))
            latents = packed * deviation + statistics.mean
        } else {
            latents = packed
        }
        let (batch, rows, columns) = (latents.dim(0), latents.dim(1), latents.dim(2))
        // A token's channels are its latent channels, each with its four pixels: top left,
        // top right, bottom left, bottom right.
        return latents.reshaped(batch, rows, columns, configuration.latentChannels, 2, 2)
            .transposed(0, 1, 4, 2, 5, 3)
            .reshaped(batch, rows * 2, columns * 2, configuration.latentChannels)
    }

    /// A latent image as FLUX.2's transformer reads it, the other way from `unpacked`:
    /// `[batch, 2 * rows, 2 * columns, latent channels]` to `[batch, rows * columns, 4 *
    /// latent channels]`, a token for each 2 by 2 latent pixels, row by row, normalized by the
    /// statistics the checkpoint keeps. Only for packed latents, whose statistics the
    /// checkpoint keeps.
    ///
    /// mflux's `patchify_latents`, `bn_normalize_vae_encoded_latents` and `pack_latents`:
    /// the statistics are rounded to the latents' precision first.
    func packed(_ latents: MLXArray) -> MLXArray {
        let (batch, height, width, channels) = (latents.dim(0), latents.dim(1), latents.dim(2), latents.dim(3))
        // A token's channels are its latent channels, each with its four pixels: top left,
        // top right, bottom left, bottom right.
        var tokens = latents.reshaped(batch, height / 2, 2, width / 2, 2, channels)
            .transposed(0, 1, 3, 5, 2, 4)
            .reshaped(batch, height / 2, width / 2, 4 * channels)
        if let statistics, let epsilon = configuration.batchNormEpsilon {
            let mean = statistics.mean.asType(latents.dtype)
            let deviation = MLX.sqrt(statistics.variance + Float(epsilon)).asType(latents.dtype)
            tokens = (tokens - mean) / deviation
        }
        return tokens.reshaped(batch, (height / 2) * (width / 2), 4 * channels)
    }

    /// The image for FLUX.2's packed latents: `[batch, height, width, 3]`, in about -1 to 1.
    ///
    /// - Parameters:
    ///   - stripRows: Rows of a layer computed at a time.
    ///   - attentionChunk: Queries the attention layer answers at a time.
    func callAsFunction(_ packed: MLXArray, stripRows: Int, attentionChunk: Int) -> MLXArray {
        decode(unpacked(packed), stripRows: stripRows, attentionChunk: attentionChunk)
    }

    /// The image for a latent image as the decoder reads it, `[batch, rows, columns,
    /// latent channels]`: `[batch, height, width, 3]`, in about -1 to 1.
    func decode(_ latents: MLXArray, stripRows: Int, attentionChunk: Int) -> MLXArray {
        let strips = Strips(rows: stripRows, precision: latents.dtype)
        var x = postQuantization.map { $0(latents) } ?? latents
        x = strips.evaluated(decoder.input(x))
        x = strips.resnet(decoder.middle.resnets[0], x)
        for attention in decoder.middle.attentions {
            x = strips.attention(attention, x, chunk: attentionChunk)
        }
        x = strips.resnet(decoder.middle.resnets[1], x)
        for level in decoder.levels {
            for resnet in level.resnets {
                x = strips.resnet(resnet, x)
            }
            for upsampler in level.upsamplers {
                x = strips.doubled(x, convolution: upsampler.conv)
            }
        }
        return strips.mapped(x, norm: decoder.outputNorm) { source, strip, height in
            strips.convolution(decoder.output, of: source, rows: strip, height: height)
        }
    }

    /// The decoder's layers, a strip of rows at a time.
    struct Strips {
        let rows: Int
        /// The precision the layers compute in; normalization is in 32 bits.
        let precision: DType

        /// Makes the rows of a strip, given the normalized, activated input for any rows.
        typealias RowMaker = (_ source: (Range<Int>) -> MLXArray, _ strip: Range<Int>, _ height: Int) -> MLXArray

        func evaluated(_ x: MLXArray) -> MLXArray {
            eval(x)
            return x
        }

        func joined(_ parts: [MLXArray]) -> MLXArray {
            parts.count == 1 ? parts[0] : evaluated(concatenated(parts, axis: 1))
        }

        /// Group normalization and SiLU of `x`, then `rows` of each strip, strip by strip.
        func mapped(_ x: MLXArray, norm: GroupNorm, _ rows: RowMaker) -> MLXArray {
            let height = x.dim(1)
            let (mean, inverseDeviation) = statistics(of: x, groups: norm.groupCount, epsilon: norm.eps)
            let source: (Range<Int>) -> MLXArray = { range in
                self.normalized(x[0..., range], norm: norm, mean: mean, inverseDeviation: inverseDeviation)
            }
            return joined(
                Flux2DecoderRows.strips(height: height, rows: self.rows).map { evaluated(rows(source, $0, height)) }
            )
        }

        /// The mean of each group of channels over the whole image, and one over its
        /// standard deviation, summed a strip at a time in 32 bits. Consecutive channels
        /// make a group.
        func statistics(of x: MLXArray, groups: Int, epsilon: Float) -> (MLXArray, MLXArray) {
            let (batch, height, channels) = (x.dim(0), x.dim(1), x.dim(3))
            let count = x.size / (batch * groups)
            let ranges = Flux2DecoderRows.strips(height: height, rows: rows)
            func grouped(_ range: Range<Int>) -> MLXArray {
                x[0..., range].asType(.float32).reshaped(batch, -1, groups, channels / groups)
            }
            var total = MLXArray.zeros([batch, groups], dtype: .float32)
            for range in ranges {
                total = evaluated(total + grouped(range).sum(axes: [1, 3]))
            }
            let mean = total / Float(count)
            var squares = MLXArray.zeros([batch, groups], dtype: .float32)
            for range in ranges {
                let difference = grouped(range) - mean.reshaped(batch, 1, groups, 1)
                squares = evaluated(squares + (difference * difference).sum(axes: [1, 3]))
            }
            return (mean, rsqrt(squares / Float(count) + epsilon))
        }

        /// Rows normalized with the whole image's statistics, scaled and shifted by the
        /// normalization's weights, rounded to the model's precision, through a SiLU.
        func normalized(_ x: MLXArray, norm: GroupNorm, mean: MLXArray, inverseDeviation: MLXArray) -> MLXArray {
            let (batch, height, width, channels) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
            let groups = norm.groupCount
            var wide = x.asType(.float32).reshaped(batch, height, width, groups, channels / groups)
            wide =
                (wide - mean.reshaped(batch, 1, 1, groups, 1)) * inverseDeviation.reshaped(batch, 1, 1, groups, 1)
            wide = wide.reshaped(batch, height, width, channels)
            if let weight = norm.weight, let bias = norm.bias {
                wide = wide * weight + bias
            }
            return silu(wide.asType(precision))
        }

        /// The rows `rows` of a 3 by 3 convolution's output.
        func convolution(
            _ convolution: Conv2d,
            of source: (Range<Int>) -> MLXArray,
            rows: Range<Int>,
            height: Int
        ) -> MLXArray {
            let halo = Flux2DecoderRows.halo(of: rows, height: height)
            let input = padded(
                source(halo.rows),
                widths: [[0, 0], [halo.zerosAbove, halo.zerosBelow], [1, 1], [0, 0]]
            )
            let output = conv2d(input, convolution.weight)
            return convolution.bias.map { output + $0 } ?? output
        }

        func resnet(_ block: Flux2ResnetBlock, _ x: MLXArray) -> MLXArray {
            let hidden = mapped(x, norm: block.norm1) { source, strip, height in
                convolution(block.conv1, of: source, rows: strip, height: height)
            }
            return mapped(hidden, norm: block.norm2) { source, strip, height in
                let input = x[0..., strip]
                let residual = block.shortcut.map { $0(input) } ?? input
                return convolution(block.conv2, of: source, rows: strip, height: height) + residual
            }
        }

        /// `x` with every pixel made four, then a 3 by 3 convolution.
        func doubled(_ x: MLXArray, convolution: Conv2d) -> MLXArray {
            let (batch, lowHeight, lowWidth, channels) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
            let height = 2 * lowHeight
            let source: (Range<Int>) -> MLXArray = { range in
                let from = Flux2DecoderRows.doubled(range)
                let count = from.rows.count
                let low = x[0..., from.rows].reshaped(batch, count, 1, lowWidth, 1, channels)
                return broadcast(low, to: [batch, count, 2, lowWidth, 2, channels])
                    .reshaped(batch, 2 * count, 2 * lowWidth, channels)[0..., from.skip..<(from.skip + range.count)]
            }
            return joined(
                Flux2DecoderRows.strips(height: height, rows: rows).map {
                    evaluated(self.convolution(convolution, of: source, rows: $0, height: height))
                }
            )
        }

        /// Attention of every pixel to every pixel, its queries a chunk at a time, so the
        /// table of scores is never larger than a chunk by the image.
        func attention(_ block: Flux2DecoderAttention, _ x: MLXArray, chunk: Int) -> MLXArray {
            let (batch, height, width, channels) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
            let normalized = block.norm(x.asType(.float32)).asType(precision)
            func projected(_ projection: Linear) -> MLXArray {
                projection(normalized).reshaped(batch, height * width, 1, channels).transposed(0, 2, 1, 3)
            }
            let (queries, keys, values) = (
                projected(block.toQueries), projected(block.toKeys), projected(block.toValues)
            )
            eval(queries, keys, values)
            let scale = Flux2.attentionScale(width: channels)
            let parts = stride(from: 0, to: height * width, by: chunk).map { start in
                evaluated(
                    MLXFast.scaledDotProductAttention(
                        queries: queries[0..., 0..., start..<min(start + chunk, height * width)],
                        keys: keys,
                        values: values,
                        scale: scale,
                        mask: nil
                    )
                )
            }
            let attended = concatenated(parts, axis: 2).transposed(0, 2, 1, 3).reshaped(batch, height, width, channels)
            return evaluated(x + block.toOutput[0](attended))
        }
    }
}
