import AppCore
import Foundation

/// What is in a Qwen4-Exp checkpoint's weight files, and how much of it the model keeps in
/// memory.
///
/// A Qwen4-Exp checkpoint holds optional components alongside the main language model and
/// vision tower: the multi-token prediction (MTP) draft head (`mtp.*`) and the large n-gram
/// embedding table (`*.ngram_embedding.shards.*`). Each is kept in memory only when it fits
/// comfortably within `MemoryFit.fits` (at most 70% of physical memory); otherwise the draft
/// head is skipped and the n-gram table stays on disk and is read row by row
/// (`NGramTableReader`). The vision tower is always loaded when present.
enum Qwen4ExpCheckpoint {
    /// Whether a tensor belongs to the n-gram embedding table.
    static func isNGramTable(_ key: String) -> Bool {
        key.contains(".ngram_embedding.shards.") || key.contains(".ngram_embedding.shard_")
    }

    /// Whether a tensor belongs to the multi-token prediction (MTP) draft head.
    static func isMTP(_ key: String) -> Bool {
        key.split(separator: ".").prefix(3).contains("mtp")
    }

    /// Whether a tensor is always read into memory (everything except the n-gram table,
    /// the draft head and the hashing constants).
    static func isLoaded(_ key: String) -> Bool {
        if isMTP(key) { return false }
        if isNGramTable(key) { return false }
        return !isHashingRecord(key)
    }

    /// Whether the weight files in `directory` hold an MTP draft head. Only the files'
    /// tables of contents are read.
    static func hasMTP(in directory: URL) -> Bool {
        weightFiles(in: directory).contains { file in
            (try? SafetensorsHeader(contentsOf: file))?.tensors.keys.contains(where: isMTP) ?? false
        }
    }

    /// Whether a checkpoint's MTP draft head fits comfortably in memory alongside the main
    /// model (`MemoryFit.fits`).
    static func keepsMTPInMemory(
        loadedBytes: Int64,
        mtpBytes: Int64,
        physicalMemoryBytes: Int64 = MemoryAssessment.systemPhysicalMemory()
    ) -> Bool {
        guard mtpBytes > 0 else { return false }
        return MemoryAssessment(modelBytes: loadedBytes + mtpBytes, physicalMemoryBytes: physicalMemoryBytes).fit
            == .fits
    }

    /// Whether loading the model in `directory` should also load its MTP draft head.
    static func shouldLoadMTP(
        in directory: URL,
        physicalMemoryBytes: Int64 = MemoryAssessment.systemPhysicalMemory()
    ) -> Bool {
        guard let loaded = CheckpointFiles.bytes(in: directory, where: isLoaded),
            let mtp = CheckpointFiles.bytes(in: directory, where: isMTP)
        else { return false }
        return keepsMTPInMemory(
            loadedBytes: loaded,
            mtpBytes: mtp,
            physicalMemoryBytes: physicalMemoryBytes
        )
    }

    /// Whether a checkpoint's n-gram table fits comfortably in memory alongside the rest
    /// of the model (`MemoryFit.fits`, i.e. at most 70% of physical memory).
    /// When it does not fit, the table stays on disk and is read row by row (`NGramTableReader`).
    static func keepsNGramTableInMemory(
        loadedBytes: Int64,
        ngramBytes: Int64,
        physicalMemoryBytes: Int64 = MemoryAssessment.systemPhysicalMemory()
    ) -> Bool {
        guard ngramBytes > 0 else { return false }
        return MemoryAssessment(modelBytes: loadedBytes + ngramBytes, physicalMemoryBytes: physicalMemoryBytes).fit
            == .fits
    }

    /// Whether loading the model in `directory` should keep its n-gram table in memory
    /// instead of reading rows from disk. Only the weight files' headers are read.
    static func shouldKeepNGramTableInMemory(
        in directory: URL,
        physicalMemoryBytes: Int64 = MemoryAssessment.systemPhysicalMemory()
    ) -> Bool {
        guard let loaded = CheckpointFiles.bytes(in: directory, where: isLoaded),
            let mtp = CheckpointFiles.bytes(in: directory, where: isMTP),
            let ngram = CheckpointFiles.bytes(in: directory, where: isNGramTable)
        else { return false }
        let base =
            keepsMTPInMemory(loadedBytes: loaded, mtpBytes: mtp, physicalMemoryBytes: physicalMemoryBytes)
            ? loaded + mtp : loaded
        return keepsNGramTableInMemory(
            loadedBytes: base,
            ngramBytes: ngram,
            physicalMemoryBytes: physicalMemoryBytes
        )
    }

    /// Whether a tensor belongs to the vision tower, under the name an MLX conversion or
    /// the original release gives it.
    static func isVisionTower(_ key: String) -> Bool {
        key.hasPrefix("vision_tower.") || key.hasPrefix("model.visual.")
    }

    /// Whether the weight files in `directory` hold a vision tower. A conversion can keep
    /// the tower's description in `config.json` and leave its weights out, and is then a
    /// language model. Only the files' tables of contents are read.
    static func hasVisionTower(in directory: URL) -> Bool {
        weightFiles(in: directory).contains { file in
            (try? SafetensorsHeader(contentsOf: file))?.tensors.keys.contains(where: isVisionTower) ?? false
        }
    }

    /// The hashing constants a checkpoint records beside its n-gram table. They are
    /// compared with this implementation's and are not parameters of the model.
    static func isHashingRecord(_ key: String) -> Bool {
        key.hasSuffix(".ple_embedding.layer_multipliers")
            || key.hasSuffix(".ple_embedding.ngram_heads_vocab_sizes")
            || key.hasSuffix(".ple_embedding.ngram_heads_offsets")
    }

    /// The model's weight files: those `model.safetensors.index.json` names, or else every
    /// `model*.safetensors` in the folder.
    static func weightFiles(in directory: URL) -> [URL] {
        CheckpointFiles.weightFiles(in: directory)
    }

    /// The bytes of weights that loading `model` reads into memory, when that is known to
    /// differ from its size on disk: for a Qwen4-Exp model whose weight files can be read.
    /// Includes the n-gram table when it fits comfortably in `physicalMemoryBytes`; otherwise
    /// the table stays on disk. Only the files' tables of contents are read.
    static func bytesInMemory(
        of model: ModelDescriptor,
        physicalMemoryBytes: Int64 = MemoryAssessment.systemPhysicalMemory()
    ) -> Int64? {
        guard let type = model.modelType, Qwen4ExpConfiguration.modelTypes.contains(type),
            let directory = model.directory,
            let loaded = CheckpointFiles.bytes(in: directory, where: isLoaded),
            let mtp = CheckpointFiles.bytes(in: directory, where: isMTP),
            let ngram = CheckpointFiles.bytes(in: directory, where: isNGramTable)
        else { return nil }
        let base =
            keepsMTPInMemory(loadedBytes: loaded, mtpBytes: mtp, physicalMemoryBytes: physicalMemoryBytes)
            ? loaded + mtp : loaded
        if keepsNGramTableInMemory(
            loadedBytes: base,
            ngramBytes: ngram,
            physicalMemoryBytes: physicalMemoryBytes
        ) {
            return base + ngram
        }
        return base
    }
}
