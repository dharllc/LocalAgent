import Foundation

/// Identifies one model on disk: where it was found, which repository, which revision.
///
/// See docs/spec/models.md, "Model identity". A new revision of the same repository is the
/// same model for settings (`settingsKey`) and a distinguishable one for analytics
/// (`analyticsKey`).
public struct ModelRef: Hashable, Codable, Sendable {
    /// Absolute path of the model folder the model was found in (for example the Hugging Face cache).
    public var sourceFolder: String
    /// Repository id, for example `mlx-community/DeepSeek-Prover-V2-7B-8bit`.
    public var repoID: String
    /// Snapshot revision. Empty when the model has no snapshot (incomplete download).
    public var revision: String

    public init(sourceFolder: String, repoID: String, revision: String) {
        self.sourceFolder = sourceFolder
        self.repoID = repoID
        self.revision = revision
    }

    /// Key for per-model settings: the same across revisions of one repository.
    public var settingsKey: String { "\(sourceFolder)|\(repoID)" }

    /// Key for analytics grouping: repository and revision. This is what `generations.model_ref` stores.
    public var analyticsKey: String { revision.isEmpty ? repoID : "\(repoID)@\(revision)" }

    /// The part of the repository id after the organization, for compact display.
    public var shortName: String {
        repoID.split(separator: "/", maxSplits: 1).last.map(String.init) ?? repoID
    }
}
