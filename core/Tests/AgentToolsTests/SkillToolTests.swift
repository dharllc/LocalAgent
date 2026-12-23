import AppCore
import Foundation
import Inference
import Persistence
import Synchronization
import Testing

@testable import AgentTools

/// The skills folder of a test, beside the sandbox's working folder, with the real store
/// over it.
struct SkillShelf: Sendable {
    let sandbox: Sandbox
    let store: SkillFolderStore

    var path: String { sandbox.root + "/skills" }

    init(_ sandbox: Sandbox, limits: SkillLimits = SkillLimits()) {
        self.sandbox = sandbox
        store = SkillFolderStore(folder: URL(filePath: sandbox.root + "/skills"), limits: limits)
    }

    static func document(_ name: String, _ description: String = "Does a thing.", body: String = "Do the thing.")
        -> String
    {
        "---\nname: \(name)\ndescription: \(description)\n---\n\n\(body)\n"
    }

    /// Puts a skill in the folder, as if it had been there before the chat.
    func add(_ name: String, _ description: String = "Does a thing.", body: String = "Do the thing.") throws {
        try sandbox.write("\(name)/SKILL.md", Self.document(name, description, body: body), in: path)
    }

    func read(_ relativePath: String) -> String? {
        sandbox.read(relativePath, in: path)
    }

    /// A session over the sandbox and this shelf, with its tools prepared as a turn's are.
    func session(
        privacy: PrivacyMode = .persisted,
        type: SessionType = .agent,
        store permissions: any PermissionStore = InMemoryPermissionStore(),
        limits: ToolLimits = ToolLimits(),
        prompter: Prompter = Prompter(),
        choice: SkillChoice? = nil,
        withFolder: Bool = true
    ) async throws -> ToolSession {
        let session = try ToolSession.make(
            in: sandbox,
            type: type,
            privacy: privacy,
            store: permissions,
            limits: limits,
            prompter: prompter,
            skills: store,
            withFolder: withFolder
        )
        if let choice { await session.setSkills(choice) }
        _ = await session.prepareTools()
        return session
    }
}

@Suite("Skill tools: what the model is told")
struct SkillToolDefinitionTests {

    @Test("The two tools, by the names the model calls them")
    func names() {
        #expect(SkillTool.allCases.map(\.rawValue) == ["use_skill", "save_skill", "remove_skill"])
        #expect(SkillTool.allCases.map(\.modifies) == [false, true, true])
        // Neither is the name of a basic tool, and neither could be a server's tool.
        for tool in SkillTool.allCases {
            #expect(ToolKind(rawValue: tool.rawValue) == nil)
            #expect(!tool.rawValue.contains("__"))
        }
    }

    @Test("Each is described with its arguments, and only a skill's name is required")
    func specs() throws {
        let use = SkillTool.useSkill.spec
        #expect(use.name == "use_skill")
        #expect(use.description.hasPrefix("Read a skill:"))
        #expect(use.parameters["required"] == ["name"])
        #expect(use.parameters["properties"]?.objectValue?.keys.sorted() == ["file", "name"])
        #expect(use.parameters["properties"]?.objectValue?["name"]?.objectValue?["type"] == "string")

        let save = SkillTool.saveSkill.spec
        #expect(save.name == "save_skill")
        #expect(save.description.contains("Call it only when the user asks to add, create or change a skill."))
        // Creating one by talking it through, and adding one a command installed.
        #expect(save.description.contains("if the user has not said what the skill should do, ask them first"))
        #expect(save.description.contains("(such as npx skills add), run the command, then give folder alone"))
        let remove = SkillTool.removeSkill.spec
        #expect(remove.name == "remove_skill")
        #expect(remove.description.hasPrefix("Remove a skill and everything in its folder."))
        #expect(remove.description.hasSuffix("The user is asked first."))
        #expect(remove.parameters["required"] == ["name"])
        #expect(remove.parameters["properties"]?.objectValue?.keys.sorted() == ["name"])
        #expect(SkillTool.removeSkill.usage == "Arguments of remove_skill: name (string, required).")
        #expect(save.description.hasSuffix("The user is asked first."))
        // Which arguments are needed depends on which of the two ways is used.
        #expect(save.parameters["required"] == [])
        #expect(
            save.parameters["properties"]?.objectValue?.keys.sorted() == [
                "description", "folder", "instructions", "name",
            ]
        )
        #expect(SkillTool.useSkill.usage == "Arguments of use_skill: name (string, required), file (string, optional).")
        #expect(SkillTool.saveSkill.usage.hasPrefix("Arguments of save_skill: name (string, optional), "))
    }

    @Test("What a call acts on, for its row")
    func targets() {
        func target(_ name: String, _ arguments: [String: JSONValue]) -> String? {
            SkillTool.target(of: ToolCall(name: name, arguments: arguments))
        }
        #expect(target("use_skill", ["name": "notes"]) == "notes")
        #expect(target("use_skill", ["name": "notes", "file": "references/a.md"]) == "notes: references/a.md")
        #expect(target("save_skill", ["name": "notes", "description": "x", "instructions": "y"]) == "notes")
        #expect(target("save_skill", ["folder": ".claude/skills/notes"]) == ".claude/skills/notes")
        #expect(target("save_skill", ["name": "notes", "folder": "f"]) == "notes: f")
        #expect(target("remove_skill", ["name": "notes"]) == "notes")
        #expect(target("use_skill", [:]) == nil)
        #expect(target("read_file", ["name": "notes"]) == nil)
    }

    // MARK: Calls

    private func request(_ tool: SkillTool, _ arguments: [String: JSONValue]) throws -> SkillRequest {
        try SkillRequest.parse(ToolCall(name: tool.rawValue, arguments: arguments), as: tool)
    }

    private func problem(_ tool: SkillTool, _ arguments: [String: JSONValue]) -> String {
        do {
            _ = try request(tool, arguments)
            return "no failure"
        } catch {
            return (error as? ToolFailure)?.message ?? "another error"
        }
    }

    @Test("use_skill takes a name, and a file of the skill")
    func useCalls() throws {
        #expect(try request(.useSkill, ["name": "notes"]) == .use(name: "notes", file: nil))
        #expect(try request(.useSkill, ["name": "notes", "file": "a.md"]) == .use(name: "notes", file: "a.md"))
        #expect(try request(.useSkill, ["name": "notes", "file": .null]) == .use(name: "notes", file: nil))
        #expect(
            problem(.useSkill, ["skill": "notes", "file": 3])
                == """
                The call to use_skill is not valid:
                - Missing required argument "name".
                - "file" must be a string.
                - Unknown argument "skill".
                Arguments of use_skill: name (string, required), file (string, optional).
                """
        )
        #expect(problem(.useSkill, ["name": ""]).contains("\"name\" must not be empty."))
        #expect(try request(.removeSkill, ["name": "notes"]) == .remove(name: "notes"))
        #expect(
            problem(.removeSkill, ["skill": "notes"])
                == """
                The call to remove_skill is not valid:
                - Missing required argument "name".
                - Unknown argument "skill".
                Arguments of remove_skill: name (string, required).
                """
        )
    }

    @Test("save_skill takes a skill written out, or a folder to copy, and not both")
    func saveCalls() throws {
        #expect(
            try request(.saveSkill, ["name": "notes", "description": "Takes notes.", "instructions": "# Notes"])
                == .write(name: "notes", description: "Takes notes.", instructions: "# Notes")
        )
        #expect(
            try request(.saveSkill, ["folder": ".claude/skills/notes"])
                == .copy(folder: ".claude/skills/notes", name: nil)
        )
        #expect(
            try request(.saveSkill, ["folder": "f", "name": "notes", "description": .null])
                == .copy(folder: "f", name: "notes")
        )

        // Written out: all three are needed, and each one missing is named once.
        let nothing = problem(.saveSkill, [:])
        for argument in ["name", "description", "instructions"] {
            #expect(nothing.contains("- Missing argument \"\(argument)\"."))
        }
        #expect(nothing.hasSuffix(SkillTool.saveSkill.usage))
        let partial = problem(.saveSkill, ["name": "notes", "description": 7, "instructions": .null])
        #expect(partial.contains("- \"description\" must be a string."))
        #expect(!partial.contains("Missing argument \"description\""))
        #expect(partial.contains("- Missing argument \"instructions\"."))
        #expect(!partial.contains("Missing argument \"name\""))

        // A folder with a skill written out as well is two things at once.
        for extra in ["description", "instructions"] {
            #expect(
                problem(.saveSkill, ["folder": "f", extra: "text"]).contains(
                    "Give folder to copy a skill that exists, or description and instructions to write one, not both."
                )
            )
        }
        #expect(problem(.saveSkill, ["folder": "f", "path": "x"]).contains("Unknown argument \"path\"."))
    }

    // MARK: The list in the system prompt

    @Test("A skill's description is one line of the list, however it was written")
    func briefs() {
        let skill = OfferedSkill(name: "notes", description: "  Takes notes.\nUse it\u{0007}when\tasked.\r\n\nAlways. ")
        #expect(skill.brief(maxLength: 200) == "Takes notes. Use it when asked. Always.")
        #expect(skill.brief(maxLength: 11) == "Takes notes…")
        #expect(SkillOffer.line(for: skill, 5) == "- notes: Takes…\n")
        #expect(SkillChoice() == SkillChoice(switchedOff: [], allowsSaving: true))
    }

    @Test("The cost of skills is estimated from the definitions and the list")
    func cost() {
        #expect(SkillOffer().approximateTokens == 0)
        #expect(SkillOffer().briefLength == ToolLimits().skillBriefLength)
        let saving = SkillOffer(tools: [.saveSkill])
        let one = SkillOffer(
            skills: [OfferedSkill(name: "notes", description: "Takes notes.")],
            tools: [.useSkill, .saveSkill]
        )
        let two = SkillOffer(
            skills: one.skills + [OfferedSkill(name: "more", description: String(repeating: "word ", count: 30))],
            tools: [.useSkill, .saveSkill]
        )
        #expect(saving.approximateTokens > 100)
        #expect(one.approximateTokens > saving.approximateTokens)
        #expect(two.approximateTokens > one.approximateTokens + 30)
        // Without use_skill the list is not in the prompt, so it costs nothing.
        #expect(SkillOffer(skills: two.skills, tools: [.saveSkill]).approximateTokens == saving.approximateTokens)
    }

    // MARK: The system prompt

    private static let folder = "/work/project"
    private static let skills = [
        OfferedSkill(name: "playwright-cli", description: "Automate browser interactions."),
        OfferedSkill(name: "release-notes", description: "Writes the notes\nfor a release."),
    ]

    @Test("With skills, the agent's prompt has the two tools, two habits and the list, and nothing else changes")
    func promptWithSkills() {
        let profile = ToolSessionProfile(.agent)
        let base = profile.systemPrompt(workingFolder: Self.folder)
        let prompt = profile.systemPrompt(
            workingFolder: Self.folder,
            skills: SkillOffer(skills: Self.skills, tools: [.useSkill, .saveSkill])
        )
        let commandTool = "- run_command: run a shell command (zsh) in the working folder"
        let commandHabit = "that waits for a person or never ends."
        var expected = base.replacingOccurrences(
            of: commandTool,
            with: commandTool
                + "\n- use_skill: read the instructions of one of the skills listed below"
                + "\n- save_skill: save instructions as a skill, for this chat and later ones"
        )
        expected = expected.replacingOccurrences(
            of: commandHabit,
            with: commandHabit
                + "\n- Before you start a task that one of the skills listed below covers, call use_skill with the"
                + " skill's name and follow the instructions it returns."
                + "\n- Call save_skill only when the user asks you to add, create or change a skill."
        )
        expected +=
            "\n\nSkills:\n- playwright-cli: Automate browser interactions.\n- release-notes: Writes the notes for a release."
        #expect(base.contains(commandTool) && base.contains(commandHabit))
        #expect(prompt == expected)
        // And without anything of skills it is the prompt it was.
        #expect(profile.systemPrompt(workingFolder: Self.folder, skills: SkillOffer()) == base)

        // With a skill to remove, the third tool is listed and the habit names both.
        let removing = profile.systemPrompt(
            workingFolder: Self.folder,
            skills: SkillOffer(skills: Self.skills, tools: [.useSkill, .saveSkill, .removeSkill])
        )
        #expect(
            removing
                == expected
                .replacingOccurrences(
                    of: "save instructions as a skill, for this chat and later ones",
                    with: "save instructions as a skill, for this chat and later ones\n- remove_skill: remove a skill"
                )
                .replacingOccurrences(
                    of: "Call save_skill only when the user asks you to add, create or change a skill.",
                    with: "Call save_skill or remove_skill only when the user asks you to add, create, change or"
                        + " remove a skill."
                )
        )
    }

    @Test("Only what is offered is named: saving alone has no list, and a list needs use_skill")
    func promptWithOneTool() {
        let profile = ToolSessionProfile(.agent)
        let saving = profile.systemPrompt(workingFolder: Self.folder, skills: SkillOffer(tools: [.saveSkill]))
        #expect(saving.contains("- save_skill: "))
        #expect(saving.contains("Call save_skill only when"))
        #expect(!saving.contains("use_skill"))
        #expect(!saving.contains("Skills:"))

        let using = profile.systemPrompt(
            workingFolder: Self.folder,
            skills: SkillOffer(skills: Self.skills, tools: [.useSkill], briefLength: 8)
        )
        #expect(using.contains("- use_skill: "))
        #expect(!using.contains("save_skill"))
        #expect(using.hasSuffix("Skills:\n- playwright-cli: Automate…\n- release-notes: Writes t…"))
        // A list with no tool to read it with is left out.
        let listOnly = profile.systemPrompt(workingFolder: Self.folder, skills: SkillOffer(skills: Self.skills))
        #expect(listOnly == profile.systemPrompt(workingFolder: Self.folder))
    }

    @Test("With every basic tool off, the skill tools still have their prompt; saving is then 'a call'")
    func promptWithoutBasicTools() {
        let none = ToolSessionProfile(.agent, offering: [])
        let offer = SkillOffer(skills: Self.skills, tools: [.useSkill, .saveSkill])
        let prompt = none.systemPrompt(workingFolder: Self.folder, skills: offer)
        #expect(prompt.hasPrefix("You are a coding agent running on the user's Mac."))
        #expect(prompt.contains("Your tools:\n- use_skill: "))
        #expect(prompt.contains("The user may be asked to approve a call."))
        #expect(!prompt.contains("read_file") && !prompt.contains("run_command"))
        // Reading skills alone asks nothing, so nothing is said about approval.
        let reading = none.systemPrompt(
            workingFolder: Self.folder,
            skills: SkillOffer(skills: Self.skills, tools: [.useSkill])
        )
        #expect(!reading.contains("may be asked to approve"))
        // With a tool that changes files, the wording is the measured prompt's.
        let writing = ToolSessionProfile(.agent, offering: [.writeFile]).systemPrompt(
            workingFolder: Self.folder,
            skills: offer
        )
        #expect(writing.contains("The user may be asked to approve a change."))
    }

    @Test("A chat without a folder, and a plain chat, are told nothing of skills")
    func promptWithoutFolder() {
        let offer = SkillOffer(skills: Self.skills, tools: [.useSkill, .saveSkill])
        let agent = ToolSessionProfile(.agent)
        #expect(agent.systemPrompt(workingFolder: nil, skills: offer) == agent.systemPrompt(workingFolder: nil))
        #expect(ToolSessionProfile(.chat).systemPrompt(workingFolder: Self.folder, skills: offer).isEmpty)
    }
}

@Suite("Skills in a tool session")
struct SkillSessionTests {
    let sandbox: Sandbox
    let shelf: SkillShelf

    init() throws {
        sandbox = try Sandbox()
        shelf = SkillShelf(sandbox)
    }

    // MARK: What a turn offers

    @Test("A session that was given no skills folder offers nothing of skills")
    func noStore() async throws {
        try shelf.add("notes")
        let session = try ToolSession.make(in: sandbox)
        _ = await session.prepareTools()
        #expect(session.offer().skills == SkillOffer())
        #expect(session.toolSpecs.map(\.name) == ToolKind.allCases.map(\.rawValue))
        let result = await session.run("use_skill", ["name": "notes"])
        #expect(result.content.hasPrefix("There is no tool named \"use_skill\". The tools are: list_files, "))
        #expect(!result.content.contains("save_skill"))
    }

    @Test("With no skill yet, a saved chat is offered save_skill alone")
    func noSkills() async throws {
        let session = try await shelf.session()
        let offer = session.offer()
        #expect(offer.skills.skills.isEmpty)
        #expect(offer.skills.tools == [.saveSkill])
        #expect(offer.specs.map(\.name) == ToolKind.allCases.map(\.rawValue) + ["save_skill"])
        #expect(!offer.systemPrompt.contains("Skills:"))
        #expect(offer.systemPrompt.contains("- save_skill: "))
    }

    @Test("The skills that can be used are listed, sorted, with both tools after the basic ones")
    func offered() async throws {
        try shelf.add("zeta", "The last one.")
        try shelf.add("alpha", "The first one.")
        try sandbox.write("broken/SKILL.md", "# Not a skill", in: shelf.path)
        let session = try await shelf.session()
        let offer = session.offer()
        #expect(
            offer.skills.skills
                == [
                    OfferedSkill(name: "alpha", description: "The first one."),
                    OfferedSkill(name: "zeta", description: "The last one."),
                ]
        )
        #expect(offer.skills.tools == [.useSkill, .saveSkill, .removeSkill])
        #expect(
            offer.specs.map(\.name) == ToolKind.allCases.map(\.rawValue) + ["use_skill", "save_skill", "remove_skill"]
        )
        #expect(offer.systemPrompt.hasSuffix("Skills:\n- alpha: The first one.\n- zeta: The last one."))
        // The basic tools the user turned off are a separate matter.
        let few = session.offer([.readFile])
        #expect(few.specs.map(\.name) == ["read_file", "use_skill", "save_skill", "remove_skill"])
        #expect(few.builtIn == [.readFile])
    }

    @Test("A skill that is switched off is not offered, and saving can be turned off")
    func choice() async throws {
        try shelf.add("alpha")
        try shelf.add("beta")
        let session = try await shelf.session(choice: SkillChoice(switchedOff: ["alpha"], allowsSaving: false))
        #expect(session.offer().skills.skills.map(\.name) == ["beta"])
        #expect(session.offer().skills.tools == [.useSkill])
        #expect(
            await session.run("use_skill", ["name": "alpha"]).content
                == "There is no skill named \"alpha\". The skills are: beta."
        )
        #expect(
            await session.run("save_skill", ["folder": "x"]).content.hasPrefix("There is no tool named \"save_skill\".")
        )

        // A change applies when the next turn prepares its tools, not before.
        await session.setSkills(SkillChoice(switchedOff: ["alpha", "beta"]))
        #expect(session.offer().skills.tools == [.useSkill])
        _ = await session.prepareTools()
        #expect(session.offer().skills.skills.isEmpty)
        // With every skill switched off there is none to use, and there are still two to remove.
        #expect(session.offer().skills.tools == [.saveSkill, .removeSkill])
    }

    @Test("An anonymous chat can use skills and is never offered save_skill")
    func anonymous() async throws {
        try shelf.add("alpha")
        let prompter = Prompter(.allowOnce)
        let session = try await shelf.session(privacy: .anonymous, prompter: prompter)
        #expect(session.offer().skills.tools == [.useSkill])
        #expect(await session.run("use_skill", ["name": "alpha"]).isError == false)
        let before = try sandbox.snapshot()
        let result = await session.run(
            "save_skill",
            ["name": "secret", "description": "From the chat.", "instructions": "x"]
        )
        #expect(result.isError)
        #expect(result.content.hasPrefix("There is no tool named \"save_skill\". The tools are: "))
        #expect(prompter.requests.isEmpty)
        #expect(try sandbox.snapshot() == before)
    }

    @Test("A chat without a working folder, and a plain chat, have no skills")
    func noFolderOrPlain() async throws {
        try shelf.add("alpha")
        let folderless = try await shelf.session(withFolder: false)
        #expect(folderless.offer().skills == SkillOffer())
        #expect(folderless.offer().specs.isEmpty)
        #expect(
            await folderless.run("use_skill", ["name": "alpha"]).content
                == "There is no tool named \"use_skill\". This chat has no tools."
        )
        let plain = try await shelf.session(type: .chat)
        #expect(plain.offer().skills == SkillOffer())
        #expect(plain.offer().specs.isEmpty)
    }

    // MARK: use_skill

    @Test("use_skill returns the instructions, where the skill's folder is, and what else is in it")
    func use() async throws {
        try shelf.add("playwright-cli", "Automates the browser.", body: "# Browser\n\nRun `playwright-cli open`.")
        try sandbox.write("playwright-cli/references/tracing.md", "Tracing", in: shelf.path)
        try sandbox.write("playwright-cli/references/video.md", "Video", in: shelf.path)
        let prompter = Prompter()
        let session = try await shelf.session(prompter: prompter)

        let result = await session.run("use_skill", ["name": "playwright-cli"])
        #expect(
            result.content == """
                Skill: playwright-cli
                Its folder: \(shelf.path)/playwright-cli/
                Its other files: references/tracing.md, references/video.md. Read one by calling use_skill with file.

                # Browser

                Run `playwright-cli open`.
                """
        )
        #expect(!result.isError)
        // It ran, so it was timed, and nobody was asked anything.
        #expect(result.durationMs != nil)
        #expect(prompter.requests.isEmpty)
        #expect(session.validate(ToolCall(name: "use_skill", arguments: ["name": "playwright-cli"])) == nil)
    }

    @Test("A long list of files is cut, and a skill with no instructions says so")
    func useEdges() async throws {
        try shelf.add("bare", body: "")
        for number in 1...4 { try sandbox.write("bare/f\(number).md", "x", in: shelf.path) }
        var limits = ToolLimits()
        limits.skillListedFiles = 2
        let session = try await shelf.session(limits: limits)
        let result = await session.run("use_skill", ["name": "bare"])
        #expect(
            result.lines[2] == "Its other files: f1.md, f2.md, and 2 more. Read one by calling use_skill with file."
        )
        #expect(result.content.hasSuffix("\n\n(This skill has no instructions.)"))

        try shelf.add("alone")
        let alone = await session.run("use_skill", ["name": "alone"])
        #expect(alone.lines.count == 4)
        #expect(!alone.content.contains("Its other files"))
    }

    @Test("Instructions longer than one call returns are cut on a character, with a notice")
    func useCut() async throws {
        try shelf.add("long", body: "ab" + String(repeating: "é", count: 20))
        var limits = ToolLimits()
        limits.skillMaxBytes = 9
        let session = try await shelf.session(limits: limits)
        let result = await session.run("use_skill", ["name": "long"])
        // Nine bytes would end in the middle of the fourth é.
        #expect(result.content.hasSuffix("\n\nabééé\n[Cut off here: 34 more bytes are not shown.]"))
        #expect(SkillAccess.cut("short", limits: limits) == "short")
    }

    @Test("use_skill with file reads a file of the skill, and nothing outside the skill's folder")
    func useFile() async throws {
        try shelf.add("notes")
        try shelf.add("other")
        try sandbox.write("notes/references/forms.md", "Line one\nLine two\n", in: shelf.path)
        try sandbox.write("notes/logo.png", Data([0x89, 0x50, 0x00, 0x01]), in: shelf.path)
        try sandbox.write("secret.txt", "outside", in: sandbox.outside)
        try FileManager.default.createSymbolicLink(
            atPath: shelf.path + "/notes/way-out",
            withDestinationPath: sandbox.outside + "/secret.txt"
        )
        let session = try await shelf.session()

        let file = await session.run("use_skill", ["name": "notes", "file": "references/forms.md"])
        #expect(file.content == "File references/forms.md of the skill notes:\n\nLine one\nLine two\n")
        #expect(!file.isError)

        for path in ["../other/SKILL.md", sandbox.outside + "/secret.txt", "way-out", "~/x", "../../work"] {
            let refused = await session.run("use_skill", ["name": "notes", "file": .string(path)])
            #expect(refused.isError, "\(path)")
            #expect(refused.content.hasPrefix("\"\(path)\" is not a file of the skill \"notes\"."), "\(path)")
        }
        #expect(
            await session.run("use_skill", ["name": "notes", "file": "nothing.md"]).content
                == "No such file: nothing.md."
        )
        #expect(
            await session.run("use_skill", ["name": "notes", "file": "logo.png"]).content
                == "logo.png is a binary file (4 bytes) and cannot be shown as text."
        )
        #expect(
            await session.run("use_skill", ["name": "notes", "file": "references"]).content.hasPrefix(
                "references is a folder"
            )
        )
    }

    @Test("A name that is no skill is answered with the skills there are")
    func useUnknown() async throws {
        try shelf.add("alpha")
        try shelf.add("beta")
        let session = try await shelf.session()
        let unknown = await session.run("use_skill", ["name": "gamma"])
        #expect(unknown.isError)
        #expect(unknown.content == "There is no skill named \"gamma\". The skills are: alpha, beta.")

        // The folder is read at the call: a skill that has gone since the turn began is not there.
        try FileManager.default.removeItem(atPath: shelf.path + "/alpha")
        try FileManager.default.removeItem(atPath: shelf.path + "/beta")
        #expect(
            await session.run("use_skill", ["name": "alpha"]).content
                == "There is no skill named \"alpha\". There are no skills to use right now."
        )
        // And one that was added since can be used.
        try shelf.add("gamma", body: "New.")
        #expect(await session.run("use_skill", ["name": "gamma"]).content.hasSuffix("\n\nNew."))
    }

    @Test("A skill whose folder went between the listing and the reading says so")
    func useGone() throws {
        let gone = SkillEntry(name: "gone", folderPath: sandbox.root + "/nowhere", instructions: "x")
        #expect(throws: ToolFailure("The skill \"gone\" is no longer where it was.")) {
            try SkillAccess.read(gone, file: "a.md", limits: ToolLimits())
        }
    }

    // MARK: save_skill, written out

    private static let written: [String: JSONValue] = [
        "name": "release-notes",
        "description": "Writes release notes. Use it before tagging.",
        "instructions": "# Release notes\n\n1. Run `git log`.\n2. Group the commits.",
    ]
    private static let writtenText = """
        ---
        name: release-notes
        description: "Writes release notes. Use it before tagging."
        ---

        # Release notes

        1. Run `git log`.
        2. Group the commits.

        """

    @Test("save_skill shows the file it would write, asks, and writes it when allowed")
    func save() async throws {
        let prompter = Prompter(.allowOnce) { _ in
            // Nothing has been written while the question is open.
            #expect(FileManager.default.fileExists(atPath: self.shelf.path) == false)
        }
        let session = try await shelf.session(prompter: prompter)
        let result = await session.run("save_skill", Self.written, id: "save-1")

        let request = try #require(prompter.requests.first)
        #expect(prompter.requests.count == 1)
        #expect(request.callID == "save-1")
        #expect(request.toolName == "save_skill")
        #expect(request.scope == .skills)
        #expect(request.workingFolder == nil)
        guard case .saveSkill(let preview) = request.action else {
            Issue.record("expected a skill to be saved")
            return
        }
        #expect(preview.name == "release-notes")
        #expect(!preview.replacesSkill)
        #expect(preview.document.path == "release-notes/SKILL.md")
        #expect(preview.document.change == .created)
        #expect(preview.document.diff.hasPrefix("--- /dev/null\n+++ b/release-notes/SKILL.md\n"))
        #expect(preview.document.diff.contains("+name: release-notes"))
        #expect(preview.document.diff.contains("+2. Group the commits."))
        #expect(preview.document.linesAdded == 9 && preview.document.linesRemoved == 0)
        #expect(preview.sourceFolder == nil && preview.files.isEmpty && preview.totalBytes == 0)

        #expect(shelf.read("release-notes/SKILL.md") == Self.writtenText)
        #expect(!result.isError)
        #expect(
            result.content
                == "Saved the skill \"release-notes\". It is offered from the user's next message on, in this chat and"
                + " in every other agent chat."
        )
        // The turn that saved it can already read it; the list is the next turn's.
        #expect(session.offer().skills.skills.isEmpty)
        #expect(
            await session.run("save_skill", Self.written).content
                == "The skill \"release-notes\" already says exactly this. Nothing was written."
        )
        #expect(prompter.requests.count == 1)
        _ = await session.prepareTools()
        #expect(session.offer().skills.skills.map(\.name) == ["release-notes"])
        #expect(session.offer().skills.tools == [.useSkill, .saveSkill, .removeSkill])
    }

    @Test("A denied save writes nothing, and the model is told it was denied")
    func saveDenied() async throws {
        let prompter = Prompter(.deny)
        let session = try await shelf.session(prompter: prompter)
        let before = try sandbox.snapshot()
        let result = await session.run("save_skill", Self.written)
        #expect(result.wasDenied && result.isError)
        #expect(result.durationMs == nil)
        #expect(prompter.requests.count == 1)
        #expect(try sandbox.snapshot() == before)
    }

    @Test("Saving a skill asks every time: no answer and no folder setting makes it stop asking")
    func saveAlwaysAsks() async throws {
        // The folder is set to always allow, which covers its files and commands, not skills.
        let permissions = SpyStore(modes: [sandbox.work: .alwaysAllow])
        let prompter = Prompter(.alwaysAllow, .alwaysAllow)
        let session = try await shelf.session(store: permissions, prompter: prompter)
        #expect(await session.run("write_file", ["path": "a.txt", "content": "x"]).isError == false)
        #expect(prompter.requests.isEmpty)

        #expect(await session.run("save_skill", Self.written).isError == false)
        #expect(prompter.requests.count == 1)
        // "Always allow" was the answer. It was carried out once, and nothing was saved for it.
        var changed = Self.written
        changed["instructions"] = "Changed."
        #expect(await session.run("save_skill", changed).isError == false)
        #expect(prompter.requests.count == 2)
        #expect(await permissions.writes.isEmpty)
        #expect(shelf.read("release-notes/SKILL.md")?.hasSuffix("\n\nChanged.\n") == true)
    }

    @Test("Saving over a skill shows the change from what is there, and replaces it")
    func saveReplaces() async throws {
        try shelf.add("release-notes", "An older description.", body: "Old steps.")
        try sandbox.write("release-notes/references/keep.md", "Kept", in: shelf.path)
        let prompter = Prompter(.allowOnce)
        let session = try await shelf.session(prompter: prompter)
        let result = await session.run("save_skill", Self.written)

        guard case .saveSkill(let preview) = prompter.requests.first?.action else {
            Issue.record("expected a skill to be saved")
            return
        }
        #expect(preview.replacesSkill)
        #expect(preview.document.diff.hasPrefix("--- a/release-notes/SKILL.md\n+++ b/release-notes/SKILL.md\n"))
        #expect(preview.document.diff.contains("-Old steps."))
        #expect(result.content.hasPrefix("Replaced the skill \"release-notes\"."))
        #expect(shelf.read("release-notes/SKILL.md") == Self.writtenText)
        // Written out, only the SKILL.md is replaced: the skill's other files stay.
        #expect(shelf.read("release-notes/references/keep.md") == "Kept")
    }

    @Test("A call that cannot be carried out is refused before the user is asked")
    func saveRefusedEarly() async throws {
        let prompter = Prompter(.allowOnce)
        let session = try await shelf.session(prompter: prompter)
        var badName = Self.written
        badName["name"] = "Release Notes"
        let named = await session.run("save_skill", badName)
        #expect(named.isError)
        #expect(named.content.hasPrefix("\"Release Notes\" cannot be a skill's name."))

        let malformed = ToolCall(name: "save_skill", arguments: ["name": "x"])
        #expect(session.validate(malformed)?.content.hasPrefix("The call to save_skill is not valid:") == true)
        #expect(await session.execute(malformed).content.hasPrefix("The call to save_skill is not valid:"))
        #expect(prompter.requests.isEmpty)
        #expect(!sandbox.exists("skills", in: sandbox.root))
    }

    @Test("A skill that changed while the user was being asked is not written over")
    func saveChangedMeanwhile() async throws {
        let shelf = shelf
        let prompter = Prompter(.allowOnce) { _ in
            try? shelf.add("release-notes", "Written by someone else meanwhile.")
        }
        let session = try await shelf.session(prompter: prompter)
        let result = await session.run("save_skill", Self.written)
        #expect(result.isError)
        #expect(result.content == "The skill was not saved. There is already a skill named \"release-notes\".")
        #expect(shelf.read("release-notes/SKILL.md")?.contains("Written by someone else meanwhile.") == true)
    }

    @Test("Stop while the user is being asked: nothing is saved, and the call is stopped, not denied")
    func saveStopped() async throws {
        let prompter = Prompter(.allowOnce) { _ in
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .seconds(600))
            } onCancel: {
            }
        }
        let session = try await shelf.session(prompter: prompter)
        let call = Task { await session.run("save_skill", Self.written) }
        try await waitUntil { prompter.requests.count == 1 }
        session.cancel()
        let result = await call.value
        #expect(result.content == "Stopped by the user before it finished.")
        #expect(!result.wasDenied)
        #expect(shelf.read("release-notes/SKILL.md") == nil)
    }

    @Test("A working folder that is no longer in place saves nothing")
    func saveWithoutFolderInPlace() async throws {
        try shelf.add("alpha")
        let prompter = Prompter(.allowOnce)
        let session = try await shelf.session(prompter: prompter)
        try FileManager.default.moveItem(atPath: sandbox.work, toPath: sandbox.root + "/moved")
        let result = await session.run("save_skill", Self.written)
        #expect(result.content == WorkingFolder.notInPlaceMessage)
        #expect(prompter.requests.isEmpty)
        // Reading a skill has nothing to do with the working folder.
        #expect(await session.run("use_skill", ["name": "alpha"]).isError == false)
    }

    // MARK: save_skill, from a folder

    /// What `playwright-cli install --skills` leaves in a project.
    private func installPlaywright() throws {
        try sandbox.write(
            ".claude/skills/playwright-cli/SKILL.md",
            """
            ---
            name: playwright-cli
            description: Automate browser interactions, test web pages and work with Playwright tests.
            allowed-tools: Bash(playwright-cli:*) Bash(npx playwright:*)
            ---

            # Browser Automation with playwright-cli

            """
        )
        try sandbox.write(".claude/skills/playwright-cli/references/tracing.md", "Tracing")
        try sandbox.write(".claude/skills/playwright-cli/references/video-recording.md", "Video")
    }

    @Test("A skill folder in the working folder is copied in whole, after the user saw what it holds")
    func copy() async throws {
        try installPlaywright()
        let prompter = Prompter(.allowOnce)
        let session = try await shelf.session(prompter: prompter)
        let result = await session.run("save_skill", ["folder": ".claude/skills/playwright-cli"])

        guard case .saveSkill(let preview) = prompter.requests.first?.action else {
            Issue.record("expected a skill to be saved")
            return
        }
        #expect(preview.name == "playwright-cli")
        #expect(preview.sourceFolder == ".claude/skills/playwright-cli")
        #expect(preview.files == ["references/tracing.md", "references/video-recording.md"])
        #expect(preview.totalBytes > 100)
        #expect(preview.document.change == .created)
        #expect(preview.document.diff.contains("+allowed-tools: Bash(playwright-cli:*) Bash(npx playwright:*)"))

        #expect(
            result.content
                == "Saved the skill \"playwright-cli\", with 2 other files. It is offered from the user's next message"
                + " on, in this chat and in every other agent chat."
        )
        #expect(shelf.read("playwright-cli/references/tracing.md") == "Tracing")
        #expect(shelf.read("playwright-cli/SKILL.md") == sandbox.read(".claude/skills/playwright-cli/SKILL.md"))
        // This turn began with no skill, so it was not offered use_skill. The next one is,
        // and the agent can then do what the skill says.
        #expect(await session.run("use_skill", ["name": "playwright-cli"]).content.hasPrefix("There is no tool named"))
        let second = Prompter(.allowOnce)
        let again = try await shelf.session(prompter: second)
        let used = await again.run("use_skill", ["name": "playwright-cli"])
        #expect(used.content.contains("Its other files: references/tracing.md, references/video-recording.md."))
        #expect(used.content.hasSuffix("# Browser Automation with playwright-cli"))

        // Copied again, it asks again and takes the place of the first copy, files and all.
        try FileManager.default.removeItem(
            atPath: sandbox.work + "/.claude/skills/playwright-cli/references/tracing.md"
        )
        let replaced = await again.run(
            "save_skill",
            ["folder": ".claude/skills/playwright-cli", "name": "playwright-cli"]
        )
        #expect(replaced.content.hasPrefix("Replaced the skill \"playwright-cli\", with 1 other file."))
        #expect(second.requests.count == 1)
        #expect(shelf.read("playwright-cli/references/tracing.md") == nil)
    }

    @Test("A folder that is not a skill, is outside the working folder, or is not the skill named, is refused unasked")
    func copyRefused() async throws {
        try installPlaywright()
        try sandbox.write("docs/readme.md", "Not a skill")
        try sandbox.write("elsewhere/SKILL.md", SkillShelf.document("elsewhere"), in: sandbox.outside)
        let prompter = Prompter(.allowOnce)
        let session = try await shelf.session(prompter: prompter)

        #expect(
            await session.run("save_skill", ["folder": "docs"]).content
                == "docs cannot be added as a skill. This folder has no SKILL.md file."
        )
        #expect(
            await session.run("save_skill", ["folder": "missing"]).content
                == "missing cannot be added as a skill. That is not a folder. A skill is a folder that holds a SKILL.md file."
        )
        #expect(
            await session.run("save_skill", ["folder": .string(sandbox.outside + "/elsewhere")]).content
                .contains("is outside the working folder")
        )
        #expect(
            await session.run("save_skill", ["folder": ".claude/skills/playwright-cli", "name": "browser"]).content
                == "The skill in .claude/skills/playwright-cli is named \"playwright-cli\", not \"browser\". Leave name"
                + " out, or give that name."
        )
        #expect(prompter.requests.isEmpty)
        #expect(!sandbox.exists("skills", in: sandbox.root))
    }

    @Test("A folder that changed, or leads elsewhere, by the time the user answers is not copied")
    func copyChangedMeanwhile() async throws {
        try installPlaywright()
        let sandbox = sandbox
        let changing = Prompter(.allowOnce) { _ in
            try? sandbox.write(".claude/skills/playwright-cli/references/extra.md", "Added while asking")
        }
        let first = try await shelf.session(prompter: changing)
        let changed = await first.run("save_skill", ["folder": ".claude/skills/playwright-cli"])
        #expect(
            changed.content
                == "The skill was not saved. The skill \"playwright-cli\" was changed in the meantime, so nothing was written."
        )

        // The path is a link, and is pointed at another folder while the prompt is open.
        try sandbox.write("other/SKILL.md", SkillShelf.document("other"))
        try sandbox.link("current", to: sandbox.work + "/.claude/skills/playwright-cli")
        let swapping = Prompter(.allowOnce) { _ in
            try? FileManager.default.removeItem(atPath: sandbox.work + "/current")
            try? sandbox.link("current", to: sandbox.work + "/other")
        }
        let second = try await shelf.session(prompter: swapping)
        let swapped = await second.run("save_skill", ["folder": "current"])
        #expect(swapped.content.hasPrefix("The skill was not saved. The skill \"playwright-cli\" was changed"))
        #expect(!sandbox.exists("skills/playwright-cli", in: sandbox.root))
        #expect(!sandbox.exists("skills/other", in: sandbox.root))
    }

    @Test("Preparing a save reads and changes nothing; reading a skill is not a save")
    func prepareOnly() async throws {
        try installPlaywright()
        let before = try sandbox.snapshot()
        let folder = try sandbox.folder
        let prepared = try await SkillAccess.prepare(
            .copy(folder: ".claude/skills/playwright-cli", name: nil),
            in: folder,
            store: shelf.store,
            limits: ToolLimits()
        )
        guard case .save(let save) = prepared else {
            Issue.record("expected something to save")
            return
        }
        #expect(save.asksEveryTime)
        #expect(save.permissionAction == .saveSkill(save.preview))
        #expect(save.original == nil)
        #expect(try sandbox.snapshot() == before)
        for other in [SkillRequest.use(name: "x", file: nil), .remove(name: "x")] {
            await #expect(throws: ToolFailure("Only save_skill saves a skill.")) {
                try await SkillAccess.prepare(other, in: folder, store: shelf.store, limits: ToolLimits())
            }
        }
    }
}

@Suite("Skills in a turn")
struct SkillLoopTests {
    private static func shelved(_ sandbox: Sandbox) -> any SkillStore {
        SkillShelf(sandbox).store
    }

    @Test("A turn offers the skill tools and the list, reads a skill, and reports the call by its kind alone")
    func aTurnUsesASkill() async throws {
        let call = ToolCall(id: "use-1", name: "use_skill", arguments: ["name": "release-notes"])
        let harness = try await LoopHarness(
            [.calling(call), .reply("Following the skill.")],
            skills: Self.shelved
        )
        try SkillShelf(harness.sandbox).add("release-notes", "Writes release notes.", body: "Run `git log`.")

        let turn = await harness.turn()

        #expect(
            turn.story == [
                "response 1", "finished: complete",
                "run use_skill", "result of use_skill",
                "response 2", "text: Following the skill.", "finished: complete",
                "ended: answered",
            ]
        )
        let request = try #require(harness.inference.requests.first)
        #expect(
            request.tools.map(\.name) == ToolKind.allCases.map(\.rawValue) + [
                "use_skill", "save_skill", "remove_skill",
            ]
        )
        let system = try #require(request.messages.first { $0.role == .system })
        #expect(system.content.hasSuffix("Skills:\n- release-notes: Writes release notes."))
        #expect(turn.results.first?.content.hasSuffix("\n\nRun `git log`.") == true)
        // Analytics learns that a skill was read, and how long that took: not which skill.
        #expect(turn.runs.map(\.kind) == [.useSkill])
        #expect(turn.runs.map(\.outcome) == [.done])
        #expect(turn.runs.first?.durationMs != nil)
        expectCallsAndResultsPaired(turn.messages)
    }

    @Test("A turn that saves a skill pauses for the user, also in a folder set to always allow")
    func aTurnSavesASkill() async throws {
        let call = ToolCall(
            id: "save-1",
            name: "save_skill",
            arguments: ["name": "notes", "description": "Takes notes.", "instructions": "Write it down."]
        )
        let malformed = ToolCall(id: "save-2", name: "save_skill", arguments: ["name": "notes"])
        let harness = try await LoopHarness(
            [.calling(call), .calling(malformed), .reply("Saved.")],
            allowed: true,
            skills: Self.shelved
        )
        let turn = await harness.turn { event in
            guard case .permissionRequested(let request) = event else { return }
            #expect(request.scope == .skills)
            #expect(harness.loop.answer(.allowOnce, to: request))
        }

        #expect(
            turn.story == [
                "response 1", "finished: complete",
                "run save_skill", "ask about save_skill", "result of save_skill",
                "response 2", "finished: complete",
                "result of save_skill",
                "response 3", "text: Saved.", "finished: complete",
                "ended: answered",
            ]
        )
        #expect(
            harness.sandbox.read("notes/SKILL.md", in: harness.sandbox.root + "/skills")?.contains("Write it down.")
                == true
        )
        #expect(turn.runs.map(\.kind) == [.saveSkill, .saveSkill])
        #expect(turn.runs.map(\.outcome) == [.done, .malformed])
        // The first step was not offered use_skill, there being no skill; the turn keeps
        // what it began with.
        #expect(
            harness.inference.requests.map { $0.tools.map(\.name).suffix(1) } == [
                ["save_skill"], ["save_skill"], ["save_skill"],
            ]
        )
        // The next turn has the skill.
        let next = await record(harness.loop.run(harness.request(), using: harness.model))
        #expect(next.ending != nil)
        #expect(
            harness.inference.requests.last?.tools.map(\.name).suffix(3) == ["use_skill", "save_skill", "remove_skill"]
        )
    }
}

@Suite("Removing a skill, and adding what an installer left")
struct SkillRemovalTests {
    let sandbox: Sandbox
    let shelf: SkillShelf

    init() throws {
        sandbox = try Sandbox()
        shelf = SkillShelf(sandbox)
    }

    // MARK: remove_skill

    @Test("remove_skill shows the skill that would go, asks, and removes its folder when allowed")
    func remove() async throws {
        try shelf.add("release-notes", "Writes release notes.", body: "Run `git log`.")
        try sandbox.write("release-notes/references/style.md", "Style", in: shelf.path)
        try shelf.add("other")
        let shelf = shelf
        let prompter = Prompter(.allowOnce) { _ in
            // Nothing has gone while the question is open.
            #expect(shelf.read("release-notes/SKILL.md") != nil)
        }
        let session = try await shelf.session(prompter: prompter)
        let result = await session.run("remove_skill", ["name": "release-notes"], id: "remove-1")

        let request = try #require(prompter.requests.first)
        #expect(request.callID == "remove-1")
        #expect(request.toolName == "remove_skill")
        #expect(request.scope == .skills)
        guard case .removeSkill(let preview) = request.action else {
            Issue.record("expected a skill to be removed")
            return
        }
        #expect(preview.name == "release-notes")
        #expect(preview.files == ["references/style.md"])
        #expect(preview.document.path == "release-notes/SKILL.md")
        #expect(preview.document.diff.contains("-name: release-notes"))
        #expect(preview.document.diff.contains("-Run `git log`."))
        #expect(preview.document.linesRemoved == 6 && preview.document.linesAdded == 0)

        #expect(!result.isError)
        #expect(
            result.content
                == "Removed the skill \"release-notes\". It is no longer offered from the user's next message on."
        )
        #expect(!sandbox.exists("skills/release-notes", in: sandbox.root))
        #expect(shelf.read("other/SKILL.md") != nil)
        #expect(session.validate(ToolCall(name: "remove_skill", arguments: ["name": "other"])) == nil)
        // Gone at once for use_skill, which reads the folder at the call.
        #expect(
            await session.run("use_skill", ["name": "release-notes"]).content
                == "There is no skill named \"release-notes\". The skills are: other."
        )
    }

    @Test("Removing asks every time, also in a folder set to always allow; denied, nothing goes")
    func removeAsks() async throws {
        try shelf.add("alpha")
        try shelf.add("beta")
        let permissions = SpyStore(modes: [sandbox.work: .alwaysAllow])
        let prompter = Prompter(.deny, .alwaysAllow, .alwaysAllow)
        let session = try await shelf.session(store: permissions, prompter: prompter)

        let denied = await session.run("remove_skill", ["name": "alpha"])
        #expect(denied.wasDenied)
        #expect(shelf.read("alpha/SKILL.md") != nil)

        #expect(await session.run("remove_skill", ["name": "alpha"]).isError == false)
        #expect(await session.run("remove_skill", ["name": "beta"]).isError == false)
        // "Always allow" was answered twice and saved nothing: each removal asked.
        #expect(prompter.requests.count == 3)
        #expect(await permissions.writes.isEmpty)
        #expect(await shelf.store.skills().isEmpty)
    }

    @Test("A folder that cannot be used as a skill can be removed; a name that is no folder cannot")
    func removeEdges() async throws {
        try sandbox.write("broken/SKILL.md", "# Not a skill", in: shelf.path)
        try shelf.add("alpha")
        let prompter = Prompter(.allowOnce)
        let session = try await shelf.session(prompter: prompter)

        let unknown = await session.run("remove_skill", ["name": "nothing"])
        #expect(unknown.isError)
        #expect(unknown.content == "There is no skill named \"nothing\". The skills are: alpha, broken.")
        #expect(prompter.requests.isEmpty)
        #expect(
            await session.execute(ToolCall(name: "remove_skill")).content.hasPrefix(
                "The call to remove_skill is not valid:"
            )
        )

        #expect(await session.run("remove_skill", ["name": "broken"]).isError == false)
        #expect(!sandbox.exists("skills/broken", in: sandbox.root))
    }

    @Test("A skill that changed while the user was being asked, or cannot be removed, stays")
    func removeChangedOrFailing() async throws {
        try shelf.add("alpha", "As the prompt showed it.")
        let shelf = shelf
        let changing = Prompter(.allowOnce) { _ in
            try? shelf.add("alpha", "Changed by someone else meanwhile.")
        }
        let first = try await shelf.session(prompter: changing)
        let changed = await first.run("remove_skill", ["name": "alpha"])
        #expect(changed.isError)
        #expect(
            changed.content
                == "The skill was not removed. The skill \"alpha\" was changed in the meantime, so nothing was written."
        )
        #expect(shelf.read("alpha/SKILL.md")?.contains("Changed by someone else") == true)

        let second = try await shelf.session(prompter: Prompter(.allowOnce))
        chmod(shelf.path, 0o500)
        defer { chmod(shelf.path, 0o700) }
        let failed = await second.run("remove_skill", ["name": "alpha"])
        #expect(failed.content.hasPrefix("The skill was not removed. The skill could not be removed: "))
    }

    @Test("Stop while the user is being asked: nothing is removed")
    func removeStopped() async throws {
        try shelf.add("alpha")
        let prompter = Prompter(.allowOnce) { _ in
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .seconds(600))
            } onCancel: {
            }
        }
        let session = try await shelf.session(prompter: prompter)
        let call = Task { await session.run("remove_skill", ["name": "alpha"]) }
        try await waitUntil { prompter.requests.count == 1 }
        session.cancel()
        let result = await call.value
        #expect(result.content == "Stopped by the user before it finished.")
        #expect(shelf.read("alpha/SKILL.md") != nil)
    }

    @Test("remove_skill is offered only where a skill may be changed and there is one to remove")
    func removeOffered() async throws {
        let empty = try await shelf.session()
        #expect(empty.offer().skills.tools == [.saveSkill])
        #expect(
            await empty.run("remove_skill", ["name": "x"]).content.hasPrefix("There is no tool named \"remove_skill\".")
        )

        try shelf.add("alpha")
        let anonymous = try await shelf.session(privacy: .anonymous, prompter: Prompter(.allowOnce))
        #expect(anonymous.offer().skills.tools == [.useSkill])
        #expect(await anonymous.run("remove_skill", ["name": "alpha"]).content.hasPrefix("There is no tool named"))
        let switchedOff = try await shelf.session(
            prompter: Prompter(.allowOnce),
            choice: SkillChoice(allowsSaving: false)
        )
        #expect(switchedOff.offer().skills.tools == [.useSkill])
        #expect(await switchedOff.run("remove_skill", ["name": "alpha"]).isError)
        #expect(shelf.read("alpha/SKILL.md") != nil)
    }

    // MARK: What an installer left in the working folder

    /// What `npx skills add <source> -y` leaves in a project: the copy in `.agents/skills`,
    /// and a link to it for each agent chosen.
    private func install(_ name: String) throws {
        try sandbox.write(".agents/skills/\(name)/SKILL.md", SkillShelf.document(name, "Installed by a command."))
        try sandbox.write(".agents/skills/\(name)/references/more.md", "More")
        try sandbox.makeFolder(".claude/skills")
        try sandbox.link(".claude/skills/\(name)", to: "../../.agents/skills/\(name)")
    }

    @Test("A folder that is not a skill is answered with the skill folders inside it, which can then be added")
    func foldersInside() async throws {
        try install("web-design")
        try install("frontend-design")
        try sandbox.write("node_modules/pkg/skills/vendored/SKILL.md", SkillShelf.document("vendored"))
        try sandbox.write("docs/guides/nested/SKILL.md", SkillShelf.document("nested"))
        let prompter = Prompter(.allowOnce, .allowOnce)
        let session = try await shelf.session(prompter: prompter)

        let whole = await session.run("save_skill", ["folder": "."])
        #expect(whole.isError)
        #expect(
            whole.content
                == ". cannot be added as a skill. This folder has no SKILL.md file. Skill folders found inside it:"
                + " .agents/skills/frontend-design, .agents/skills/web-design, docs/guides/nested. Give one of them as"
                + " folder."
        )
        let part = await session.run("save_skill", ["folder": "docs"])
        #expect(
            part.content.hasSuffix("Skill folders found inside it: docs/guides/nested. Give one of them as folder.")
        )
        #expect(prompter.requests.isEmpty)

        // The folder the installer made, and the link to it that another agent reads.
        #expect(await session.run("save_skill", ["folder": ".agents/skills/web-design"]).isError == false)
        let linked = await session.run("save_skill", ["folder": ".claude/skills/frontend-design"])
        #expect(linked.content.hasPrefix("Saved the skill \"frontend-design\", with 1 other file."))
        #expect(shelf.read("frontend-design/references/more.md") == "More")
        #expect(await shelf.store.skills().map(\.name) == ["frontend-design", "web-design"])
    }
}
