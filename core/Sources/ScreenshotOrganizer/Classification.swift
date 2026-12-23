import CoreFoundation
import Foundation

/// What the model said of one screenshot, checked and made safe.
public struct Classification: Hashable, Codable, Sendable {
    /// The category folder's name: one safe path component.
    public var category: String
    /// The file's new name without its extension: one safe path component.
    public var filename: String
    /// How sure the model said it was, from 0 to 1.
    public var confidence: Double
    /// The model's one-sentence explanation.
    public var reason: String

    public init(category: String, filename: String, confidence: Double, reason: String) {
        self.category = category
        self.filename = filename
        self.confidence = confidence
        self.reason = reason
    }

    /// What the model is told to answer for a screenshot it cannot make out, and what a
    /// filename with nothing left in it becomes.
    public static let unsortedCategory = "Unsorted"
    public static let unsortedName = "Unsorted Image"
}

/// Why a model's answer cannot be used.
public enum ClassificationProblem: Error, Hashable, Sendable {
    /// The model wrote no answer.
    case empty
    /// The answer is not one JSON object, alone or in one code fence.
    case notJSON
    case missing(field: String)
    case wrongType(field: String)
    case confidenceOutOfRange
    case category(PathComponent.Problem)
    case filename(PathComponent.Problem)

    public var message: String {
        switch self {
        case .empty: "it was empty"
        case .notJSON: "it was not a JSON object"
        case .missing(let field): "it has no \"\(field)\""
        case .wrongType(let field): "its \"\(field)\" is of the wrong type"
        case .confidenceOutOfRange: "its \"confidence\" is not between 0 and 1"
        case .category(let problem): "the category cannot be a folder name: \(problem.message)"
        case .filename(let problem): "the filename cannot be a file name: \(problem.message)"
        }
    }
}

/// Reads the model's answer. See docs/spec/screenshot-organizer.md, "The answer".
///
/// The answer must be one JSON object with a `category` and a `filename` (strings), a
/// `confidence` (a number from 0 to 1) and a `reason` (a string). It may stand alone or in
/// one Markdown code fence, which models often add whatever they are told; anything else
/// around it is refused. Other keys are ignored. Nothing is guessed: a field that is
/// missing or of another type refuses the whole answer.
enum ClassificationParser {
    /// The longest reason kept, in characters.
    static let maxReasonCharacters = 240

    static func parse(_ answer: String, sourceExtension: String) throws(ClassificationProblem) -> Classification {
        let text = unfenced(answer.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !text.isEmpty else { throw .empty }
        guard text.hasPrefix("{"), text.hasSuffix("}"),
            let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { throw .notJSON }

        let category = try string("category", in: object)
        let filename = try string("filename", in: object)
        let reason = try string("reason", in: object)
        guard let number = object["confidence"] else { throw .missing(field: "confidence") }
        // A JSON `true` is a number to Foundation. It is not one here.
        guard let number = number as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw .wrongType(field: "confidence")
        }
        let confidence = number.doubleValue
        guard (0...1).contains(confidence) else { throw .confidenceOutOfRange }

        let safeCategory: String
        do { safeCategory = try PathComponent.make(category) } catch { throw .category(error) }
        let safeFilename: String
        do {
            safeFilename = try PathComponent.make(FilenameRules.cleaned(filename, sourceExtension: sourceExtension))
        } catch {
            throw .filename(error)
        }
        return Classification(
            category: safeCategory,
            filename: safeFilename,
            confidence: confidence,
            reason: oneLine(reason)
        )
    }

    /// The text inside one Markdown code fence, when the whole answer is one; otherwise
    /// the answer as it is.
    static func unfenced(_ text: String) -> String {
        if text.hasPrefix("```"), text.hasSuffix("```"), text.count >= 6,
            let firstLineEnd = text.firstIndex(where: \.isNewline)
        {
            let body = text[text.index(after: firstLineEnd)...].dropLast(3)
            return body.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func string(_ field: String, in object: [String: Any]) throws(ClassificationProblem) -> String {
        guard let value = object[field] else { throw .missing(field: field) }
        guard let value = value as? String else { throw .wrongType(field: field) }
        return value
    }

    /// The reason on one line, without control characters, and no longer than the limit.
    static func oneLine(_ reason: String) -> String {
        let scalars = reason.unicodeScalars.map { PathComponent.isControl($0) ? " " : Character($0) }
        let line = String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(line.prefix(maxReasonCharacters))
    }
}

/// What a filename may not hold even when the model writes it: the image's extension, the
/// word "screenshot" and its like, and a date. The original name had all three, and the
/// new one is meant to say what the picture shows.
enum FilenameRules {
    /// Words that say only that the file is a screenshot.
    static let genericWords: Set<String> = [
        "screenshot", "screenshots", "screencap", "screencapture", "screengrab", "screen-shot",
    ]
    /// Pairs of words that say the same.
    static let genericPairs: Set<String> = ["screen shot", "screen capture", "screen grab"]
    /// Words that are left dangling at the start once one of those is gone.
    static let connectors: Set<String> = ["of", "from", "for", "-", "–", "—"]

    /// A date written with separators: 2026-12-19, 19.12.2026, 12/19/26. Three numbers with
    /// a four-digit year among them, or three short ones with slashes between. Three short
    /// numbers with dots are left alone: that is how a version is written.
    static func isDate(_ word: String) -> Bool {
        for separator in ["-", ".", "/"] as [Character] {
            let parts = word.split(separator: separator, omittingEmptySubsequences: false)
            let areNumbers =
                parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.count <= 4 && $0.allSatisfy(\.isNumber) }
            if areNumbers, parts[0].count == 4 || parts[2].count == 4 || separator == "/" { return true }
        }
        return false
    }

    static func cleaned(_ raw: String, sourceExtension: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let written = (name as NSString).pathExtension.lowercased()
        if !written.isEmpty,
            written == sourceExtension.lowercased() || ScreenshotFilter.imageExtensions.contains(written)
        {
            name = (name as NSString).deletingPathExtension
        }
        // Words are what spaces part. A tab or a line break inside the name stays in its
        // word, and the name is then refused for it as a category would be.
        var words = name.split(separator: " ").map(String.init)
        var kept: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index].lowercased()
            let pair = index + 1 < words.count ? word + " " + words[index + 1].lowercased() : ""
            if genericPairs.contains(pair) {
                index += 2
            } else if genericWords.contains(word) || isDate(word) {
                index += 1
            } else {
                kept.append(words[index])
                index += 1
            }
        }
        words = Array(kept.drop { connectors.contains($0.lowercased()) })
        return words.isEmpty ? Classification.unsortedName : words.joined(separator: " ")
    }
}
