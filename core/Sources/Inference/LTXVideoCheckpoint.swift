import AppCore
import Foundation

/// The files of the video model and of its text encoder, which of their tensors loading reads,
/// and how much memory they take. See docs/spec/video-generation.md, "The video model".
///
/// The video model is one LTX-2.3 checkpoint that holds the transformer, the prompt's
/// projection and connectors, both autoencoders and the vocoder, with the ×2 latent
/// upscaler beside it, in the layout for
/// ComfyUI (`split/diffusion_models/`, `split/latent_upscale_models/`) or as Lightricks does
/// (both at the top of the folder). Each is found by what its header says it is, not by its
/// name. The text encoder is a second download: an MLX conversion of Gemma 3 12B.
public enum LTXVideoCheckpoint {
    /// The folders of the model's folder the two files are looked for in, in order.
    static let checkpointFolders = ["split/diffusion_models", ""]
    static let upscalerFolders = ["split/latent_upscale_models", ""]
    /// What the missing files are called when none is found.
    static let checkpointName = "split/diffusion_models/<LTX-2.3 checkpoint>.safetensors"
    static let upscalerName = "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"

    // MARK: Finding the files

    /// The checkpoint in `directory`: the first `.safetensors` file of the folders in
    /// ``checkpointFolders`` whose header says it is an LTX-2.3 audio-video checkpoint.
    static func checkpoint(in directory: URL) -> URL? {
        first(in: directory, folders: checkpointFolders) { isCheckpoint(metadata: $0) }
    }

    /// The ×2 spatial latent upscaler in `directory`, found the same way.
    static func upscaler(in directory: URL) -> URL? {
        first(in: directory, folders: upscalerFolders) { isSpatialUpscaler(metadata: $0) }
    }

    private static func first(in directory: URL, folders: [String], where test: ([String: String]) -> Bool) -> URL? {
        for folder in folders {
            let location = folder.isEmpty ? directory : directory.appending(path: folder)
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: location.path)) ?? [])
                .filter { $0.hasSuffix(".safetensors") }
                .sorted()
            for name in names {
                let file = location.appending(path: name)
                if let header = try? SafetensorsHeader(contentsOf: file), test(header.metadata) {
                    return file
                }
            }
        }
        return nil
    }

    /// Whether a header's metadata is an LTX-2.3 checkpoint the app runs: its `config` names
    /// the joint audio-video transformer and holds the two autoencoders and the vocoder.
    static func isCheckpoint(metadata: [String: String]) -> Bool {
        guard let config = jsonObject(metadata["config"]),
            let transformer = config["transformer"] as? [String: Any],
            transformer["_class_name"] as? String == "AVTransformer3DModel",
            config["vae"] != nil, config["audio_vae"] != nil, config["vocoder"] != nil
        else { return false }
        return true
    }

    /// Whether a header's metadata is the ×2 spatial latent upscaler.
    static func isSpatialUpscaler(metadata: [String: String]) -> Bool {
        guard let config = jsonObject(metadata["config"]),
            config["_class_name"] as? String == "LatentUpsampler",
            config["spatial_upsample"] as? Bool == true,
            config["temporal_upsample"] as? Bool != true,
            config["rational_resampler"] as? Bool != true,
            (config["spatial_scale"] as? Double).map({ $0 == 2 }) ?? true
        else { return false }
        return true
    }

    private static func jsonObject(_ text: String?) -> [String: Any]? {
        guard let data = text?.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: The text encoder

    /// The files of the text encoder's folder that are not weights.
    static let textEncoderFiles = ["config.json", "tokenizer.json", "tokenizer_config.json"]

    /// The text encoder's weight files: those its index names, or every `model*.safetensors`.
    static func textEncoderWeights(in directory: URL) -> [URL] {
        CheckpointFiles.weightFiles(in: directory)
    }

    // MARK: What is missing

    /// The files the two folders lack, by their paths in them (the text encoder's after
    /// `text_encoder/`): an empty list when the model can be loaded. A weight file shorter
    /// than its own table of contents says is named with `(incomplete)` after it.
    public static func missingFiles(in directory: URL, textEncoder: URL) -> [String] {
        var missing: [String] = []
        var weights: [(String, URL)] = []
        if let checkpoint = checkpoint(in: directory) {
            weights.append((relativePath(of: checkpoint, in: directory), checkpoint))
        } else {
            missing.append(checkpointName)
        }
        if let upscaler = upscaler(in: directory) {
            weights.append((relativePath(of: upscaler, in: directory), upscaler))
        } else {
            missing.append(upscalerName)
        }
        missing += textEncoderFiles.filter { !DiffusersWeightFiles.exists(textEncoder.appending(path: $0)) }
            .map { "text_encoder/\($0)" }
        let encoder = textEncoderWeights(in: textEncoder)
        if encoder.isEmpty { missing.append("text_encoder/model.safetensors") }
        weights += encoder.map { ("text_encoder/\($0.lastPathComponent)", $0) }
        for (name, file) in weights {
            if !DiffusersWeightFiles.exists(file) {
                missing.append(name)
            } else if !DiffusersWeightFiles.isWhole(file) {
                missing.append("\(name) (incomplete)")
            }
        }
        return missing.sorted()
    }

    static func relativePath(of file: URL, in directory: URL) -> String {
        let base = directory.standardizedFileURL.path + "/"
        let path = file.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : file.lastPathComponent
    }

    // MARK: Which tensors are read

    /// The parts of the checkpoint the app reads.
    enum Part: String, CaseIterable, Sendable {
        /// The transformer (`model.diffusion_model.*`, the connectors aside).
        case transformer
        /// The projection of the text encoder's layers and the two connectors.
        case textConnector
        case videoDecoder
        case audioDecoder
        case vocoder
    }

    /// The part a tensor of the checkpoint belongs to, and its name within the part; `nil` for
    /// a tensor that is not read: the two encoders, the inverse STFT, and the 8-bit format's
    /// own description of itself (`comfy_quant`).
    static func part(of key: String) -> (part: Part, name: String)? {
        if key.hasSuffix(".comfy_quant") { return nil }
        let model = "model.diffusion_model."
        if key.hasPrefix(model) {
            let name = String(key.dropFirst(model.count))
            let isConnector =
                name.hasPrefix("video_embeddings_connector.") || name.hasPrefix("audio_embeddings_connector.")
            return (isConnector ? .textConnector : .transformer, name)
        }
        if key.hasPrefix("text_embedding_projection.") { return (.textConnector, key) }
        for (prefix, part) in [("vae.", Part.videoDecoder), ("audio_vae.", Part.audioDecoder)]
        where key.hasPrefix(prefix) {
            let name = String(key.dropFirst(prefix.count))
            if name.hasPrefix("decoder.") { return (part, String(name.dropFirst("decoder.".count))) }
            if name.hasPrefix("per_channel_statistics.") { return (part, name) }
            return nil
        }
        if key.hasPrefix("vocoder."), !key.hasSuffix(".inverse_basis") {
            return (.vocoder, String(key.dropFirst("vocoder.".count)))
        }
        return nil
    }

    /// How a convolution's weight is turned from the layout PyTorch stores into MLX's (output
    /// channels, kernel, input channels): the permutation of its axes, or `nil` when it is
    /// used as stored. The upscaler's file is `part` `nil`.
    static func mlxAxes(of name: String, in part: Part?, rank: Int) -> [Int]? {
        switch (part, rank) {
        case (.videoDecoder, 5), (nil, 5): [0, 2, 3, 4, 1]
        case (.audioDecoder, 4), (nil, 4): [0, 2, 3, 1]
        // A transposed convolution is stored (input, output, kernel).
        case (.vocoder, 3): name.contains("ups.") && name.hasSuffix(".weight") ? [1, 2, 0] : [0, 2, 1]
        default: nil
        }
    }

    /// Whether a part is read at 32 bits: the decoders and the vocoder are, as the reference
    /// ports compute them; the transformer and the connectors are read as stored.
    static func isWidened(_ part: Part?) -> Bool {
        switch part {
        case .transformer, .textConnector: false
        case .videoDecoder, .audioDecoder, .vocoder, nil: true
        }
    }

    // MARK: Memory

    /// The bytes of weights a generation holds in memory at its most, or `nil` when a file is
    /// missing or cannot be read: the checkpoint's parts that are read, the decoders, the
    /// vocoder and the upscaler at 32 bits, and the text encoder. Only the files' tables of
    /// contents are read.
    public static func loadedBytes(in directory: URL, textEncoder: URL) -> Int64? {
        guard let checkpoint = checkpoint(in: directory), let upscaler = upscaler(in: directory),
            let header = try? SafetensorsHeader(contentsOf: checkpoint),
            let upscalerHeader = try? SafetensorsHeader(contentsOf: upscaler)
        else { return nil }
        var total: Int64 = 0
        for (key, tensor) in header.tensors {
            guard let (part, _) = part(of: key) else { continue }
            total += Int64(tensor.byteRange.count) * widening(of: tensor, part: part)
        }
        for tensor in upscalerHeader.tensors.values {
            total += Int64(tensor.byteRange.count) * widening(of: tensor, part: nil)
        }
        let encoder = textEncoderWeights(in: textEncoder)
        guard !encoder.isEmpty else { return nil }
        for file in encoder {
            guard let header = try? SafetensorsHeader(contentsOf: file) else { return nil }
            total += header.tensors.values.reduce(Int64(0)) { $0 + Int64($1.byteRange.count) }
        }
        return total
    }

    /// How many times larger a stored tensor becomes in memory: twice for a 16-bit tensor
    /// of a part read at 32 bits.
    static func widening(of tensor: SafetensorsHeader.Tensor, part: Part?) -> Int64 {
        isWidened(part) && (tensor.dtype == "BF16" || tensor.dtype == "F16") ? 2 : 1
    }

    /// The bytes of weights `model` holds in memory while it makes a video, when it is a video
    /// model with its text encoder: less than the folders' size on disk, because the
    /// checkpoint's encoders are not read. `nil` for any other model, or when its files cannot
    /// be read.
    public static func bytesInMemory(of model: ModelDescriptor) -> Int64? {
        guard model.isVideoModel, let directory = model.directory, let encoder = model.textEncoderDirectory else {
            return nil
        }
        return loadedBytes(in: directory, textEncoder: encoder)
    }
}
