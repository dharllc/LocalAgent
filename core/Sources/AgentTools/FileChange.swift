import Foundation

/// A `write_file` or `edit_file` call that has been checked and worked out, and not yet
/// carried out. Preparing reads and never writes; the write happens in ``FileChange/apply``,
/// which needs the gate's authorization.
struct PreparedFileChange: GatedAction, Hashable {
    /// The path as the model gave it. It is resolved again right before writing.
    let requestedPath: String
    let target: ResolvedPath
    /// The file's bytes when the change was prepared; `nil` if it did not exist.
    let original: Data?
    /// The file's bytes after the change.
    let replacement: Data
    let preview: FileChangePreview
    /// What the model is told when the change has been made.
    let successMessage: String

    var permissionAction: PermissionAction { .changeFile(preview) }
}

enum FileChange {
    enum Preparation: Hashable {
        case change(PreparedFileChange)
        /// The file already is what the call asks for, so there is nothing to permit or to
        /// write. The message says so.
        case unchanged(String)
    }

    // MARK: write_file

    static func prepareWrite(
        path: String,
        content: String,
        in folder: WorkingFolder,
        limits: ToolLimits
    ) throws(ToolFailure) -> Preparation {
        let target = try folder.resolve(path)
        let original = try existingFile(at: target)
        let replacement = Data(content.utf8)
        guard original != replacement else {
            return .unchanged("\(target.relativePath) already has exactly this content. Nothing was written.")
        }

        let lineCount = TextFile.lines(of: content).lines.count
        guard let original else {
            return .change(
                PreparedFileChange(
                    requestedPath: path,
                    target: target,
                    original: nil,
                    replacement: replacement,
                    preview: preview(old: nil, new: content, target: target, limits: limits),
                    successMessage: "Created \(target.relativePath) (\(lineCount) lines)."
                )
            )
        }
        // A binary file has no lines to compare, so all of the new content is shown.
        let oldText = TextFile.decode(original)
        let note =
            oldText == nil ? "Binary file \(target.relativePath) (\(original.count) bytes) will be replaced." : nil
        return .change(
            PreparedFileChange(
                requestedPath: path,
                target: target,
                original: original,
                replacement: replacement,
                preview: preview(old: oldText ?? "", new: content, target: target, note: note, limits: limits),
                successMessage: "Overwrote \(target.relativePath) (\(lineCount) lines)."
            )
        )
    }

    // MARK: edit_file

    static func prepareEdit(
        path: String,
        oldText: String,
        newText: String,
        replaceAll: Bool,
        in folder: WorkingFolder,
        limits: ToolLimits
    ) throws(ToolFailure) -> Preparation {
        let target = try folder.resolve(path)
        guard let original = try existingFile(at: target) else {
            throw ToolFailure("No such file: \(target.relativePath). Use write_file to create a new file.")
        }
        guard let text = TextFile.decode(original) else {
            throw ToolFailure("\(target.relativePath) is a binary file and cannot be edited as text.")
        }

        var needle = Data(oldText.utf8)
        var substitute = Data(newText.utf8)
        var matches = occurrences(of: needle, in: original)
        if matches.isEmpty, original.range(of: Data([0x0D, 0x0A])) != nil {
            // The file has Windows line endings and the model, which was shown the lines
            // without them, wrote plain ones. Look again with the file's own endings.
            needle = withCarriageReturns(needle)
            substitute = withCarriageReturns(substitute)
            matches = occurrences(of: needle, in: original)
        }
        guard !matches.isEmpty else {
            throw ToolFailure(
                "old_text was not found in \(target.relativePath). It must match the file exactly, including"
                    + " spaces, indentation and line breaks, and without the line numbers read_file shows."
                    + " Read the file again and copy the text from it."
            )
        }
        guard matches.count == 1 || replaceAll else {
            throw ToolFailure(
                "old_text occurs \(matches.count) times in \(target.relativePath). Include more of the"
                    + " surrounding text so that it matches exactly once, or set replace_all to true to"
                    + " replace every occurrence."
            )
        }

        var replacement = Data()
        var cursor = original.startIndex
        for match in matches {
            replacement.append(original[cursor..<match.lowerBound])
            replacement.append(substitute)
            cursor = match.upperBound
        }
        replacement.append(original[cursor...])

        // Whole characters were replaced by whole characters, so this is still UTF-8.
        let newContent = String(decoding: replacement, as: UTF8.self)
        let count = matches.count == 1 ? "1 occurrence" : "\(matches.count) occurrences"
        return .change(
            PreparedFileChange(
                requestedPath: path,
                target: target,
                original: original,
                replacement: replacement,
                preview: preview(old: text, new: newContent, target: target, limits: limits),
                successMessage: "Edited \(target.relativePath): replaced \(count)."
            )
        )
    }

    // MARK: Carrying a change out

    /// Writes the file. This is the only code in the module that changes a file, and it
    /// cannot be called without the gate's authorization.
    ///
    /// The user may have looked at the prompt for a while, so the path and the file are
    /// checked once more: if the path now leads somewhere else, or the file is no longer
    /// what the diff was made from, nothing is written.
    ///
    /// - Returns: The message for the model.
    static func apply(
        _ authorization: Authorization<PreparedFileChange>,
        in folder: WorkingFolder
    ) throws(ToolFailure) -> String {
        let change = authorization.action
        let target = try folder.resolve(change.requestedPath)
        guard target == change.target, try existingFile(at: target) == change.original else {
            throw ToolFailure(
                "\(change.target.relativePath) changed while waiting for permission, so nothing was written."
                    + " Read it again and retry."
            )
        }
        do {
            try FileManager.default.createDirectory(
                at: target.url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try change.replacement.write(to: target.url, options: .atomic)
        } catch {
            throw ToolFailure("Could not write \(target.relativePath): \(error.localizedDescription)")
        }
        return change.successMessage
    }

    // MARK: Parts

    /// The bytes of the file at `target`, or `nil` if nothing is there. A folder, or
    /// anything else that is not a regular file, is a failure.
    static func existingFile(at target: ResolvedPath) throws(ToolFailure) -> Data? {
        switch TextFile.existing(at: target) {
        case .nothing: return nil
        case .file: return try TextFile.contents(of: target)
        case .directory: throw ToolFailure("\(target.relativePath) is a folder, not a file.")
        case .special: throw ToolFailure("\(target.relativePath) is not a regular file and cannot be written.")
        }
    }

    static func preview(
        old: String?,
        new: String,
        target: ResolvedPath,
        note: String? = nil,
        limits: ToolLimits
    ) -> FileChangePreview {
        let diff = UnifiedDiff.make(old: old, new: new, path: target.relativePath, note: note, limits: limits)
        return FileChangePreview(
            path: target.relativePath,
            change: old == nil ? .created : .modified,
            diff: diff.text,
            linesAdded: diff.linesAdded,
            linesRemoved: diff.linesRemoved,
            isDiffTruncated: diff.isTruncated
        )
    }

    /// Where `needle` occurs in `haystack`, left to right, without overlaps. The search is
    /// on bytes, so it is exact: no Unicode form or line ending is treated as equal to another.
    static func occurrences(of needle: Data, in haystack: Data) -> [Range<Data.Index>] {
        var found: [Range<Data.Index>] = []
        var start = haystack.startIndex
        while let match = haystack.range(of: needle, in: start..<haystack.endIndex) {
            found.append(match)
            start = match.upperBound
        }
        return found
    }

    /// `text` with a carriage return before every line feed that does not have one.
    static func withCarriageReturns(_ text: Data) -> Data {
        var result = Data()
        var previous: UInt8 = 0
        for byte in text {
            if byte == 0x0A, previous != 0x0D { result.append(0x0D) }
            result.append(byte)
            previous = byte
        }
        return result
    }
}
