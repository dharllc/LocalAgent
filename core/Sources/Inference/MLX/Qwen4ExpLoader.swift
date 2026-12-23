import AppCore
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN

/// Loads a Qwen4-Exp model (`Qwen4ExpModel`) from its folder.
///
/// The library's own factory cannot be used for two reasons. It does not know the
/// architecture, and its weight loader reads every tensor of every weight file into
/// memory before the model gets a say. For the released Qwen3.8-Flash-Next that is 129 GB,
/// of which 40 GB is never needed in memory: the n-gram table, which is read from disk row
/// by row (`NGramTableReader`), and the draft head.
///
/// So this does what the factory does (`LLMModelFactory._load` in `mlx-swift-lm` 3.32.3),
/// step for step, with its own weight loading that leaves those tensors on disk. Re-check
/// it against the factory when upgrading the library.
///
/// A checkpoint with a vision tower is given a processor that lets images in
/// (`Qwen4ExpInputProcessor`), set up from the model's `preprocessor_config.json`.
///
/// **No network.** Everything is read from `directory`.
enum Qwen4ExpLoader {
    /// Whether the model in `directory` is one this loader exists for.
    static func applies(to directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: directory.appending(path: "config.json")),
            let base = try? JSONDecoder.json5().decode(BaseConfiguration.self, from: data)
        else { return false }
        return Qwen4ExpConfiguration.modelTypes.contains(base.modelType)
    }

    static func loadContainer(
        from directory: URL,
        using tokenizerLoader: any TokenizerLoader
    ) async throws -> ModelContainer {
        let configData = try Data(contentsOf: directory.appending(path: "config.json"))
        let base = try JSONDecoder.json5().decode(BaseConfiguration.self, from: configData)
        let model = try Qwen4ExpModel(Qwen4ExpConfiguration(configJSON: configData), directory: directory)

        // End-of-sequence tokens: the config's, unless the generation config names its own.
        var eosTokenIds = base.effectiveEOSTokenIds
        var stopStrings: Set<String> = []
        if let data = try? Data(contentsOf: directory.appending(path: "generation_config.json")),
            let generation = try? JSONDecoder.json5().decode(GenerationConfigFile.self, from: data)
        {
            if let ids = generation.eosTokenIds?.values { eosTokenIds = Set(ids) }
            stopStrings = generation.stopStrings
        }

        async let tokenizer = loadTokenizer(from: directory, modelType: base.modelType, using: tokenizerLoader)
        let loadMTP = Qwen4ExpCheckpoint.shouldLoadMTP(in: directory)
        let keepNGramInMemory = Qwen4ExpCheckpoint.shouldKeepNGramTableInMemory(in: directory)
        try await loadWeights(
            into: model,
            from: directory,
            quantization: base.perLayerQuantization,
            loadMTP: loadMTP,
            keepNGramInMemory: keepNGramInMemory
        )

        let configuration = ModelConfiguration(
            directory: directory,
            stopStrings: stopStrings,
            eosTokenIds: eosTokenIds,
            toolCallFormat: model.toolCallFormat,
            reasoningConfig: model.reasoningConfig
        )
        let loadedTokenizer = try await tokenizer
        return ModelContainer(
            context: ModelContext(
                configuration: configuration,
                model: model,
                processor: try processor(for: model, tokenizer: loadedTokenizer, directory: directory),
                tokenizer: loadedTokenizer
            )
        )
    }

    // The oQ checkpoint ships a tiktoken vocabulary and a Python encoder. Only read
    // the data files. Conversions with tokenizer.json use their own template as usual.
    static func loadTokenizer(from directory: URL, modelType: String, using loader: any TokenizerLoader) async throws
        -> any Tokenizer
    {
        let vocabulary = directory.appending(path: "tiktoken.model")
        if modelType == ModelDescriptor.qwen4MoEType, FileManager.default.fileExists(atPath: vocabulary.path) {
            return try Qwen4Tokenizer(
                vocabulary: String(contentsOf: vocabulary, encoding: .utf8),
                config: Data(contentsOf: directory.appending(path: "tokenizer_config.json"))
            )
        }
        return try await loader.load(from: directory)
    }

    /// The model's input processor: the chat template, and for a model with a vision
    /// tower the image processor its files describe.
    ///
    /// **A check at load.** The chat template marks an image with a token it names as
    /// text, and the model is told the token by number; the processor cuts an image into
    /// the patches its settings say, and the tower takes the patches its config says. A
    /// checkpoint in which either pair disagrees would run and see something other than
    /// the image, so it is refused.
    static func processor(
        for model: Qwen4ExpModel,
        tokenizer: any Tokenizer,
        directory: URL
    ) throws -> Qwen4ExpInputProcessor {
        var processor = Qwen4ExpInputProcessor(tokenizer: tokenizer)
        guard model.visionTower != nil, let vision = model.configuration.vision else { return processor }
        let settings = try Qwen4ExpImageSettings(
            preprocessorJSON: try? Data(contentsOf: directory.appending(path: "preprocessor_config.json"))
        )
        guard settings.matches(vision) else {
            throw Qwen4ExpConfigurationError.invalid("the image processor's patches are not the vision tower's")
        }
        guard tokenizer.convertTokenToId(Qwen4ExpInputProcessor.imageTokenText) == vision.imageToken else {
            throw Qwen4ExpConfigurationError.invalid("the image token is not the one the model is told")
        }
        processor.images = (vision, settings)
        return processor
    }

    // MARK: - Weights

    /// Reads the model's weights, leaving on disk what `Qwen4ExpCheckpoint.isLoaded` says to.
    ///
    /// Runs on a global queue: reading tens of gigabytes blocks its threads, which Swift
    /// concurrency's own threads must never do.
    private static func loadWeights(
        into model: Qwen4ExpModel,
        from directory: URL,
        quantization: BaseConfiguration.PerLayerQuantization?,
        loadMTP: Bool,
        keepNGramInMemory: Bool
    ) async throws {
        nonisolated(unsafe) let model = model
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    with: Result {
                        try loadWeightsNow(
                            into: model,
                            from: directory,
                            quantization: quantization,
                            loadMTP: loadMTP,
                            keepNGramInMemory: keepNGramInMemory
                        )
                    }
                )
            }
        }
    }

    static func loadWeightsNow(
        into model: Qwen4ExpModel,
        from directory: URL,
        quantization: BaseConfiguration.PerLayerQuantization?,
        loadMTP: Bool = false,
        keepNGramInMemory: Bool = false
    ) throws {
        let files = Qwen4ExpCheckpoint.weightFiles(in: directory)
        guard !files.isEmpty else {
            throw InferenceError.modelFilesMissing(detail: "model.safetensors")
        }
        // A tower the model does not have (a config without one) stays on disk.
        let rawWeights = try readWeights(
            files: files,
            takesVisionTower: model.visionTower != nil,
            takesMTP: loadMTP
        )
        try checkHashing(of: model, against: rawWeights)
        let (weights, recentered) = Qwen4ExpWeights.sanitizedWithFlag(rawWeights)

        // A layer whose weights come with scales is stored quantized; make the module match.
        quantize(model: model) { path, _ in
            guard weights["\(path).scales"] != nil else { return nil }
            return quantization?.quantization(layer: path)?.asTuple
        }
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        eval(model)
        model.prepareForInference()

        if loadMTP {
            let mtpWeights = Qwen4ExpMTPContainer.sanitized(rawWeights, recentered: recentered)
            if !mtpWeights.isEmpty {
                let container = Qwen4ExpMTPContainer(model.configuration)
                quantize(model: container) { path, _ in
                    guard mtpWeights["\(path).scales"] != nil else { return nil }
                    return quantization?.quantization(layer: path)?.asTuple
                }
                if (try? container.update(parameters: ModuleParameters.unflattened(mtpWeights), verify: [.all])) != nil
                {
                    eval(container)
                    container.mtp.prepare()
                    model.mtpHead = container.mtp
                }
            }
        }

        if keepNGramInMemory {
            model.loadNGramTablesIntoMemory()
        }
    }

    /// Opens every file, which reads nothing but its header, and then reads the wanted
    /// tensors, several files at a time.
    private static func readWeights(
        files: [URL],
        takesVisionTower: Bool,
        takesMTP: Bool
    ) throws -> [String: MLXArray] {
        let collected = Collected()
        DispatchQueue.concurrentPerform(iterations: files.count) { index in
            do {
                let all = try loadArrays(url: files[index], stream: .cpu)
                let wanted = all.filter {
                    (Qwen4ExpCheckpoint.isLoaded($0.key) || Qwen4ExpCheckpoint.isHashingRecord($0.key)
                        || (takesMTP && Qwen4ExpCheckpoint.isMTP($0.key)))
                        && (takesVisionTower || !Qwen4ExpCheckpoint.isVisionTower($0.key))
                }
                eval(Array(wanted.values))
                collected.add(wanted)
            } catch {
                collected.fail(error)
            }
        }
        return try collected.result()
    }

    /// The checkpoint records the constants its n-gram hashing was trained with. If this
    /// implementation derives different ones, every table lookup would be wrong and the
    /// model would still produce fluent text, so the difference is an error here.
    private static func checkHashing(of model: Qwen4ExpModel, against weights: [String: MLXArray]) throws {
        for (index, layer) in model.languageModel.backbone.layers.enumerated() {
            guard let hasher = layer.ple?.embedding.hasher else { continue }
            let prefix = "language_model.model.layers.\(index).ple.ple_embedding."
            let expected: [(String, [Int])] = [
                ("layer_multipliers", hasher.multipliers.map { Int($0) }),
                ("ngram_heads_vocab_sizes", hasher.headSizes),
                ("ngram_heads_offsets", hasher.headOffsets),
            ]
            for (name, values) in expected {
                guard let recorded = weights[prefix + name] else { continue }
                guard recorded.asType(.int64).asArray(Int64.self).map({ Int($0) }) == values else {
                    throw InferenceError.loadFailed(
                        detail: "the model's n-gram hashing (\(name)) differs from what this app implements"
                    )
                }
            }
        }
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var weights: [String: MLXArray] = [:]
        private var error: (any Error)?

        func add(_ more: [String: MLXArray]) {
            lock.withLock { weights.merge(more) { _, new in new } }
        }

        func fail(_ new: any Error) {
            lock.withLock { if error == nil { error = new } }
        }

        func result() throws -> [String: MLXArray] {
            try lock.withLock {
                if let error { throw error }
                return weights
            }
        }
    }
}

extension Qwen4Tokenizer: Tokenizer {}

/// The weights of a Qwen4-Exp checkpoint under the names the model gives its parameters.
enum Qwen4ExpWeights {
    /// The weights under the names of `Qwen4ExpModel`'s parameters.
    static func sanitized(_ weights: [String: MLXArray]) -> [String: MLXArray] {
        sanitizedWithFlag(weights).weights
    }

    /// The weights under the names of `Qwen4ExpModel`'s parameters, plus whether offset
    /// norm weights were recentered from 1 to 0.
    static func sanitizedWithFlag(_ weights: [String: MLXArray]) -> (weights: [String: MLXArray], recentered: Bool) {
        var sanitized: [String: MLXArray] = [:]
        for (key, value) in weights where Qwen4ExpCheckpoint.isLoaded(key) {
            var key = key
            if Qwen4ExpCheckpoint.isVisionTower(key) {
                if key.hasPrefix("model.visual.") {
                    key = "vision_tower." + key.dropFirst("model.visual.".count)
                }
                // The patch convolution's weight as PyTorch lays it out: channels second.
                let isUnconverted =
                    key.hasSuffix("patch_embed.proj.weight") && value.ndim == 5 && value.dim(-1) != 3
                    && value.dim(1) == 3
                sanitized[key] = isUnconverted ? value.transposed(0, 2, 3, 4, 1) : value
                continue
            }
            if key.hasPrefix("model.language_model.") {
                key = "language_model.model." + key.dropFirst("model.language_model.".count)
            } else if !key.hasPrefix("language_model.") {
                key = "language_model." + key
            }
            // A convolution's weight as PyTorch lays it out: channels, 1, kernel.
            let isUnconvertedConv = key.hasSuffix("conv1d.weight") && value.ndim == 3 && value.dim(-1) != 1
            sanitized[key] = isUnconvertedConv ? value.movedAxis(source: 2, destination: 1) : value
        }
        // One scale for a whole n-gram table; checkpoints without one mean 1.
        for key in sanitized.keys where key.hasSuffix(".ple.conv1d.weight") {
            let scale = key.dropLast("conv1d.weight".count) + "ple_embedding.ngram_embedding.weight_scale"
            if sanitized[String(scale)] == nil {
                sanitized[String(scale)] = MLXArray.ones([1], dtype: .bfloat16)
            }
        }
        let recentered = recenterNormWeights(&sanitized)
        return (sanitized, recentered)
    }

    /// The norms whose weight the model reads as an offset from 1 (`Qwen4ExpRMSNorm`).
    private static let offsetNorms = [
        ".hc_norm.weight", ".q_norm.weight", ".k_norm.weight", ".q_layernorm.weight", ".k_layernorm.weight",
        ".norm_key.weight", ".norm_query.weight", ".norm_conv.weight",
    ]

    /// Some early conversions stored those weights as the scale itself, around 1, rather
    /// than its offset, around 0. The per-layer mixer norms tell the two apart: when
    /// nearly all of them average above one half, the checkpoint is of that kind and every
    /// such weight has 1 taken off. The same test the reference implementation applies.
    private static func recenterNormWeights(_ weights: inout [String: MLXArray]) -> Bool {
        let anchors = weights.filter { $0.key.hasSuffix(".attn_hyper_connection.hc_norm.weight") }
        guard anchors.count >= 8 else { return false }
        let means = anchors.values.map { $0.asType(.float32).mean().item(Float.self) }.sorted()
        let median = means[means.count / 2]
        let aboveHalf = Float(means.count { $0 > 0.5 }) / Float(means.count)
        guard aboveHalf >= 0.9, median >= 0.75, median <= 1.5 else { return false }
        for key in weights.keys where offsetNorms.contains(where: key.hasSuffix) {
            weights[key] = weights[key].map { $0.asType(.float32) - 1 }
        }
        return true
    }
}

/// Hands the model's chat template a message as the fields it renders.
///
/// An earlier reply is taken apart into thinking and answer: see `Qwen4ExpReply`. A
/// message with images is given as a list of parts, the images first and then the text,
/// which is how the reference lays one out (`LIST_WITH_IMAGE_FIRST` in mlx-vlm, which oMLX
/// uses for this model); the template writes a placeholder for each image. An image's
/// label is not written: the app gives none. Every other message is passed as it is.
struct Qwen4ExpMessageGenerator: MessageGenerator {
    func generate(message: MLXLMCommon.Chat.Message) -> MLXLMCommon.Message {
        var dictionary = DefaultMessageGenerator().generate(message: message)
        if !message.images.isEmpty {
            let images = [[String: String]](repeating: ["type": "image"], count: message.images.count)
            dictionary["content"] = images + [["type": "text", "text": message.content]]
        }
        guard message.role == .assistant else { return dictionary }
        let reply = Qwen4ExpReply(parsing: message.content)
        dictionary["content"] = reply.text
        if let reasoning = reply.reasoning {
            dictionary["reasoning_content"] = reasoning
        }
        return dictionary
    }
}

/// Prepares a request for a Qwen4-Exp model.
///
/// A request is rendered through the model's chat template, as the library's own processor
/// for language models does (that one is private to the library). One without images is
/// those tokens and nothing else, as before the model took images.
///
/// For one with images the template has written one placeholder token where each image
/// goes. Every image is read in memory (`Inkling2ImageReader`), resized and cut into
/// patches the way the reference's processor does (`Qwen4ExpImageProcessing`), and its
/// placeholder is repeated for every token it takes. The patches travel beside the tokens
/// to `Qwen4ExpModel.prepare`, where the vision tower runs. Nothing is written to disk.
///
/// Every image of the conversation is prepared again on every turn, because the library's
/// chat session hands over the whole conversation each time; the model is then given only
/// what its prompt cache does not hold (`splitPreparedInput`).
///
/// An image is not scaled to the request's `processing.resize`, which the library's chat
/// session sets to 512 by 512 unless told otherwise: the model's own processor decides an
/// image's size, as in the reference. No attention mask is returned, with or without
/// images: the library's session rebuilds a prompt cache whenever there is one.
struct Qwen4ExpInputProcessor: UserInputProcessor {
    /// The token a chat template writes for an image, as text.
    static let imageTokenText = "<|image_pad|>"

    let tokenizer: any Tokenizer
    var messageGenerator = Qwen4ExpMessageGenerator()
    /// The tower's configuration and the image processor's settings, for a model that
    /// has a vision tower.
    var images: (vision: Qwen4ExpVisionConfiguration, settings: Qwen4ExpImageSettings)?

    func prepare(input: UserInput) throws -> LMInput {
        let tokens = try tokenizer.applyChatTemplate(
            messages: messageGenerator.generate(from: input),
            tools: input.tools,
            additionalContext: input.additionalContext
        )
        guard !input.images.isEmpty else { return LMInput(tokens: MLXArray(tokens)) }
        guard let (vision, settings) = images else { throw Qwen4ExpImageError.noVisionTower }
        let prepared = try input.images.map { image in
            try Qwen4ExpImageProcessing.prepare(Self.pixels(of: image), settings: settings)
        }
        let merge = settings.mergeSize * settings.mergeSize
        let expanded = try Qwen4ExpImageTokens.expanded(
            tokens,
            placeholder: vision.imageToken,
            counts: prepared.map { $0.patchRows * $0.patchColumns / merge }
        )
        let patches = prepared.reduce(0) { $0 + $1.patchRows * $1.patchColumns }
        return LMInput(
            text: .init(tokens: MLXArray(expanded)),
            image: .init(
                pixels: MLXArray(prepared.flatMap(\.values), [patches, vision.patchValues]),
                frames: prepared.map { THW(1, $0.patchRows, $0.patchColumns) }
            )
        )
    }

    /// The colours of an image of a request, whichever way the request holds it. The app
    /// hands images over in memory; a file is turned the way it says it should be shown.
    static func pixels(of image: UserInput.Image) throws -> Qwen4ExpPixels {
        let raster =
            switch image.source {
            case .url(let url): try Inkling2ImageReader.raster(contentsOf: url)
            case .ciImage(let image): try Inkling2ImageReader.raster(of: image)
            case .array: try Inkling2ImageReader.raster(of: try image.asCIImage())
            }
        return Qwen4ExpPixels(droppingTransparencyOf: raster)
    }
}
