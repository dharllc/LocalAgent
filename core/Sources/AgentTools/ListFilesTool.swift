import Foundation

/// `list_files`: the entries of a folder, one per line, as paths relative to the working
/// folder so they can be passed straight back to another tool.
enum ListFilesTool {
    static func run(
        path: String,
        recursive: Bool,
        maxDepth: Int?,
        in folder: WorkingFolder,
        limits: ToolLimits,
        shouldStop: () -> Bool
    ) throws(ToolFailure) -> String {
        let directory = try folder.resolve(path)
        switch TextFile.existing(at: directory) {
        case .nothing:
            throw ToolFailure("No such folder: \(directory.relativePath).")
        case .file, .special:
            throw ToolFailure("\(directory.relativePath) is a file, not a folder. Use read_file to read it.")
        case .directory:
            break
        }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw ToolFailure("Could not list \(directory.relativePath): \(error.localizedDescription)")
        }

        var lines: [String] = []
        var stopped = false
        var hasMore = false
        FileWalker.walk(directory, maxDepth: recursive ? maxDepth ?? limits.listDefaultDepth : 1) { entry in
            stopped = shouldStop()
            hasMore = lines.count == limits.listMaxEntries
            guard !stopped, !hasMore else { return false }
            lines.append(describe(entry, recursive: recursive))
            return true
        }
        guard !stopped else { throw .stopped }
        guard !lines.isEmpty else { return "\(directory.relativePath) is an empty folder." }
        if hasMore {
            lines.append(
                "[Stopped after \(limits.listMaxEntries) entries; there are more."
                    + " List a subfolder, or use search to find a file by name.]"
            )
        }
        return lines.joined(separator: "\n")
    }

    /// Folders end with `/`. A link shows where it points.
    static func describe(_ entry: FileWalker.Entry, recursive: Bool) -> String {
        switch entry.kind {
        case .file, .special: entry.relativePath
        case .directory: entry.relativePath + "/"
        case .skippedDirectory: entry.relativePath + (recursive ? "/ (contents not listed)" : "/")
        case .symbolicLink(let target): [entry.relativePath, target].compactMap(\.self).joined(separator: " -> ")
        }
    }
}
