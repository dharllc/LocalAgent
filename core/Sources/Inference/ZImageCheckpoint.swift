import AppCore
import Foundation

/// What is in a Z-Image checkpoint's folder, how its tensors are named, and how much of it
/// loading reads.
///
/// The checkpoint is `Tongyi-MAI/Z-Image-Turbo` as it is published (a folder for each part of
/// the pipeline, the transformer in three files), or a fine-tune of it in the same layout. A
/// fine-tune is often published as one file of the transformer alone, in the layout ComfyUI
/// saves (`ComfyUI`): put in the `transformer` folder of a copy of the released one as
/// `diffusion_pytorch_model.safetensors`, it is read as the released transformer is
/// (docs/spec/inference.md, "Z-Image").
///
/// Not all of the folder is read:
///
/// - **The text encoder's last block.** The prompt's features are the hidden state before
///   it (`ZImageSettings.hiddenLayer`), so it and the final normalization are never run and
///   never read.
/// - **The image encoder.** The `vae` file holds an encoder as well as a decoder. Only
///   making an image from text is built, which needs the decoder alone.
///
/// Which tensors are read, and as which parameter, is decided here (`targets`), for the
/// loader and for the memory figure (`loadedBytes`) alike.
public enum ZImageCheckpoint {
    /// The repository the model is published as.
    public static let repositoryID = "Tongyi-MAI/Z-Image-Turbo"

    /// The small files every load reads.
    static let configurationFiles = [
        "model_index.json",
        "scheduler/scheduler_config.json",
        "text_encoder/config.json",
        "tokenizer/tokenizer.json",
        "tokenizer/tokenizer_config.json",
        "transformer/config.json",
        "vae/config.json",
    ]

    /// A part's weight files. The transformer is one file, or several and an index that
    /// names them; the text encoder is a language model, saved as several files and an
    /// index. An empty list when the part has none.
    static func weightFiles(of part: Flux2KleinCheckpoint.Part, in directory: URL) -> [URL] {
        let folder = directory.appending(path: part.rawValue)
        switch part {
        case .textEncoder: return CheckpointFiles.weightFiles(in: folder)
        case .transformer: return DiffusersWeightFiles.files(in: folder)
        case .vae: return [folder.appending(path: Flux2KleinCheckpoint.singleWeightFile)]
        }
    }

    /// The files a snapshot in `directory` lacks, by their paths in it: an empty list when
    /// the model can be loaded from it. A weight file that is shorter than its own table of
    /// contents says, as one cut off in copying is, is named with `(incomplete)` after it.
    public static func missingFiles(in directory: URL) -> [String] {
        DiffusersWeightFiles.missingFiles(
            in: directory,
            configurationFiles: configurationFiles,
            weightFiles: { weightFiles(of: $0, in: directory) }
        )
    }

    /// The bytes of weights loading reads into memory, at the precision they are loaded in
    /// (bfloat16), or `nil` when a file is missing or cannot be read. Only the files' tables
    /// of contents and the text encoder's config are read.
    public static func loadedBytes(in directory: URL) -> Int64? {
        guard
            let data = try? Data(contentsOf: directory.appending(path: "text_encoder/config.json")),
            let textEncoder = try? Flux2TextEncoderConfiguration(configJSON: data)
        else { return nil }
        let depth = ZImageSettings.hiddenLayer(of: textEncoder)
        var total: Int64 = 0
        for part in Flux2KleinCheckpoint.Part.allCases {
            let files = weightFiles(of: part, in: directory)
            if files.isEmpty { return nil }
            for file in files {
                guard let header = try? SafetensorsHeader(contentsOf: file) else { return nil }
                for (key, tensor) in header.tensors where !targets(of: key, in: part, textEncoderDepth: depth).isEmpty {
                    total += Int64(tensor.shape.reduce(1, *)) * 2
                }
            }
        }
        return total
    }

    /// The bytes of weights `model` keeps in memory once loaded, when it is a Z-Image model:
    /// less than its size on disk, because the released transformer is stored in 32-bit
    /// floats and loaded in bfloat16, and the text encoder's last block is not read. `nil`
    /// for any other model, or when its files cannot be read.
    public static func bytesInMemory(of model: ModelDescriptor) -> Int64? {
        guard model.isImageModel, let directory = model.directory, ImagePipelineKind.of(directory) == .zImage else {
            return nil
        }
        return loadedBytes(in: directory)
    }

    /// Where a tensor of the checkpoint goes: a parameter of the app's model, or a part of a
    /// parameter's rows.
    struct Target: Equatable, Sendable {
        var name: String
        /// For a tensor that holds several parameters one above the other (ComfyUI's fused
        /// queries, keys and values), which of three equal parts of its rows this one is.
        var third: Int?
    }

    /// The parameters of the app's model that a tensor of the checkpoint fills: none for a
    /// tensor that is not read, one for most, three for a fused projection.
    ///
    /// The app's transformer names its parameters as diffusers does, except for the few
    /// that diffusers keeps under a patch size (`all_x_embedder.2-1`) or in a sequence with
    /// an activation between (`t_embedder.mlp.0` and `.2`, `cap_embedder.0` and `.1`). The
    /// ComfyUI layout's names are taken to diffusers' first. The decoder's parameters are
    /// named as the checkpoint names them; the text encoder's are under `model.` in the file.
    static func targets(of key: String, in part: Flux2KleinCheckpoint.Part, textEncoderDepth: Int) -> [Target] {
        switch part {
        case .transformer:
            return transformerTargets(of: key)
        case .vae:
            return key.hasPrefix("decoder.") ? [Target(name: key)] : []
        case .textEncoder:
            return Flux2KleinCheckpoint.parameterName(of: key, in: .textEncoder, textEncoderDepth: textEncoderDepth)
                .map { [Target(name: $0)] } ?? []
        }
    }

    /// The names diffusers gives what the transformer has once, and the app's names for them.
    static let topLevelNames: [String: String] = [
        "all_x_embedder.2-1.weight": "x_embedder.weight",
        "all_x_embedder.2-1.bias": "x_embedder.bias",
        "all_final_layer.2-1.linear.weight": "final_layer.linear.weight",
        "all_final_layer.2-1.linear.bias": "final_layer.linear.bias",
        "all_final_layer.2-1.adaLN_modulation.1.weight": "final_layer.modulation.weight",
        "all_final_layer.2-1.adaLN_modulation.1.bias": "final_layer.modulation.bias",
        "t_embedder.mlp.0.weight": "t_embedder.linear_1.weight",
        "t_embedder.mlp.0.bias": "t_embedder.linear_1.bias",
        "t_embedder.mlp.2.weight": "t_embedder.linear_2.weight",
        "t_embedder.mlp.2.bias": "t_embedder.linear_2.bias",
        "cap_embedder.0.weight": "cap_embedder.norm.weight",
        "cap_embedder.1.weight": "cap_embedder.linear.weight",
        "cap_embedder.1.bias": "cap_embedder.linear.bias",
        "x_pad_token": "x_pad_token",
        "cap_pad_token": "cap_pad_token",
    ]

    /// The block kinds, by the names of their lists.
    static let blockLists = ["layers.", "noise_refiner.", "context_refiner."]

    private static func transformerTargets(of key: String) -> [Target] {
        let key = ComfyUI.diffusersName(of: key)
        if let name = topLevelNames[key] { return [Target(name: name)] }
        guard blockLists.contains(where: key.hasPrefix) else { return [] }
        if key.hasSuffix(ComfyUI.fusedProjection) {
            let block = key.dropLast(ComfyUI.fusedProjection.count)
            return ["to_q", "to_k", "to_v"].enumerated().map { index, projection in
                Target(name: "\(block)attention.\(projection).weight", third: index)
            }
        }
        return [Target(name: key)]
    }

    /// The layout ComfyUI saves a Z-Image transformer in, which fine-tunes are often
    /// published in: the queries, keys and values of each attention in one tensor, and a few
    /// names of its own.
    enum ComfyUI {
        /// What ComfyUI calls the fused projection, at the end of a key.
        static let fusedProjection = "attention.qkv.weight"

        /// A prefix ComfyUI gives every key of a whole checkpoint, which some files keep.
        static let prefix = "model.diffusion_model."

        /// ComfyUI's names that differ from diffusers', at the ends of keys.
        static let suffixes: [(comfy: String, diffusers: String)] = [
            ("attention.out.weight", "attention.to_out.0.weight"),
            ("attention.q_norm.weight", "attention.norm_q.weight"),
            ("attention.k_norm.weight", "attention.norm_k.weight"),
        ]

        /// ComfyUI's names that differ from diffusers' at the start of keys.
        static let prefixes: [(comfy: String, diffusers: String)] = [
            ("x_embedder.", "all_x_embedder.2-1."),
            ("final_layer.", "all_final_layer.2-1."),
        ]

        /// The diffusers name of a key in either layout. The fused projection keeps its own
        /// name, which is split by `targets`.
        static func diffusersName(of key: String) -> String {
            var key = key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
            for (comfy, diffusers) in prefixes where key.hasPrefix(comfy) {
                key = diffusers + key.dropFirst(comfy.count)
            }
            for (comfy, diffusers) in suffixes where key.hasSuffix(comfy) {
                key = key.dropLast(comfy.count) + diffusers
            }
            return key
        }
    }
}

/// The weight files of a diffusers part, and what a pipeline's folder lacks.
enum DiffusersWeightFiles {
    /// The base of the names diffusers gives a part's weights.
    static let base = "diffusion_pytorch_model"

    /// A part's weight files: the one file when it is there, or else those the index names,
    /// or else every numbered file. An empty list when there are none.
    static func files(in folder: URL) -> [URL] {
        let single = folder.appending(path: "\(base).safetensors")
        if FileManager.default.fileExists(atPath: single.path) { return [single] }
        struct Index: Decodable {
            var weightMap: [String: String]

            private enum CodingKeys: String, CodingKey {
                case weightMap = "weight_map"
            }
        }
        let names: [String]
        if let data = try? Data(contentsOf: folder.appending(path: "\(base).safetensors.index.json")),
            let index = try? JSONDecoder().decode(Index.self, from: data)
        {
            names = Set(index.weightMap.values).sorted()
        } else {
            names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasPrefix("\(base)-") && $0.hasSuffix(".safetensors") }
                .sorted()
        }
        return names.map { folder.appending(path: $0) }
    }

    /// The files of a pipeline's folder that are missing or cut short, by their paths in
    /// it, sorted. A part with no weight files at all is named by its single file's name.
    static func missingFiles(
        in directory: URL,
        configurationFiles: [String],
        weightFiles: (Flux2KleinCheckpoint.Part) -> [URL]
    ) -> [String] {
        var missing = configurationFiles.filter { !exists(directory.appending(path: $0)) }
        for part in Flux2KleinCheckpoint.Part.allCases {
            let files = weightFiles(part)
            if files.isEmpty {
                missing.append("\(part.rawValue)/\(part == .textEncoder ? "model" : base).safetensors")
            }
            for file in files {
                let name = "\(part.rawValue)/\(file.lastPathComponent)"
                if !exists(file) {
                    missing.append(name)
                } else if !isWhole(file) {
                    missing.append("\(name) (incomplete)")
                }
            }
        }
        return missing.sorted()
    }

    /// Whether a file is there. A link whose target is missing, as the Hugging Face cache
    /// leaves for a download that did not finish, is not.
    static func exists(_ file: URL) -> Bool {
        FileManager.default.fileExists(atPath: file.path)
    }

    /// Whether a weight file is as long as its table of contents says.
    static func isWhole(_ file: URL) -> Bool {
        guard let header = try? SafetensorsHeader(contentsOf: file),
            let size = (try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        else { return false }
        return header.tensors.values.allSatisfy { $0.byteRange.upperBound <= size }
    }
}
