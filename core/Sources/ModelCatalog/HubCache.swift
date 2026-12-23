import Foundation

/// The Hugging Face cache layout. See docs/spec/models.md, "Hugging Face cache layout".
enum HubCache {
    /// What a directory directly inside a model folder is, going by its name.
    enum Entry: Equatable {
        /// `models--<org>--<name>` or `models--<name>`.
        case model(repoID: String)
        /// A cache entry that is not a model: `datasets--*`, `spaces--*`, or a malformed name.
        case ignored
        /// Not a cache entry. It may be a plain model directory.
        case plain
    }

    /// Decodes a cache directory name.
    ///
    /// The cache names a repository's directory by joining its type and the parts of its id
    /// with `--`: `mlx-community/Foo` becomes `models--mlx-community--Foo`, and a repository
    /// with no organization (`gpt2`) becomes `models--gpt2`. Only the first `--` after the
    /// prefix separates the organization from the name. The Hub does not allow `--` inside
    /// either part, so a later `--` cannot occur in a real cache; if one does, it is kept as
    /// part of the name.
    static func entry(named name: String) -> Entry {
        if name.hasPrefix("datasets--") || name.hasPrefix("spaces--") { return .ignored }
        guard name.hasPrefix("models--") else { return .plain }
        let encoded = name.dropFirst("models--".count)
        var parts = [encoded]
        if let separator = encoded.range(of: "--") {
            parts = [encoded[..<separator.lowerBound], encoded[separator.upperBound...]]
        }
        if parts.contains(where: \.isEmpty) { return .ignored }
        return .model(repoID: parts.joined(separator: "/"))
    }

    /// The snapshot to use for a repository directory: the one `refs/main` names, else the
    /// most recently modified one. `nil` when there is no snapshot.
    static func snapshot(in repository: URL) -> URL? {
        let snapshots = repository.appending(path: "snapshots", directoryHint: .isDirectory)
        if let named = Disk.data(at: repository.appending(path: "refs/main"), maximumBytes: 1024) {
            let revision = String(decoding: named, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = snapshots.appending(path: revision, directoryHint: .isDirectory)
            if isRevisionName(revision), Disk.isDirectory(candidate) { return candidate }
        }
        let candidates = Disk.children(of: snapshots).compactMap { entry -> (url: URL, modified: Double)? in
            guard isRevisionName(entry.lastPathComponent), let status = Disk.status(entry), status.isDirectory else {
                return nil
            }
            return (URL(fileURLWithPath: entry.path, isDirectory: true), status.modified)
        }
        // Children are sorted by name, so equal times resolve to the same snapshot every time.
        return candidates.max { $0.modified < $1.modified }?.url
    }

    /// A revision is one visible path component. This keeps a damaged `refs/main` from
    /// pointing the scanner outside `snapshots/`.
    private static func isRevisionName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
    }
}
