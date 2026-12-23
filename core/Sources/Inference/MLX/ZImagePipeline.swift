import AppCore
import Foundation
import MLX
import MLXLMCommon
import MLXNN

// Z-Image, loaded: the text encoder, the transformer and the decoder, and the steps that make
// an image from a prompt with them.
//
// This is a port of diffusers' `ZImagePipeline` (Apache-2.0) as mflux runs it
// (github.com/filipstrand/mflux, MIT: `ZImage.generate_image`, `PromptEncoder`, `TextEncoder`,
// `ZImageLatentCreator` and `VAEBlockDecoder`). Where the two differ the published config and
// diffusers decide: the schedule is the scheduler config's static shift (mflux shifts by the
// image's size), and the latents stay in 32-bit floats between steps, as diffusers keeps them.
// Text to image only: one prompt, no negative prompt (the Turbo model is run without
// classifier-free guidance), no input image.
//
// **No network.** Everything is read from the folder; the tokenizer too
// (`LocalTokenizerLoader`).

/// The loaded model. Not safe to share between threads: `MLXImageEngine` owns it.
final class ZImageModel {
    let transformer: ZImageTransformer
    let decoder: Flux2VAEDecoder
    let textEncoder: Flux2TextEncoder
    let tokenizer: any MLXLMCommon.Tokenizer
    let scheduler: ZImageSchedulerConfiguration
    /// What the autoencoder's latents were multiplied by, and then shifted by, to make the
    /// latents the transformer works on.
    let latentScale: Double
    let latentShift: Double
    let settings: ZImageSettings
    /// What the model computes in: the precision of its weights.
    let precision: DType

    init(
        transformer: ZImageTransformer,
        decoder: Flux2VAEDecoder,
        textEncoder: Flux2TextEncoder,
        tokenizer: any MLXLMCommon.Tokenizer,
        scheduler: ZImageSchedulerConfiguration,
        latentScale: Double,
        latentShift: Double,
        settings: ZImageSettings,
        precision: DType
    ) {
        self.transformer = transformer
        self.decoder = decoder
        self.textEncoder = textEncoder
        self.tokenizer = tokenizer
        self.scheduler = scheduler
        self.latentScale = latentScale
        self.latentShift = latentShift
        self.settings = settings
        self.precision = precision
    }

    // MARK: Loading

    /// Reads the model in `directory` into memory.
    ///
    /// - Parameters:
    ///   - precision: What every weight is rounded to, and the model computes in. The
    ///     released transformer is stored in 32-bit floats and the text encoder and decoder in
    ///     bfloat16; diffusers and mflux run all three in bfloat16.
    ///   - progress: Called with the share of the weights read so far, 0 to 1.
    /// - Throws: `Flux2ConfigurationError` for a checkpoint that is not this model, and
    ///   whatever reading a file throws. `MLXImageEngine` turns both into `InferenceError`.
    static func load(
        from directory: URL,
        settings: ZImageSettings,
        precision: DType = .bfloat16,
        progress: (Double) -> Void
    ) async throws -> ZImageModel {
        func data(_ path: String) throws -> Data {
            try Data(contentsOf: directory.appending(path: path))
        }
        guard try ImagePipelineKind(modelIndexJSON: try data("model_index.json")) == .zImage else {
            throw Flux2ConfigurationError.invalid("model_index.json does not describe a ZImagePipeline")
        }
        let scheduler = try ZImageSchedulerConfiguration(configJSON: try data("scheduler/scheduler_config.json"))
        let transformerConfiguration = try ZImageTransformerConfiguration(
            configJSON: try data("transformer/config.json")
        )
        let vae = try ZImageVAEConfiguration.decoder(configJSON: try data("vae/config.json"))
        let textConfiguration = try Flux2TextEncoderConfiguration(configJSON: try data("text_encoder/config.json"))
        try settings.validate(transformer: transformerConfiguration, vae: vae.decoder, textEncoder: textConfiguration)

        let tokenizer = try await LocalTokenizerLoader().load(from: directory.appending(path: "tokenizer"))
        let depth = ZImageSettings.hiddenLayer(of: textConfiguration)
        let textEncoder = Flux2TextEncoder(textConfiguration, hiddenLayers: [depth])
        let transformer = ZImageTransformer(transformerConfiguration, settings: settings)
        let decoder = Flux2VAEDecoder(vae.decoder)
        let parts: [(Flux2KleinCheckpoint.Part, Module)] = [
            (.textEncoder, textEncoder), (.transformer, transformer), (.vae, decoder),
        ]
        let total = ZImageCheckpoint.loadedBytes(in: directory) ?? 0
        var read = 0
        try withError {
            for (part, module) in parts {
                try fill(
                    module,
                    with: part,
                    from: directory,
                    textEncoderDepth: depth,
                    dimensions: transformerConfiguration.dimensions,
                    precision: precision
                )
                // The files are read when their arrays are first evaluated, a few at a
                // time so that the progress moves.
                let arrays = module.parameters().flattened().map(\.1)
                for start in stride(from: 0, to: arrays.count, by: 8) {
                    let batch = Array(arrays[start..<min(start + 8, arrays.count)])
                    eval(batch)
                    read += batch.reduce(0) { $0 + $1.nbytes }
                    progress(total > 0 ? min(Double(read) / Double(total), 1) : 0)
                }
            }
        }
        return ZImageModel(
            transformer: transformer,
            decoder: decoder,
            textEncoder: textEncoder,
            tokenizer: tokenizer,
            scheduler: scheduler,
            latentScale: vae.scale,
            latentShift: vae.shift,
            settings: settings,
            precision: precision
        )
    }

    /// Gives a part of the model the tensors of its weight files, and checks that every
    /// parameter got one of the right shape. Nothing is read from disk yet.
    private static func fill(
        _ module: Module,
        with part: Flux2KleinCheckpoint.Part,
        from directory: URL,
        textEncoderDepth: Int,
        dimensions: Int,
        precision: DType
    ) throws {
        var weights: [String: MLXArray] = [:]
        for file in ZImageCheckpoint.weightFiles(of: part, in: directory) {
            for (key, tensor) in try loadArrays(url: file) {
                for target in ZImageCheckpoint.targets(of: key, in: part, textEncoderDepth: textEncoderDepth) {
                    var value = tensor
                    if let third = target.third {
                        // ComfyUI's queries, keys and values, one above the other.
                        guard tensor.ndim == 2, tensor.dim(0) == 3 * dimensions else {
                            throw Flux2ConfigurationError.invalid("transformer: \(key) is not three projections")
                        }
                        value = tensor[(third * dimensions)..<((third + 1) * dimensions)]
                    }
                    // The checkpoint keeps a convolution's weights as (out, in, height,
                    // width); MLX as (out, height, width, in).
                    if value.ndim == 4 { value = value.transposed(0, 2, 3, 1) }
                    weights[target.name] = value.dtype == precision ? value : value.asType(precision)
                }
            }
        }
        try module.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
    }

    // MARK: The steps of a generation

    /// A prompt's tokens, as the text encoder is given them.
    func tokens(for prompt: String) -> [Int32] {
        ZImagePrompt.truncated(
            tokenizer.encode(text: ZImagePrompt.formatted(prompt), addSpecialTokens: true),
            to: settings.maximumTextTokens
        )
    }

    /// The prompt's features: `[tokens, caption width]`, in the model's precision.
    ///
    /// The text encoder computes in 32-bit floats from bfloat16 weights, as mflux runs it,
    /// and its answer is rounded to the model's precision.
    func encode(_ tokens: [Int32]) -> MLXArray {
        let ids = Flux2Prompt.Tokens(ids: tokens, isReal: Array(repeating: true, count: tokens.count))
        return textEncoder(ids, precision: .float32)[0].asType(precision)
    }

    /// The noise a generation starts from, `[channels, height / 8, width / 8]` in 32-bit
    /// floats: the same numbers as the reference draws for the seed, in the same order.
    func noise(seed: UInt64, geometry: Flux2Geometry) -> MLXArray {
        let channels = transformer.configuration.inChannels
        return MLXRandom.normal([channels, 1, 2 * geometry.rows, 2 * geometry.columns], key: MLXRandom.key(seed))
            .reshaped(channels, 2 * geometry.rows, 2 * geometry.columns)
    }

    func schedule(steps: Int) -> ZImageSchedule {
        ZImageSchedule(steps: steps, shift: scheduler.shift, trainTimesteps: scheduler.trainTimesteps)
    }

    /// The velocity the transformer predicts for `latents` at a step of `schedule`, in the
    /// model's precision.
    func velocity(latents: MLXArray, caption: MLXArray, schedule: ZImageSchedule, step: Int) -> MLXArray {
        transformer(latents: latents.asType(precision), caption: caption, time: schedule.time(step))
    }

    /// One Euler step, in 32-bit floats: the latents moved along the velocity by the fall in
    /// sigma.
    func advanced(_ latents: MLXArray, along velocity: MLXArray, schedule: ZImageSchedule, step: Int) -> MLXArray {
        latents + velocity.asType(.float32) * schedule.stepSize(step)
    }

    /// The image for finished latents: `[1, height, width, 3]`, in about -1 to 1.
    ///
    /// The latents are rounded to the model's precision first and taken back out of the
    /// scale and shift in it, as diffusers and mflux do.
    func decode(_ latents: MLXArray) -> MLXArray {
        let rounded = latents.asType(precision)
        let scale = MLXArray(Float(latentScale)).asType(precision)
        let shift = MLXArray(Float(latentShift)).asType(precision)
        let image = (rounded / scale + shift).transposed(1, 2, 0).expandedDimensions(axis: 0)
        return decoder.decode(
            image,
            stripRows: settings.decoderStripRows,
            attentionChunk: settings.decoderAttentionChunk
        )
    }
}

extension ZImageModel: LoadedImageModel {
    var standardSteps: Int { settings.standardSteps }

    /// Z-Image Turbo makes images from a prompt alone.
    var startsFromPictures: Bool { false }

    func image(
        for request: ImageGenerationRequest,
        steps: Int,
        geometry: Flux2Geometry,
        progress: (ImageGenerationProgress) -> Void
    ) throws -> GeneratedPixels {
        try Task.checkCancellation()
        progress(.encodingPrompt)
        let caption = encode(tokens(for: request.prompt))
        eval(caption)

        let schedule = schedule(steps: steps)
        var latents = noise(seed: request.seed, geometry: geometry)
        for step in 0..<steps {
            try Task.checkCancellation()
            progress(.denoising(step: step + 1, of: steps))
            let velocity = velocity(latents: latents, caption: caption, schedule: schedule, step: step)
            latents = advanced(latents, along: velocity, schedule: schedule, step: step)
            eval(latents)
        }

        try Task.checkCancellation()
        progress(.decoding)
        return Flux2Pixels.image(decode(latents), geometry: geometry)
    }
}
