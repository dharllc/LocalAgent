import AppCore
import Foundation
import Inference
import Testing

@testable import AgentTools
@testable import AppUI

extension ToolCall {
    static func useSkill(_ name: String, file: String? = nil, id: String = "use-1") -> ToolCall {
        var arguments: [String: JSONValue] = ["name": .string(name)]
        if let file { arguments["file"] = .string(file) }
        return ToolCall(id: id, name: "use_skill", arguments: arguments)
    }

    static func saveSkill(_ name: String, _ description: String, _ instructions: String, id: String = "save-1")
        -> ToolCall
    {
        ToolCall(
            id: id,
            name: "save_skill",
            arguments: [
                "name": .string(name), "description": .string(description), "instructions": .string(instructions),
            ]
        )
    }
}

/// What the rows and the prompts of the three skill tools say.
@MainActor
@Suite("Skill rows and the prompt for saving a skill", .hangBackstop)
struct SkillDisplayTests {
    @Test("A row names the skill, and the file or the folder when there is one")
    func rows() {
        let cases: [(ToolCall, title: String, target: String, symbol: String)] = [
            (.useSkill("release-notes"), "Use skill", "release-notes", "book.closed"),
            (
                .useSkill("notes", file: "references/forms.md"), "Use skill", "notes: references/forms.md",
                "book.closed"
            ),
            (.saveSkill("notes", "Takes notes.", "Write it down."), "Save skill", "notes", "square.and.arrow.down"),
            (
                ToolCall(name: "save_skill", arguments: ["folder": ".claude/skills/x"]), "Save skill",
                ".claude/skills/x", "square.and.arrow.down"
            ),
            (ToolCall(name: "remove_skill", arguments: ["name": "notes"]), "Remove skill", "notes", "trash"),
            (ToolCall(name: "use_skill"), "Use skill", "", "book.closed"),
        ]
        for (call, title, target, symbol) in cases {
            let row = ToolCallViewModel(call, isLive: true)
            #expect(row.name == call.name)
            #expect(row.title == title)
            #expect(row.target == target)
            #expect(row.symbolName == symbol)
        }
        // The arguments are listed with the name first.
        let save = ToolCallViewModel(.saveSkill("notes", "Takes notes.", "Write it down."), isLive: true)
        #expect(save.arguments.map(\.name) == ["name", "description", "instructions"])
    }

    @Test("A skill counts as used once its instructions were read")
    func used() {
        let read = ToolCallViewModel(.useSkill("notes"), isLive: true)
        #expect(read.skillUsed == nil)
        read.finish(with: ToolResult(callID: "use-1", toolName: "use_skill", content: "Skill: notes"))
        #expect(read.skillUsed == "notes")

        let unknown = ToolCallViewModel(.useSkill("nothing"), isLive: true)
        unknown.finish(
            with: ToolResult(callID: "use-1", toolName: "use_skill", content: "There is no skill", isError: true)
        )
        #expect(unknown.skillUsed == nil)

        let saved = ToolCallViewModel(.saveSkill("notes", "d", "i"), isLive: true)
        saved.finish(with: ToolResult(callID: "save-1", toolName: "save_skill", content: "Saved"))
        #expect(saved.skillUsed == nil)

        // A server's tool that happens to be called use_skill is not the app's.
        var served = ToolCall.useSkill("notes")
        served.server = ToolCallServer(serverID: UUID(), serverName: "Other", toolName: "use_skill", toolTitle: nil)
        let other = ToolCallViewModel(served, isLive: true)
        other.finish(with: ToolResult(callID: "use-1", toolName: "use_skill", content: "ok"))
        #expect(other.skillUsed == nil)
        #expect(other.symbolName == "puzzlepiece.extension")
        #expect(other.title == other.name, "A server's tool has the name its server gave it")
    }

    private func request(_ preview: SkillSavePreview) -> PermissionRequest {
        PermissionRequest(callID: "save-1", toolName: "save_skill", scope: .skills, action: .saveSkill(preview))
    }

    private func document(_ change: ChangedFile.Change, added: Int = 6, removed: Int = 0) -> FileChangePreview {
        FileChangePreview(
            path: "notes/SKILL.md",
            change: change,
            diff: "--- /dev/null\n+++ b/notes/SKILL.md\n@@ -0,0 +1,2 @@\n+---\n+name: notes",
            linesAdded: added,
            linesRemoved: removed,
            isDiffTruncated: false
        )
    }

    @Test("The prompt for a skill shows its file, has no Always Allow, and says what saving brings about")
    func promptForAWrittenSkill() {
        let prompt = PermissionPromptContent(
            request(
                SkillSavePreview(
                    name: "notes",
                    document: document(.created),
                    sourceFolder: nil,
                    files: [],
                    totalBytes: 0
                )
            )
        )
        #expect(prompt.title == "Add this skill?")
        #expect(prompt.subject == "notes")
        #expect(prompt.summary == "+6 −0 lines")
        #expect(prompt.scope == .skills)
        #expect(prompt.workingFolder == nil)
        #expect(prompt.serverName == nil)
        // Saving a skill is asked about every time.
        #expect(prompt.alwaysAllowLabel == nil)
        #expect(prompt.alwaysAllowExplanation.isEmpty)
        #expect(prompt.caution == PermissionPromptContent.skillCaution)
        #expect(prompt.copiedFiles.isEmpty)
        guard case .diff(let lines, let isTruncated) = prompt.detail else {
            Issue.record("a skill shows the diff of its SKILL.md")
            return
        }
        #expect(lines.count == 5 && !isTruncated)

        let replaced = PermissionPromptContent(
            request(
                SkillSavePreview(
                    name: "notes",
                    document: document(.modified, added: 1, removed: 2),
                    sourceFolder: nil,
                    files: [],
                    totalBytes: 0
                )
            ),
            privacyMode: .anonymous
        )
        #expect(replaced.title == "Replace this skill?")
        #expect(replaced.summary == "+1 −2 lines")
    }

    @Test("A skill copied from a folder says where from and what comes with it")
    func promptForACopiedSkill() {
        func summary(_ files: [String]) -> PermissionPromptContent {
            PermissionPromptContent(
                request(
                    SkillSavePreview(
                        name: "playwright-cli",
                        document: document(.created),
                        sourceFolder: ".claude/skills/playwright-cli",
                        files: files,
                        totalBytes: 4_096
                    )
                )
            )
        }
        #expect(summary([]).summary == "+6 −0 lines in SKILL.md · copied from .claude/skills/playwright-cli")
        #expect(summary(["a.md"]).summary.hasSuffix("copied from .claude/skills/playwright-cli with 1 other file"))
        let two = summary(["references/a.md", "references/b.md"])
        #expect(two.summary.hasSuffix("with 2 other files"))
        #expect(two.copiedFiles == ["references/a.md", "references/b.md"])
        #expect(two.subject == "playwright-cli")
    }

    @Test("The prompt for removing a skill shows what goes, has no Always Allow, and says it cannot be undone")
    func promptForARemoval() {
        func prompt(lines: Int, files: [String]) -> PermissionPromptContent {
            PermissionPromptContent(
                PermissionRequest(
                    callID: "remove-1",
                    toolName: "remove_skill",
                    scope: .skills,
                    action: .removeSkill(
                        SkillRemovalPreview(
                            name: "notes",
                            document: document(.modified, added: 0, removed: lines),
                            files: files
                        )
                    )
                )
            )
        }
        let alone = prompt(lines: 1, files: [])
        #expect(alone.title == "Remove this skill?")
        #expect(alone.subject == "notes")
        #expect(alone.summary == "−1 line of SKILL.md")
        #expect(alone.alwaysAllowLabel == nil)
        #expect(alone.alwaysAllowExplanation.isEmpty)
        #expect(alone.caution == PermissionPromptContent.skillRemovalCaution)
        #expect(alone.copiedFiles.isEmpty)
        guard case .diff = alone.detail else {
            Issue.record("a removal shows the skill's file")
            return
        }
        #expect(prompt(lines: 6, files: ["a.md"]).summary == "−6 lines of SKILL.md and 1 other file")
        let several = prompt(lines: 6, files: ["a.md", "b.md"])
        #expect(several.summary == "−6 lines of SKILL.md and 2 other files")
        #expect(several.copiedFiles == ["a.md", "b.md"])
    }

    @Test("The other prompts are as they were: their own Always Allow, and nothing copied")
    func otherPrompts() {
        let command = PermissionPromptContent(
            PermissionRequest(
                callID: "c",
                toolName: "run_command",
                workingFolder: "/work",
                action: .runCommand(command: "make", timeLimitSeconds: 120)
            )
        )
        #expect(command.alwaysAllowLabel == "Always Allow in This Folder")
        #expect(command.copiedFiles.isEmpty && command.caution == nil)
        let file = PermissionPromptContent(
            PermissionRequest(
                callID: "c",
                toolName: "write_file",
                workingFolder: "/work",
                action: .changeFile(document(.created))
            )
        )
        #expect(file.copiedFiles.isEmpty && file.caution == nil)
    }
}

/// Skills in an agent chat, through the real tool loop and the real skills folder store.
@MainActor
@Suite("Skills in an agent chat", .hangBackstop)
struct SkillChatTests {
    @Test("A plain chat, a chat without a folder, and an app without a skills folder show no skills")
    func noSkills() async throws {
        let without = try await ToolChat()
        // An app that was given no skills folder shows nothing of skills.
        #expect(!without.chat.showsSkills)
        #expect(!without.harness.session.makeSettings().showsSkills)
        #expect(!without.harness.skills.isAvailable)
        #expect(without.chat.skillRows.isEmpty)
        #expect(without.chat.skillsLabel == "No Skills")
        #expect(without.chat.skillsNotice == nil)
        #expect(without.chat.usedSkillNames.isEmpty)

        let harness = Harness(models: [.tools, .primary], engine: ScriptedEngine())
        let (plain, _) = await harness.makeChat()
        #expect(!plain.showsSkills)
        #expect(plain.skillRows.isEmpty)
        #expect(plain.skillsNotice == nil)
        let (agent, _) = await harness.makeChat(selecting: .tools, startingAs: .agent)
        #expect(agent.isToolChat)
        #expect(agent.tools.workingFolder == nil)
        #expect(agent.skillRows.isEmpty)
        #expect(agent.skillsNotice == ChatViewModel.skillsNeedFolder)
        #expect(agent.skillsLabel == "No Skills")
    }

    @Test("The chat lists the skills that are on, follows the switches, and asks for Settings > Skills")
    func rows() async throws {
        let session = try await ToolChat(skills: true)
        #expect(session.chat.showsSkills)
        #expect(session.harness.session.makeSettings().showsSkills)
        #expect(session.chat.skillRows.isEmpty)
        #expect(session.chat.skillsLabel == "No Skills")
        try await session.addSkill("alpha", "The first.")
        #expect(session.chat.skillsLabel == "1 Skill")
        try await session.addSkill("beta", "The second.")
        #expect(
            session.chat.skillRows
                == [
                    ChatViewModel.SkillRow(name: "alpha", description: "The first.", wasUsed: false),
                    ChatViewModel.SkillRow(name: "beta", description: "The second.", wasUsed: false),
                ]
        )
        #expect(session.chat.skillRows.map(\.id) == ["alpha", "beta"])
        #expect(session.chat.skillsLabel == "2 Skills")
        #expect(session.chat.skillsNotice == nil)

        session.harness.preferences.setSkill("alpha", isOn: false)
        #expect(session.chat.skillRows.map(\.name) == ["beta"])

        session.chat.showSkillSettings(for: "beta")
        #expect(session.harness.skills.settingsRequest.skillName == "beta")
        session.chat.showSkillSettings()
        #expect(session.harness.skills.settingsRequest == SkillDirectory.SettingsRequest(count: 2, skillName: nil))
    }

    @Test("A turn is offered the skills and both tools, reads a skill unasked, and the chat then shows it as used")
    func aTurnUsesASkill() async throws {
        let session = try await ToolChat(
            [
                .calling(
                    .useSkill("release-notes"),
                    .useSkill("nothing", id: "use-2"),
                    .useSkill("release-notes", id: "use-3")
                ),
                .reply("Done as the skill says."),
                .reply("Again."),
            ],
            skills: true
        )
        try await session.addSkill("release-notes", "Writes release notes.", body: "Run `git log`.")
        try await session.addSkill("other", "Something else.")

        await session.run("Write the release notes")

        let first = try #require(await session.engine.requests.first)
        #expect(
            first.tools.map(\.name) == ToolKind.allCases.map(\.rawValue) + ["use_skill", "save_skill", "remove_skill"]
        )
        let system = try #require(first.messages.first { $0.role == .system })
        #expect(system.content.hasSuffix("Skills:\n- other: Something else.\n- release-notes: Writes release notes."))
        // Reading a skill asked nothing.
        #expect(session.tools.pendingRequest == nil)
        #expect(session.rows.map(\.statusLabel) == ["Done", "Error", "Done"])
        #expect(session.rows[0].output?.hasSuffix("\n\nRun `git log`.") == true)
        #expect(session.rows[0].target == "release-notes")
        #expect(session.chat.usedSkillNames == ["release-notes"])
        #expect(session.chat.skillRows.map(\.wasUsed) == [false, true])
        // What analytics has of it is the kind of tool, not the skill.
        #expect(session.harness.recorder.toolRuns.map(\.run.kind) == [.useSkill, .useSkill, .useSkill])

        // A skill switched off in Settings is gone from the next turn, and a turn with no
        // skill on and saving off has neither tool.
        session.harness.preferences.setSkill("release-notes", isOn: false)
        session.harness.preferences.setSkill("other", isOn: false)
        session.harness.preferences.agentSavesSkills = false
        await session.run("And again")
        let later = try #require(await session.engine.requests.last)
        #expect(later.tools.map(\.name) == ToolKind.allCases.map(\.rawValue))
        #expect(later.messages.first { $0.role == .system }?.content.contains("Skills:") == false)
        // What the chat used stays said, though the skill is no longer offered.
        #expect(session.chat.usedSkillNames == ["release-notes"])
        #expect(session.chat.skillRows.isEmpty)
    }

    @Test("Asked to save a skill, the chat shows the file and waits; allowed, the skill is there for the next turn")
    func aTurnSavesASkill() async throws {
        let session = try await ToolChat(
            [
                .calling(.saveSkill("release-notes", "Writes release notes.", "Run `git log`.")), .reply("Saved it."),
                .reply("Using it."),
            ],
            allowed: true,
            skills: true
        )
        await session.runUntilAsked("Save that as a skill")

        // The folder is set to always allow, and saving a skill asks all the same.
        #expect(session.tools.permissionMode == .alwaysAllow)
        let prompt = try #require(session.tools.pendingPrompt)
        #expect(prompt.title == "Add this skill?")
        #expect(prompt.subject == "release-notes")
        #expect(prompt.alwaysAllowLabel == nil)
        #expect(session.rows.first?.statusLabel == "Needs permission")
        #expect(session.chat.permissionPrompt(for: session.rows[0]) == prompt)
        #expect(!FileManager.default.fileExists(atPath: session.skillsPath + "/release-notes"))

        session.tools.answer(.allowOnce)
        await session.chat.generationTask?.value
        #expect(session.rows.first?.statusLabel == "Done")
        #expect(session.rows.first?.symbolName == "square.and.arrow.down")
        let saved = try String(contentsOfFile: session.skillsPath + "/release-notes/SKILL.md", encoding: .utf8)
        #expect(saved.contains("description: \"Writes release notes.\""))
        // The app's list follows the store.
        await eventually("the directory read the new skill") { session.chat.skillRows.map(\.name) == ["release-notes"] }
        #expect(session.harness.recorder.toolRuns.map(\.run.kind) == [.saveSkill])

        await session.run("Now use it")
        #expect(
            await session.engine.requests.last?.tools.map(\.name).suffix(3) == [
                "use_skill", "save_skill", "remove_skill",
            ]
        )
    }

    @Test("Asked to remove a skill, the chat shows what would go and waits; allowed, the skill is gone")
    func aTurnRemovesASkill() async throws {
        let session = try await ToolChat(
            [
                .calling(ToolCall(id: "remove-1", name: "remove_skill", arguments: ["name": "old-notes"])),
                .reply("Removed."),
            ],
            allowed: true,
            skills: true
        )
        try await session.addSkill("old-notes", "No longer wanted.")
        try await session.addSkill("kept")
        await session.runUntilAsked("Remove the old-notes skill")

        let prompt = try #require(session.tools.pendingPrompt)
        #expect(prompt.title == "Remove this skill?")
        #expect(prompt.subject == "old-notes")
        #expect(prompt.alwaysAllowLabel == nil)
        #expect(FileManager.default.fileExists(atPath: session.skillsPath + "/old-notes/SKILL.md"))

        session.tools.answer(.allowOnce)
        await session.chat.generationTask?.value
        #expect(session.rows.map(\.statusLabel) == ["Done"])
        #expect(session.rows.first?.symbolName == "trash")
        #expect(!FileManager.default.fileExists(atPath: session.skillsPath + "/old-notes"))
        await eventually("the directory read the folder again") { session.chat.skillRows.map(\.name) == ["kept"] }
        #expect(session.harness.recorder.toolRuns.map(\.run.kind) == [.removeSkill])
    }

    @Test("An anonymous agent chat can use a skill and is not offered save_skill")
    func anonymous() async throws {
        let session = try await ToolChat(
            [.calling(.useSkill("notes")), .reply("Read.")],
            mode: .anonymous,
            skills: true
        )
        try await session.addSkill("notes")
        await session.run()
        let request = try #require(await session.engine.requests.first)
        #expect(request.tools.map(\.name) == ToolKind.allCases.map(\.rawValue) + ["use_skill"])
        #expect(session.rows.map(\.statusLabel) == ["Done"])
        #expect(session.chat.usedSkillNames == ["notes"])
        // Nothing of the skill's name or text went into preferences.
        #expect(!session.harness.defaultsDump.contains("notes"))
    }
}

@MainActor
@Suite("Settings and skills", .hangBackstop)
struct SkillSettingsWindowTests {
    @Test("A chat's request shows the Skills tab and its skill once")
    func request() async throws {
        let bench = try await SkillBench()
        try await bench.add("notes")
        let settings = bench.harness.session.makeSettings()
        #expect(settings.selectedTab == .general)
        // Nothing has been asked for.
        settings.handle(skillsRequest: settings.skillsRequest)
        #expect(settings.selectedTab == .general)

        bench.directory.requestSettings(for: "notes")
        settings.handle(skillsRequest: settings.skillsRequest)
        #expect(settings.selectedTab == .skills)
        #expect(settings.skills.selection == "notes")

        // Reopened later, Settings does not go back there by itself.
        let reopened = bench.harness.session.makeSettings()
        reopened.handle(skillsRequest: reopened.skillsRequest)
        #expect(reopened.selectedTab == .general)
        bench.directory.requestSettings()
        reopened.handle(skillsRequest: reopened.skillsRequest)
        #expect(reopened.selectedTab == .skills)
        #expect(reopened.skills.selection == nil)
    }

    @Test("Delete Everything says that the skills go, and forgets which were switched off")
    func deleteEverything() async throws {
        let bench = try await SkillBench()
        try await bench.add("notes")
        bench.preferences.setSkill("notes", isOn: false)
        bench.preferences.agentSavesSkills = false
        #expect(PrivacyAction.deleteEverything.explanation.contains("and your skills."))

        let settings = bench.harness.session.makeSettings()
        settings.request(.deleteAllChats)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        #expect(bench.preferences.disabledSkills == ["notes"])

        // The harness's eraser is a fake that removes nothing; what is checked here is
        // what Settings does around it. The real one is checked through the live wiring.
        try FileManager.default.removeItem(at: bench.folder.appending(path: "notes"))
        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        #expect(bench.preferences.disabledSkills.isEmpty)
        #expect(bench.preferences.agentSavesSkills)
        #expect(bench.directory.entries.isEmpty)
        #expect(!bench.harness.defaultsDump.contains("notes"))
    }
}
