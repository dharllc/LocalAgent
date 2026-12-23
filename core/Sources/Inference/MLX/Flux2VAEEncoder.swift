import Foundation
import MLX
import MLXNN

// The encoder of FLUX.2's autoencoder: a picture to the latents a new image starts from.
//
// This is a port of the reference implementation in mflux (github.com/filipstrand/mflux,
// MIT, 0.24.0: `Flux2Encoder`, `Flux2DownEncoderBlock2D`, `Flux2Downsample2D`,
// `Flux2ResnetBlock2D`, `Flux2AttentionBlock` and `Flux2VAE.encode` under
// `src/mflux/models/flux2/model/flux2_vae/`, as `VAEUtil.encode` calls it), cross-read with
// diffusers' `AutoencoderKLFlux2` (Apache-2.0). Module and parameter names are the
// checkpoint's. The residual blocks and the attention layer are the decoder's modules
// (`Flux2ResnetBlock`, `Flux2MidBlock`); the encoder computes them over the whole picture,
// as the reference does, where the decoder works in strips.
//
// What it does: a convolution, four levels of residual blocks, each level but the last
// halving the picture, the middle block with its attention layer, and a convolution to twice
// the latent channels, followed by a 1 by 1 one (`quant_conv`). The first half of what that
// makes is the mean, which is the latent the reference takes (it does not sample): one latent
// pixel for 8 by 8 pixels. The tokens the transformer reads are made of it by
// `Flux2VAEDecoder.packed`.
//
// Precision, as in the reference. The picture is given in 32-bit floats, and the first
// convolution's weights are widened to meet it, so the stream between blocks stays in 32
// bits; inside a block each normalization is computed in 32 bits and rounded to the model's
// precision, in which the convolutions after it run. The last normalization is rounded the
// same way, and the convolutions after it run in the model's precision.
//
// Memory. A megapixel's first level holds 128 channels at full size: half a gigabyte a copy
// in 32 bits, and group normalization and the convolutions make several such copies. Built
// as one graph, as the reference builds it, or a block at a time, the encoder needs 5.7 GB
// beyond the weights for a picture of a megapixel, because MLX keeps a piece of work's
// temporary arrays until all of it is done; mflux's encoder needs the same. So each
// normalization, each convolution and each block is evaluated before the next is built,
// which needs 2.7 GB and changes no number.

/// A convolution that halves the picture.
final class Flux2Downsampler: Module {
    let conv: Conv2d

    init(channels: Int) {
        conv = Conv2d(inputChannels: channels, outputChannels: channels, kernelSize: 3, stride: 2)
    }
}

final class Flux2DownBlock: Module {
    let resnets: [Flux2ResnetBlock]
    /// One, or none in the last level.
    let downsamplers: [Flux2Downsampler]

    init(input: Int, output: Int, layers: Int, groups: Int, halves: Bool) {
        resnets = (0..<layers).map {
            Flux2ResnetBlock(input: $0 == 0 ? input : output, output: output, groups: groups)
        }
        downsamplers = halves ? [Flux2Downsampler(channels: output)] : []
    }
}

final class Flux2Encoder: Module {
    @ModuleInfo(key: "conv_in") var input: Conv2d
    @ModuleInfo(key: "down_blocks") var levels: [Flux2DownBlock]
    @ModuleInfo(key: "mid_block") var middle: Flux2MidBlock
    @ModuleInfo(key: "conv_norm_out") var outputNorm: GroupNorm
    @ModuleInfo(key: "conv_out") var output: Conv2d

    init(_ configuration: Flux2VAEConfiguration) {
        // From the finest level to the coarsest.
        let channels = configuration.blockChannels
        let groups = configuration.groups
        let coarsest = channels[channels.count - 1]
        _input.wrappedValue = Conv2d(inputChannels: 3, outputChannels: channels[0], kernelSize: 3, padding: 1)
        _levels.wrappedValue = channels.indices.map { level in
            Flux2DownBlock(
                input: channels[max(level - 1, 0)],
                output: channels[level],
                layers: configuration.layersPerBlock,
                groups: groups,
                halves: level < channels.count - 1
            )
        }
        _middle.wrappedValue = Flux2MidBlock(channels: coarsest, groups: groups)
        _outputNorm.wrappedValue = GroupNorm(
            groupCount: groups,
            dimensions: coarsest,
            eps: Flux2VAEConfiguration.groupNormEpsilon,
            pytorchCompatible: true
        )
        _output.wrappedValue = Conv2d(
            inputChannels: coarsest,
            outputChannels: 2 * configuration.latentChannels,
            kernelSize: 3,
            padding: 1
        )
    }
}

/// The encoder half of FLUX.2's autoencoder, and the convolution after it: the tensors of
/// the checkpoint's `vae` file under `encoder.` and `quant_conv.`
/// (`Flux2KleinCheckpoint.isEncoderParameter`). The rest are `Flux2VAEDecoder`'s.
final class Flux2VAEEncoder: Module {
    let configuration: Flux2VAEConfiguration
    let encoder: Flux2Encoder
    @ModuleInfo(key: "quant_conv") var quantization: Conv2d

    init(_ configuration: Flux2VAEConfiguration) {
        self.configuration = configuration
        encoder = Flux2Encoder(configuration)
        _quantization.wrappedValue = Conv2d(
            inputChannels: 2 * configuration.latentChannels,
            outputChannels: 2 * configuration.latentChannels,
            kernelSize: 1
        )
    }

    /// The latent image of a picture: `[batch, height / 8, width / 8, latent channels]`, in
    /// `precision`.
    ///
    /// - Parameters:
    ///   - picture: `[batch, height, width, 3]`, in 32-bit floats between -1 and 1
    ///     (`Flux2ReferenceImage.values`), as the reference gives it.
    ///   - precision: What the model computes in.
    func callAsFunction(_ picture: MLXArray, precision: DType) -> MLXArray {
        var x = evaluated(encoder.input(picture))
        for level in encoder.levels {
            for resnet in level.resnets {
                x = evaluated(residual(resnet, x, precision: precision))
            }
            for downsampler in level.downsamplers {
                x = evaluated(halved(x, convolution: downsampler.conv))
            }
        }
        x = evaluated(residual(encoder.middle.resnets[0], x, precision: precision))
        for attention in encoder.middle.attentions {
            x = evaluated(attended(attention, x, precision: precision))
        }
        x = evaluated(residual(encoder.middle.resnets[1], x, precision: precision))
        x = encoder.outputNorm(x.asType(.float32)).asType(precision)
        x = quantization(encoder.output(silu(x).asType(precision)))
        // The mean. The reference then takes off a shift of 0 and scales by 1, which changes
        // no number.
        return split(x, parts: 2, axis: -1)[0]
    }

    private func evaluated(_ x: MLXArray) -> MLXArray {
        eval(x)
        return x
    }

    /// A residual block over the whole picture: `Flux2ResnetBlock2D` of the reference. Each
    /// normalization and each convolution is evaluated before the next is built.
    private func residual(_ block: Flux2ResnetBlock, _ x: MLXArray, precision: DType) -> MLXArray {
        var hidden = evaluated(silu(block.norm1(x.asType(.float32)).asType(precision)))
        hidden = evaluated(block.conv1(hidden))
        hidden = evaluated(silu(block.norm2(hidden.asType(.float32)).asType(precision)))
        hidden = evaluated(block.conv2(hidden))
        return hidden + (block.shortcut.map { $0(x) } ?? x)
    }

    /// The picture with a row of zeros below it and a column to its right, through a 3 by 3
    /// convolution of stride 2: half as wide and half as high.
    private func halved(_ x: MLXArray, convolution: Conv2d) -> MLXArray {
        convolution(padded(x, widths: [[0, 0], [0, 1], [0, 1], [0, 0]]))
    }

    /// Attention of every pixel to every pixel, in one piece: `Flux2AttentionBlock` of the
    /// reference.
    private func attended(_ block: Flux2DecoderAttention, _ x: MLXArray, precision: DType) -> MLXArray {
        let (batch, height, width, channels) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let normalized = block.norm(x.asType(.float32)).asType(precision)
        func projected(_ projection: Linear) -> MLXArray {
            projection(normalized).reshaped(batch, height * width, 1, channels).transposed(0, 2, 1, 3)
        }
        let attended = MLXFast.scaledDotProductAttention(
            queries: projected(block.toQueries),
            keys: projected(block.toKeys),
            values: projected(block.toValues),
            scale: Flux2.attentionScale(width: channels),
            mask: nil
        )
        return x + block.toOutput[0](attended.transposed(0, 2, 1, 3).reshaped(batch, height, width, channels))
    }
}
