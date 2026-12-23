import Foundation

// Skills: instructions the user saved for one kind of task, in the open Agent Skills
// format. A skill is a folder named for the skill that holds a `SKILL.md` file (a short
// block of `name` and `description`, then the instructions in Markdown) and whatever other
// files the instructions refer to. See docs/spec/skills.md.

/// The rules for a skill's name, which is also the name of its folder.
public enum SkillName {
    /// The longest name the format allows.
    public static let maxLength = 64

    /// What is wrong with `name` as a skill's name, in words for the user and for the
    /// model, or `nil` when it is a name a skill can have: 1 to 64 characters, lowercase
    /// ASCII letters, digits and hyphens, no hyphen first or last, and no two in a row.
    public static func problem(with name: String) -> String? {
        let rule =
            "A skill's name is 1 to \(maxLength) characters: lowercase letters, digits and hyphens, with no hyphen"
            + " at either end and no two in a row. For example: release-notes."
        guard !name.isEmpty else { return "The skill has no name. " + rule }
        let isAllowed = name.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "-")
        }
        let hyphens = name.hasPrefix("-") || name.hasSuffix("-") || name.contains("--")
        guard isAllowed, !hyphens, name.utf8.count <= maxLength else {
            return "\"\(name)\" cannot be a skill's name. " + rule
        }
        return nil
    }
}

/// Why a `SKILL.md` cannot be used as a skill. The message is the app's own and quotes
/// nothing of the file but the name it gives.
public struct SkillProblem: Error, Hashable, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// What a `SKILL.md` says: the skill's name, the description that tells a model when to
/// use it, and the instructions.
public struct SkillDocument: Hashable, Sendable {
    /// The file every skill's folder holds.
    public static let fileName = "SKILL.md"

    public var name: String
    /// What the skill is for and when to use it. This is what a model sees of a skill
    /// until it asks for the instructions.
    public var description: String
    /// The Markdown after the opening block.
    public var instructions: String

    public init(name: String, description: String, instructions: String) {
        self.name = name
        self.description = description
        self.instructions = instructions
    }

    /// Reads the text of a `SKILL.md`.
    ///
    /// The opening block is YAML between two lines of three hyphens. Only `name` and
    /// `description` are read from it, each written on its line, in quotes or not, or as a
    /// block (`>` or `|`) on the lines below. Every other key (`license`, `metadata`,
    /// `allowed-tools` and whatever else) is passed over: the app does not act on them, and
    /// it never rewrites the block, so they stay in the file as they are.
    public init(parsing text: String) throws(SkillProblem) {
        var text = text.replacingOccurrences(of: "\r\n", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard Self.isDelimiter(lines[0]) else {
            throw SkillProblem(
                "SKILL.md must begin with a line of three hyphens (---), then name and description, then another"
                    + " line of three hyphens."
            )
        }
        guard let end = lines.dropFirst().firstIndex(where: Self.isDelimiter) else {
            throw SkillProblem(
                "The block at the top of SKILL.md is not closed. Put a line of three hyphens (---) after the"
                    + " description."
            )
        }
        let fields = Self.fields(of: Array(lines[1..<end]))
        let name = fields["name"] ?? ""
        if let problem = SkillName.problem(with: name) { throw SkillProblem(problem) }
        let description = fields["description"] ?? ""
        guard !description.isEmpty else {
            throw SkillProblem(
                "SKILL.md has no description. Add a line that says what the skill is for and when to use it, such"
                    + " as: description: Writes release notes from the commits since the last tag."
            )
        }
        self.name = name
        self.description = description
        self.instructions = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The text of a `SKILL.md` for a skill written in the app. The description is put in
    /// double quotes on one line, so that whatever it contains is read back as it was.
    public static func text(name: String, description: String, instructions: String) -> String {
        let oneLine = description.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let quoted = oneLine.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let body = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        return "---\nname: \(name)\ndescription: \"\(quoted)\"\n---\n\n\(body)\n"
    }

    /// What a new skill starts as in Settings: a file to fill in.
    public static let template = """
        ---
        name: my-skill
        description: What this skill is for, and when the model should use it.
        ---

        # My skill

        Write the instructions here: the steps to follow, the commands to run, and what to watch out for.

        """

    // MARK: The opening block

    private static func isDelimiter(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces) == "---"
    }

    /// The top-level keys of the block whose value is text, with that text.
    static func fields(of lines: [String]) -> [String: String] {
        var fields: [String: String] = [:]
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            // A key starts its line. Anything else here is a comment, a blank line, or
            // something the app does not read.
            guard let first = line.first, !first.isWhitespace, first != "#",
                let colon = line.range(of: #":(\s|$)"#, options: .regularExpression)
            else { continue }
            let key = String(line[..<colon.lowerBound])
            let rest = line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
            // The lines that belong to this key: indented, or blank between indented ones.
            var below: [String] = []
            while index < lines.count, lines[index].first?.isWhitespace ?? true {
                below.append(lines[index])
                index += 1
            }
            fields[key] = value(rest, below: below)
        }
        return fields
    }

    /// One value: quoted, a block, or plain text that may go on over indented lines.
    private static func value(_ first: String, below: [String]) -> String {
        if first.hasPrefix("|") { return block(below, folded: false) }
        if first.hasPrefix(">") { return block(below, folded: true) }
        if first.count >= 2, first.hasPrefix("\""), first.hasSuffix("\"") {
            return unescaped(String(first.dropFirst().dropLast()))
        }
        if first.count >= 2, first.hasPrefix("'"), first.hasSuffix("'") {
            return first.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
        }
        // Plain text ends at a comment, and goes on over the indented lines below it.
        let plain = first.range(of: " #").map { String(first[..<$0.lowerBound]) } ?? first
        let continued = below.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // A key with nothing on its line and lines below it holds a list or a map, which
        // is none of the two values read here.
        guard !plain.isEmpty else { return "" }
        return ([plain] + continued).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// A block value: the indented lines, joined by line breaks (`|`) or folded into
    /// paragraphs (`>`).
    private static func block(_ lines: [String], folded: Bool) -> String {
        let trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        guard folded else { return trimmed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
        let paragraphs = trimmed.split(separator: "", omittingEmptySubsequences: true)
        return paragraphs.map { $0.joined(separator: " ") }.joined(separator: "\n")
    }

    /// The text of a double-quoted value, with its escapes read.
    private static func unescaped(_ text: String) -> String {
        var result = ""
        var isEscaped = false
        for character in text {
            if isEscaped {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                default: result.append(character)
                }
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else {
                result.append(character)
            }
        }
        return result
    }
}

/// One folder of the skills folder, as the app reads it: a skill that can be used, or a
/// folder that cannot, with the reason.
public struct SkillEntry: Identifiable, Hashable, Sendable {
    /// The folder's name, which is the skill's name and its identity.
    public var name: String
    /// The folder's absolute path.
    public var folderPath: String
    /// The whole `SKILL.md` as it is on disk. Empty when there is none, or it is not text.
    public var text: String
    /// What the skill is for. Empty for a folder that cannot be used.
    public var description: String
    /// The instructions. Empty for a folder that cannot be used.
    public var instructions: String
    /// Why the folder cannot be used as a skill. `nil` for a skill that can.
    public var problem: String?
    /// The skill's other files, as paths below its folder, sorted. A long list is cut
    /// (``SkillLimits/maxListedFiles``).
    public var files: [String]

    public var id: String { name }

    /// Whether the skill can be offered to a model.
    public var isUsable: Bool { problem == nil }

    public init(
        name: String,
        folderPath: String,
        text: String = "",
        description: String = "",
        instructions: String = "",
        problem: String? = nil,
        files: [String] = []
    ) {
        self.name = name
        self.folderPath = folderPath
        self.text = text
        self.description = description
        self.instructions = instructions
        self.problem = problem
        self.files = files
    }
}

/// A folder outside the skills folder that holds a skill, as read before it is copied in.
public struct SkillSource: Hashable, Sendable {
    /// The name its `SKILL.md` gives, which becomes the name of its folder.
    public var name: String
    /// The whole `SKILL.md`.
    public var text: String
    /// The other files that would be copied, as paths below the folder, sorted.
    public var files: [String]
    /// The size of everything that would be copied, in bytes.
    public var totalBytes: Int

    public init(name: String, text: String, files: [String], totalBytes: Int) {
        self.name = name
        self.text = text
        self.files = files
        self.totalBytes = totalBytes
    }
}

/// The limits on what is read from, and copied into, the skills folder.
public struct SkillLimits: Hashable, Sendable {
    /// A `SKILL.md` larger than this is not read. The format recommends a file of under
    /// 500 lines; this is many times that.
    public var maxDocumentBytes = 256_000
    /// Other files of a skill that are listed.
    public var maxListedFiles = 200
    /// Files a folder may hold to be added as a skill.
    public var maxImportFiles = 500
    /// Bytes a folder may hold to be added as a skill.
    public var maxImportBytes = 20_000_000
    /// Levels of folders looked through for skills inside a folder that is not one.
    public var maxSearchDepth = 6
    /// Skill folders found inside a folder before the search stops.
    public var maxSearchResults = 50

    public init() {}
}

/// Why a change to the skills could not be made. The message is the app's own.
public enum SkillStoreError: Error, Hashable, Sendable {
    /// The text is not a `SKILL.md`, or the folder does not hold a skill.
    case invalid(String)
    /// A skill of this name is there, and the change was to add a new one.
    case nameTaken(String)
    /// The skill is no longer what it was when the change was prepared.
    case changedMeanwhile(String)
    /// The file system refused.
    case failed(String)

    public var message: String {
        switch self {
        case .invalid(let reason): reason
        case .nameTaken(let name): "There is already a skill named \"\(name)\"."
        case .changedMeanwhile(let name):
            "The skill \"\(name)\" was changed in the meantime, so nothing was written."
        case .failed(let reason): reason
        }
    }
}

/// Where the skills are kept. The app's store is a folder of folders
/// (`SkillFolderStore` in `Persistence`), which a person or a coding agent can change as
/// well as the app.
///
/// Declared here so that `AgentTools` can read skills, and save one through the permission
/// gate, without knowing the store.
public protocol SkillStore: Sendable {
    /// The skills folder, whether or not it exists yet.
    var folder: URL { get }

    /// Every folder of the skills folder, usable or not, sorted by name. Read from disk
    /// each time.
    func skills() async -> [SkillEntry]

    /// Writes a skill's `SKILL.md`, making its folder if there is none. The skill's name
    /// is the one the text gives.
    ///
    /// - Parameter expected: The `SKILL.md` the caller saw under that name: `nil` when it
    ///   saw no such skill. If something else is there now, nothing is written.
    /// - Returns: The skill's name.
    @discardableResult
    func save(_ text: String, replacing expected: String?) async throws(SkillStoreError) -> String

    /// Reads a folder that is to be added as a skill, without changing anything.
    func inspect(_ source: URL) async throws(SkillStoreError) -> SkillSource

    /// The folders inside `folder` that hold a `SKILL.md`, as paths below it, sorted. This
    /// is how the skills an installer left in a project are found (`.claude/skills/…`,
    /// `.agents/skills/…`), hidden folders included. Symbolic links are not followed, a
    /// skill's own folder is not looked into, and the search is bounded
    /// (``SkillLimits/maxSearchDepth``, ``SkillLimits/maxSearchResults``).
    func skillFolders(below folder: URL) async -> [String]

    /// Copies a folder in as a skill, under the name its `SKILL.md` gives, in place of
    /// the skill of that name when there is one. Regular files and folders are copied;
    /// symbolic links are not.
    ///
    /// - Parameter expected: As for ``save(_:replacing:)``.
    /// - Returns: The skill's name.
    @discardableResult
    func importSkill(from source: URL, replacing expected: String?) async throws(SkillStoreError) -> String

    /// Removes a skill's folder and everything in it. Removing one that is not there does nothing.
    func remove(_ name: String) async throws(SkillStoreError)

    /// Removes every skill. Part of "Delete everything".
    func removeAll() async throws(SkillStoreError)

    /// Signals that the skills may have changed, in the app or outside it.
    func changes() -> AsyncStream<Void>
}
