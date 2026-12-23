import Foundation
import MLX
import MLXNN

// LTX-2.3's transformer: 48 blocks that denoise the video and its sound together. Each block
// lets the video attend to itself, to the prompt and to the sound, and the sound to itself, to
// the prompt and to the video, each step scaled and shifted by the noise level (AdaLN).
//
// Port of `DiT.swift` in ltx-2-mlx-swift (github.com/xocialize/ltx-2-mlx-swift, Apache-2.0),
// itself a port of `ltx_core_mlx/model/transformer` in ltx-2-mlx (github.com/dgrauet/ltx-2-mlx,
// MIT) and of Lightricks' `ltx-core` (Apache-2.0). Text to video only: one noise level for
// every token, no conditioning frames, no LoRA. It computes in bfloat16, as Lightricks' own
// code does; normalizations and attention's softmax run in 32 bits inside.

/// The transformer's sizes. Every LTX-2.3 checkpoint has these.
struct LTXTransformerConfiguration: Sendable {
    var layers = 48
    var videoWidth = 4096
    var audioWidth = 2048
    var videoHeads = 32
    var videoHeadWidth = 128
    var audioHeads = 32
    var audioHeadWidth = 64
    /// The attention between video and sound: 32 heads of 64.
    var crossHeads = 32
    var crossHeadWidth = 64
    var timestepWidth = 256
    var timestepScale: Float = 1000
    var ropeTheta: Float = 10_000
    /// Time in seconds, then height and width in pixels.
    var videoMaximumPositions = [20, 2048, 2048]
    var audioMaximumPositions = [20]
    var epsilon: Float = 1e-6
}

/// What the prompt means to the transformer: the connector's output for the video and for the
/// sound, `[batch, tokens, width]`.
struct LTXPromptEmbedding {
    var video: MLXArray
    var audio: MLXArray
}

/// The transformer of a loaded checkpoint.
struct LTXVideoTransformer {
    let weights: LTXWeights
    let configuration: LTXTransformerConfiguration
    /// What it computes in: bfloat16, as Lightricks' code does; 32 bits to compare it with
    /// the reference port, which computes in 32 bits.
    var dtype: DType = .bfloat16

    /// The velocity of the video and of the sound at their noise levels.
    ///
    /// - Parameters:
    ///   - video: `[batch, video tokens, 128]`, the noisy video latent as tokens.
    ///   - audio: `[batch, audio tokens, 128]`, the noisy sound latent as tokens.
    ///   - videoSigma: The video's noise level, 0...1, the same for every token.
    ///   - audioSigma: The sound's: the video's, or 0 for sound that is kept as it is while
    ///     the video is refined. Each modality's own level drives its AdaLN and its prompt's,
    ///     and the gate of the attention that brings it to the other modality, as upstream's
    ///     `Modality.sigma` does.
    ///   - prompt: The connector's output, one prompt per batch entry.
    ///   - videoPositions: `[1, video tokens, 3]`: seconds, then pixels down and across.
    ///   - audioPositions: `[1, audio tokens, 1]`: seconds.
    func callAsFunction(
        video: MLXArray,
        audio: MLXArray,
        videoSigma: Float,
        audioSigma: Float,
        prompt: LTXPromptEmbedding,
        videoPositions: MLXArray,
        audioPositions: MLXArray
    ) -> (video: MLXArray, audio: MLXArray) {
        let c = configuration
        let batch = video.dim(0)
        // The latents and the prompt are rounded to bfloat16 first, whatever the precision the
        // rest computes in, as the reference port does.
        var videoHidden = weights.linear(video.asType(.bfloat16), "patchify_proj")
        var audioHidden = weights.linear(audio.asType(.bfloat16), "audio_patchify_proj")

        let videoEmbedding = timestepEmbedding(sigma: videoSigma, batch: batch)
        let audioEmbedding =
            audioSigma == videoSigma ? videoEmbedding : timestepEmbedding(sigma: audioSigma, batch: batch)
        let (videoParameters, videoEmbedded) = adaLN(videoEmbedding, "adaln_single")
        let (audioParameters, audioEmbedded) = adaLN(audioEmbedding, "audio_adaln_single")
        let (videoCross, _) = adaLN(videoEmbedding, "av_ca_video_scale_shift_adaln_single")
        let (audioCross, _) = adaLN(audioEmbedding, "av_ca_audio_scale_shift_adaln_single")
        // The gate of the sound's attention into the video reads the sound's level, and the
        // other way about.
        let (videoGate, _) = adaLN(audioEmbedding, "av_ca_a2v_gate_adaln_single")
        let (audioGate, _) = adaLN(videoEmbedding, "av_ca_v2a_gate_adaln_single")
        let (videoPrompt, _) = adaLN(videoEmbedding, "prompt_adaln_single")
        let (audioPrompt, _) = adaLN(audioEmbedding, "audio_prompt_adaln_single")

        let videoRope = LTXRotary.frequencies(
            positions: videoPositions,
            innerDimensions: c.videoHeads * c.videoHeadWidth,
            heads: c.videoHeads,
            theta: c.ropeTheta,
            maximumPositions: c.videoMaximumPositions
        )
        let audioRope = LTXRotary.frequencies(
            positions: audioPositions,
            innerDimensions: c.audioHeads * c.audioHeadWidth,
            heads: c.audioHeads,
            theta: c.ropeTheta,
            maximumPositions: c.audioMaximumPositions
        )
        // Between video and sound only time counts.
        let crossMaximum = [max(c.videoMaximumPositions[0], c.audioMaximumPositions[0])]
        let videoCrossRope = LTXRotary.frequencies(
            positions: videoPositions[0..., 0..., 0..<1],
            innerDimensions: c.crossHeads * c.crossHeadWidth,
            heads: c.crossHeads,
            theta: c.ropeTheta,
            maximumPositions: crossMaximum
        )
        let audioCrossRope = LTXRotary.frequencies(
            positions: audioPositions[0..., 0..., 0..<1],
            innerDimensions: c.crossHeads * c.crossHeadWidth,
            heads: c.crossHeads,
            theta: c.ropeTheta,
            maximumPositions: crossMaximum
        )
        let conditioning = BlockConditioning(
            video: videoParameters,
            audio: audioParameters,
            videoCross: videoCross,
            audioCross: audioCross,
            videoGate: videoGate,
            audioGate: audioGate,
            videoPrompt: videoPrompt,
            audioPrompt: audioPrompt,
            videoText: prompt.video.asType(.bfloat16),
            audioText: prompt.audio.asType(.bfloat16),
            videoRope: videoRope,
            audioRope: audioRope,
            videoCrossRope: videoCrossRope,
            audioCrossRope: audioCrossRope
        )
        for index in 0..<c.layers {
            (videoHidden, audioHidden) = block(index, videoHidden, audioHidden, conditioning)
            // A command buffer per few blocks keeps each under the GPU's time limit.
            if (index + 1) % 4 == 0 { eval(videoHidden, audioHidden) }
        }
        return (
            output(videoHidden, videoEmbedded, table: "scale_shift_table", projection: "proj_out"),
            output(audioHidden, audioEmbedded, table: "audio_scale_shift_table", projection: "audio_proj_out")
        )
    }

    // MARK: The blocks

    /// What every block is given besides the hidden states: the AdaLN parameters of this
    /// noise level, the prompt, and the rotary angles.
    private struct BlockConditioning {
        var video, audio, videoCross, audioCross, videoGate, audioGate, videoPrompt, audioPrompt: MLXArray
        var videoText, audioText: MLXArray
        var videoRope, audioRope, videoCrossRope, audioCrossRope: (cos: MLXArray, sin: MLXArray)
    }

    private func block(
        _ index: Int,
        _ videoIn: MLXArray,
        _ audioIn: MLXArray,
        _ c: BlockConditioning
    ) -> (MLXArray, MLXArray) {
        let p = "transformer_blocks.\(index)"
        let cfg = configuration
        var video = videoIn
        var audio = audioIn
        // Rows: shift, scale and gate of self-attention (0-2), the feed-forward (3-5) and
        // the prompt's attention (6-8).
        let v = modulation(c.video, table: "\(p).scale_shift_table", count: 9)
        let a = modulation(c.audio, table: "\(p).audio_scale_shift_table", count: 9)
        // Rows: scale and shift of the video side, then of the sound side; the gate is row 4.
        let videoCross = modulation(c.videoCross, table: "\(p).scale_shift_table_a2v_ca_video", count: 4)
        let audioCross = modulation(c.audioCross, table: "\(p).scale_shift_table_a2v_ca_audio", count: 4)
        let videoGate = gate(c.videoGate, table: "\(p).scale_shift_table_a2v_ca_video")
        let audioGate = gate(c.audioGate, table: "\(p).scale_shift_table_a2v_ca_audio")

        // 1-2. Each attends to itself.
        video =
            video
            + attention(
                norm(video) * (1 + v[1]) + v[0],
                "\(p).attn1",
                heads: cfg.videoHeads,
                width: cfg.videoHeadWidth,
                rope: c.videoRope
            ) * v[2]
        audio =
            audio
            + attention(
                norm(audio) * (1 + a[1]) + a[0],
                "\(p).audio_attn1",
                heads: cfg.audioHeads,
                width: cfg.audioHeadWidth,
                rope: c.audioRope
            ) * a[2]

        // 3-4. Each attends to the prompt, itself scaled and shifted by the noise level.
        let videoPrompt = modulation(c.videoPrompt, table: "\(p).prompt_scale_shift_table", count: 2)
        video =
            video
            + attention(
                norm(video) * (1 + v[7]) + v[6],
                "\(p).attn2",
                heads: cfg.videoHeads,
                width: cfg.videoHeadWidth,
                context: c.videoText * (1 + videoPrompt[1]) + videoPrompt[0]
            ) * v[8]
        let audioPrompt = modulation(c.audioPrompt, table: "\(p).audio_prompt_scale_shift_table", count: 2)
        audio =
            audio
            + attention(
                norm(audio) * (1 + a[7]) + a[6],
                "\(p).audio_attn2",
                heads: cfg.audioHeads,
                width: cfg.audioHeadWidth,
                context: c.audioText * (1 + audioPrompt[1]) + audioPrompt[0]
            ) * a[8]

        // 5-6. The video attends to the sound and the sound to the video, both from the same
        // normalized states.
        let videoNormed = norm(video)
        let audioNormed = norm(audio)
        let toVideo =
            attention(
                videoNormed * (1 + videoCross[0]) + videoCross[1],
                "\(p).audio_to_video_attn",
                heads: cfg.crossHeads,
                width: cfg.crossHeadWidth,
                context: audioNormed * (1 + audioCross[0]) + audioCross[1],
                rope: c.videoCrossRope,
                contextRope: c.audioCrossRope
            ) * videoGate
        let toAudio =
            attention(
                audioNormed * (1 + audioCross[2]) + audioCross[3],
                "\(p).video_to_audio_attn",
                heads: cfg.crossHeads,
                width: cfg.crossHeadWidth,
                context: videoNormed * (1 + videoCross[2]) + videoCross[3],
                rope: c.audioCrossRope,
                contextRope: c.videoCrossRope
            ) * audioGate
        video = video + toVideo
        audio = audio + toAudio

        // 7-8. The feed-forward networks.
        video = video + feedForward(norm(video) * (1 + v[4]) + v[3], "\(p).ff") * v[5]
        audio = audio + feedForward(norm(audio) * (1 + a[4]) + a[3], "\(p).audio_ff") * a[5]
        return (video, audio)
    }

    /// Multi-head attention with normalized queries and keys, rotary positions when given,
    /// and a gate per head (`2 * sigmoid`).
    private func attention(
        _ x: MLXArray,
        _ prefix: String,
        heads: Int,
        width: Int,
        context: MLXArray? = nil,
        rope: (cos: MLXArray, sin: MLXArray)? = nil,
        contextRope: (cos: MLXArray, sin: MLXArray)? = nil
    ) -> MLXArray {
        let source = context ?? x
        let batch = x.dim(0)
        var queries = MLXFast.rmsNorm(
            weights.linear(x, "\(prefix).to_q"),
            weight: weights["\(prefix).q_norm.weight"].asType(dtype),
            eps: configuration.epsilon
        )
        var keys = MLXFast.rmsNorm(
            weights.linear(source, "\(prefix).to_k"),
            weight: weights["\(prefix).k_norm.weight"].asType(dtype),
            eps: configuration.epsilon
        )
        let values = weights.linear(source, "\(prefix).to_v").reshaped(batch, -1, heads, width).transposed(0, 2, 1, 3)
        queries = queries.reshaped(batch, -1, heads, width).transposed(0, 2, 1, 3)
        keys = keys.reshaped(batch, -1, heads, width).transposed(0, 2, 1, 3)
        if let rope {
            queries = LTXRotary.apply(queries, cos: rope.cos, sin: rope.sin)
            let turn = contextRope ?? rope
            keys = LTXRotary.apply(keys, cos: turn.cos, sin: turn.sin)
        }
        var out = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: 1 / Float(width).squareRoot(),
            mask: .none
        )
        let gates = 2 * sigmoid(weights.linear(x, "\(prefix).to_gate_logits"))
        out = out * gates.transposed(0, 2, 1).expandedDimensions(axis: -1)
        return weights.linear(out.transposed(0, 2, 1, 3).reshaped(batch, -1, heads * width), "\(prefix).to_out.0")
    }

    private func feedForward(_ x: MLXArray, _ prefix: String) -> MLXArray {
        weights.linear(geluApproximate(weights.linear(x, "\(prefix).net.0.proj")), "\(prefix).net.2")
    }

    private func norm(_ x: MLXArray) -> MLXArray {
        ltxRMSNorm(x, epsilon: configuration.epsilon)
    }

    // MARK: Conditioning on the noise level

    /// The sinusoidal embedding of the noise level's timestep, cosines first: `[batch, 256]`,
    /// 32 bits. The level and the timestep are rounded to bfloat16 on the way, as the
    /// reference ports and Lightricks' code do: 0.955 is timestep 952.
    private func timestepEmbedding(sigma: Float, batch: Int) -> MLXArray {
        let timesteps = MLXArray(Array(repeating: sigma, count: batch)).asType(.bfloat16) * configuration.timestepScale
        let half = configuration.timestepWidth / 2
        let frequencies = MLX.exp(-Foundation.log(Float(10_000)) * MLXArray(0..<half).asType(.float32) / Float(half))
        let angles = timesteps.asType(.float32).expandedDimensions(axis: -1) * frequencies
        return concatenated([MLX.cos(angles), MLX.sin(angles)], axis: -1)
    }

    /// An AdaLN-single module: the timestep's embedding through two layers (`emb`), then the
    /// parameters it makes (`linear`). Returns both.
    private func adaLN(_ embedding: MLXArray, _ prefix: String) -> (parameters: MLXArray, embedded: MLXArray) {
        let input = embedding.asType(dtype)
        let embedded = weights.linear(
            silu(weights.linear(input, "\(prefix).emb.timestep_embedder.linear_1")),
            "\(prefix).emb.timestep_embedder.linear_2"
        )
        return (weights.linear(silu(embedded), "\(prefix).linear"), embedded)
    }

    /// The first `count` rows of a block's table added to the parameters, each `[batch, 1, width]`.
    private func modulation(_ parameters: MLXArray, table: String, count: Int) -> [MLXArray] {
        let rows = weights[table][0..<count].asType(dtype)
        let width = rows.dim(-1)
        let summed = parameters.reshaped(parameters.dim(0), count, width) + rows.expandedDimensions(axis: 0)
        return (0..<count).map { summed[0..., $0, 0...].expandedDimensions(axis: 1) }
    }

    /// A cross-attention gate: the parameters plus row 4 of the table, `[batch, 1, width]`.
    private func gate(_ parameters: MLXArray, table: String) -> MLXArray {
        (parameters + weights[table][4].asType(dtype)).expandedDimensions(axis: 1)
    }

    /// The last normalization, scaled and shifted by the timestep's embedding, then the
    /// projection back to the latent's 128 channels.
    private func output(_ x: MLXArray, _ embedded: MLXArray, table: String, projection: String) -> MLXArray {
        let rows = weights[table].asType(dtype)
        let summed = rows.expandedDimensions(axis: 0) + embedded.expandedDimensions(axis: 1)
        let shift = summed[0..., 0, 0...].expandedDimensions(axis: 1)
        let scale = summed[0..., 1, 0...].expandedDimensions(axis: 1)
        let normed = MLXFast.layerNorm(x, weight: nil, bias: nil, eps: configuration.epsilon)
        return weights.linear(normed * (1 + scale) + shift, projection)
    }
}
