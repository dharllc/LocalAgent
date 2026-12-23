import Foundation

/// A path a file tool may use: inside the working folder once every symbolic link on the
/// way has been followed.
struct ResolvedPath: Hashable, Sendable {
    /// Absolute, with no symbolic link, `.` or `..` in it. This, and never the text the
    /// model wrote, is what is handed to the file system.
    let path: String
    /// The same place relative to the working folder; `.` for the folder itself. This is
    /// how paths are shown to the model and to the user.
    let relativePath: String

    var url: URL { URL(filePath: path) }
}

/// The folder a tool session works in, and the boundary check for the file tools.
///
/// The check follows the path the way the kernel would, one component at a time, reading
/// each symbolic link itself. Looking only at the text of a path is not enough: `a/../..`
/// leaves by its spelling, but `link/file` leaves through what `link` points at, and
/// `new/file` leaves if `new` does not exist yet and its parent is a link.
///
/// What it cannot see: a hard link inside the folder to a file outside it is a file inside
/// the folder as far as any path can tell. And the check is made when the tool runs; a
/// command running at the same moment could swap a folder for a link between the check and
/// the use. `FileChange.apply` checks again right before it writes, which narrows that
/// window but does not close it.
struct WorkingFolder: Hashable, Sendable {
    /// Absolute, with symbolic links resolved and the spelling the file system uses.
    let path: String
    private let components: [String]

    /// The folder must exist and be a directory.
    init(path: String) throws(ToolSessionError) {
        guard path.hasPrefix("/") else { throw .workingFolderNotAbsolute(path) }
        let canonical = Self.canonicalPath(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory) else {
            throw .workingFolderNotFound(path)
        }
        guard isDirectory.boolValue else { throw .workingFolderNotADirectory(path) }
        self.path = canonical
        self.components = Self.components(of: canonical)
    }

    /// Whether the folder is still the directory the session was made for: its path still
    /// exists, is a directory, and leads to itself.
    ///
    /// It stops being so when the folder is moved or deleted, and when its path is made a
    /// symbolic link to another place. That last case is the dangerous one. Everything
    /// below the path is then somewhere else, and ``resolve(_:)`` starts from the path
    /// without looking at it again, so files "inside the folder" and the directory a
    /// command starts in would be that other place, under this folder's permission.
    var isInPlace: Bool {
        var isDirectory: ObjCBool = false
        return Self.canonicalPath(path) == path
            && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// What a call is answered with once the folder is no longer in place.
    static let notInPlaceMessage =
        "The working folder is not where it was when this chat started: it was moved or deleted, or its path now"
        + " leads to another place. Nothing was done. Tell the user to choose the working folder again."

    /// Refuses to go on when the folder is no longer in place.
    func verifyInPlace() throws(ToolFailure) {
        guard isInPlace else { throw ToolFailure(Self.notInPlaceMessage) }
    }

    /// Where `input` leads, if that is inside the folder.
    ///
    /// A relative path starts at the working folder. The path does not have to exist: the
    /// part that exists is resolved, and the rest is appended to it, which is where the
    /// file would be created.
    func resolve(_ input: String) throws(ToolFailure) -> ResolvedPath {
        // The C file APIs stop reading at a zero byte, so the path checked would not be
        // the path named.
        guard !input.utf8.contains(0) else { throw ToolFailure("A path cannot contain a null character.") }
        guard !input.hasPrefix("~") else {
            throw ToolFailure(
                "\"~\" is not expanded. Give a path relative to the working folder, such as \"src/main.swift\"."
            )
        }

        // Components still to walk, last first, so a link's target can be put on top.
        var pending = Array(Self.components(of: input).reversed())
        // The part walked so far that exists, with every link on the way followed.
        var current = input.hasPrefix("/") ? "/" : path
        // Components below `current` that do not exist yet.
        var missing: [String] = []
        var linksFollowed = 0

        while let component = pending.popLast() {
            if component == "." { continue }
            if component == ".." {
                if missing.isEmpty { current = Self.parent(of: current) } else { missing.removeLast() }
                continue
            }
            // Nothing exists below a component that does not exist.
            guard missing.isEmpty else {
                missing.append(component)
                continue
            }
            let candidate = current == "/" ? "/" + component : current + "/" + component
            var info = stat()
            guard lstat(candidate, &info) == 0 else {
                guard errno == ENOENT else {
                    throw ToolFailure("Cannot use the path \"\(input)\": \(String(cString: strerror(errno))).")
                }
                missing.append(component)
                continue
            }
            guard info.st_mode & S_IFMT == S_IFLNK else {
                current = candidate
                continue
            }
            linksFollowed += 1
            guard linksFollowed <= Self.maxLinksFollowed,
                let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate)
            else {
                throw ToolFailure("Cannot use the path \"\(input)\": too many symbolic links.")
            }
            // A relative target starts in the link's own directory, which is `current`.
            if target.hasPrefix("/") { current = "/" }
            pending.append(contentsOf: Self.components(of: target).reversed())
        }

        // The spelling the file system uses for the part that exists, so that a different
        // case or Unicode form of the working folder's own name is not taken for outside.
        let resolved = Self.components(of: Self.canonicalPath(current)) + missing
        guard Array(resolved.prefix(components.count)) == components else {
            throw ToolFailure(
                "The path \"\(input)\" is outside the working folder. File tools only work inside \(path)."
            )
        }
        let relative = resolved.dropFirst(components.count).joined(separator: "/")
        return ResolvedPath(
            path: "/" + resolved.joined(separator: "/"),
            relativePath: relative.isEmpty ? "." : relative
        )
    }

    /// Symbolic links followed for one path before giving up. The kernel's own limit is 32.
    static let maxLinksFollowed = 32

    /// The path with symbolic links resolved, spelled the way the file system spells it.
    /// A path that cannot be resolved, because nothing exists there, is returned as it is.
    static func canonicalPath(_ path: String) -> String {
        guard let pointer = realpath(path, nil) else { return path }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// Splits at `/` bytes, as the kernel does. Splitting by character would not: a `/`
    /// followed by a combining mark is a single character that is not `/`, and a component
    /// holding a separator would be checked as one name and then opened as two.
    static func components(of path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(Substring($0)) }
    }

    static func parent(of path: String) -> String {
        "/" + components(of: path).dropLast().joined(separator: "/")
    }
}
