import AppCore
import Foundation
import MLX
import MLXLMCommon
import MLXNN

// FLUX.2 [klein], loaded: the text encoder, the transformer and the autoencoder, and the
// steps that make an image from a prompt with them, and from pictures to start from.
//
// This is a port of the reference pipelines in mflux (github.com/filipstrand/mflux, MIT:
// `Flux2Klein.generate_image` and `Flux2KleinEdit.generate_image`, `Flux2Initializer`,
// `Flux2LatentCreator`, `Flux2PromptEncoder`, `_Flux2KleinEditHelpers` and
// `FlowMatchEulerDiscreteScheduler.step`), cross-read with diffusers' `Flux2KleinPipeline`
// (Apache-2.0). One prompt, no negative prompt (the distilled model is run without
// classifier-free guidance).
//
// Pictures to start from (`ImageGenerationRequest.references`). Each is read at its own
// size (`Flux2ReferenceImage`), encoded, and made into tokens of its own grid, set apart in
// time (`Flux2Geometry.referenceTime`). At every step they follow the image's tokens into
// the transformer, and its answer for them is left out. Nothing is cached between steps:
// mflux keeps the pictures' keys and values for FLUX.2 klein 9B's `kv` model only, and
// computes them again at every step for this one.
//
// **No network.** Everything is read from the folder; the tokenizer too
// (`LocalTokenizerLoader`).

/// The pictures a new image starts from, as the transformer reads them.
struct Flux2References {
    /// `[1, tokens, channels]`: each picture's tokens in turn, row by row.
    var tokens: MLXArray
    /// Where each token is, four coordinates a token (`Flux2Geometry.positions(time:)`).
    var positions: [Int32]
}

/// The loaded model. Not safe to share between threads: `MLXImageEngine` owns it.
final class Flux2KleinModel {
    let transformer: Flux2Transformer
    let decoder: Flux2VAEDecoder
    let encoder: Flux2VAEEncoder
    let textEncoder: Flux2TextEncoder
    let tokenizer: any MLXLMCommon.Tokenizer
    /// The token a prompt is filled up with.
    let paddingID: Int
    let scheduler: Flux2SchedulerConfiguration
    let settings: Flux2KleinSettings
    /// What the model computes in: the precision of its weights.
    let precision: DType

    init(
        transformer: Flux2Transformer,
        decoder: Flux2VAEDecoder,
        encoder: Flux2VAEEncoder,
        textEncoder: Flux2TextEncoder,
        tokenizer: any MLXLMCommon.Tokenizer,
        paddingID: Int,
        scheduler: Flux2SchedulerConfiguration,
        settings: Flux2KleinSettings,
        precision: DType
    ) {
        self.transformer = transformer
        self.decoder = decoder
        self.encoder = encoder
        self.textEncoder = textEncoder
        self.tokenizer = tokenizer
        self.paddingID = paddingID
        self.scheduler = scheduler
        self.settings = settings
        self.precision = precision
    }

    // MARK: Loading

    /// Reads the model in `directory` into memory.
    ///
    /// - Parameters:
    ///   - precision: What every weight is rounded to, and the model computes in. The
    ///     released weights are bfloat16 already, and the reference rounds every part to
    ///     bfloat16 on loading whatever it is stored as.
    ///   - progress: Called with the share of the weights read so far, 0 to 1.
    /// - Throws: `Flux2ConfigurationError` for a checkpoint that is not this model, and
    ///   whatever reading a file throws. `MLXImageEngine` turns both into `InferenceError`.
    static func load(
        from directory: URL,
        settings: Flux2KleinSettings,
        precision: DType = .bfloat16,
        progress: (Double) -> Void
    ) async throws -> Flux2KleinModel {
        func data(_ path: String) throws -> Data {
            try Data(contentsOf: directory.appending(path: path))
        }
        _ = try Flux2ModelIndex(json: try data("model_index.json"))
        let scheduler = try Flux2SchedulerConfiguration(configJSON: try data("scheduler/scheduler_config.json"))
        let transformerConfiguration = try Flux2TransformerConfiguration(
            configJSON: try data("transformer/config.json")
        )
        let autoencoderConfiguration = try Flux2VAEConfiguration(configJSON: try data("vae/config.json"))
        let textConfiguration = try Flux2TextEncoderConfiguration(configJSON: try data("text_encoder/config.json"))
        try settings.validate(
            transformer: transformerConfiguration,
            vae: autoencoderConfiguration,
            textEncoder: textConfiguration
        )

        let tokenizerFolder = directory.appending(path: "tokenizer")
        let tokenizer = try await LocalTokenizerLoader().load(from: tokenizerFolder)
        guard
            let paddingToken = Flux2Prompt.paddingToken(
                tokenizerConfigJSON: try data("tokenizer/tokenizer_config.json")
            ),
            let paddingID = tokenizer.convertTokenToId(paddingToken)
        else {
            throw Flux2ConfigurationError.invalid("tokenizer/tokenizer_config.json names no padding token")
        }

        let textEncoder = Flux2TextEncoder(textConfiguration, hiddenLayers: settings.hiddenLayers)
        let transformer = Flux2Transformer(transformerConfiguration, queryKeyEpsilon: settings.queryKeyNormEpsilon)
        let decoder = Flux2VAEDecoder(autoencoderConfiguration)
        let encoder = Flux2VAEEncoder(autoencoderConfiguration)
        // The autoencoder's file fills two modules, each with its own tensors.
        let parts: [(Flux2KleinCheckpoint.Part, Module, (String) -> Bool)] = [
            (.textEncoder, textEncoder, { _ in true }),
            (.transformer, transformer, { _ in true }),
            (.vae, decoder, { !Flux2KleinCheckpoint.isEncoderParameter($0) }),
            (.vae, encoder, Flux2KleinCheckpoint.isEncoderParameter),
        ]
        let total = Flux2KleinCheckpoint.loadedBytes(in: directory, textEncoderDepth: settings.textEncoderDepth) ?? 0
        var read = 0
        try withError {
            for (part, module, isFor) in parts {
                try fill(module, with: part, keeping: isFor, from: directory, settings: settings, precision: precision)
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
        return Flux2KleinModel(
            transformer: transformer,
            decoder: decoder,
            encoder: encoder,
            textEncoder: textEncoder,
            tokenizer: tokenizer,
            paddingID: paddingID,
            scheduler: scheduler,
            settings: settings,
            precision: precision
        )
    }

    /// Gives a part of the model the tensors of its weight files that `isFor` names, and
    /// checks that every parameter got one of the right shape. Nothing is read from disk yet.
    private static func fill(
        _ module: Module,
        with part: Flux2KleinCheckpoint.Part,
        keeping isFor: (String) -> Bool,
        from directory: URL,
        settings: Flux2KleinSettings,
        precision: DType
    ) throws {
        var weights: [String: MLXArray] = [:]
        for file in Flux2KleinCheckpoint.weightFiles(of: part, in: directory) {
            for (key, tensor) in try loadArrays(url: file) {
                guard
                    let name = Flux2KleinCheckpoint.parameterName(
                        of: key,
                        in: part,
                        textEncoderDepth: settings.textEncoderDepth
                    ),
                    isFor(name)
                else { continue }
                // The checkpoint keeps a convolution's weights as (out, in, height, width);
                // MLX as (out, height, width, in).
                let laidOut = tensor.ndim == 4 ? tensor.transposed(0, 2, 3, 1) : tensor
                weights[name] = laidOut.dtype == precision ? laidOut : laidOut.asType(precision)
            }
        }
        try module.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
    }

    // MARK: The steps of a generation

    /// A prompt's tokens, as the text encoder is given them.
    func tokens(for prompt: String) -> Flux2Prompt.Tokens {
        Flux2Prompt.padded(
            tokenizer.encode(text: Flux2Prompt.formatted(prompt), addSpecialTokens: true),
            to: settings.maximumTextTokens,
            padding: paddingID
        )
    }

    /// The prompt's features: `[1, text tokens, text width]`.
    ///
    /// - Parameter precision: What the encoder computes in, when it is not `precision`.
    ///   Every later stage computes in the precision of its inputs, so features and noise
    ///   in 32-bit floats run the whole model, bfloat16 weights and all, in 32 bits. The
    ///   tests do, to set the port beside the reference without bfloat16's rounding.
    func encode(_ tokens: Flux2Prompt.Tokens, precision: DType? = nil) -> MLXArray {
        textEncoder(tokens, precision: precision)
    }

    /// The noise a generation starts from, `[1, image tokens, channels]`: the same numbers
    /// as the reference draws for the seed, in the same order (channel by channel, then
    /// laid out a token a row).
    func noise(seed: UInt64, geometry: Flux2Geometry, precision: DType? = nil) -> MLXArray {
        let channels = transformer.configuration.inChannels
        return MLXRandom.normal([1, channels, geometry.rows, geometry.columns], key: MLXRandom.key(seed))
            .asType(precision ?? self.precision)
            .reshaped(1, channels, geometry.imageTokens)
            .transposed(0, 2, 1)
    }

    func schedule(steps: Int, geometry: Flux2Geometry) -> Flux2Schedule {
        Flux2Schedule(steps: steps, imageTokens: geometry.imageTokens, trainTimesteps: scheduler.trainTimesteps)
    }

    /// The tokens of the pictures a new image starts from, each encoded at the size it is
    /// read at and set apart from the others in time, as the reference makes them
    /// (`prepare_reference_image_conditioning`).
    ///
    /// - Parameter precision: What the encoder computes in, when it is not `precision`, as
    ///   for `encode(_:precision:)`.
    func referenceTokens(_ pictures: [Flux2ReferenceImage], precision: DType? = nil) throws -> Flux2References {
        var tokens: [MLXArray] = []
        var positions: [Int32] = []
        for (index, picture) in pictures.enumerated() {
            let pixels = MLXArray(picture.values, [1, picture.height, picture.width, 3])
            tokens.append(decoder.packed(encoder(pixels, precision: precision ?? self.precision)))
            let grid = try Flux2Geometry(width: picture.width, height: picture.height)
            positions += grid.positions(time: Flux2Geometry.referenceTime(index))
        }
        return Flux2References(tokens: concatenated(tokens, axis: 1), positions: positions)
    }

    /// The velocity the transformer predicts for `latents` at a step of `schedule`.
    ///
    /// - Parameter references: The pictures the image starts from, if any. Their tokens
    ///   follow the image's into the transformer, and its answer for them is left out.
    func velocity(
        latents: MLXArray,
        text: MLXArray,
        references: Flux2References? = nil,
        schedule: Flux2Schedule,
        step: Int,
        geometry: Flux2Geometry
    ) -> MLXArray {
        let velocity = transformer(
            latents: references.map { concatenated([latents, $0.tokens], axis: 1) } ?? latents,
            text: text,
            timestep: schedule.timesteps[step],
            imagePositions: geometry.imagePositions + (references?.positions ?? []),
            textPositions: Flux2Geometry.textPositions(count: text.dim(1))
        )
        return references == nil ? velocity : velocity[0..., ..<geometry.imageTokens]
    }

    /// One Euler step: the latents moved along the velocity by the fall in sigma.
    func advanced(_ latents: MLXArray, along velocity: MLXArray, schedule: Flux2Schedule, step: Int) -> MLXArray {
        latents + MLXArray(schedule.stepSize(step)).asType(latents.dtype) * velocity.asType(latents.dtype)
    }

    /// The image for finished latents: `[1, height, width, 3]`, in about -1 to 1.
    func decode(_ latents: MLXArray, geometry: Flux2Geometry) -> MLXArray {
        decoder(
            latents.reshaped(1, geometry.rows, geometry.columns, -1),
            stripRows: settings.decoderStripRows,
            attentionChunk: settings.decoderAttentionChunk
        )
    }

    /// A decoded image as 8-bit pixels.
    func pixels(_ decoded: MLXArray, geometry: Flux2Geometry) -> GeneratedPixels {
        Flux2Pixels.image(decoded, geometry: geometry)
    }
}

extension Flux2KleinModel: LoadedImageModel {
    var standardSteps: Int { Flux2KleinCheckpoint.standardSteps }

    var startsFromPictures: Bool { true }

    func image(
        for request: ImageGenerationRequest,
        steps: Int,
        geometry: Flux2Geometry,
        progress: (ImageGenerationProgress) -> Void
    ) throws -> GeneratedPixels {
        try Task.checkCancellation()
        progress(.encodingPrompt)
        let text = encode(tokens(for: request.prompt))
        eval(text)

        var references: Flux2References?
        if !request.references.isEmpty {
            try Task.checkCancellation()
            progress(.encodingImages)
            let pictures = try request.references.map(Flux2ReferenceImage.init(data:))
            let encoded = try referenceTokens(pictures)
            eval(encoded.tokens)
            references = encoded
        }

        let schedule = schedule(steps: steps, geometry: geometry)
        var latents = noise(seed: request.seed, geometry: geometry)
        for step in 0..<steps {
            try Task.checkCancellation()
            progress(.denoising(step: step + 1, of: steps))
            let velocity = velocity(
                latents: latents,
                text: text,
                references: references,
                schedule: schedule,
                step: step,
                geometry: geometry
            )
            latents = advanced(latents, along: velocity, schedule: schedule, step: step)
            eval(latents)
        }

        try Task.checkCancellation()
        progress(.decoding)
        return pixels(decode(latents, geometry: geometry), geometry: geometry)
    }
}

/// An image model, loaded: what `MLXImageEngine` holds, of either architecture.
protocol LoadedImageModel: AnyObject {
    /// The denoising steps the model is published to run at: what a request that names no
    /// number of its own is made with.
    var standardSteps: Int { get }

    /// Whether the model can start from pictures (`ImageGenerationRequest.references`). A
    /// request with pictures is not given to one that cannot.
    var startsFromPictures: Bool { get }

    /// Makes one image of `geometry`'s size in `steps` steps, saying where it has got to.
    /// Throws `CancellationError` between two steps when the task is cancelled,
    /// `InferenceError` for a picture to start from that cannot be read, and MLX's own
    /// errors, which describe arrays and shapes, never the prompt or a picture.
    func image(
        for request: ImageGenerationRequest,
        steps: Int,
        geometry: Flux2Geometry,
        progress: (ImageGenerationProgress) -> Void
    ) throws -> GeneratedPixels
}

extension Flux2Pixels {
    /// A decoded image, `[1, height, width, 3]` in about -1 to 1, as 8-bit pixels.
    static func image(_ decoded: MLXArray, geometry: Flux2Geometry) -> GeneratedPixels {
        let colours = clip(decoded / 2 + 0.5, min: 0, max: 1).asType(.float32)
        return GeneratedPixels(width: geometry.width, height: geometry.height, rgb: bytes(colours.asArray(Float.self)))
    }
}
