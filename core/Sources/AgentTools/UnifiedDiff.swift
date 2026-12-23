import Foundation

/// The change a `write_file` or `edit_file` call would make, as a unified diff: the format
/// of `diff -u`, which the permission prompt shows.
///
/// Lines are compared by their exact bytes, so a change in line ending or Unicode form
/// shows up as a change. A last line with no line feed after it is marked the way `diff`
/// marks it.
///
/// The work is bounded. Lines that are the same at the start and at the end of the two
/// texts are set aside first, which is all that most edits need. What is left is lined up
/// with Myers' algorithm, up to a limit on the number of changed lines; past that limit the
/// region is shown as removed and then added in one block. That is still a correct diff,
/// only not the shortest one.
struct UnifiedDiff: Hashable, Sendable {
    /// The diff text. Cut off, with a notice as its last line, when it is very long.
    var text: String
    /// Counted over the whole change, including any part of the diff that was cut off.
    var linesAdded: Int
    var linesRemoved: Int
    var isTruncated: Bool

    /// - Parameters:
    ///   - old: The current text, or `nil` when the file does not exist yet.
    ///   - path: The file's path relative to the working folder, for the header.
    ///   - note: A line to put before the diff.
    static func make(old: String?, new: String, path: String, note: String? = nil, limits: ToolLimits) -> UnifiedDiff {
        let before = Side(old ?? "")
        let after = Side(new)
        let steps = Self.steps(from: before, to: after, limits: limits)

        var lines = note.map { [$0] } ?? []
        lines.append(old == nil ? "--- /dev/null" : "--- a/\(path)")
        lines.append("+++ b/\(path)")
        lines.append(contentsOf: hunks(steps, from: before, to: after, context: limits.diffContextLines))

        // Whole lines are kept until either limit is reached.
        var kept: [String] = []
        var bytes = 0
        for line in lines {
            bytes += line.utf8.count + 1
            guard kept.count < limits.diffMaxLines, bytes <= limits.diffMaxBytes else { break }
            kept.append(line)
        }
        let isTruncated = kept.count < lines.count
        if isTruncated { kept.append("[Diff cut off: \(lines.count - kept.count) more lines are not shown.]") }

        return UnifiedDiff(
            text: kept.joined(separator: "\n"),
            linesAdded: steps.count { $0.kind == .add },
            linesRemoved: steps.count { $0.kind == .remove },
            isTruncated: isTruncated
        )
    }

    // MARK: Lines

    /// One of the two texts, as lines.
    struct Side {
        let lines: [String]
        let endsWithNewline: Bool

        init(_ text: String) {
            (lines, endsWithNewline) = TextFile.lines(of: text)
        }

        /// Only a text's last line can be without a line feed.
        func hasNewline(_ index: Int) -> Bool {
            endsWithNewline || index < lines.count - 1
        }

        /// What makes two lines the same line: the bytes, and whether a line feed follows.
        func identity(_ index: Int) -> Data {
            Data(lines[index].utf8) + (hasNewline(index) ? [0x0A] : [])
        }
    }

    enum Kind {
        case keep
        case remove
        case add
    }

    /// One line of the edit script, with the line's index in the text it comes from: the
    /// old text for `keep` and `remove`, the new text for `add`.
    struct Step: Hashable {
        var kind: Kind
        var oldIndex: Int
        var newIndex: Int
    }

    /// The edit script for the part of the texts that differs, with up to `context`
    /// unchanged lines before and after it. Empty when the texts are the same.
    static func steps(from before: Side, to after: Side, limits: ToolLimits) -> [Step] {
        // Give every distinct line a number, so that lines are compared as integers.
        var numbers: [Data: Int] = [:]
        func number(_ identity: Data) -> Int {
            if let known = numbers[identity] { return known }
            numbers[identity] = numbers.count
            return numbers.count - 1
        }
        let old = before.lines.indices.map { number(before.identity($0)) }
        let new = after.lines.indices.map { number(after.identity($0)) }

        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
            old[old.count - 1 - suffix] == new[new.count - 1 - suffix]
        {
            suffix += 1
        }
        let oldMiddle = Array(old[prefix..<old.count - suffix])
        let newMiddle = Array(new[prefix..<new.count - suffix])
        guard !oldMiddle.isEmpty || !newMiddle.isEmpty else { return [] }

        let maxDistance = min(
            limits.diffMaxEditDistance,
            limits.diffWorkBudget / (oldMiddle.count + newMiddle.count)
        )
        let middle =
            shortestEdit(oldMiddle, newMiddle, maxDistance: maxDistance)
            ?? oldMiddle.map { _ in Kind.remove } + newMiddle.map { _ in Kind.add }

        let leading = min(prefix, limits.diffContextLines)
        let trailing = min(suffix, limits.diffContextLines)
        let kinds = Array(repeating: Kind.keep, count: leading) + middle + Array(repeating: .keep, count: trailing)

        var steps: [Step] = []
        var oldIndex = prefix - leading
        var newIndex = prefix - leading
        for kind in kinds {
            steps.append(Step(kind: kind, oldIndex: oldIndex, newIndex: newIndex))
            if kind != .add { oldIndex += 1 }
            if kind != .remove { newIndex += 1 }
        }
        return steps
    }

    // MARK: Myers' algorithm

    /// The shortest sequence of kept, removed and added lines that turns `old` into `new`,
    /// or `nil` if it needs more than `maxDistance` removals and additions.
    ///
    /// E. W. Myers, "An O(ND) Difference Algorithm and Its Variations" (1986), the greedy
    /// form. `furthest` holds, for each diagonal (old index minus new index), how far along
    /// the old text a path with the current number of changes can get.
    static func shortestEdit(_ old: [Int], _ new: [Int], maxDistance: Int) -> [Kind]? {
        let limit = min(old.count + new.count, maxDistance)
        let offset = limit + 1
        var furthest = [Int](repeating: 0, count: 2 * limit + 3)
        var history: [[Int]] = []
        for distance in 0...limit {
            history.append(furthest)
            for diagonal in stride(from: -distance, through: distance, by: 2) {
                var x =
                    arrivesByAdding(furthest, offset: offset, diagonal: diagonal, distance: distance)
                    ? furthest[offset + diagonal + 1] : furthest[offset + diagonal - 1] + 1
                var y = x - diagonal
                while x < old.count, y < new.count, old[x] == new[y] {
                    x += 1
                    y += 1
                }
                furthest[offset + diagonal] = x
                if x >= old.count, y >= new.count {
                    return path(history, offset: offset, oldCount: old.count, newCount: new.count)
                }
            }
        }
        return nil
    }

    /// Whether the best path onto `diagonal` gets there by adding a line (coming from the
    /// diagonal above) rather than by removing one (coming from the diagonal below).
    private static func arrivesByAdding(_ furthest: [Int], offset: Int, diagonal: Int, distance: Int) -> Bool {
        diagonal == -distance
            || (diagonal != distance && furthest[offset + diagonal - 1] < furthest[offset + diagonal + 1])
    }

    /// Walks back from the end of both texts through the saved states to recover the path.
    private static func path(_ history: [[Int]], offset: Int, oldCount: Int, newCount: Int) -> [Kind] {
        var kinds: [Kind] = []
        var x = oldCount
        var y = newCount
        for distance in stride(from: history.count - 1, through: 0, by: -1) {
            let furthest = history[distance]
            let diagonal = x - y
            let added = arrivesByAdding(furthest, offset: offset, diagonal: diagonal, distance: distance)
            let previousDiagonal = added ? diagonal + 1 : diagonal - 1
            let previousX = furthest[offset + previousDiagonal]
            let previousY = previousX - previousDiagonal
            while x > previousX, y > previousY {
                kinds.append(.keep)
                x -= 1
                y -= 1
            }
            // Before the first change there is only the run of kept lines.
            if distance > 0 { kinds.append(added ? .add : .remove) }
            x = previousX
            y = previousY
        }
        return kinds.reversed()
    }

    // MARK: Hunks

    /// The body of the diff: for each group of changes, a `@@` header and the lines, with
    /// `context` unchanged lines around the changes. Changes with no more than twice that
    /// many unchanged lines between them share a hunk.
    static func hunks(_ steps: [Step], from before: Side, to after: Side, context: Int) -> [String] {
        var lines: [String] = []
        var start = 0
        while let firstChange = steps[start...].firstIndex(where: { $0.kind != .keep }) {
            // Extend the hunk while the next change is within reach of this one's context.
            var lastChange = firstChange
            while let next = steps[(lastChange + 1)...].firstIndex(where: { $0.kind != .keep }),
                next - lastChange - 1 <= 2 * context
            {
                lastChange = next
            }
            let hunk = steps[max(start, firstChange - context)..<min(steps.count, lastChange + context + 1)]
            start = hunk.endIndex

            let oldCount = hunk.count { $0.kind != .add }
            let newCount = hunk.count { $0.kind != .remove }
            // A range of no lines is numbered by the line before it.
            let oldStart = hunk[hunk.startIndex].oldIndex + (oldCount == 0 ? 0 : 1)
            let newStart = hunk[hunk.startIndex].newIndex + (newCount == 0 ? 0 : 1)
            lines.append("@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@")
            for step in hunk {
                switch step.kind {
                case .keep: lines.append(" " + before.lines[step.oldIndex])
                case .remove: lines.append("-" + before.lines[step.oldIndex])
                case .add: lines.append("+" + after.lines[step.newIndex])
                }
                let hasNewline =
                    step.kind == .add ? after.hasNewline(step.newIndex) : before.hasNewline(step.oldIndex)
                if !hasNewline { lines.append("\\ No newline at end of file") }
            }
        }
        return lines
    }
}
