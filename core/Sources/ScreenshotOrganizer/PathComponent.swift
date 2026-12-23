import Foundation

/// Makes a name the model chose into one safe path component, or refuses it.
///
/// A category becomes a folder and a filename becomes a file, both inside the destination
/// and nowhere else. So a name is refused, never repaired, when it could mean another
/// place or another kind of file: a path separator, `.` or `..`, a leading dot, a control
/// character, a name some system reserves, or nothing at all. What is only untidy is
/// tidied: space around the name, runs of spaces inside it, dots and spaces at its end,
/// and a name that is too long is cut at a word.
public enum PathComponent {
    public enum Problem: Error, Hashable, Sendable {
        case empty
        /// `/`, `\` or `:` (which the Finder shows as a slash).
        case separator
        /// `.` or `..`.
        case traversal
        /// A name beginning with a dot, which is hidden.
        case hidden
        case controlCharacter
        /// A device name that Windows and some file servers reserve.
        case reserved

        var message: String {
            switch self {
            case .empty: "it is empty"
            case .separator: "it has a path separator"
            case .traversal: "it names another folder"
            case .hidden: "it begins with a dot"
            case .controlCharacter: "it has a control character"
            case .reserved: "it is a reserved name"
            }
        }
    }

    /// The most characters a name may have. Longer ones are cut at a word.
    public static let maxCharacters = 80
    /// The most bytes of UTF-8. A path component may take 255, and the extension and a
    /// number for a collision come on top.
    static let maxBytes = 200

    static let reservedNames: Set<String> = {
        var names: Set<String> = ["con", "prn", "aux", "nul"]
        for number in 1...9 {
            names.insert("com\(number)")
            names.insert("lpt\(number)")
        }
        return names
    }()

    public static func make(_ raw: String) throws(Problem) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.unicodeScalars.contains(where: isControl) else { throw .controlCharacter }
        guard !trimmed.contains(where: { $0 == "/" || $0 == "\\" || $0 == ":" }) else { throw .separator }
        guard trimmed != ".", trimmed != ".." else { throw .traversal }
        guard !trimmed.hasPrefix(".") else { throw .hidden }
        var name = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        name = cut(name)
        while name.hasSuffix(".") || name.hasSuffix(" ") { name.removeLast() }
        guard !name.isEmpty else { throw .empty }
        let stem = name.prefix { $0 != "." }
        guard !reservedNames.contains(stem.lowercased()) else { throw .reserved }
        return name
    }

    /// A control character, a line or paragraph separator, or a format character that can
    /// reorder or hide text (a right-to-left override, a zero-width space).
    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// The name within both limits: cut after the last whole word that fits, or in the
    /// middle of a single word that is too long by itself.
    static func cut(_ name: String) -> String {
        name.count > maxCharacters || name.utf8.count > maxBytes ? shortened(name) : name
    }

    private static func shortened(_ name: String) -> String {
        var kept = ""
        for word in name.split(separator: " ") {
            let longer = kept.isEmpty ? String(word) : kept + " " + word
            if longer.count > maxCharacters || longer.utf8.count > maxBytes { break }
            kept = longer
        }
        if !kept.isEmpty { return kept }
        var single = String(name.prefix(maxCharacters))
        while single.utf8.count > maxBytes { single.removeLast() }
        return single
    }
}
