import Foundation

/// What is in a FLUX.2 [klein] checkpoint's folder, and how much of it loading reads.
///
/// The checkpoint is `black-forest-labs/FLUX.2-klein-4B` as it is published: a folder for
/// each part of the pipeline. Not all of it is read: the prompt's features are the outputs
/// of three of the text encoder's hidden layers, the last of them the 27th of 36, so the nine
/// blocks after it and the final normalization are never run and never read. (The
/// reference, mflux, loads and runs all 36; the three outputs are the same.) The autoencoder
/// is read whole, its encoder for the pictures a new image starts from and its decoder for
/// the image made, but for a count of the batches its statistics were gathered over.
///
/// Which tensors are read is decided here (`parameterName`), for the loader and for the
/// memory figure (`loadedBytes`) alike.
public enum Flux2KleinCheckpoint {
    /// The repository the model is published as.
    public static let repositoryID = "black-forest-labs/FLUX.2-klein-4B"

    /// The denoising steps the model is distilled for. Not in the checkpoint's files: the
    /// number of its model card, and the default of mflux's `Flux2Klein.generate_image`.
    public static let standardSteps = 4

    /// A part of the pipeline with weights, named as its folder is.
    enum Part: String, CaseIterable, Sendable {
        case textEncoder = "text_encoder"
        case transformer
        case vae
    }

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

    /// The name diffusers gives a part's weights when they are one file.
    static let singleWeightFile = "diffusion_pytorch_model.safetensors"

    /// A part's weight files. The text encoder is a language model, saved as one: several
    /// files and an index that names them. An empty list when it has none.
    static func weightFiles(of part: Part, in directory: URL) -> [URL] {
        let folder = directory.appending(path: part.rawValue)
        switch part {
        case .textEncoder: return CheckpointFiles.weightFiles(in: folder)
        case .transformer, .vae: return [folder.appending(path: singleWeightFile)]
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

    /// The bytes of weights loading reads into memory, for the released model's settings,
    /// or `nil` when a weight file is missing or cannot be read. Only the files' tables of
    /// contents are read.
    public static func loadedBytes(in directory: URL) -> Int64? {
        loadedBytes(in: directory, textEncoderDepth: Flux2KleinSettings.released.textEncoderDepth)
    }

    /// - Parameter textEncoderDepth: How many of the text encoder's blocks run.
    static func loadedBytes(in directory: URL, textEncoderDepth: Int) -> Int64? {
        var total: Int64 = 0
        for part in Part.allCases {
            let files = weightFiles(of: part, in: directory)
            if files.isEmpty { return nil }
            for file in files {
                guard let header = try? SafetensorsHeader(contentsOf: file) else { return nil }
                for (key, tensor) in header.tensors
                where parameterName(of: key, in: part, textEncoderDepth: textEncoderDepth) != nil {
                    total += Int64(tensor.byteRange.count)
                }
            }
        }
        return total
    }

    /// The parameter of the app's model that a tensor of the checkpoint fills, or `nil`
    /// for a tensor that is not read.
    ///
    /// The transformer's and the autoencoder's parameters are named as the checkpoint names
    /// them. The text encoder's are under `model.` in the file.
    static func parameterName(of key: String, in part: Part, textEncoderDepth: Int) -> String? {
        switch part {
        case .transformer:
            return key
        case .vae:
            let isRead = ["encoder.", "quant_conv.", "decoder.", "post_quant_conv.", "bn.running_"].contains {
                key.hasPrefix($0)
            }
            return isRead ? key : nil
        case .textEncoder:
            guard key.hasPrefix("model.") else { return nil }
            let name = String(key.dropFirst("model.".count))
            if name == "embed_tokens.weight" { return name }
            let parts = name.split(separator: ".")
            guard parts.count > 2, parts[0] == "layers", let layer = Int(parts[1]), layer < textEncoderDepth else {
                return nil
            }
            return name
        }
    }

    /// Whether a parameter of the autoencoder is its encoder's, or the convolution after the
    /// encoder's: those make up `Flux2VAEEncoder`, the rest `Flux2VAEDecoder`.
    static func isEncoderParameter(_ name: String) -> Bool {
        name.hasPrefix("encoder.") || name.hasPrefix("quant_conv.")
    }
}
