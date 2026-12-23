import Foundation

/// How the scanner knows a folder for the video model, LTX-2.3: by what the headers of its
/// `.safetensors` files say they are, as the video engine finds them (`LTXVideoCheckpoint` in
/// `Inference`). See docs/spec/video-generation.md, "The video model".
///
/// The checkpoint holds the whole model but the text encoder; the ×2 latent upscaler is a
/// file beside it. ComfyUI folders hold both files
/// under `split/`; Lightricks publishes them at the top of the folder.
enum LTXVideoFolder {
    static let checkpointFolders = ["split/diffusion_models", ""]
    static let upscalerFolders = ["split/latent_upscale_models", ""]
    /// The upscaler's name as it is published, for the reason given when it is missing.
    static let upscalerName = "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
    /// The model type the scanner gives the video model.
    static let modelType = "LTX-2.3"

    /// Whether `directory` holds an LTX-2.3 checkpoint.
    static func hasCheckpoint(in directory: URL) -> Bool {
        hasFile(in: directory, folders: checkpointFolders, where: isCheckpoint)
    }

    /// Whether `directory` holds the ×2 spatial latent upscaler.
    static func hasUpscaler(in directory: URL) -> Bool {
        hasFile(in: directory, folders: upscalerFolders, where: isSpatialUpscaler)
    }

    private static func hasFile(
        in directory: URL,
        folders: [String],
        where test: ([String: Any]) -> Bool
    ) -> Bool {
        for folder in folders {
            let location = folder.isEmpty ? directory : directory.appending(path: folder)
            for file in Disk.children(of: location) where file.lastPathComponent.hasSuffix(".safetensors") {
                if let config = configuration(of: file), test(config) { return true }
            }
        }
        return false
    }

    /// The `config` its header's `__metadata__` holds, as JSON: `nil` when there is none or
    /// the file is not a `.safetensors` file.
    static func configuration(of file: URL) -> [String: Any]? {
        guard let header = header(of: file),
            let object = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any],
            let metadata = object["__metadata__"] as? [String: Any],
            let text = metadata["config"] as? String,
            let data = text.data(using: .utf8)
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The JSON header of a `.safetensors` file: an 8-byte little-endian length, then that
    /// many bytes. Headers of the largest checkpoints are a few megabytes.
    private static func header(of file: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 8), prefix.count == 8 else { return nil }
        let length = prefix.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        guard length > 0, length <= UInt64(Disk.maximumJSONBytes),
            let json = try? handle.read(upToCount: Int(length)), json.count == Int(length)
        else { return nil }
        return json
    }

    /// The joint audio-video transformer with both autoencoders and the vocoder.
    static func isCheckpoint(_ config: [String: Any]) -> Bool {
        (config["transformer"] as? [String: Any])?["_class_name"] as? String == "AVTransformer3DModel"
            && config["vae"] != nil && config["audio_vae"] != nil && config["vocoder"] != nil
    }

    /// The latent upscaler that doubles width and height.
    static func isSpatialUpscaler(_ config: [String: Any]) -> Bool {
        config["_class_name"] as? String == "LatentUpsampler"
            && config["spatial_upsample"] as? Bool == true
            && config["temporal_upsample"] as? Bool != true
            && config["rational_resampler"] as? Bool != true
            && (config["spatial_scale"] as? Double).map { $0 == 2 } ?? true
    }

    // MARK: The text encoder

    /// Gemma 3 12B, the text encoder LTX-2.3 reads prompts with: its `model_type`, width and
    /// layers.
    static let textEncoderTypes: Set<String> = ["gemma3", "gemma3_text"]
    static let textEncoderWidth = 3840
    static let textEncoderLayers = 48
}
