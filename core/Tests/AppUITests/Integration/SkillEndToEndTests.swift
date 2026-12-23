import AgentTools
import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// Skills through the whole app: `AppEnvironment.live` over a real skills folder, the real
/// tool loop and session, the real database, with a scripted engine where the app has MLX.
@MainActor
@Suite("Skills, end to end", .hangBackstop)
struct SkillEndToEndTests {
    static let instructions = "Q9X4-SKILL-BODY: run git log and group the commits."
    static let description = "Q9X4-SKILL-DESCRIPTION for release notes."

    private func writeSkill(
        _ name: String,
        in sandbox: LiveSandbox,
        description: String = SkillEndToEndTests.description
    ) throws {
        let url = sandbox.skillsFolder.appending(path: "\(name)/SKILL.md")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: \(name)\ndescription: \(description)\n---\n\n\(Self.instructions)\n".utf8).write(to: url)
    }

    private func configure(_ chat: ChatViewModel, in folder: String, harness: LiveHarness) async throws {
        try await harness.selectChatModel(in: chat, LiveSandbox.toolModel)
        chat.setSessionType(.agent)
        chat.setWorkingFolder(URL(filePath: folder))
        await chat.saveTask?.value
        await chat.tools.refresh()
    }

    @Test("Without a skills folder the app has no skills; with one, the folder is made at launch and watched")
    func wiring() async throws {
        let plain = try LiveSandbox()
        let without = try await LiveHarness(sandbox: plain)
        await without.environment.applyPreferences()
        #expect(without.environment.skills.store == nil)
        #expect(!without.environment.skills.isAvailable)
        #expect(!FileManager.default.fileExists(atPath: plain.skillsFolder.path))

        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox, skills: true)
        await harness.environment.applyPreferences()
        let directory = harness.environment.skills
        #expect(directory.store is SkillFolderStore)
        #expect(directory.isAvailable)
        #expect(directory.folder == sandbox.skillsFolder.standardizedFileURL)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: sandbox.skillsFolder.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(directory.hasLoaded && directory.entries.isEmpty)

        // A skill written into the folder by something else is seen when the watcher says so.
        try writeSkill("release-notes", in: sandbox)
        #expect(directory.entries.isEmpty)
        harness.skillsWatcher.fire()
        await eventually("the app read the skills folder again") { directory.entries.map(\.name) == ["release-notes"] }
        #expect(directory.entries.first?.description == Self.description)

        // Left to itself, the wiring watches the folder with the system's file events.
        let elsewhere = sandbox.root.appending(path: "Elsewhere/skills", directoryHint: .isDirectory)
        let real = AppEnvironment.live(
            database: try AppDatabase.inMemory(),
            engine: ScriptedEngine(),
            isArchitectureSupported: { _ in true },
            modelFolders: [sandbox.modelFolder],
            defaults: harness.defaults,
            appVersion: "1",
            skillsFolder: elsewhere
        )
        await real.skills.loaded()
        #expect(real.skills.folder == elsewhere.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    @Test("A saved agent chat reads a skill and saves one; analytics has the kinds of the calls and no skill's name")
    func persisted() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addToolModel()
        try writeSkill("release-notes", in: sandbox)
        let folder = try sandbox.makeWorkingFolder("work")
        let harness = try await LiveHarness(sandbox: sandbox, skills: true)
        await harness.environment.applyPreferences()
        let window = await harness.openWindow()
        let chat = window.chat
        try await configure(chat, in: folder, harness: harness)
        #expect(chat.skillRows.map(\.name) == ["release-notes"])

        let use = ToolCall(id: "use-1", name: "use_skill", arguments: ["name": "release-notes"])
        let save = ToolCall(
            id: "save-1",
            name: "save_skill",
            arguments: ["name": "q9x4-saved", "description": "Saved from a chat.", "instructions": "Q9X4-SAVED-BODY"]
        )
        await harness.engine.enqueue(.calling(use, save))
        await harness.engine.enqueue(.reply("Both done."))
        chat.draft = "Use the skill, then save another"
        chat.send()
        await eventually { chat.tools.pendingRequest?.callID == "save-1" }
        #expect(chat.tools.pendingPrompt?.title == "Add this skill?")
        chat.answerPermission(.allowOnce)
        await chat.generationTask?.value

        #expect(chat.messages.flatMap(\.toolCalls).map(\.state) == [.finished(.succeeded), .finished(.succeeded)])
        #expect(chat.usedSkillNames == ["release-notes"])
        let request = try #require(await harness.engine.requests.first)
        #expect(request.tools.map(\.name).suffix(3) == ["use_skill", "save_skill", "remove_skill"])
        let saved = sandbox.skillsFolder.appending(path: "q9x4-saved/SKILL.md")
        #expect(try String(contentsOf: saved, encoding: .utf8).contains("Q9X4-SAVED-BODY"))
        await eventually { harness.environment.skills.entries.map(\.name) == ["q9x4-saved", "release-notes"] }

        // One row per call, with the kind of tool and nothing of the skill.
        #expect(
            try sandbox.rows("SELECT kind, outcome FROM tool_runs ORDER BY created_at") == [
                ["use_skill", "done"], ["save_skill", "done"],
            ]
        )
        #expect(try sandbox.toolRunProblems().isEmpty)
        #expect(try sandbox.metricsProblems().isEmpty)
        for table in ["tool_runs", "generations"] {
            let rows = try sandbox.rows("SELECT * FROM \(table)").flatMap { $0 }.compactMap { $0 }.joined(
                separator: " "
            )
            #expect(!rows.contains("release-notes") && !rows.contains("q9x4") && !rows.contains("Q9X4"), "\(table)")
        }
        #expect(try !sandbox.preferencesDump().contains("release-notes"))
        window.close()
        await chat.closeTask?.value
        await harness.endWindowTasks()
    }

    @Test("An anonymous agent chat that reads a skill leaves nothing of it anywhere but the skill's own file")
    func anonymous() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addToolModel()
        try writeSkill("release-notes", in: sandbox)
        let folder = try sandbox.makeWorkingFolder("work")
        let harness = try await LiveHarness(sandbox: sandbox, skills: true)
        await harness.environment.applyPreferences()
        let window = await harness.openAnonymousWindow()
        let chat = window.chat
        try await configure(chat, in: folder, harness: harness)

        let use = ToolCall(id: "use-1", name: "use_skill", arguments: ["name": "release-notes"])
        let save = ToolCall(
            id: "save-1",
            name: "save_skill",
            arguments: [
                "name": "q9x4-anon", "description": "From an anonymous chat.", "instructions": "Q9X4-ANON-BODY",
            ]
        )
        await harness.engine.enqueue(.calling(use, save))
        await harness.engine.enqueue(.reply("Read it."))
        chat.draft = "Q9X4-ANON-QUESTION"
        chat.send()
        await chat.generationTask?.value

        // The skill was read; saving is not a tool an anonymous chat has, so nothing was
        // asked and nothing written.
        let request = try #require(await harness.engine.requests.first)
        #expect(request.tools.map(\.name).last == "use_skill")
        #expect(chat.messages.flatMap(\.toolCalls).map(\.state) == [.finished(.succeeded), .finished(.failed)])
        #expect(chat.messages.flatMap(\.toolCalls).first?.output?.contains(Self.instructions) == true)
        #expect(!FileManager.default.fileExists(atPath: sandbox.skillsFolder.appending(path: "q9x4-anon").path))

        // On disk: the skill's own file, as before, and content-free metrics rows.
        #expect(try sandbox.filesContaining("Q9X4-SKILL-BODY") == ["Database/skills/release-notes/SKILL.md"])
        #expect(try sandbox.filesContaining("Q9X4-ANON").isEmpty)
        #expect(try sandbox.count("chats") == 0 && sandbox.count("messages") == 0)
        #expect(
            try sandbox.rows("SELECT kind, outcome, anonymous FROM tool_runs ORDER BY created_at") == [
                ["use_skill", "done", "1"], ["save_skill", "malformed", "1"],
            ]
        )
        #expect(try sandbox.toolRunProblems().isEmpty)
        let preferences = try sandbox.preferencesDump()
        #expect(!preferences.contains("release-notes") && !preferences.contains("Q9X4"))
        window.close()
        await chat.closeTask?.value
        await harness.endWindowTasks()
    }

    @Test("Delete everything removes every skill and which were switched off, and leaves the folder to be used again")
    func deleteEverything() async throws {
        let sandbox = try LiveSandbox()
        try writeSkill("release-notes", in: sandbox)
        try writeSkill("q9x4-other", in: sandbox)
        let harness = try await LiveHarness(sandbox: sandbox, skills: true)
        await harness.environment.applyPreferences()
        let preferences = harness.environment.preferences
        preferences.setSkill("q9x4-other", isOn: false)
        #expect(harness.environment.skills.entries.count == 2)
        #expect(try sandbox.preferencesDump().contains("q9x4-other"))

        let settings = harness.session.makeSettings()
        settings.request(.deleteAllChats)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        settings.request(.deleteAllAnalytics)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        // Skills are neither chats nor analytics.
        #expect(try sandbox.filesContaining("Q9X4-SKILL-BODY").count == 2)

        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        #expect(settings.statusMessage == PrivacyAction.deleteEverything.doneMessage)
        #expect(harness.environment.skills.entries.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.skillsFolder.path).isEmpty)
        #expect(try sandbox.filesContaining("Q9X4-SKILL").isEmpty)
        #expect(try sandbox.filesContaining("q9x4-other").isEmpty)
        #expect(try !sandbox.preferencesDump().contains("q9x4-other"))
        #expect(preferences.agentSavesSkills)

        // What the user does afterwards is done as usual.
        settings.skills.newSkill()
        settings.skills.editor?.text = "---\nname: fresh\ndescription: A new start.\n---\n\nBegin.\n"
        settings.skills.saveEditor()
        await settings.skills.changeTask?.value
        #expect(harness.environment.skills.entries.map(\.name) == ["fresh"])
    }
}
