import Foundation

/// `read_file`: a text file, or a range of its lines, with a line number before each line.
enum ReadFileTool {
    static func run(
        path: String,
        startLine: Int?,
        endLine: Int?,
        in folder: WorkingFolder,
        limits: ToolLimits
    ) throws(ToolFailure) -> String {
        let target = try folder.resolve(path)
        let data = try TextFile.load(target, maxBytes: limits.readMaxFileBytes)
        guard let text = TextFile.decode(data) else {
            throw ToolFailure(
                "\(target.relativePath) is a binary file (\(data.count) bytes) and cannot be shown as text."
            )
        }
        let lines = TextFile.lines(of: text).lines
        guard !lines.isEmpty else { return "\(target.relativePath) is an empty file." }

        let first = startLine ?? 1
        guard first <= lines.count else {
            throw ToolFailure(
                "start_line \(first) is past the end of \(target.relativePath), which has \(lines.count) lines."
            )
        }
        // The parser has already checked that end_line is not before start_line.
        let wanted = min(endLine ?? lines.count, lines.count)

        var output: [String] = []
        var bytes = 0
        for number in first...wanted where output.count < limits.readMaxLines {
            var line = lines[number - 1]
            if line.count > limits.readMaxLineLength {
                let cut = line.count - limits.readMaxLineLength
                line = String(line.prefix(limits.readMaxLineLength)) + " [line cut off: \(cut) more characters]"
            }
            let numbered = "\(number)\t\(line)"
            // The first line is always given, so that a call never returns nothing.
            guard output.isEmpty || bytes + numbered.utf8.count < limits.readMaxBytes else { break }
            output.append(numbered)
            bytes += numbered.utf8.count + 1
        }

        let last = first + output.count - 1
        if last < wanted {
            output.append(
                "[Showing lines \(first)-\(last) of \(lines.count). The rest did not fit:"
                    + " call read_file with start_line \(last + 1) to continue.]"
            )
        } else if first > 1 || last < lines.count {
            output.append("[Showing lines \(first)-\(last) of \(lines.count).]")
        }
        return output.joined(separator: "\n")
    }
}
