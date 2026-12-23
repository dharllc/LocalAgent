import AppCore
import Foundation

/// Finds and classifies the models in model folders. See docs/spec/models.md.
///
/// Synchronous and read-only: it lists directories, reads file sizes and reads a few small
/// metadata files. It never writes to, moves, or deletes anything, and it logs nothing.
///
/// The scanner looks only at what is on disk. Whether the engine implements a model's
/// architecture is a separate question, because answering it is asynchronous: see
/// `applyingArchitectureSupport(to:isSupported:)`.
public struct ModelScanner: Sendable {
    /// Shown for GGUF models. The wording is fixed by docs/spec/models.md.
    public static let ggufReason = "GGUF is not supported. Download the MLX version of this model."
    /// Shown for models with no snapshot or with files still missing.
    public static let incompleteReason = "Download incomplete"
    /// Shown for an image model that is whole. It is not a chat model, so the picker lists
    /// it as one that cannot be chosen, and says what it is for.
    public static let imageModelReason = "An image model. The agent's generate_image tool uses it."
    /// The diffusers pipelines the app runs as image models, by the `_class_name` of
    /// `model_index.json` (docs/spec/image-generation.md): FLUX.2 klein and Z-Image.
    public static let imagePipelines: Set<String> = ["Flux2KleinPipeline", "ZImagePipeline"]
    /// What a folder of such a pipeline must hold, below the top level, for the image
    /// engine to load it. The text encoder's weights are checked beside these. The
    /// transformer's weights may instead be a whole numbered set of files
    /// (`hasTransformerWeights`), as Z-Image's are published.
    static let imageModelFiles = [
        "scheduler/scheduler_config.json",
        "text_encoder/config.json",
        "tokenizer/tokenizer.json",
        "transformer/config.json",
        "transformer/diffusion_pytorch_model.safetensors",
        "vae/config.json",
        "vae/diffusion_pytorch_model.safetensors",
    ]

    /// Shown for a video model that is whole, with its text encoder installed. It is not a
    /// chat model, so the picker lists it as one that cannot be chosen, and says what it is for.
    public static let videoModelReason = "A video model. The agent's generate_video tool uses it."
    /// Shown for a whole video model whose text encoder is not installed: it cannot be used yet.
    public static let noTextEncoderReason =
        "A video model. The generate_video tool also needs an MLX Gemma 3 12B text encoder."
    /// The Hugging Face cache's store of files shared between repositories, beside the
    /// repositories' own folders (`<cache>/blobs/<2 hex digits>/<hash>`). Never a model.
    static let sharedBlobs = "blobs"

    public init() {}

    /// Scans every folder and returns what was found: available models first, then
    /// unavailable ones, each group sorted by display name without regard to case. A folder
    /// listed twice is scanned once, and a model directory reached through two folders (a
    /// folder of models, and one of those models added as a folder itself) is listed once,
    /// under the folder that comes first.
    ///
    /// A video model's text encoder is a download of its own, found anywhere among the
    /// folders. Once everything is found, each whole video model is given its text encoder's
    /// folder (`pairingVideoModels`).
    public func scan(folders: [URL]) -> [ModelDescriptor] {
        var seenRefs = Set<ModelRef>()
        var seenDirectories = Set<String>()
        let found = ModelFolders.unique(folders).flatMap(scan(folder:)).filter { model in
            guard seenRefs.insert(model.ref).inserted else { return false }
            guard let directory = model.directory else { return true }
            return seenDirectories.insert(directory.path).inserted
        }
        return Self.sorted(Self.pairingVideoModels(found))
    }

    /// Keep compatible encoders in catalog order. Settings can disable an encoder between
    /// scans, so Preferences chooses the pair for each turn (docs/spec/models.md, "Video models").
    static func pairingVideoModels(_ models: [ModelDescriptor]) -> [ModelDescriptor] {
        let encoders = sorted(models.filter(isVideoTextEncoder)).compactMap { model in
            model.directory.map { VideoEncoder(ref: model.ref, directory: $0) }
        }
        return models.map { model in
            guard model.format == .videoGeneration, model.videoEncoders.isEmpty else { return model }
            guard !encoders.isEmpty else { return model.classified(.unsupported, unavailable: noTextEncoderReason) }
            var paired = model
            paired.videoEncoders = encoders
            return paired
        }
    }

    /// Whether a model can be the video model's text encoder: an MLX conversion of Gemma 3
    /// 12B with its files whole.
    static func isVideoTextEncoder(_ model: ModelDescriptor) -> Bool {
        guard model.format == .mlx, let type = model.modelType, LTXVideoFolder.textEncoderTypes.contains(type),
            let directory = model.directory,
            let config = ModelFiles.decode(ConfigFile.self, at: directory.appending(path: "config.json"))
        else { return false }
        return config.hiddenSize == LTXVideoFolder.textEncoderWidth
            && config.layerCount == LTXVideoFolder.textEncoderLayers
    }

    /// Marks every otherwise available model whose `model_type` the engine does not implement
    /// as unavailable, with a reason that names the type, and sorts the list again (available
    /// first). A marked model keeps its format. This is the only place that rule lives.
    ///
    /// A model the engine can show images (`supportsImages`) is never marked: saying so
    /// already means the engine has a vision model of its type, which is what loads it.
    ///
    /// - Parameters:
    ///   - reason: A reason of the engine's own for not running a model, as a whole
    ///     sentence, listed in place of the general one. The engine has one for a model
    ///     whose type it knows as a vision model and will not load as one (its input
    ///     processor cannot carry a conversation, say). `nil` for the general reason.
    ///   - isSupported: Whether the engine implements a `model_type` as a language
    ///     model. Asked only about the types `architectures(in:)` returns.
    public static func applyingArchitectureSupport(
        to models: [ModelDescriptor],
        reason: (ModelDescriptor) -> String? = { _ in nil },
        isSupported: (String) -> Bool
    ) -> [ModelDescriptor] {
        let marked = models.map { model in
            guard isUnsupported(model, isSupported: isSupported), let type = model.modelType else { return model }
            var copy = model
            copy.availability = .unavailable(
                reason: reason(model) ?? "Model type \"\(type)\" is not supported by the MLX engine."
            )
            return copy
        }
        return sorted(marked)
    }

    /// Whether `applyingArchitectureSupport` marks a model: its files are whole, the engine
    /// is not shown it images, and the engine has no language model of its type.
    public static func isUnsupported(_ model: ModelDescriptor, isSupported: (String) -> Bool) -> Bool {
        guard model.availability.isAvailable, !model.supportsImages, let type = model.modelType else { return false }
        return !isSupported(type)
    }

    /// The distinct `model_type`s of the available models that are not already known to
    /// take images, sorted: the ones whose support by the engine decides anything.
    public static func architectures(in models: [ModelDescriptor]) -> [String] {
        Set(models.filter { $0.availability.isAvailable && !$0.supportsImages }.compactMap(\.modelType)).sorted()
    }

    /// Scans one folder. It may hold Hugging Face cache entries (`models--<org>--<name>`),
    /// plain model directories (subdirectories that directly contain a model's files), or
    /// both. Or it may be a model directory itself: it directly contains a model's files and
    /// holds no cache entries. Then it is the one model, and its subdirectories are part of it.
    func scan(folder: URL) -> [ModelDescriptor] {
        let folder = ModelFolders.normalized(folder)
        let directories = Disk.children(of: folder).filter { entry in
            !entry.lastPathComponent.hasPrefix(".") && Disk.isDirectory(entry)
        }
        let holdsCacheEntries = directories.contains { HubCache.entry(named: $0.lastPathComponent) != .plain }
        if !holdsCacheEntries, Self.looksLikeModel(folder) {
            return [plainModel(directory: folder, sourceFolder: folder.path)]
        }
        var models: [ModelDescriptor] = []
        for entry in directories {
            let directory = URL(fileURLWithPath: entry.path, isDirectory: true)
            // A cache keeps the files its repositories share in a folder of its own, beside
            // them. It holds files by their hashes, and is never a model.
            if holdsCacheEntries, entry.lastPathComponent == Self.sharedBlobs { continue }
            switch HubCache.entry(named: entry.lastPathComponent) {
            case .model(let repoID):
                models.append(hubModel(repository: directory, repoID: repoID, sourceFolder: folder))
            case .plain where Self.looksLikeModel(directory):
                models.append(plainModel(directory: directory, sourceFolder: folder.path))
            case .plain, .ignored:
                continue
            }
        }
        return models
    }

    static func sorted(_ models: [ModelDescriptor]) -> [ModelDescriptor] {
        models.sorted { first, second in
            if first.availability.isAvailable != second.availability.isAvailable {
                return first.availability.isAvailable
            }
            let order = first.displayName.caseInsensitiveCompare(second.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            // Same name: keep the order stable from scan to scan.
            return (first.displayName, first.ref.sourceFolder, first.ref.revision)
                < (second.displayName, second.ref.sourceFolder, second.ref.revision)
        }
    }

    // MARK: - Layouts

    /// A plain model directory directly contains a `config.json`, weights, or the
    /// `model_index.json` of an image model, or is laid out as the video model is published
    /// for ComfyUI, with its weights under `split/`. Anything else in a model folder (the
    /// cache's own `blobs/`, unrelated directories) is not listed.
    private static func looksLikeModel(_ directory: URL) -> Bool {
        Disk.children(of: directory).contains { file in
            let name = file.lastPathComponent.lowercased()
            return name == "config.json" || name == "model_index.json" || name.hasSuffix(".safetensors")
                || name.hasSuffix(".gguf")
        } || LTXVideoFolder.hasCheckpoint(in: directory)
    }

    private func hubModel(repository: URL, repoID: String, sourceFolder: URL) -> ModelDescriptor {
        guard let snapshot = HubCache.snapshot(in: repository) else {
            return ModelDescriptor(
                ref: ModelRef(sourceFolder: sourceFolder.path, repoID: repoID, revision: ""),
                directory: nil,
                format: .incomplete,
                availability: .unavailable(reason: Self.incompleteReason)
            )
        }
        return describe(
            ref: ModelRef(sourceFolder: sourceFolder.path, repoID: repoID, revision: snapshot.lastPathComponent),
            directory: snapshot,
            // The Hub client downloads each file to `blobs/<hash>.incomplete` and renames it
            // when done. A newer one then moves the file to the cache's shared store and
            // leaves a link in its place, and could keep an unfinished file there as well.
            downloads: [repository.appending(path: "blobs")] + Self.sharedBlobFolders(in: sourceFolder)
        )
    }

    private func plainModel(directory: URL, sourceFolder: String) -> ModelDescriptor {
        describe(
            ref: ModelRef(sourceFolder: sourceFolder, repoID: directory.lastPathComponent, revision: ""),
            directory: directory,
            // Where `hf download --local-dir` keeps files that are still downloading.
            downloads: [directory.appending(path: ".cache/huggingface/download")]
        )
    }

    /// The folders of a cache's shared store, `<cache>/blobs/<2 hex digits>/`. None when the
    /// cache has no such store, as one written by an older Hub client has not.
    static func sharedBlobFolders(in cache: URL) -> [URL] {
        Disk.children(of: cache.appending(path: sharedBlobs)).filter(Disk.isDirectory)
    }

    /// Whether the downloader has an unfinished file (`*.incomplete`) in one of `folders`.
    static func isDownloading(in folders: [URL]) -> Bool {
        folders.contains { folder in
            Disk.children(of: folder).contains { $0.lastPathComponent.hasSuffix(".incomplete") }
        }
    }

    // MARK: - Classification

    /// Reads one model directory and classifies it.
    ///
    /// - Parameter downloads: Where the downloader keeps unfinished files (`*.incomplete`).
    func describe(ref: ModelRef, directory: URL, downloads: [URL]) -> ModelDescriptor {
        let files = ModelFileListing(directory: directory)
        let index = ModelFiles.decode(ModelIndexFile.self, at: directory.appending(path: "model_index.json"))
        if let pipeline = index?.pipeline, Self.imagePipelines.contains(pipeline) {
            var model = describeImageModel(ref: ref, directory: directory, downloads: downloads, files: files)
            // Which architecture it is: what it can do depends on it (`ModelDescriptor.editsImages`).
            model.modelType = pipeline
            return model
        }
        if index == nil, !files.rootFiles.contains("config.json"), LTXVideoFolder.hasCheckpoint(in: directory) {
            var model = describeVideoModel(ref: ref, directory: directory, downloads: downloads, files: files)
            model.modelType = LTXVideoFolder.modelType
            return model
        }
        let config = ModelFiles.decode(ConfigFile.self, at: directory.appending(path: "config.json"))
        let tokenizerConfig = ModelFiles.decode(
            TokenizerConfigFile.self,
            at: directory.appending(path: "tokenizer_config.json")
        )
        let generationConfig = ModelFiles.decode(
            GenerationConfigFile.self,
            at: directory.appending(path: "generation_config.json")
        )
        let weights = files.rootFiles.filter { $0.lowercased().hasSuffix(".safetensors") }.sorted()

        var model = ModelDescriptor(ref: ref, directory: directory, format: .unsupported, availability: .available)
        model.sizeOnDisk = files.sizeOnDisk
        model.quantizationBits = config?.quantizationBits
        model.contextLength = config?.contextLength
        model.modelType = config?.modelType
        model.generationDefaults = generationConfig?.overrides ?? GenerationSettingsOverrides()
        // Qwen4's tiktoken checkpoints use a segmented chat encoder, ported in
        // Inference. No Python from the model folder is loaded or evaluated.
        let nativeQwen4 =
            config?.modelType == ModelDescriptor.qwen4MoEType && files.rootFiles.contains("tiktoken.model")
        model.hasChatTemplate =
            nativeQwen4 || tokenizerConfig?.hasChatTemplate == true
            || files.rootFiles.contains("chat_template.jinja")
            || files.rootFiles.contains("chat_template.json")
        model.supportsTools =
            nativeQwen4
            || (Self.chatTemplate(in: directory, files: files, tokenizerConfig: tokenizerConfig)
                .map(ChatTemplate.referencesTools) ?? false)

        // 1. GGUF: never supported, whether or not the download has finished.
        if files.hasGGUF, weights.isEmpty {
            return model.classified(.gguf, unavailable: Self.ggufReason)
        }
        // 2. A file the snapshot lists is missing, or a numbered set of weight files is short.
        if files.hasMissingFile || !Self.hasEveryShard(weights) {
            return model.classified(.incomplete, unavailable: Self.incompleteReason)
        }
        // 3. A required file is absent: a download in progress if the downloader left an
        //    unfinished file behind, otherwise not something this app can run.
        if let missing = Self.missingRequirement(files: files, weights: weights, nativeQwen4: nativeQwen4) {
            return Self.isDownloading(in: downloads)
                ? model.classified(.incomplete, unavailable: Self.incompleteReason)
                : model.classified(.unsupported, unavailable: missing)
        }
        // 4. The files are there but cannot be used.
        guard let config else {
            return model.classified(.unsupported, unavailable: "config.json could not be read.")
        }
        if files.rootFiles.contains("tokenizer_config.json"), tokenizerConfig == nil {
            return model.classified(.unsupported, unavailable: "tokenizer_config.json could not be read.")
        }
        guard config.modelType != nil else {
            return model.classified(.unsupported, unavailable: "config.json does not name a model type.")
        }
        // 5. A complete safetensors model: MLX-converted or plain. Whether the engine
        //    implements its architecture is decided after the scan.
        model.format =
            Self.isMLXConverted(config: config, weights: directory.appending(path: weights[0]), repoID: ref.repoID)
            ? .mlx : .safetensors
        return model
    }

    /// Classifies the folder of an image model the app runs. Its files are in subfolders,
    /// one for each part of the pipeline, so none of the rules for a chat model fit it.
    ///
    /// Whole, it is an image model: not selectable in the picker, which says what it is
    /// for, and what the `generate_image` tool uses. With a file missing it is incomplete
    /// while the downloader has an unfinished file, or a link leads nowhere, and otherwise
    /// unsupported, with the first missing file named.
    private func describeImageModel(
        ref: ModelRef,
        directory: URL,
        downloads: [URL],
        files: ModelFileListing
    ) -> ModelDescriptor {
        var missing = Self.imageModelFiles.first { path in
            path == Self.transformerWeights
                ? !Self.hasTransformerWeights(in: directory) : Disk.status(directory.appending(path: path)) == nil
        }
        if missing == nil, !Self.hasTextEncoderWeights(in: directory) {
            missing = "text_encoder/model.safetensors"
        }
        return Self.classifyPart(
            ModelDescriptor(ref: ref, directory: directory, format: .unsupported, availability: .available),
            missing: missing,
            downloads: downloads,
            files: files,
            whole: (.imageGeneration, Self.imageModelReason),
            name: "image model"
        )
    }

    /// Classifies the folder of the video model, LTX-2.3, once its checkpoint is found: whole
    /// with the upscaler beside it, it is a video model, until the scan finds it no text
    /// encoder (`pairingVideoModels`); without the upscaler, incomplete or unsupported as an
    /// image model is.
    private func describeVideoModel(
        ref: ModelRef,
        directory: URL,
        downloads: [URL],
        files: ModelFileListing
    ) -> ModelDescriptor {
        Self.classifyPart(
            ModelDescriptor(ref: ref, directory: directory, format: .unsupported, availability: .available),
            missing: LTXVideoFolder.hasUpscaler(in: directory) ? nil : LTXVideoFolder.upscalerName,
            downloads: downloads,
            files: files,
            whole: (.videoGeneration, Self.videoModelReason),
            name: "video model"
        )
    }

    /// Classifies a model whose parts are in subfolders, or a part published on its own,
    /// once the first file it lacks is known (`missing`). Whole, it is `whole`: not
    /// selectable in the picker, with a reason that says what it is for. With a file
    /// missing it is incomplete while the downloader has an unfinished file or a link leads
    /// nowhere, and otherwise unsupported, with the file named: "The image model is missing
    /// vae/config.json."
    private static func classifyPart(
        _ model: ModelDescriptor,
        missing: String?,
        downloads: [URL],
        files: ModelFileListing,
        whole: (format: ModelFormat, reason: String),
        name: String
    ) -> ModelDescriptor {
        var model = model
        model.sizeOnDisk = files.sizeOnDisk
        guard let missing else { return model.classified(whole.format, unavailable: whole.reason) }
        return isDownloading(in: downloads) || files.hasMissingFile
            ? model.classified(.incomplete, unavailable: incompleteReason)
            : model.classified(.unsupported, unavailable: "The \(name) is missing \(missing).")
    }

    /// Whether a pipeline's text encoder has its weights: at least one file, and every file
    /// of a numbered set.
    private static func hasTextEncoderWeights(in directory: URL) -> Bool {
        let weights = Disk.children(of: directory.appending(path: "text_encoder"))
            .map(\.lastPathComponent)
            .filter { $0.lowercased().hasSuffix(".safetensors") }
        return !weights.isEmpty && hasEveryShard(weights)
    }

    /// The text of the chat template the engine will use, read the way the engine's
    /// tokenizer loader reads it: a `chat_template.jinja` file first, then
    /// `chat_template.json`, then `tokenizer_config.json`. `nil` when there is none, or it
    /// cannot be read.
    private static func chatTemplate(
        in directory: URL,
        files: ModelFileListing,
        tokenizerConfig: TokenizerConfigFile?
    ) -> String? {
        if files.rootFiles.contains("chat_template.jinja") {
            return Disk.data(at: directory.appending(path: "chat_template.jinja"), maximumBytes: Disk.maximumJSONBytes)
                .map { String(decoding: $0, as: UTF8.self) }
        }
        if files.rootFiles.contains("chat_template.json") {
            return ModelFiles.decode(ChatTemplateFile.self, at: directory.appending(path: "chat_template.json"))?
                .chatTemplate
        }
        return tokenizerConfig?.toolTemplate
    }

    /// The reason to show when a file every runnable model needs is absent.
    private static func missingRequirement(files: ModelFileListing, weights: [String], nativeQwen4: Bool) -> String? {
        if weights.isEmpty { return "No safetensors weights found. Download the MLX version of this model." }
        if !files.rootFiles.contains("config.json") { return "config.json is missing." }
        if nativeQwen4 {
            return files.rootFiles.contains("tokenizer_config.json") ? nil : "tokenizer_config.json is missing."
        }
        // The tokenizer library loads `tokenizer.json`; `tokenizer_config.json` is optional.
        if !files.rootFiles.contains("tokenizer.json") { return "tokenizer.json is missing." }
        return nil
    }

    /// Whether the weights were converted for MLX. In order:
    ///
    /// 1. `config.json` has a `quantization` object. Only an MLX conversion writes one.
    /// 2. The weights file's own header names its format: `mlx` is converted, anything else
    ///    (`pt` for PyTorch) is not. This is what identifies an unquantized local conversion.
    /// 3. The header names no format: the `mlx-community` organization publishes only MLX
    ///    conversions.
    private static func isMLXConverted(config: ConfigFile, weights: URL, repoID: String) -> Bool {
        if config.hasQuantization { return true }
        if let format = SafetensorsHeader.format(of: weights) { return format == "mlx" }
        return repoID.lowercased().hasPrefix("mlx-community/")
    }

    /// False when weight files named `<name>-<index>-of-<total>.safetensors` are not all there.
    /// The transformer's weights as one file, which `imageModelFiles` names.
    static let transformerWeights = "transformer/diffusion_pytorch_model.safetensors"

    /// Whether an image model's transformer has its weights: one file, or a whole numbered
    /// set of them (`diffusion_pytorch_model-00001-of-00003.safetensors` and the rest). A link
    /// that leads nowhere is not a file.
    static func hasTransformerWeights(in directory: URL) -> Bool {
        if Disk.status(directory.appending(path: transformerWeights)) != nil { return true }
        let shards = Disk.children(of: directory.appending(path: "transformer"))
            .filter { Disk.status($0) != nil }
            .map(\.lastPathComponent)
            .filter { $0.hasPrefix("diffusion_pytorch_model-") && $0.hasSuffix(".safetensors") }
        return !shards.isEmpty && hasEveryShard(shards)
    }

    static func hasEveryShard(_ weights: [String]) -> Bool {
        var sets: [String: (total: Int, found: Set<Int>)] = [:]
        for name in weights {
            let parts = name.dropLast(".safetensors".count).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count >= 3, parts[parts.count - 2] == "of" else { continue }
            guard let index = Int(parts[parts.count - 3]), let total = Int(parts[parts.count - 1]) else { continue }
            let key = parts.dropLast(3).joined(separator: "-") + "/\(total)"
            sets[key, default: (total, [])].found.insert(index)
        }
        return sets.values.allSatisfy { $0.found.count >= $0.total }
    }
}

extension ModelDescriptor {
    fileprivate func classified(_ format: ModelFormat, unavailable reason: String) -> ModelDescriptor {
        var copy = self
        copy.format = format
        copy.availability = .unavailable(reason: reason)
        return copy
    }
}

/// The files of one model directory, links followed.
struct ModelFileListing: Equatable {
    /// Names of the files directly in the directory.
    var rootFiles: Set<String> = []
    /// True when there is a `.gguf` file at any depth.
    var hasGGUF = false
    /// True when an entry cannot be reached: a link whose target is gone.
    var hasMissingFile = false
    /// Total size in bytes. A file reached through several links is counted once.
    var sizeOnDisk: Int64 = 0

    /// How far below the model directory to look. Real models are one or two levels deep;
    /// the limit stops a directory link that points back up from looping.
    static let maximumDepth = 8

    /// Lists `directory`. Hidden entries (`.git`, `.cache`, `.DS_Store`) are skipped.
    init(directory: URL) {
        var counted = Set<Disk.Identity>()
        add(directory, depth: 0, counted: &counted)
    }

    private mutating func add(_ directory: URL, depth: Int, counted: inout Set<Disk.Identity>) {
        guard depth <= Self.maximumDepth else { return }
        for entry in Disk.children(of: directory) where !entry.lastPathComponent.hasPrefix(".") {
            guard let status = Disk.status(entry) else {
                hasMissingFile = true
                continue
            }
            if status.isDirectory {
                add(entry, depth: depth + 1, counted: &counted)
                continue
            }
            let name = entry.lastPathComponent
            if name.lowercased().hasSuffix(".gguf") { hasGGUF = true }
            if counted.insert(status.identity).inserted { sizeOnDisk += status.size }
            if depth == 0 { rootFiles.insert(name) }
        }
    }
}
