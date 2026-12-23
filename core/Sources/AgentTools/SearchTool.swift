import Foundation

/// `search`: files by name pattern, lines of text by regular expression, or both. It reads
/// the files itself; nothing is handed to `grep` or `find`.
enum SearchTool {
    /// Why a search ended before it had looked at everything.
    enum Interruption {
        /// The user pressed Stop.
        case cancelled
        /// The search ran for longer than its time limit.
        case timeLimit
    }

    /// - Parameters:
    ///   - glob: Only files whose name matches are considered.
    ///   - regex: With it, the result is the matching lines of those files; without it, the files.
    ///   - interruption: Asked before each file and during long matches.
    static func run(
        glob: String?,
        regex: String?,
        path: String,
        ignoreCase: Bool,
        in folder: WorkingFolder,
        limits: ToolLimits,
        interruption: () -> Interruption?
    ) throws(ToolFailure) -> String {
        let root = try folder.resolve(path)
        let names = try glob.map { pattern throws(ToolFailure) in try Glob(pattern) }
        let expression = try regex.map { pattern throws(ToolFailure) in
            try compile(pattern, ignoreCase: ignoreCase)
        }

        var results: [String] = []
        var interrupted: Interruption?
        // Looks at one entry and says whether to go on.
        func visit(_ entry: FileWalker.Entry) -> Bool {
            interrupted = interruption()
            guard interrupted == nil else { return false }
            guard entry.kind == .file, names?.matches(entry.relativePath) ?? true else { return true }
            guard let expression else {
                results.append(entry.relativePath)
                return results.count < limits.searchMaxResults
            }
            interrupted = scan(
                entry,
                for: expression,
                limits: limits,
                interruption: interruption,
                results: &results
            )
            return interrupted == nil && results.count < limits.searchMaxResults
        }

        switch TextFile.existing(at: root) {
        case .nothing:
            throw ToolFailure("No such file or folder: \(root.relativePath).")
        case .special:
            throw ToolFailure("\(root.relativePath) is not a regular file and cannot be searched.")
        case .file(let size):
            _ = visit(FileWalker.Entry(path: root.path, relativePath: root.relativePath, kind: .file, size: size))
        case .directory:
            FileWalker.walk(root, maxDepth: .max, visit: visit)
        }

        guard interrupted != .cancelled else { throw .stopped }
        guard !results.isEmpty || interrupted != nil else { return "No matches." }
        if results.count >= limits.searchMaxResults {
            results.append(
                "[Stopped at \(limits.searchMaxResults) results; there may be more."
                    + " Narrow the search with glob, regex or path.]"
            )
        }
        if interrupted == .timeLimit {
            results.append(
                "[Stopped at the time limit of \(limits.searchTimeLimit.components.seconds) seconds;"
                    + " not everything was searched. Narrow the search with glob or path.]"
            )
        }
        return results.joined(separator: "\n")
    }

    static func compile(_ pattern: String, ignoreCase: Bool) throws(ToolFailure) -> NSRegularExpression {
        do {
            return try NSRegularExpression(
                pattern: pattern,
                options: ignoreCase ? [.anchorsMatchLines, .caseInsensitive] : [.anchorsMatchLines]
            )
        } catch {
            throw ToolFailure("\"\(pattern)\" is not a valid regular expression: \(error.localizedDescription)")
        }
    }

    /// Appends one result per matching line of a file, as `path:line: text`. Files that are
    /// too large, unreadable or binary are passed over.
    ///
    /// - Returns: The interruption that ended the scan early, if one did.
    static func scan(
        _ entry: FileWalker.Entry,
        for expression: NSRegularExpression,
        limits: ToolLimits,
        interruption: () -> Interruption?,
        results: inout [String]
    ) -> Interruption? {
        guard entry.size <= limits.searchMaxFileBytes,
            let data = FileManager.default.contents(atPath: entry.path),
            let text = TextFile.decode(data)
        else { return nil }

        let content = text as NSString
        // Offsets at which lines start, worked out when the file has its first match.
        var lineStarts: [Int] = []
        var line = 0
        var lastReported = -1
        var interrupted: Interruption?
        var found = results
        // Progress reports let a slow match (a pattern that backtracks badly) be interrupted.
        expression.enumerateMatches(
            in: text,
            options: [.reportProgress],
            range: NSRange(location: 0, length: content.length)
        ) { match, _, stop in
            interrupted = interruption()
            guard interrupted == nil, found.count < limits.searchMaxResults else {
                stop.pointee = true
                return
            }
            guard let match else { return }
            if lineStarts.isEmpty { lineStarts = Self.lineStarts(of: text) }
            while line + 1 < lineStarts.count, lineStarts[line + 1] <= match.range.location { line += 1 }
            guard line != lastReported else { return }
            lastReported = line
            let end = line + 1 < lineStarts.count ? lineStarts[line + 1] - 1 : content.length
            let matched = content.substring(with: NSRange(location: lineStarts[line], length: end - lineStarts[line]))
            found.append("\(entry.relativePath):\(line + 1): \(clip(matched, to: limits.searchMaxLineLength))")
        }
        results = found
        return interrupted
    }

    /// The UTF-16 offset of the start of each line. Lines end at line feeds, as in `read_file`.
    static func lineStarts(of text: String) -> [Int] {
        var starts = [0]
        for (offset, unit) in text.utf16.enumerated() where unit == 0x0A {
            starts.append(offset + 1)
        }
        return starts
    }

    /// A matching line without the white space around it, cut to a maximum length.
    static func clip(_ line: String, to maxLength: Int) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > maxLength ? String(trimmed.prefix(maxLength)) + "…" : trimmed
    }
}
