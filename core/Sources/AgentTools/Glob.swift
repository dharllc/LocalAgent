import Foundation

/// A file name pattern, as `search` takes it.
///
/// - `*` matches any run of characters within one path component, `?` exactly one.
/// - `**` matches across components; `**/` also matches no folder at all.
/// - `[abc]`, `[a-z]` and `[!abc]` match one character from a set.
/// - `{a,b}` matches either alternative.
///
/// A pattern with no `/` is matched against the file's name, so `*.swift` finds Swift files
/// in every folder. A pattern with a `/` is matched against the whole path relative to the
/// working folder. Matching ignores case, as the usual macOS file system does.
struct Glob {
    private let expression: NSRegularExpression
    private let matchesWholePath: Bool

    init(_ pattern: String) throws(ToolFailure) {
        var pattern = pattern
        for prefix in ["./", "/"] where pattern.hasPrefix(prefix) {
            pattern.removeFirst(prefix.count)
        }
        do {
            expression = try NSRegularExpression(
                pattern: Self.regularExpression(for: pattern),
                options: [.caseInsensitive]
            )
        } catch {
            throw ToolFailure(
                "\"\(pattern)\" is not a valid file name pattern. Use * and ? as wildcards, for example \"*.swift\"."
            )
        }
        matchesWholePath = pattern.contains("/")
    }

    /// Whether the file at this path, relative to the working folder, matches.
    func matches(_ relativePath: String) -> Bool {
        let subject = matchesWholePath ? relativePath : WorkingFolder.components(of: relativePath).last ?? ""
        return expression.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil
    }

    /// The pattern as an anchored regular expression.
    static func regularExpression(for pattern: String) -> String {
        let characters = Array(pattern)
        var result = "^"
        var index = 0
        var openBraces = 0
        while index < characters.count {
            let character = characters[index]
            index += 1
            switch character {
            case "*":
                guard index < characters.count, characters[index] == "*" else {
                    result += "[^/]*"
                    continue
                }
                index += 1
                if index < characters.count, characters[index] == "/" {
                    index += 1
                    result += "(?:.*/)?"
                } else {
                    result += ".*"
                }
            case "?":
                result += "[^/]"
            case "[":
                // A set needs something in it and a closing bracket; otherwise `[` is itself.
                guard let close = characters[index...].firstIndex(of: "]"), close > index else {
                    result += "\\["
                    continue
                }
                var members = String(characters[index..<close]).replacingOccurrences(of: "\\", with: "\\\\")
                if members.hasPrefix("!") { members = "^" + members.dropFirst() }
                result += "[" + members + "]"
                index = close + 1
            case "{" where characters[index...].contains("}"):
                openBraces += 1
                result += "(?:"
            case "}" where openBraces > 0:
                openBraces -= 1
                result += ")"
            case "," where openBraces > 0:
                result += "|"
            default:
                result += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        return result + "$"
    }
}
