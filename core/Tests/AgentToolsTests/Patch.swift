import Foundation

@testable import AgentTools

/// Applies a unified diff, strictly: every context and removed line must be exactly what
/// the old text has at that place, line ending included, and every hunk header must count
/// its lines correctly. This is the tests' independent check that a diff says what changed.
enum Patch {
    struct Mismatch: Error, CustomStringConvertible {
        var description: String
    }

    struct Line: Equatable {
        var text: String
        var hasNewline: Bool
    }

    static let noNewlineMarker = "\\ No newline at end of file"

    static func lines(of text: String) -> [Line] {
        let (lines, endsWithNewline) = TextFile.lines(of: text)
        return lines.enumerated().map { Line(text: $1, hasNewline: endsWithNewline || $0 < lines.count - 1) }
    }

    /// - Parameter diff: A diff as `UnifiedDiff` writes it: two header lines, then hunks.
    static func apply(_ diff: String, to old: String) throws -> String {
        let oldLines = lines(of: old)
        let diffLines = Array(diff.components(separatedBy: "\n").dropFirst(2))
        var output: [Line] = []
        var cursor = 0
        var remainingOld = 0
        var remainingNew = 0

        for (index, line) in diffLines.enumerated() where line != noNewlineMarker {
            if line.hasPrefix("@@") {
                guard remainingOld == 0, remainingNew == 0 else {
                    throw Mismatch(description: "short hunk before \(line)")
                }
                let numbers = line.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
                guard numbers.count == 4 else { throw Mismatch(description: "bad header \(line)") }
                // A range of no lines is numbered by the line before it.
                let start = numbers[1] == 0 ? numbers[0] : numbers[0] - 1
                guard start >= cursor, start <= oldLines.count else {
                    throw Mismatch(description: "bad start in \(line)")
                }
                output.append(contentsOf: oldLines[cursor..<start])
                guard output.count == (numbers[3] == 0 ? numbers[2] : numbers[2] - 1) else {
                    throw Mismatch(description: "new start is wrong in \(line)")
                }
                cursor = start
                (remainingOld, remainingNew) = (numbers[1], numbers[3])
                continue
            }
            let text = String(line.dropFirst())
            // Whether the diff says that no line feed follows this line.
            let isMarked = index + 1 < diffLines.count && diffLines[index + 1] == noNewlineMarker
            if line.first != "+" {
                guard cursor < oldLines.count, oldLines[cursor] == Line(text: text, hasNewline: !isMarked) else {
                    throw Mismatch(description: "old line \(cursor + 1) is not \(text.debugDescription)")
                }
                cursor += 1
                remainingOld -= 1
            }
            if line.first != "-" {
                output.append(Line(text: text, hasNewline: !isMarked))
                remainingNew -= 1
            }
        }
        guard remainingOld == 0, remainingNew == 0 else { throw Mismatch(description: "short last hunk") }
        output.append(contentsOf: oldLines[cursor...])
        return output.map { $0.text + ($0.hasNewline ? "\n" : "") }.joined()
    }
}
