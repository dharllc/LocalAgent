import Foundation

/// Read-only file system access for the scanner. Nothing here creates, changes, moves or
/// deletes anything, and nothing is logged.
enum Disk {
    /// What a path refers to once every link in the chain has been followed.
    struct Status: Equatable {
        var isDirectory: Bool
        var size: Int64
        /// Modification time in seconds, with sub-second precision.
        var modified: Double
        /// Identifies the underlying file, so one blob reached through two links is counted once.
        var identity: Identity
    }

    struct Identity: Hashable {
        var device: Int64
        var inode: UInt64
    }

    /// The largest JSON file the scanner will read. Model metadata files are a few kilobytes
    /// (tokenizer configurations occasionally a few megabytes); anything bigger is not one.
    static let maximumJSONBytes: Int64 = 64 << 20

    /// Follows links. `nil` when the path does not exist, which includes a link whose target
    /// is missing.
    static func status(_ url: URL) -> Status? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return Status(
            isDirectory: (info.st_mode & S_IFMT) == S_IFDIR,
            size: Int64(info.st_size),
            modified: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000,
            identity: Identity(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
        )
    }

    static func isDirectory(_ url: URL) -> Bool {
        status(url)?.isDirectory == true
    }

    /// The entries directly inside a directory, hidden ones included, sorted by name. Empty
    /// when the directory is missing or unreadable. A link to a directory is followed. Each
    /// URL is the directory's own URL plus the entry's name, so paths keep the spelling the
    /// caller started with.
    static func children(of directory: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted().map { directory.appending(path: $0, directoryHint: .notDirectory) }
    }

    /// The file's bytes, or `nil` when it is missing, unreadable, a directory, or larger than
    /// `maximumBytes`.
    static func data(at url: URL, maximumBytes: Int64 = maximumJSONBytes) -> Data? {
        guard let status = status(url), !status.isDirectory, status.size <= maximumBytes else { return nil }
        return try? Data(contentsOf: url)
    }
}
