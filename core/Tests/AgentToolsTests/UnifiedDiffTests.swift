import Foundation
import Testing

@testable import AgentTools

@Suite("Unified diff")
struct UnifiedDiffTests {
    func diff(_ old: String?, _ new: String, limits: ToolLimits = ToolLimits(), note: String? = nil) -> UnifiedDiff {
        UnifiedDiff.make(old: old, new: new, path: "f.txt", note: note, limits: limits)
    }

    func numbered(_ range: ClosedRange<Int>) -> String {
        range.map { "line \($0)\n" }.joined()
    }

    // MARK: The format

    @Test("A change in the middle is shown with three lines around it")
    func changeInTheMiddle() {
        let old = numbered(1...10)
        let new = old.replacingOccurrences(of: "line 5\n", with: "LINE FIVE\nand more\n")
        let result = diff(old, new)
        #expect(
            result.text == """
                --- a/f.txt
                +++ b/f.txt
                @@ -2,7 +2,8 @@
                 line 2
                 line 3
                 line 4
                -line 5
                +LINE FIVE
                +and more
                 line 6
                 line 7
                 line 8
                """
        )
        #expect(result.linesAdded == 2)
        #expect(result.linesRemoved == 1)
        #expect(result.isTruncated == false)
    }

    @Test("A new file is every line added, from /dev/null")
    func newFile() {
        let result = diff(nil, "one\ntwo\n")
        #expect(result.text == "--- /dev/null\n+++ b/f.txt\n@@ -0,0 +1,2 @@\n+one\n+two")
        #expect(result.linesAdded == 2)
        #expect(result.linesRemoved == 0)

        // A new, empty file changes no lines.
        #expect(diff(nil, "").text == "--- /dev/null\n+++ b/f.txt")
    }

    @Test("Emptying a file is every line removed")
    func emptied() {
        let result = diff("one\ntwo\n", "")
        #expect(result.text == "--- a/f.txt\n+++ b/f.txt\n@@ -1,2 +0,0 @@\n-one\n-two")
        #expect(result.linesRemoved == 2)
    }

    @Test("Lines added at the very start and the very end are numbered correctly")
    func edges() {
        #expect(diff("b\nc\n", "a\nb\nc\n").text.contains("@@ -1,2 +1,3 @@\n+a\n b\n c"))
        #expect(diff("a\nb\n", "a\nb\nc\n").text.contains("@@ -1,2 +1,3 @@\n a\n b\n+c"))
        #expect(diff("a\nb\nc\n", "b\nc\n").text.contains("@@ -1,3 +1,2 @@\n-a\n b\n c"))
        // Nothing but an insertion, with no context to show: the old range is empty and
        // numbered by the line before it.
        var limits = ToolLimits()
        limits.diffContextLines = 0
        #expect(diff("a\nb\n", "a\nX\nb\n", limits: limits).text.hasSuffix("@@ -1,0 +2,1 @@\n+X"))
        #expect(diff("a\nX\nb\n", "a\nb\n", limits: limits).text.hasSuffix("@@ -2,1 +1,0 @@\n-X"))
    }

    @Test("A missing line feed at the end of a file is marked, on whichever side lacks it")
    func noNewlineAtEnd() {
        #expect(
            diff("a\nb", "a\nb\n").text.hasSuffix("@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+b")
        )
        #expect(
            diff("a\nb\n", "a\nb").text.hasSuffix("@@ -1,2 +1,2 @@\n a\n-b\n+b\n\\ No newline at end of file")
        )
        #expect(
            diff("a\nb", "a\nc").text.hasSuffix(
                "@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+c\n\\ No newline at end of file"
            )
        )
        // Unchanged last line without a line feed, shown as context.
        #expect(
            diff("a\nb\nc", "A\nb\nc").text.hasSuffix("@@ -1,3 +1,3 @@\n-a\n+A\n b\n c\n\\ No newline at end of file")
        )
        #expect(diff(nil, "only").text.hasSuffix("@@ -0,0 +1,1 @@\n+only\n\\ No newline at end of file"))
    }

    @Test("Changes far apart get a hunk each; changes close together share one")
    func hunks() {
        let old = numbered(1...30)
        let far = old.replacingOccurrences(of: "line 3\n", with: "three\n")
            .replacingOccurrences(of: "line 25\n", with: "twenty-five\n")
        let farText = diff(old, far).text
        #expect(
            farText.components(separatedBy: "\n").filter { $0.hasPrefix("@@") } == [
                "@@ -1,6 +1,6 @@", "@@ -22,7 +22,7 @@",
            ]
        )

        // Six unchanged lines between two changes is exactly twice the context: one hunk.
        let near = old.replacingOccurrences(of: "line 3\n", with: "three\n")
            .replacingOccurrences(of: "line 10\n", with: "ten\n")
        #expect(
            diff(old, near).text.components(separatedBy: "\n").filter { $0.hasPrefix("@@") } == ["@@ -1,13 +1,13 @@"]
        )

        // Seven is one too many.
        let apart = old.replacingOccurrences(of: "line 3\n", with: "three\n")
            .replacingOccurrences(of: "line 11\n", with: "eleven\n")
        #expect(
            diff(old, apart).text.components(separatedBy: "\n").filter { $0.hasPrefix("@@") } == [
                "@@ -1,6 +1,6 @@", "@@ -8,7 +8,7 @@",
            ]
        )
    }

    @Test("The same text gives no hunks")
    func identical() {
        let result = diff("a\nb\n", "a\nb\n")
        #expect(result.text == "--- a/f.txt\n+++ b/f.txt")
        #expect(result.linesAdded == 0)
        #expect(result.linesRemoved == 0)
    }

    @Test("Lines are compared by their bytes: line endings and Unicode forms are changes")
    func exactComparison() {
        let endings = diff("a\r\nb\r\n", "a\nb\r\n")
        #expect(endings.text.hasSuffix("@@ -1,2 +1,2 @@\n-a\r\n+a\n b\r"))

        // The same word precomposed and decomposed: equal as Swift strings, different bytes.
        let forms = diff("caf\u{E9}\n", "cafe\u{301}\n")
        #expect(forms.linesAdded == 1)
        #expect(forms.linesRemoved == 1)
    }

    @Test("A note goes before the diff")
    func note() {
        #expect(
            diff("", "a\n", note: "Binary file will be replaced.").text.hasPrefix(
                "Binary file will be replaced.\n--- a/f.txt\n"
            )
        )
    }

    // MARK: Limits

    @Test("A long diff is cut off at the line limit, with the full counts kept")
    func lineLimit() {
        var limits = ToolLimits()
        limits.diffMaxLines = 5
        let result = diff(nil, numbered(1...100), limits: limits)
        #expect(
            result.text == """
                --- /dev/null
                +++ b/f.txt
                @@ -0,0 +1,100 @@
                +line 1
                +line 2
                [Diff cut off: 98 more lines are not shown.]
                """
        )
        #expect(result.isTruncated)
        #expect(result.linesAdded == 100)
    }

    @Test("A long diff is cut off at the size limit, on a line boundary")
    func sizeLimit() {
        var limits = ToolLimits()
        limits.diffMaxBytes = 55
        let result = diff(nil, numbered(1...100), limits: limits)
        let lines = result.text.components(separatedBy: "\n")
        #expect(lines.prefix(3) == ["--- /dev/null", "+++ b/f.txt", "@@ -0,0 +1,100 @@"])
        #expect(lines.last == "[Diff cut off: 99 more lines are not shown.]")
        #expect(result.isTruncated)
        #expect(result.linesAdded == 100)
    }

    @Test("One changed line in a very large file is found without comparing the rest")
    func largeFileSmallChange() {
        let old = numbered(1...60_000)
        let new = old.replacingOccurrences(of: "line 31234\n", with: "changed\n")
        let result = diff(old, new)
        #expect(result.text.contains("@@ -31231,7 +31231,7 @@"))
        #expect(result.linesAdded == 1)
        #expect(result.linesRemoved == 1)
        #expect(result.text.components(separatedBy: "\n").count == 11)
    }

    @Test("A rewrite too large to line up is shown as one block removed and one added")
    func largeRewrite() {
        let old = (1...3_000).map { "old \($0)\n" }.joined()
        let new = (1...3_000).map { "new \($0)\n" }.joined()
        let result = diff("same\n" + old + "end\n", "same\n" + new + "end\n")
        #expect(result.linesAdded == 3_000)
        #expect(result.linesRemoved == 3_000)
        #expect(result.isTruncated)
        let lines = result.text.components(separatedBy: "\n")
        #expect(lines[2] == "@@ -1,3002 +1,3002 @@")
        #expect(lines[3] == " same")
        #expect(lines[4] == "-old 1")
        #expect(lines.count == 2_001)

        // The same happens when the allowed work, not the distance, is what runs out.
        var limits = ToolLimits()
        limits.diffWorkBudget = 10
        let small = diff("a\nb\nc\nd\ne\nf\n", "a\nX\nc\nd\nY\nf\n", limits: limits)
        #expect(small.text.hasSuffix("@@ -1,6 +1,6 @@\n a\n-b\n-c\n-d\n-e\n+X\n+c\n+d\n+Y\n f"))
    }

    // MARK: Correctness

    /// A small deterministic generator, so that a failure can be reproduced.
    struct Generator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    /// Random text over a small alphabet, so that lines repeat and alignments are ambiguous.
    static func randomText(_ generator: inout Generator, maxLines: Int) -> String {
        let count = Int.random(in: 0...maxLines, using: &generator)
        var text = (0..<count).map { _ in ["a", "b", "c", "d", ""].randomElement(using: &generator)! }
            .joined(separator: "\n")
        if Bool.random(using: &generator), count > 0 { text += "\n" }
        return text
    }

    /// `old` with a few random edits.
    static func edited(_ old: String, _ generator: inout Generator) -> String {
        var lines = old.components(separatedBy: "\n")
        for _ in 0..<Int.random(in: 0...4, using: &generator) {
            let index = Int.random(in: 0...lines.count, using: &generator)
            switch Int.random(in: 0...2, using: &generator) {
            case 0: lines.insert(["x", "y", "a"].randomElement(using: &generator)!, at: index)
            case 1: if index < lines.count { lines.remove(at: index) }
            default: if index < lines.count { lines[index] = "z" }
            }
        }
        return lines.joined(separator: "\n")
    }

    @Test("Applying the diff to the old text gives the new text, for many random pairs")
    func appliesCleanly() throws {
        var generator = Generator(state: 20_261_121)
        for round in 0..<600 {
            var limits = ToolLimits()
            limits.diffContextLines = round % 4
            // Every so often, so little room that the block fallback is used.
            if round % 5 == 0 { limits.diffMaxEditDistance = round % 3 }
            let old = Self.randomText(&generator, maxLines: 14)
            let new = round % 2 == 0 ? Self.edited(old, &generator) : Self.randomText(&generator, maxLines: 14)
            let result = UnifiedDiff.make(old: old, new: new, path: "f.txt", limits: limits)
            let applied = try Patch.apply(result.text, to: old)
            #expect(applied == new, "round \(round): \(old.debugDescription) -> \(new.debugDescription)")

            let steps = UnifiedDiff.steps(from: .init(old), to: .init(new), limits: limits)
            #expect(result.linesAdded == steps.count { $0.kind == .add })
            #expect((old == new) == steps.isEmpty)
        }
    }

    @Test("The shortest edit really is the shortest")
    func shortestEdit() throws {
        // Known answers.
        #expect(UnifiedDiff.shortestEdit([], [], maxDistance: 5) == [])
        #expect(UnifiedDiff.shortestEdit([1, 2, 3], [1, 2, 3], maxDistance: 0) == [.keep, .keep, .keep])
        #expect(UnifiedDiff.shortestEdit([1], [], maxDistance: 5) == [.remove])
        #expect(UnifiedDiff.shortestEdit([], [1], maxDistance: 5) == [.add])
        #expect(UnifiedDiff.shortestEdit([1, 2, 3], [1, 3], maxDistance: 5) == [.keep, .remove, .keep])
        #expect(UnifiedDiff.shortestEdit([1], [2], maxDistance: 1) == nil)
        #expect(UnifiedDiff.shortestEdit([1], [2], maxDistance: 2)?.count == 2)

        // Against the longest common subsequence, worked out the slow, obvious way.
        var generator = Generator(state: 7)
        for _ in 0..<300 {
            let old = (0..<Int.random(in: 0...9, using: &generator)).map { _ in Int.random(in: 0...3, using: &generator)
            }
            let new = (0..<Int.random(in: 0...9, using: &generator)).map { _ in Int.random(in: 0...3, using: &generator)
            }
            var table = [[Int]](repeating: [Int](repeating: 0, count: new.count + 1), count: old.count + 1)
            for i in old.indices {
                for j in new.indices {
                    table[i + 1][j + 1] = old[i] == new[j] ? table[i][j] + 1 : max(table[i][j + 1], table[i + 1][j])
                }
            }
            let common = table[old.count][new.count]
            let kinds = try #require(UnifiedDiff.shortestEdit(old, new, maxDistance: 100))
            #expect(kinds.count { $0 == .keep } == common)
            #expect(kinds.count { $0 == .remove } == old.count - common)
            #expect(kinds.count { $0 == .add } == new.count - common)
        }
    }

    @Test("The system's own patch tool accepts the diffs")
    func systemPatchAccepts() throws {
        let patch = "/usr/bin/patch"
        guard FileManager.default.isExecutableFile(atPath: patch) else { return }
        let sandbox = try Sandbox()
        var generator = Generator(state: 99)
        for round in 0..<25 {
            let old = Self.randomText(&generator, maxLines: 12)
            let new = Self.edited(old, &generator)
            guard old != new else { continue }
            let name = "case\(round).txt"
            try sandbox.write(name, old)
            try sandbox.write(
                "change.diff",
                UnifiedDiff.make(old: old, new: new, path: name, limits: ToolLimits()).text + "\n"
            )

            let process = Process()
            process.executableURL = URL(filePath: patch)
            process.arguments = ["-p1", "-s", "-i", "change.diff"]
            process.currentDirectoryURL = URL(filePath: sandbox.work)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "round \(round)")
            #expect(
                (sandbox.read(name) ?? "") == new,
                "round \(round): \(old.debugDescription) -> \(new.debugDescription)"
            )
        }
    }
}
