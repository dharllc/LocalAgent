import Foundation

/// Reading files as text: what counts as a line, and what counts as text at all.
enum TextFile {
    /// The lines of `text`, split at line feeds. A final line feed ends the last line; it
    /// does not start an empty one. A carriage return before a line feed stays in its line.
    ///
    /// Splitting is done on bytes. By character it would miss every Windows line ending,
    /// because a carriage return and a line feed together are one character.
    static func lines(of text: String) -> (lines: [String], endsWithNewline: Bool) {
        var lines = text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            .map { String(Substring($0)) }
        // The piece after the last line feed. Empty when the text ends with one, or is empty.
        let endsWithNewline = lines[lines.count - 1].isEmpty
        if endsWithNewline { lines.removeLast() }
        return (lines, endsWithNewline)
    }

    /// The file's bytes as text, or `nil` when it is binary: a zero byte near the start, or
    /// bytes that are not UTF-8.
    static func decode(_ data: Data) -> String? {
        guard !data.prefix(8192).contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// What is at a resolved path.
    enum Existing {
        case nothing
        case directory
        /// A regular file and its size in bytes.
        case file(size: Int)
        /// A pipe, socket or device. Reading one can block for ever, so none is ever opened.
        case special
    }

    static func existing(at target: ResolvedPath) -> Existing {
        var info = stat()
        guard stat(target.path, &info) == 0 else { return .nothing }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .file(size: Int(info.st_size))
        default: return .special
        }
    }

    /// The bytes of a regular file no larger than `maxBytes`. Everything else is a failure
    /// that says what the path is instead.
    static func load(_ target: ResolvedPath, maxBytes: Int) throws(ToolFailure) -> Data {
        switch existing(at: target) {
        case .nothing:
            throw ToolFailure("No such file: \(target.relativePath).")
        case .directory:
            throw ToolFailure("\(target.relativePath) is a folder, not a file. Use list_files to see what is in it.")
        case .special:
            throw ToolFailure("\(target.relativePath) is not a regular file and cannot be read.")
        case .file(let size):
            guard size <= maxBytes else {
                throw ToolFailure(
                    "\(target.relativePath) is too large to read (\(size) bytes; the limit is \(maxBytes))."
                        + " Use search to find the part you need."
                )
            }
            return try contents(of: target)
        }
    }

    static func contents(of target: ResolvedPath) throws(ToolFailure) -> Data {
        do {
            return try Data(contentsOf: target.url)
        } catch {
            throw ToolFailure("Could not read \(target.relativePath): \(error.localizedDescription)")
        }
    }
}
