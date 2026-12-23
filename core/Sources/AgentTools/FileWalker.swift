import Foundation

/// Walks a folder for `list_files` and `search`: depth first, names in sorted order, so the
/// same folder always gives the same result.
///
/// Symbolic links are reported and never followed. Following one could leave the working
/// folder or go round in a circle.
enum FileWalker {
    /// Folders whose contents are noise to a model: version-control internals, dependency
    /// trees and build output. They are reported as entries and not descended into. Naming
    /// one of them as the place to list or search does look inside it.
    static let skippedDirectories: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "DerivedData", "__pycache__", ".venv", "Pods",
    ]

    /// Files that are never reported.
    static let skippedFiles: Set<String> = [".DS_Store"]

    enum Kind: Hashable {
        case file
        case directory
        /// One of ``skippedDirectories``: reported, not descended into.
        case skippedDirectory
        /// A link and where it points; `nil` if that could not be read.
        case symbolicLink(target: String?)
        /// A pipe, socket or device.
        case special
    }

    struct Entry {
        /// Absolute path.
        let path: String
        /// Relative to the working folder.
        let relativePath: String
        let kind: Kind
        /// Size in bytes, for a file.
        let size: Int
    }

    /// Visits everything under `directory`, down to `maxDepth` levels (1 is the folder's
    /// own entries). `visit` returns `false` to stop the walk.
    ///
    /// - Returns: `false` if `visit` stopped the walk.
    @discardableResult
    static func walk(_ directory: ResolvedPath, maxDepth: Int, visit: (Entry) -> Bool) -> Bool {
        walk(path: directory.path, relativePath: directory.relativePath, depth: 1, maxDepth: maxDepth, visit: visit)
    }

    private static func walk(
        path: String,
        relativePath: String,
        depth: Int,
        maxDepth: Int,
        visit: (Entry) -> Bool
    ) -> Bool {
        // A folder that cannot be read has nothing to report.
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
        for name in names where !skippedFiles.contains(name) {
            let childPath = path + "/" + name
            let childRelativePath = relativePath == "." ? name : relativePath + "/" + name
            var info = stat()
            // Gone since the folder was read.
            guard lstat(childPath, &info) == 0 else { continue }
            let kind: Kind
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                kind = .file
            case S_IFDIR:
                kind = skippedDirectories.contains(name) ? .skippedDirectory : .directory
            case S_IFLNK:
                kind = .symbolicLink(target: try? FileManager.default.destinationOfSymbolicLink(atPath: childPath))
            default:
                kind = .special
            }
            let entry = Entry(path: childPath, relativePath: childRelativePath, kind: kind, size: Int(info.st_size))
            guard visit(entry) else { return false }
            guard kind == .directory, depth < maxDepth else { continue }
            guard
                walk(
                    path: childPath,
                    relativePath: childRelativePath,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    visit: visit
                )
            else { return false }
        }
        return true
    }
}
