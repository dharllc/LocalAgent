import Foundation
import MLX
import MLXNN

// LTX-2.3's sound, from latent to waveform: the audio autoencoder's decoder makes a stereo mel
// spectrogram (100 frames a second, 64 bands), a BigVGAN vocoder makes 16 kHz sound of it,
// and a second BigVGAN adds what lies above 8 kHz, for 48 kHz stereo.
//
// Ports of `AudioVAE.swift` and `Vocoder.swift` in ltx-2-mlx-swift
// (github.com/xocialize/ltx-2-mlx-swift, Apache-2.0), themselves ports of
// `ltx_core_mlx/model/audio_vae` in ltx-2-mlx (github.com/dgrauet/ltx-2-mlx, MIT). Everything
// computes in 32 bits: the vocoder runs over a hundred convolutions one after another.

/// The decoder of the audio autoencoder (`audio_vae.decoder.*`, with
/// `audio_vae.per_channel_statistics.*`).
struct LTXAudioDecoder {
    let weights: LTXWeights

    /// `[1, tokens, 128]` as the transformer makes it, to a mel spectrogram
    /// `[1, 2, 4 * tokens - 3, 64]`.
    func callAsFunction(_ tokens: MLXArray) -> MLXArray {
        let (batch, count) = (tokens.dim(0), tokens.dim(1))
        var flat = tokens.asType(.float32)
        flat =
            flat * weights["per_channel_statistics.std-of-means"].reshaped(1, 1, -1)
            + weights["per_channel_statistics.mean-of-means"].reshaped(1, 1, -1)
        // 128 channels are 8 channels of 16 frequency bands: `[b, time, bands, 8]`.
        var x = flat.reshaped(batch, count, 8, 16).transposed(0, 1, 3, 2)
        x = convolution(x, "conv_in")
        x = residual(x, "mid.block_1", shortcut: false)
        x = residual(x, "mid.block_2", shortcut: false)
        for (level, upsample) in [(2, true), (1, true), (0, false)] {
            for block in 0..<3 {
                x = residual(x, "up.\(level).block.\(block)", shortcut: block == 0 && level < 2)
            }
            if upsample {
                x = MLX.repeated(MLX.repeated(x, count: 2, axis: 1), count: 2, axis: 2)
                x = convolution(x, "up.\(level).upsample.conv")[0..., 1...]
            }
            eval(x)
        }
        x = convolution(silu(pixelNorm(x)), "conv_out")
        return x.transposed(0, 3, 1, 2)
    }

    private func residual(_ x: MLXArray, _ prefix: String, shortcut: Bool) -> MLXArray {
        var y = convolution(silu(pixelNorm(x)), "\(prefix).conv1")
        y = convolution(silu(pixelNorm(y)), "\(prefix).conv2")
        let skip =
            shortcut
            ? conv2d(x, weights["\(prefix).nin_shortcut.conv.weight"], stride: 1, padding: 0)
                + weights["\(prefix).nin_shortcut.conv.bias"]
            : x
        return y + skip
    }

    /// A 2D convolution of kernel 3, causal in time: padded by two before and none after in
    /// time, by one on each side in frequency.
    private func convolution(_ x: MLXArray, _ prefix: String) -> MLXArray {
        var input = padded(
            x,
            widths: [IntOrPair(0), IntOrPair((2, 0)), IntOrPair((1, 1)), IntOrPair(0)]
        )
        var weight = weights["\(prefix).conv.weight"]
        // Channels padded to a multiple of 16 keep MLX on one convolution kernel.
        let channels = input.dim(-1)
        if channels >= 5, channels % 16 != 0 {
            let extra = (channels + 15) / 16 * 16 - channels
            input = padded(input, widths: [IntOrPair(0), IntOrPair(0), IntOrPair(0), IntOrPair((0, extra))])
            weight = padded(weight, widths: [IntOrPair(0), IntOrPair(0), IntOrPair(0), IntOrPair((0, extra))])
        }
        return conv2d(input, weight, stride: 1, padding: 0) + weights["\(prefix).conv.bias"]
    }

    private func pixelNorm(_ x: MLXArray) -> MLXArray {
        ltxRMSNorm(x, epsilon: 1e-6)
    }
}

/// The vocoder with its bandwidth extension (`vocoder.*`).
struct LTXVocoder {
    let weights: LTXWeights

    struct Generator {
        var prefix: String
        var rates: [Int]
        var finalTanh: Bool
    }

    static let base = Generator(prefix: "vocoder.", rates: [5, 2, 2, 2, 2, 2], finalTanh: true)
    static let bandwidthExtension = Generator(prefix: "bwe_generator.", rates: [6, 5, 2, 2, 2], finalTanh: false)
    static let kernels = [3, 7, 11]
    static let dilations = [1, 3, 5]

    /// A mel spectrogram `[1, 2, frames, 64]` to 48 kHz stereo, `[1, 2, frames * 480]`, -1...1.
    func callAsFunction(_ mel: MLXArray) -> MLXArray {
        let input = mel.asType(.float32)
        let (batch, channels, frames, bands) = (input.dim(0), input.dim(1), input.dim(2), input.dim(3))
        // The two channels' bands side by side: `[b, frames, 128]`.
        let joined = input.transposed(0, 1, 3, 2).reshaped(batch, channels * bands, frames).transposed(0, 2, 1)
        var low = generate(joined, Self.base).transposed(0, 2, 1)
        eval(low)
        let length = low.dim(-1)
        let hop = 80
        if length % hop != 0 {
            low = padded(low, widths: [IntOrPair(0), IntOrPair(0), IntOrPair((0, hop - length % hop))])
        }
        let bandsOfLow = melSpectrogram(low.reshaped(batch * channels, low.dim(-1)))
        let lowFrames = bandsOfLow.dim(1)
        let lowJoined = bandsOfLow.reshaped(batch, channels, lowFrames, bands)
            .transposed(0, 1, 3, 2).reshaped(batch, channels * bands, lowFrames).transposed(0, 2, 1)
        let high = generate(lowJoined, Self.bandwidthExtension).transposed(0, 2, 1)
        let resampled = stacked((0..<channels).map { resampleThreeTimes(low[0..., $0, 0...], length: length) }, axis: 1)
        let count = min(resampled.dim(-1), high.dim(-1))
        let out = clip(resampled[0..., 0..., 0..<count] + high[0..., 0..., 0..<count], min: -1, max: 1)
        let wanted = min(count, length * 3)
        let result = out[0..., 0..., 0..<wanted]
        eval(result)
        return result
    }

    // MARK: BigVGAN

    private func generate(_ x0: MLXArray, _ g: Generator) -> MLXArray {
        let p = g.prefix
        var x = convolution(x0, "\(p)conv_pre", padding: 3)
        for (stage, rate) in g.rates.enumerated() {
            let kernel = weights["\(p)ups.\(stage).weight"].dim(1)
            x =
                convTransposed1d(x, weights["\(p)ups.\(stage).weight"], stride: rate, padding: (kernel - rate) / 2)
                + weights["\(p)ups.\(stage).bias"]
            var sum: MLXArray?
            for (index, kernelSize) in Self.kernels.enumerated() {
                let out = residual(x, "\(p)resblocks.\(stage * Self.kernels.count + index)", kernel: kernelSize)
                sum = sum.map { $0 + out } ?? out
            }
            x = sum! / Float(Self.kernels.count)
            eval(x)
        }
        x = activation(x, "\(p)act_post")
        x = conv1d(x, weights["\(p)conv_post.weight"], stride: 1, padding: 3)
        return g.finalTanh ? tanh(x) : x
    }

    /// AMP block: three dilated convolutions with anti-aliased SnakeBeta between, each with
    /// its own skip.
    private func residual(_ x0: MLXArray, _ prefix: String, kernel: Int) -> MLXArray {
        var x = x0
        for (index, dilation) in Self.dilations.enumerated() {
            let skip = x
            x = activation(x, "\(prefix).acts1.\(index)")
            x = convolution(
                x,
                "\(prefix).convs1.\(index)",
                padding: (kernel * dilation - dilation) / 2,
                dilation: dilation
            )
            x = activation(x, "\(prefix).acts2.\(index)")
            x = convolution(x, "\(prefix).convs2.\(index)", padding: kernel / 2)
            x = x + skip
        }
        return x
    }

    private func convolution(_ x: MLXArray, _ prefix: String, padding: Int, dilation: Int = 1) -> MLXArray {
        conv1d(x, weights["\(prefix).weight"], stride: 1, padding: padding, dilation: dilation)
            + weights["\(prefix).bias"]
    }

    /// SnakeBeta between a 2× upsampling and a 2× downsampling, each through its filter.
    private func activation(_ x: MLXArray, _ prefix: String) -> MLXArray {
        var y = upsample(x, filter: weights["\(prefix).upsample.filter"])
        let alpha = MLX.exp(weights["\(prefix).act.alpha"]).reshaped(1, 1, -1)
        let beta = MLX.exp(weights["\(prefix).act.beta"]).reshaped(1, 1, -1)
        let s = sin(alpha * y)
        y = y + (1 / (beta + 1e-9)) * (s * s)
        return downsample(y, filter: weights["\(prefix).downsample.lowpass.filter"])
    }

    /// `[b, t, c]` to `[b, 2t, c]`: zeros between the samples, edges repeated, then the filter.
    private func upsample(_ x: MLXArray, filter: MLXArray) -> MLXArray {
        let (b, t, c) = (x.dim(0), x.dim(1), x.dim(2))
        let size = filter.dim(1)
        var y = stacked([x, MLXArray.zeros(like: x)], axis: 2).reshaped(b, t * 2, c)
        y = y.transposed(0, 2, 1).reshaped(b * c, t * 2, 1)
        let pad = size / 2
        y = concatenated(
            [
                MLX.repeated(y[0..., 0..<1, 0...], count: pad, axis: 1),
                y,
                MLX.repeated(y[0..., (y.dim(1) - 1)..., 0...], count: pad - 1, axis: 1),
            ],
            axis: 1
        )
        let out = conv1d(y, filter, stride: 1, padding: 0)
        return out.reshaped(b, c, out.dim(1)).transposed(0, 2, 1) * 2
    }

    /// `[b, t, c]` to `[b, t / 2, c]` through the low-pass filter, edges repeated.
    private func downsample(_ x: MLXArray, filter: MLXArray) -> MLXArray {
        let (b, t, c) = (x.dim(0), x.dim(1), x.dim(2))
        let size = filter.dim(1)
        var y = x.transposed(0, 2, 1).reshaped(b * c, t, 1)
        let left = size / 2 - (size % 2 == 0 ? 1 : 0)
        let right = size / 2
        y = concatenated(
            [
                MLX.repeated(y[0..., 0..<1, 0...], count: left, axis: 1),
                y,
                MLX.repeated(y[0..., (y.dim(1) - 1)..., 0...], count: right, axis: 1),
            ],
            axis: 1
        )
        let out = conv1d(y, filter, stride: 2, padding: 0)
        return out.reshaped(b, c, out.dim(1)).transposed(0, 2, 1)
    }

    // MARK: Bandwidth extension

    /// The log mel spectrogram the extension reads: a causal STFT of 512 at a hop of 80, by
    /// the checkpoint's own bases. `[b, samples]` to `[b, frames, 64]`.
    private func melSpectrogram(_ waveform: MLXArray) -> MLXArray {
        let bins = 257
        var x = waveform.expandedDimensions(axis: -1)
        x = padded(x, widths: [IntOrPair(0), IntOrPair((512 - 80, 0)), IntOrPair(0)])
        let spectrum = conv1d(x, weights["mel_stft.stft_fn.forward_basis"], stride: 80, padding: 0)
        let real = spectrum[0..., 0..., 0..<bins]
        let imaginary = spectrum[0..., 0..., bins..<(2 * bins)]
        let magnitude = sqrt(real * real + imaginary * imaginary + 1e-9)
        let mel = matmul(magnitude, weights["mel_stft.mel_basis"].transposed())
        return log(maximum(mel, 1e-5))
    }

    /// One channel, `[b, samples]`, at three times the rate: Hann-windowed sinc, 43 taps.
    private func resampleThreeTimes(_ x: MLXArray, length: Int) -> MLXArray {
        let ratio = 3
        let filterWidth = 6
        let rolloff = 0.99
        let width = Int((Double(filterWidth) / rolloff).rounded(.up))
        let size = 2 * width * ratio + 1
        var taps = [Float](repeating: 0, count: size)
        for index in 0..<size {
            let time = (Double(index) / Double(ratio) - Double(width)) * rolloff
            let clamped = Swift.max(-Double(filterWidth), Swift.min(Double(filterWidth), time))
            let window = Foundation.pow(Foundation.cos(clamped * Double.pi / Double(filterWidth) / 2), 2)
            let sinc = time == 0 ? 1.0 : Foundation.sin(Double.pi * time) / (Double.pi * time)
            taps[index] = Float(sinc * window * rolloff / Double(ratio))
        }
        let kernel = MLXArray(taps).reshaped(1, size, 1)
        let (batch, samples) = (x.dim(0), x.dim(1))
        let edged = concatenated(
            [
                MLX.repeated(x[0..., 0..<1], count: width, axis: 1),
                x,
                MLX.repeated(x[0..., (samples - 1)...], count: width, axis: 1),
            ],
            axis: 1
        )
        let count = edged.dim(1)
        let spaced = concatenated(
            [edged.reshaped(batch, count, 1), MLXArray.zeros([batch, count, ratio - 1])],
            axis: 2
        )
        .reshaped(batch, count * ratio)[0..., 0..<((count - 1) * ratio + 1)]
        let input = padded(
            spaced.reshaped(batch, spaced.dim(1), 1),
            widths: [IntOrPair(0), IntOrPair((size - 1, size - 1)), IntOrPair(0)]
        )
        var out = conv1d(input, kernel, stride: 1, padding: 0).reshaped(batch, -1) * Float(ratio)
        let left = 2 * width * ratio
        let right = size - ratio
        out = out[0..., left..<(out.dim(1) - right)]
        return out[0..., 0..<(length * ratio)]
    }
}
