import Foundation

/// Moves a screenshot into its category folder without ever replacing a file.
///
/// On one volume the move is a rename that fails when the name is taken, so it is atomic
/// and cannot overwrite: either the file is at its new name or it is where it was. When
/// the name is taken the next is tried ("Name 2.png"). Across volumes there is no such
/// rename, so the file is copied under a hidden name beside its destination, compared with
/// the original byte for byte, renamed into place the same way, and only then is the
/// original removed. A failure on the way removes the copy and leaves the original.
struct FileMover: Sendable {
    var fileSystem: FileSystem

    /// The most names tried in one folder before giving up.
    static let maxNames = 500

    enum Step: Hashable, Sendable {
        /// Moved, to this path.
        case moved(String)
        /// The destination is on another volume: nothing was done.
        case crossesVolumes
    }

    /// Where a move would put the file: the first name that is free. Nothing is made or
    /// moved.
    func freePath(folder: String, base: String, fileExtension: String) throws(OrganizeFailure) -> String {
        let free = (1...Self.maxNames).lazy
            .map { Destination.path(folder: folder, base: base, fileExtension: fileExtension, attempt: $0) }
            .first { fileSystem.status($0) == nil }
        guard let free else { throw .noFreeName }
        return free
    }

    /// Makes the folder and renames the file into it under the first free name.
    func rename(
        _ source: String,
        into folder: String,
        base: String,
        fileExtension: String
    ) throws(OrganizeFailure) -> Step {
        do {
            try fileSystem.createFolder(folder)
        } catch {
            throw .cannotCreateFolder(permission: FileSystem.isPermission(error))
        }
        var step: Step?
        for attempt in 1...Self.maxNames where step == nil {
            let candidate = Destination.path(folder: folder, base: base, fileExtension: fileExtension, attempt: attempt)
            if fileSystem.status(candidate) != nil { continue }
            do {
                try fileSystem.renameExclusive(source, candidate)
                step = .moved(candidate)
            } catch {
                switch FileSystem.code(of: error) {
                case .EEXIST: continue
                case .EXDEV: step = .crossesVolumes
                case .ENOENT: throw .vanished
                case let code: throw .moveFailed(code: code?.rawValue ?? EIO)
                }
            }
        }
        guard let step else { throw .noFreeName }
        return step
    }

    /// Copies the file to the destination's volume, checks the copy, puts it in place and
    /// removes the original.
    ///
    /// - Parameters:
    ///   - partial: The hidden name the copy is made under, in `folder`.
    ///   - willPlace: Called with each final name just before the copy is renamed to it,
    ///     so that a move cut short after that can be finished (`ScreenshotOrganizer`).
    /// - Returns: Where the file is now, and whether the original is gone. A copy that is
    ///   in place and checked is kept even when the original could not be removed.
    func copyAcross(
        _ source: String,
        into folder: String,
        base: String,
        fileExtension: String,
        partial: String,
        willPlace: (String) -> Void
    ) throws(OrganizeFailure) -> (path: String, sourceRemoved: Bool) {
        do {
            try fileSystem.copy(source, partial)
        } catch {
            try? fileSystem.remove(partial)
            throw .copyFailed(permission: FileSystem.isPermission(error))
        }
        guard fileSystem.sameContents(source, partial) else {
            try? fileSystem.remove(partial)
            throw .copyMismatch
        }
        var placed: (path: String, sourceRemoved: Bool)?
        for attempt in 1...Self.maxNames where placed == nil {
            let candidate = Destination.path(folder: folder, base: base, fileExtension: fileExtension, attempt: attempt)
            if fileSystem.status(candidate) != nil { continue }
            willPlace(candidate)
            do {
                try fileSystem.renameExclusive(partial, candidate)
            } catch {
                if FileSystem.code(of: error) == .EEXIST { continue }
                try? fileSystem.remove(partial)
                throw .moveFailed(code: FileSystem.code(of: error)?.rawValue ?? EIO)
            }
            placed = (candidate, (try? fileSystem.remove(source)) != nil)
        }
        guard let placed else {
            try? fileSystem.remove(partial)
            throw .noFreeName
        }
        return placed
    }
}
