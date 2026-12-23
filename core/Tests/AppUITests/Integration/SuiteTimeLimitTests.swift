import Foundation
import Testing

/// The waits in this target's test support (`eventually`, `StreamScript.send`) have no time
/// limits of their own: a test that would never end is ended by its suite's time limit,
/// `Trait.hangBackstop`. A suite without it turns a broken test into a test run that never
/// finishes, so every suite in the target must have it.
@Suite("Every suite has the hang backstop", .hangBackstop)
struct SuiteTimeLimitTests {
    /// The opt-in tests that load a real model take as long as the model does, and have a
    /// limit of their own.
    static let exceptions = ["RealModel/RealModelWindowTests.swift"]

    @Test("Every suite in this target is declared with the hang backstop")
    func everySuiteHasTheBackstop() throws {
        let target = SourceScan.packageRoot.appending(path: "Tests/AppUITests", directoryHint: .isDirectory)
        let files = try #require(FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil))
        var suites = 0
        var missing: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let name = String(file.path(percentEncoded: false).dropFirst(target.path(percentEncoded: false).count))
            guard !Self.exceptions.contains(name) else { continue }
            let lines = try String(contentsOf: file, encoding: .utf8).split(
                separator: "\n",
                omittingEmptySubsequences: false
            )
            for (index, line) in lines.enumerated() where line.drop(while: \.isWhitespace).hasPrefix("@Suite") {
                suites += 1
                // The declaration may run over several lines, up to where its type begins.
                let end = lines[index...].firstIndex { $0.contains("{") } ?? index
                let declaration = lines[index...end].joined(separator: " ")
                if !declaration.contains(".hangBackstop") { missing.append("\(name):\(index + 1)") }
            }
        }
        #expect(suites > 50, "The scan found the target's suites")
        #expect(missing.isEmpty, "Add `.hangBackstop` to these suites: \(missing.joined(separator: ", "))")
    }
}
