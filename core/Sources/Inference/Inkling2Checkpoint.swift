import AppCore
import Foundation

/// What is in an Inkling 2 checkpoint's weight files, and how much of it the model keeps in
/// memory.
///
/// The checkpoint is of a vision-language model, and all of it is kept: the language model
/// and, when the checkpoint has one, the vision tower. (The draft head is a file of its
/// own, `mtp.safetensors`, which the weight index does not name and nothing reads.)
///
/// **Whether a checkpoint has a vision tower is decided here** (`hasVisionTower`), for
/// everything that asks: the model that is built (`Inkling2Loader`), the memory it is said
/// to take (`bytesInMemory`), and whether it is shown images (`ImageSupport`).
enum Inkling2Checkpoint {
    /// What the names of the vision tower's tensors begin with.
    static let visionTowerPrefix = "vision_tower."

    /// Whether a tensor is kept in memory. The tower's tensors are kept by a model that
    /// has a tower to put them in.
    static func isLoaded(_ key: String, hasVisionTower: Bool) -> Bool {
        !key.hasPrefix("mtp.") && (hasVisionTower || !key.hasPrefix(visionTowerPrefix))
    }

    /// Whether the checkpoint in `directory` has a vision tower: its `config.json`
    /// describes one (`Inkling2VisionConfiguration.described`) and its weight files hold
    /// the tower's tensors. A checkpoint with one and not the other is a language model: a
    /// text-only conversion that kept `vision_config`, empty or whole, and one whose files
    /// still hold a tower nothing describes.
    static func hasVisionTower(in directory: URL) -> Bool {
        guard let config = try? Data(contentsOf: directory.appending(path: "config.json")) else { return false }
        return Inkling2VisionConfiguration.described(in: config) != nil && holdsVisionTowerTensors(in: directory)
    }

    /// Whether a weight file of the checkpoint holds a tensor of the vision tower. Only
    /// the files' tables of contents are read.
    static func holdsVisionTowerTensors(in directory: URL) -> Bool {
        CheckpointFiles.weightFiles(in: directory).contains { file in
            let names = (try? SafetensorsHeader(contentsOf: file))?.tensors.keys
            return names?.contains { $0.hasPrefix(visionTowerPrefix) } == true
        }
    }

    /// The bytes of weights the loaded model keeps in memory, for an Inkling 2 model whose
    /// weight files can be read. Only the files' tables of contents are read.
    static func bytesInMemory(of model: ModelDescriptor) -> Int64? {
        guard model.modelType == Inkling2Configuration.modelType, let directory = model.directory else { return nil }
        let hasVisionTower = hasVisionTower(in: directory)
        return CheckpointFiles.bytes(in: directory) { isLoaded($0, hasVisionTower: hasVisionTower) }
    }
}
