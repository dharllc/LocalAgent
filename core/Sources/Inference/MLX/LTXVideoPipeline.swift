import AppCore
import Foundation
import MLX
import MLXLMCommon
import MLXNN

// The video model, loaded, and the steps that make a video with sound from a prompt.
//
// This follows the two-stage text-to-video pipeline of ltx-2-mlx-swift
// (github.com/xocialize/ltx-2-mlx-swift, Apache-2.0: `LTX2Pipeline.t2vTwoStage`,
// `DenoiseLoop.run`) and ltx-2-mlx (github.com/dgrauet/ltx-2-mlx, MIT:
// `DistilledPipeline`): the prompt read once, a first pass at half the width and height
// from pure noise, the latent doubled in size by the upscaler, a second pass from it partly
// noised again, then the video and the sound decoded. The first pass is guided by a negative
// prompt, as the released model's card advises; the second is not, and keeps the first's
// sound as it is while it refines the video, as Lightricks' guided two-stage pipeline does
// (`freeze_audio`). Text to video only.
//
// **No network.** Everything is read from the two folders; the tokenizer too
// (`LocalTokenizerLoader`). **No prompt in any error**: errors name files and shapes.

/// Why a load failed, for what the app shows.
enum LTXVideoLoadError: Error, Equatable, CustomStringConvertible {
    /// The text encoder is not Gemma 3 12B.
    case wrongTextEncoder(width: Int, layers: Int)
    /// A weight the model needs is not in the checkpoint.
    case missingWeight(String)

    var description: String {
        switch self {
        case .wrongTextEncoder(let width, let layers):
            "the text encoder is not Gemma 3 12B (\(width) wide, \(layers) layers; LTX-2.3 reads "
                + "\(LTXTextEncoding.gemmaWidth) wide, \(LTXTextEncoding.gemmaLayers) layers)"
        case .missingWeight(let name): "the checkpoint has no \(name)"
        }
    }
}

/// The loaded video model. Not safe to share between threads: `MLXVideoEngine` owns it.
final class LTXVideoModel {
    let transformer: LTXVideoTransformer
    let videoDecoder: LTXVideoDecoder
    let audioDecoder: LTXAudioDecoder
    let vocoder: LTXVocoder
    let upscaler: LTXLatentUpscaler
    /// Read again for each video: the prompt's projection and connectors, which are needed
    /// only while the prompt is read.
    let checkpoint: URL
    let textEncoderDirectory: URL
    let tokenizer: any MLXLMCommon.Tokenizer
    let settings: LTXVideoSettings

    private init(
        transformer: LTXVideoTransformer,
        videoDecoder: LTXVideoDecoder,
        audioDecoder: LTXAudioDecoder,
        vocoder: LTXVocoder,
        upscaler: LTXLatentUpscaler,
        checkpoint: URL,
        textEncoderDirectory: URL,
        tokenizer: any MLXLMCommon.Tokenizer,
        settings: LTXVideoSettings
    ) {
        self.transformer = transformer
        self.videoDecoder = videoDecoder
        self.audioDecoder = audioDecoder
        self.vocoder = vocoder
        self.upscaler = upscaler
        self.checkpoint = checkpoint
        self.textEncoderDirectory = textEncoderDirectory
        self.tokenizer = tokenizer
        self.settings = settings
    }

    // MARK: Loading

    /// Reads the video model in `directory` into memory: the transformer at the precision it
    /// is stored in (8-bit matrices stay 8-bit), the decoders, the vocoder and the upscaler at
    /// 32 bits. The text encoder in `textEncoder` is read for each video, and freed before
    /// denoising.
    ///
    /// - Parameter progress: Called with the share of the weights read so far, 0 to 1.
    static func load(
        from directory: URL,
        textEncoder: URL,
        tokenizer: any MLXLMCommon.Tokenizer,
        settings: LTXVideoSettings,
        progress: (Double) -> Void
    ) throws -> LTXVideoModel {
        guard let checkpoint = LTXVideoCheckpoint.checkpoint(in: directory) else {
            throw InferenceError.modelFilesMissing(detail: LTXVideoCheckpoint.checkpointName)
        }
        guard let upscalerFile = LTXVideoCheckpoint.upscaler(in: directory) else {
            throw InferenceError.modelFilesMissing(detail: LTXVideoCheckpoint.upscalerName)
        }
        let parts = try readParts(of: checkpoint, keeping: [.transformer, .videoDecoder, .audioDecoder, .vocoder])
        var upscaler: [String: MLXArray] = [:]
        for (name, array) in try loadArrays(url: upscalerFile) {
            upscaler[name] = converted(array, name: name, part: nil)
        }
        let transformer = LTXWeights(arrays: parts.arrays[.transformer] ?? [:], scales: parts.scales)
        let groups: [LTXWeights] = [
            transformer,
            LTXWeights(arrays: parts.arrays[.videoDecoder] ?? [:]),
            LTXWeights(arrays: parts.arrays[.audioDecoder] ?? [:]),
            LTXWeights(arrays: parts.arrays[.vocoder] ?? [:]),
            LTXWeights(arrays: upscaler),
        ]
        try check(groups)
        // Read a few arrays at a time so that the progress moves.
        let all = groups.flatMap { Array($0.arrays.values) }
        let total = max(1, all.reduce(0) { $0 + $1.nbytes })
        var read = 0
        var batch: [MLXArray] = []
        for array in all {
            batch.append(array)
            read += array.nbytes
            if batch.count == 64 {
                eval(batch)
                batch.removeAll()
                progress(Double(read) / Double(total))
            }
        }
        eval(batch)
        progress(1)
        return LTXVideoModel(
            transformer: LTXVideoTransformer(weights: transformer, configuration: LTXTransformerConfiguration()),
            videoDecoder: LTXVideoDecoder(weights: groups[1]),
            audioDecoder: LTXAudioDecoder(weights: groups[2]),
            vocoder: LTXVocoder(weights: groups[3]),
            upscaler: LTXLatentUpscaler(weights: groups[4]),
            checkpoint: checkpoint,
            textEncoderDirectory: textEncoder,
            tokenizer: tokenizer,
            settings: settings
        )
    }

    /// The checkpoint's arrays for `parts`, by part, in MLX's layout and the precision each
    /// part computes in, with the scales of the 8-bit matrices by layer. Nothing is read
    /// yet: MLX reads an array when it is first evaluated.
    static func readParts(
        of checkpoint: URL,
        keeping wanted: Set<LTXVideoCheckpoint.Part>
    ) throws -> (arrays: [LTXVideoCheckpoint.Part: [String: MLXArray]], scales: [String: Float]) {
        var arrays: [LTXVideoCheckpoint.Part: [String: MLXArray]] = [:]
        var scales: [String: Float] = [:]
        for (key, array) in try loadArrays(url: checkpoint) {
            guard let (part, name) = LTXVideoCheckpoint.part(of: key), wanted.contains(part) else { continue }
            if name.hasSuffix(".weight_scale") {
                scales[String(name.dropLast(".weight_scale".count))] = array.asType(.float32).item(Float.self)
                continue
            }
            arrays[part, default: [:]][name] = converted(array, name: name, part: part)
        }
        return (arrays, scales)
    }

    /// An array as a part uses it: a convolution's weight in MLX's layout, and a part that
    /// computes in 32 bits widened to them.
    static func converted(_ array: MLXArray, name: String, part: LTXVideoCheckpoint.Part?) -> MLXArray {
        var out = array
        if let axes = LTXVideoCheckpoint.mlxAxes(of: name, in: part, rank: array.ndim) {
            out = out.transposed(axes: axes)
        }
        if LTXVideoCheckpoint.isWidened(part), out.dtype == .bfloat16 || out.dtype == .float16 {
            out = out.asType(.float32)
        }
        return out
    }

    /// Throws for a part that lacks a weight every checkpoint of the model has: every block
    /// of the transformer, and the last layer of each other part, so that a checkpoint cut
    /// short fails here rather than halfway through a video.
    private static func check(_ groups: [LTXWeights]) throws {
        let blocks = LTXTransformerConfiguration().layers
        let perBlock = [
            "attn1.to_q.weight", "attn2.to_k.weight", "audio_attn1.to_v.weight", "audio_attn2.to_out.0.weight",
            "audio_to_video_attn.to_gate_logits.weight", "video_to_audio_attn.to_out.0.weight", "ff.net.2.weight",
            "audio_ff.net.2.weight", "scale_shift_table", "scale_shift_table_a2v_ca_audio",
        ]
        var required = (0..<blocks).flatMap { block in perBlock.map { (0, "transformer_blocks.\(block).\($0)") } }
        required += [
            (0, "audio_adaln_single.linear.weight"),
            (0, "proj_out.weight"),
            (1, "up_blocks.8.res_blocks.3.conv2.conv.weight"),
            (2, "conv_out.conv.weight"),
            (3, "bwe_generator.conv_post.weight"),
            (4, "final_conv.weight"),
        ]
        for (group, name) in required where !groups[group].contains(name) {
            throw LTXVideoLoadError.missingWeight(name)
        }
    }

    // MARK: Making a video

    /// Makes the video of `request`.
    ///
    /// - Throws: `CancellationError` between steps when the task is cancelled.
    func video(
        for request: VideoGenerationRequest,
        geometry: LTXVideoGeometry,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) throws -> GeneratedVideo {
        let settings = settings.shortened(to: request.steps)
        progress(.encodingPrompt)
        let prompt = try readPrompt(request.prompt, guided: settings.guidanceScale != 1, settings: settings)
        try Task.checkCancellation()

        let audioTokens = geometry.audioTokens
        let audioPositions = MLXArray(LTXVideoPositions.audio(tokens: audioTokens)).reshaped(1, audioTokens, 1)
        let total = settings.stepCount
        var step = 0

        // The first pass, at half size, from pure noise.
        let (frames, halfHeight, halfWidth) = (
            geometry.latentFrames, geometry.halfLatentHeight, geometry.halfLatentWidth
        )
        let firstKeys = split(key: MLXRandom.key(request.seed))
        var video = MLXRandom.normal([1, frames * halfHeight * halfWidth, 128], key: firstKeys.0)
        var audio = MLXRandom.normal([1, audioTokens, 128], key: firstKeys.1)
        let halfPositions = positions(frames: frames, height: halfHeight, width: halfWidth, geometry: geometry)
        (video, audio) = try denoise(
            video: video,
            audio: audio,
            sigmas: settings.firstPassSigmas,
            guidance: settings.guidanceScale,
            prompt: prompt,
            videoPositions: halfPositions,
            audioPositions: audioPositions
        ) {
            step += 1
            progress(.denoising(step: step, of: total))
        }

        // Twice the width and height, in the autoencoder's own scale.
        let half = video.reshaped(1, frames, halfHeight, halfWidth, 128).transposed(0, 4, 1, 2, 3)
        let enlarged = videoDecoder.normalizeLatent(upscaler(videoDecoder.denormalizeLatent(half)))
        let (height, width) = (geometry.latentHeight, geometry.latentWidth)
        let tokens = enlarged.transposed(0, 2, 3, 4, 1).reshaped(1, frames * height * width, 128)
        eval(tokens)
        Memory.clearCache()

        // The second pass, at full size, from the enlarged latent partly noised again. The
        // sound is the first pass's, kept as it is.
        let start = settings.secondPassSigmas[0]
        video = MLXRandom.normal(tokens.shape, key: MLXRandom.key(request.seed &+ 2)) * start + tokens * (1 - start)
        let fullPositions = positions(frames: frames, height: height, width: width, geometry: geometry)
        let conditional = LTXPromptEmbedding(video: prompt.video[0..<1], audio: prompt.audio[0..<1])
        (video, audio) = try denoise(
            video: video,
            audio: audio,
            sigmas: settings.secondPassSigmas,
            guidance: 1,
            soundIsKept: true,
            prompt: conditional,
            videoPositions: fullPositions,
            audioPositions: audioPositions
        ) {
            step += 1
            progress(.denoising(step: step, of: total))
        }
        Memory.clearCache()

        progress(.decoding)
        let latent = video.reshaped(1, frames, height, width, 128).transposed(0, 4, 1, 2, 3)
        var rgb = Data()
        rgb.reserveCapacity(geometry.frameCount * geometry.width * geometry.height * 3)
        for window in LTXDecodeWindow.plan(latentFrames: frames, run: 6, margin: 3) {
            try Task.checkCancellation()
            let pixels = videoDecoder.decode(latent, window: window)
            let bytes = ((clip(pixels, min: -1, max: 1) + 1) * 127.5).round().asType(.uint8)
            rgb.append(bytes.asData(access: .copy).data)
            Memory.clearCache()
        }
        let sound = makeSound(audio, geometry: geometry)
        Memory.clearCache()
        return GeneratedVideo(
            width: geometry.width,
            height: geometry.height,
            frameCount: geometry.frameCount,
            framesPerSecond: geometry.framesPerSecond,
            rgb: rgb,
            sound: sound
        )
    }

    /// The prompt, and with `guided` the negative prompt after it, as the transformer reads
    /// them: Gemma 3 is loaded, reads each and is freed, then the connectors are.
    private func readPrompt(_ text: String, guided: Bool, settings: LTXVideoSettings) throws -> LTXPromptEmbedding {
        let prompts = guided ? [text, settings.negativePrompt] : [text]
        var gemma: LTXGemma? = try LTXGemma.load(from: textEncoderDirectory, tokenizer: tokenizer)
        let states = try prompts.map { try gemma!.hiddenStates(of: $0, limit: settings.promptTokens) }
        gemma = nil
        Memory.clearCache()
        let parts = try Self.readParts(of: checkpoint, keeping: [.textConnector])
        let connector = LTXTextConnector(weights: LTXWeights(arrays: parts.arrays[.textConnector] ?? [:]))
        guard connector.weights.contains("text_embedding_projection.video_aggregate_embed.weight") else {
            throw LTXVideoLoadError.missingWeight("text_embedding_projection.video_aggregate_embed.weight")
        }
        let embeddings = try states.map { try connector(states: $0, tokens: settings.promptTokens) }
        let video = concatenated(embeddings.map(\.video), axis: 0).asType(.bfloat16)
        let audio = concatenated(embeddings.map(\.audio), axis: 0).asType(.bfloat16)
        eval(video, audio)
        Memory.clearCache()
        return LTXPromptEmbedding(video: video, audio: audio)
    }

    /// Steps the latents down `sigmas` with Euler's method, the transformer's velocity guided
    /// by the prompt's second entry (the negative prompt) when `guidance` is not 1. With
    /// `soundIsKept` the sound is clean, at noise level 0, and is not stepped. `stepped` is
    /// called as each step begins.
    private func denoise(
        video start: MLXArray,
        audio startAudio: MLXArray,
        sigmas: [Float],
        guidance: Float,
        soundIsKept: Bool = false,
        prompt: LTXPromptEmbedding,
        videoPositions: MLXArray,
        audioPositions: MLXArray,
        stepped: () -> Void
    ) throws -> (MLXArray, MLXArray) {
        var video = start.asType(.float32)
        var audio = startAudio.asType(.float32)
        for index in 0..<(sigmas.count - 1) {
            try Task.checkCancellation()
            stepped()
            let (sigma, next) = (sigmas[index], sigmas[index + 1])
            let audioSigma = soundIsKept ? 0 : sigma
            var videoVelocity: MLXArray
            var audioVelocity: MLXArray
            if guidance != 1 {
                let (v, a) = transformer(
                    video: concatenated([video, video], axis: 0),
                    audio: concatenated([audio, audio], axis: 0),
                    videoSigma: sigma,
                    audioSigma: audioSigma,
                    prompt: prompt,
                    videoPositions: videoPositions,
                    audioPositions: audioPositions
                )
                let (vc, vu) = (v[0..<1].asType(.float32), v[1..<2].asType(.float32))
                let (ac, au) = (a[0..<1].asType(.float32), a[1..<2].asType(.float32))
                videoVelocity = vu + guidance * (vc - vu)
                audioVelocity = au + guidance * (ac - au)
            } else {
                let (v, a) = transformer(
                    video: video,
                    audio: audio,
                    videoSigma: sigma,
                    audioSigma: audioSigma,
                    prompt: prompt,
                    videoPositions: videoPositions,
                    audioPositions: audioPositions
                )
                videoVelocity = v.asType(.float32)
                audioVelocity = a.asType(.float32)
            }
            // Euler: x + (next - sigma) * (x - x0) / sigma, with x0 = x - sigma * velocity.
            video = video + (next - sigma) * videoVelocity
            if !soundIsKept { audio = audio + (next - sigma) * audioVelocity }
            eval(video, audio)
        }
        return (video, audio)
    }

    private func positions(frames: Int, height: Int, width: Int, geometry: LTXVideoGeometry) -> MLXArray {
        let values = LTXVideoPositions.video(
            frames: frames,
            height: height,
            width: width,
            framesPerSecond: geometry.framesPerSecond
        )
        return MLXArray(values).reshaped(1, frames * height * width, 3)
    }

    /// The sound latent decoded, cut or padded with silence to the video's length.
    private func makeSound(_ audio: MLXArray, geometry: LTXVideoGeometry) -> GeneratedSound {
        let waveform = vocoder(audioDecoder(audio))[0]
        let channels = LTXVideoGeometry.audioChannels
        let wanted = geometry.audioSamples
        var interleaved = waveform.transposed(1, 0)
        if interleaved.dim(0) > wanted {
            interleaved = interleaved[0..<wanted]
        } else if interleaved.dim(0) < wanted {
            interleaved = concatenated(
                [interleaved, MLXArray.zeros([wanted - interleaved.dim(0), channels])],
                axis: 0
            )
        }
        let samples = interleaved.asType(.float32).asData(access: .copy).data
        return GeneratedSound(sampleRate: LTXVideoGeometry.audioSampleRate, channels: channels, samples: samples)
    }
}
