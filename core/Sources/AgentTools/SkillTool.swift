import AppCore

/// The three tools that have to do with skills (docs/spec/skills.md). They are not among
/// the six basic tools: `use_skill` is offered only while there is a skill to use, and
/// `save_skill` and `remove_skill` only where a skill may be changed. Raw values are the
/// names the model calls them by.
public enum SkillTool: String, CaseIterable, Hashable, Sendable {
    /// Reads a skill's instructions, or one of its other files. It changes nothing.
    case useSkill = "use_skill"
    /// Writes a skill, or copies one in from the working folder. It always asks first.
    case saveSkill = "save_skill"
    /// Removes a skill's folder. It always asks first.
    case removeSkill = "remove_skill"

    /// Whether the tool changes the skills, and so goes through the permission gate.
    public var modifies: Bool { self != .useSkill }

    /// The tool as it is described to the model.
    public var spec: ToolSpec {
        var properties: [String: JSONValue] = [:]
        for argument in arguments {
            properties[argument.name] = [
                "type": .string(argument.type.rawValue),
                "description": .string(argument.description),
            ]
        }
        return ToolSpec(
            name: rawValue,
            description: summary,
            parameters: [
                "type": "object",
                "properties": .object(properties),
                "required": .array(arguments.filter(\.isRequired).map { .string($0.name) }),
            ]
        )
    }

    /// What the call acts on, for its row in the transcript: the skill, and the file of it
    /// when one is asked for; or the folder a skill is copied from. `nil` when the call
    /// names neither tool or has no such argument.
    public static func target(of call: ToolCall) -> String? {
        guard SkillTool(rawValue: call.name) != nil else { return nil }
        let name = call.arguments["name"]?.stringValue
        let other = call.arguments["file"]?.stringValue ?? call.arguments["folder"]?.stringValue
        guard let name else { return other }
        return other.map { "\(name): \($0)" } ?? name
    }

    /// What the tool does. The model reads this.
    var summary: String {
        switch self {
        case .useSkill:
            "Read a skill: instructions the user saved for one kind of task. Before starting a task that a listed"
                + " skill covers, call this with the skill's name and follow what it returns. Give file as well to"
                + " read another file of the skill, which its instructions name."
        case .saveSkill:
            "Save a skill: instructions for one kind of task, kept for later chats. Call it only when the user asks"
                + " to add, create or change a skill. To write one, give name, description and instructions; if the"
                + " user has not said what the skill should do, ask them first. To add one that a command installed"
                + " in the working folder (such as npx skills add), run the command, then give folder alone. A"
                + " skill of the same name is replaced. The user is asked first."
        case .removeSkill:
            "Remove a skill and everything in its folder. Call it only when the user asks to remove or delete a"
                + " skill. The user is asked first."
        }
    }

    /// The tool in a few words, for the list in the system prompt.
    var brief: String {
        switch self {
        case .useSkill: "read the instructions of one of the skills listed below"
        case .saveSkill: "save instructions as a skill, for this chat and later ones"
        case .removeSkill: "remove a skill"
        }
    }

    /// The arguments the tool takes, required ones first.
    var arguments: [ToolArgument] {
        switch self {
        case .useSkill: [.skillName, .skillFile]
        case .saveSkill: [.newSkillName, .skillDescription, .skillInstructions, .skillFolder]
        case .removeSkill: [.skillName]
        }
    }

    /// One line naming every argument, for the error returned to the model when a call is malformed.
    var usage: String {
        let described = arguments.map { argument in
            "\(argument.name) (\(argument.type.rawValue), \(argument.isRequired ? "required" : "optional"))"
        }
        return "Arguments of \(rawValue): \(described.joined(separator: ", "))."
    }
}

extension ToolArgument {
    // MARK: use_skill

    static let skillName = ToolArgument(
        name: "name",
        type: .string,
        isRequired: true,
        description: "The skill's name, as listed."
    )
    static let skillFile = ToolArgument(
        name: "file",
        type: .string,
        isRequired: false,
        description: "A file of the skill to read instead, as a path below the skill's folder, such as"
            + " references/forms.md."
    )

    // MARK: save_skill

    static let newSkillName = ToolArgument(
        name: "name",
        type: .string,
        isRequired: false,
        description: "Lowercase letters, digits and hyphens, such as release-notes."
    )
    static let skillDescription = ToolArgument(
        name: "description",
        type: .string,
        isRequired: false,
        description: "What the skill is for and when to use it, in a sentence or two."
    )
    static let skillInstructions = ToolArgument(
        name: "instructions",
        type: .string,
        isRequired: false,
        description: "The instructions, in Markdown: steps, commands, what to watch out for."
    )
    static let skillFolder = ToolArgument(
        name: "folder",
        type: .string,
        isRequired: false,
        description: "A folder in the working folder that holds a SKILL.md, such as .claude/skills/playwright-cli."
            + " It is copied whole. Not together with description or instructions."
    )
}

/// A call to one of the skill tools whose arguments have been checked.
enum SkillRequest: Hashable, Sendable {
    /// `use_skill`: the skill, and the file of it to read instead of its instructions.
    case use(name: String, file: String?)
    /// `save_skill` with the skill written out.
    case write(name: String, description: String, instructions: String)
    /// `save_skill` with a folder of the working folder to copy.
    case copy(folder: String, name: String?)
    /// `remove_skill`.
    case remove(name: String)

    /// Checks a call's arguments. As for the basic tools, the failure names every problem
    /// and lists the tool's arguments, so that the model can correct the call.
    static func parse(_ call: ToolCall, as tool: SkillTool) throws(ToolFailure) -> SkillRequest {
        var reader = ArgumentReader(
            name: tool.rawValue,
            arguments: tool.arguments,
            usage: tool.usage,
            values: call.arguments
        )
        switch tool {
        case .useSkill:
            let name = reader.string(.skillName)
            let file = reader.string(.skillFile)
            return try reader.finish(name.map { .use(name: $0, file: file) })

        case .removeSkill:
            let name = reader.string(.skillName)
            return try reader.finish(name.map { .remove(name: $0) })

        case .saveSkill:
            let name = reader.string(.newSkillName)
            let description = reader.string(.skillDescription)
            let instructions = reader.string(.skillInstructions)
            guard let folder = reader.string(.skillFolder) else {
                // Written out: all three are needed.
                for (argument, value) in [("name", name), ("description", description), ("instructions", instructions)]
                where value == nil && call.arguments[argument]?.isNull ?? true {
                    reader.reject("Missing argument \"\(argument)\".")
                }
                let written = name.flatMap { name in
                    description.flatMap { description in
                        instructions.map {
                            SkillRequest.write(name: name, description: description, instructions: $0)
                        }
                    }
                }
                return try reader.finish(written)
            }
            if description != nil || instructions != nil {
                reader.reject(
                    "Give folder to copy a skill that exists, or description and instructions to write one, not both."
                )
            }
            return try reader.finish(SkillRequest.copy(folder: folder, name: name))
        }
    }
}

/// A skill as a turn offers it: what the system prompt's list says of it.
public struct OfferedSkill: Hashable, Sendable {
    public var name: String
    public var description: String

    public init(name: String, description: String) {
        self.name = name
        self.description = description
    }

    /// The description as one line of the list, cut at `maxLength` characters. Line breaks
    /// and control characters become single spaces, so that a skill's description cannot
    /// add lines to the app's own instructions.
    public func brief(maxLength: Int) -> String {
        let cleaned = String(
            String.UnicodeScalarView(
                description.unicodeScalars.map { scalar in
                    scalar.properties.generalCategory == .control || scalar.properties.isWhitespace ? " " : scalar
                }
            )
        )
        let oneLine = cleaned.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return oneLine.count > maxLength ? String(oneLine.prefix(maxLength)) + "…" : oneLine
    }
}

/// Which skills a chat's next turn may use, as the user set them.
public struct SkillChoice: Hashable, Sendable {
    /// The names of the skills switched off in Settings > Skills. Every other skill that
    /// can be used is on.
    public var switchedOff: Set<String>
    /// Whether the model may be offered `save_skill`. An anonymous chat is never offered
    /// it, whatever this says.
    public var allowsSaving: Bool

    public init(switchedOff: Set<String> = [], allowsSaving: Bool = true) {
        self.switchedOff = switchedOff
        self.allowsSaving = allowsSaving
    }
}

/// What a turn offers of skills: the skills the model may ask for, and the skill tools.
public struct SkillOffer: Hashable, Sendable {
    /// The skills that can be used and are switched on, sorted by name.
    public var skills: [OfferedSkill]
    /// `use_skill` when there is a skill to use; `save_skill` where one may be saved, and
    /// `remove_skill` there while there is one to remove.
    public var tools: [SkillTool]
    /// Characters of a skill's description shown in the system prompt's list.
    public var briefLength: Int

    public init(
        skills: [OfferedSkill] = [],
        tools: [SkillTool] = [],
        briefLength: Int = ToolLimits().skillBriefLength
    ) {
        self.skills = skills
        self.tools = tools
        self.briefLength = briefLength
    }

    /// About how many tokens this adds to every prompt: the definitions of the skill tools
    /// and the list of skills. An estimate from the size of the text, made the way the
    /// cost of a server's tools is estimated (``ServerToolTable/approximateTokens(of:)``).
    public var approximateTokens: Int {
        let definitions = tools.reduce(0) { $0 + $1.spec.functionSchema.jsonString().utf8.count }
        let list = tools.contains(.useSkill) ? skills.reduce(0) { $0 + Self.line(for: $1, briefLength).utf8.count } : 0
        return Int((Double(definitions + list) / ServerToolTable.bytesPerToken).rounded(.up))
    }

    /// A skill's line of the system prompt's list.
    static func line(for skill: OfferedSkill, _ briefLength: Int) -> String {
        "- \(skill.name): \(skill.brief(maxLength: briefLength))\n"
    }
}
