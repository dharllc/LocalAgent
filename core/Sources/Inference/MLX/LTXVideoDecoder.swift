import Foundation
import MLX
import MLXNN

// LTX-2.3's video autoencoder, its decoding half: 128 latent channels to RGB, 8 times longer
// in time and 32 times larger in space. And the latent upscaler that doubles a latent's
// width and height between the two passes.
//
// Ports of `VideoVAE.swift` and `Upsampler.swift` in ltx-2-mlx-swift
// (github.com/xocialize/ltx-2-mlx-swift, Apache-2.0), themselves ports of
// `ltx_core_mlx/model/video_vae` and `model/upsampler` in ltx-2-mlx
// (github.com/dgrauet/ltx-2-mlx, MIT). Both compute in 32 bits. Convolution weights are
// stored as PyTorch lays them out and are turned into MLX's layout when loaded
// (`LTXVideoPipeline`).

/// The decoder of the video autoencoder (`vae.decoder.*` and `vae.per_channel_statistics.*`).
struct LTXVideoDecoder {
    let weights: LTXWeights

    /// Residual blocks of the stages at even positions; the stages between them upsample by
    /// (space, time).
    static let residualBlocks: [Int: Int] = [0: 2, 2: 2, 4: 4, 6: 6, 8: 4]
    static let upsampling: [(space: Int, time: Int)] = [(2, 2), (2, 2), (1, 2), (2, 1)]

    /// One window of the latent decoded (`LTXDecodeWindow`): the frames it is for as RGB in
    /// -1...1, `[frames, height, width, 3]`, 32 bits.
    ///
    /// - Parameter latent: `[1, 128, frames, height, width]`, normalized as the transformer
    ///   makes it.
    func decode(_ latent: MLXArray, window: LTXDecodeWindow) -> MLXArray {
        var x = latent[0..., 0..., window.latentFrames].asType(.float32).transposed(0, 2, 3, 4, 1)
        x = denormalize(x)
        x = convolution(x, "conv_in")
        var upsample = 0
        for stage in 0..<9 {
            if let blocks = Self.residualBlocks[stage] {
                for block in 0..<blocks {
                    let p = "up_blocks.\(stage).res_blocks.\(block)"
                    let residual = x
                    x = convolution(silu(pixelNorm(x)), "\(p).conv1")
                    eval(x)
                    x = convolution(silu(pixelNorm(x)), "\(p).conv2") + residual
                    eval(x)
                }
            } else {
                x = convolution(x, "up_blocks.\(stage).conv")
                let factor = Self.upsampling[upsample]
                x = depthToSpace(x, space: factor.space, time: factor.time)
                // The first latent frame stands for one frame, not `time`.
                if factor.time > 1 { x = x[0..., 1...] }
                upsample += 1
                eval(x)
            }
        }
        x = convolution(silu(pixelNorm(x)), "conv_out")
        let frames = unpatchify(x, patch: 4)[0, window.keptFrames]
        eval(frames)
        return frames
    }

    /// A non-causal 3D convolution of kernel 3: the edge frames repeated in time, zeros in space.
    private func convolution(_ x: MLXArray, _ prefix: String) -> MLXArray {
        let first = x[0..., 0..<1]
        let last = x[0..., (x.dim(1) - 1)...]
        let padded = concatenated([first, x, last], axis: 1)
        // Padding of one in time as well keeps MLX on its implicit-GEMM kernel; the two extra
        // frames it makes are dropped.
        let y = conv3d(padded, weights["\(prefix).conv.weight"], stride: 1, padding: 1)
        return y[0..., 1..<(y.dim(1) - 1)] + weights["\(prefix).conv.bias"]
    }

    private func denormalize(_ x: MLXArray) -> MLXArray {
        x * weights["per_channel_statistics.std-of-means"].reshaped(1, 1, 1, 1, -1)
            + weights["per_channel_statistics.mean-of-means"].reshaped(1, 1, 1, 1, -1)
    }

    private func pixelNorm(_ x: MLXArray) -> MLXArray {
        ltxRMSNorm(x, epsilon: 1e-8)
    }

    /// `[b, d, h, w, c * time * space²]` to `[b, d * time, h * space, w * space, c]`.
    private func depthToSpace(_ x: MLXArray, space: Int, time: Int) -> MLXArray {
        let (b, d, h, w, all) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
        let c = all / (space * space * time)
        return x.reshaped(b, d, h, w, c, time, space, space)
            .transposed(0, 1, 5, 2, 6, 3, 7, 4)
            .reshaped(b, d * time, h * space, w * space, c)
    }

    /// The last patch: `[b, f, h, w, c * patch²]` to `[b, f, h * patch, w * patch, c]`,
    /// columns before rows within each patch.
    private func unpatchify(_ x: MLXArray, patch: Int) -> MLXArray {
        let (b, f, h, w, all) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
        let c = all / (patch * patch)
        return x.reshaped(b, f, h, w, c, patch, patch)
            .transposed(0, 1, 2, 6, 3, 5, 4)
            .reshaped(b, f, h * patch, w * patch, c)
    }

    /// A latent as the upscaler takes it, out of the transformer's normalization, and back.
    func denormalizeLatent(_ latent: MLXArray) -> MLXArray {
        let x = latent.asType(.float32).transposed(0, 2, 3, 4, 1)
        return denormalize(x).transposed(0, 4, 1, 2, 3)
    }

    func normalizeLatent(_ latent: MLXArray) -> MLXArray {
        let x = latent.asType(.float32).transposed(0, 2, 3, 4, 1)
        let mean = weights["per_channel_statistics.mean-of-means"].reshaped(1, 1, 1, 1, -1)
        let std = weights["per_channel_statistics.std-of-means"].reshaped(1, 1, 1, 1, -1)
        return ((x - mean) / std).transposed(0, 4, 1, 2, 3)
    }
}

/// The spatial latent upscaler, ×2 (`ltx-2.3-spatial-upscaler-x2-1.1.safetensors`): it works
/// on latents out of the transformer's normalization.
struct LTXLatentUpscaler {
    let weights: LTXWeights

    /// `[1, 128, frames, height, width]` to `[1, 128, frames, height * 2, width * 2]`.
    func callAsFunction(_ latent: MLXArray) -> MLXArray {
        var x = latent.asType(.float32).transposed(0, 2, 3, 4, 1)
        x = silu(groupNorm(convolution(x, "initial_conv"), "initial_norm"))
        for index in 0..<4 { x = residual(x, "res_blocks.\(index)") }
        let (b, d, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
        var frames = x.reshaped(b * d, h, w, c)
        frames = conv2d(frames, weights["upsampler.0.weight"], stride: 1, padding: 1) + weights["upsampler.0.bias"]
        let channels = frames.dim(-1) / 4
        frames = frames.reshaped(b * d, h, w, channels, 2, 2).transposed(0, 1, 4, 2, 5, 3)
            .reshaped(b * d, h * 2, w * 2, channels)
        x = frames.reshaped(b, d, h * 2, w * 2, channels)
        for index in 0..<4 { x = residual(x, "post_upsample_res_blocks.\(index)") }
        x = convolution(x, "final_conv")
        eval(x)
        return x.transposed(0, 4, 1, 2, 3)
    }

    private func residual(_ x: MLXArray, _ prefix: String) -> MLXArray {
        var y = silu(groupNorm(convolution(x, "\(prefix).conv1"), "\(prefix).norm1"))
        y = groupNorm(convolution(y, "\(prefix).conv2"), "\(prefix).norm2")
        let out = silu(y + x)
        eval(out)
        return out
    }

    /// A 3D convolution of kernel 3 padded with zeros on every side.
    private func convolution(_ x: MLXArray, _ prefix: String) -> MLXArray {
        conv3d(x, weights["\(prefix).weight"], stride: 1, padding: 1) + weights["\(prefix).bias"]
    }

    /// Group normalization over 32 groups of channels, per frame and pixel together, as
    /// PyTorch computes it.
    private func groupNorm(_ x: MLXArray, _ prefix: String) -> MLXArray {
        let (b, d, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3), x.dim(4))
        let groups = 32
        let grouped = x.reshaped(b, d * h * w, groups, c / groups)
        let mean = grouped.mean(axes: [1, 3], keepDims: true)
        let variance = ((grouped - mean) * (grouped - mean)).mean(axes: [1, 3], keepDims: true)
        let normed = ((grouped - mean) * rsqrt(variance + 1e-5)).reshaped(b, d, h, w, c)
        return normed * weights["\(prefix).weight"] + weights["\(prefix).bias"]
    }
}
