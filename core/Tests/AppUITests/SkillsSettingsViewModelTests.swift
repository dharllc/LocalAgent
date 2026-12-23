import AgentTools
import AppCore
import AppKit
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// A harness whose app has a skills folder, in a temporary place of its own.
@MainActor
final class SkillBench {
    let root: URL
    let harness: Harness
    let model: SkillsSettingsViewModel

    var folder: URL { root.appending(path: "skills", directoryHint: .isDirectory) }
    var directory: SkillDirectory { harness.skills }
    var preferences: Preferences { harness.preferences }

    init() async throws {
        let made = FileManager.default.temporaryDirectory
            .appending(path: "AppUISkillTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = made.resolvingSymlinksInPath()
        harness = Harness(skillsFolder: root.appending(path: "skills", directoryHint: .isDirectory))
        model = SkillsSettingsViewModel(environment: harness.environment, pasteboard: harness.pasteboard)
        await harness.skills.loaded()
    }

    isolated deinit {
        chmod(root.appending(path: "skills").path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    static func document(_ name: String, _ description: String = "Does a thing.", body: String = "Do the thing.")
        -> String
    {
        "---\nname: \(name)\ndescription: \(description)\n---\n\n\(body)\n"
    }

    /// Writes a file below the skills folder (or below `base`), as something outside the
    /// app would, and has the directory read the folder again.
    func write(_ path: String, _ text: String, in base: URL? = nil) async throws {
        let url = (base ?? folder).appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        await directory.reload()
    }

    func add(_ name: String, _ description: String = "Does a thing.", body: String = "Do the thing.") async throws {
        try await write("\(name)/SKILL.md", Self.document(name, description, body: body))
    }

    func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: folder.appending(path: path).path).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    /// A folder outside the skills folder that holds a skill, with `files` other files.
    func source(_ name: String, files: Int = 0) async throws -> URL {
        let source = root.appending(path: "outside/\(name)", directoryHint: .isDirectory)
        try await write("SKILL.md", Self.document(name, "From outside."), in: source)
        for number in 0..<files { try await write("references/f\(number).md", "File \(number)", in: source) }
        return source
    }

    /// Waits for the change the view model was last asked to make.
    func settle() async {
        await model.changeTask?.value
    }
}

@MainActor
@Suite("Skill preferences", .hangBackstop)
struct SkillPreferencesTests {
    @Test("Every skill is on, and the agent may save one, until the user says otherwise")
    func defaults() {
        let harness = Harness()
        let preferences = harness.preferences
        #expect(preferences.disabledSkills.isEmpty)
        #expect(preferences.agentSavesSkills)
        #expect(preferences.isSkillOn("anything"))
        #expect(preferences.skillChoice == SkillChoice(switchedOff: [], allowsSaving: true))
        // Nothing is saved while that is so.
        #expect(harness.defaults.object(forKey: Preferences.Key.disabledSkills) == nil)
        #expect(harness.defaults.object(forKey: Preferences.Key.agentSavesSkills) == nil)
    }

    @Test("What is switched off is kept across launches, by name, and reset by Delete Everything")
    func switches() {
        let harness = Harness()
        let preferences = harness.preferences
        preferences.setSkill("notes", isOn: false)
        preferences.setSkill("browser", isOn: false)
        preferences.setSkill("notes", isOn: false)
        preferences.agentSavesSkills = false
        #expect(preferences.disabledSkills == ["browser", "notes"])
        #expect(!preferences.isSkillOn("notes"))
        #expect(preferences.skillChoice == SkillChoice(switchedOff: ["notes", "browser"], allowsSaving: false))

        let relaunched = Preferences(defaults: harness.defaults)
        #expect(relaunched.disabledSkills == ["browser", "notes"])
        #expect(!relaunched.agentSavesSkills)

        preferences.setSkill("notes", isOn: true)
        #expect(preferences.disabledSkills == ["browser"])
        preferences.resetSkills()
        #expect(preferences.disabledSkills.isEmpty && preferences.agentSavesSkills)
        #expect(harness.defaults.object(forKey: Preferences.Key.disabledSkills) == nil)
        #expect(Preferences(defaults: harness.defaults).agentSavesSkills)
    }
}

@MainActor
@Suite("The app's directory of skills", .hangBackstop)
struct SkillDirectoryTests {
    @Test("An environment that was given no skills folder has no skills and saves none")
    func empty() async {
        let directory = SkillDirectory.empty()
        #expect(directory.store == nil)
        #expect(directory.folder == nil)
        #expect(!directory.hasLoaded)
        await directory.loaded()
        #expect(directory.hasLoaded)
        #expect(directory.entries.isEmpty)
        #expect(directory.offer(SkillChoice()) == SkillOffer())
        #expect(directory.offer(SkillChoice()).approximateTokens == 0)

        let refused = SkillStoreError.failed(SkillDirectory.noStoreMessage)
        await #expect(throws: refused) { try await directory.save("---", replacing: nil) }
        await #expect(throws: refused) { try await directory.inspect(URL(filePath: "/tmp")) }
        await #expect(throws: refused) { try await directory.importSkill(from: URL(filePath: "/tmp"), replacing: nil) }
        await #expect(throws: refused) { try await directory.remove("notes") }
        #expect(await directory.skillFolders(below: URL(filePath: "/tmp")).isEmpty)
        // Every environment has one, and a harness is given none unless it asks.
        #expect(Harness().environment.skills.store == nil)
    }

    @Test("The folder is read at launch, and again whenever the store says it changed")
    func following() async throws {
        let bench = try await SkillBench()
        #expect(bench.directory.hasLoaded)
        #expect(bench.directory.entries.isEmpty)
        #expect(bench.directory.folder == bench.folder.standardizedFileURL)
        // Starting twice follows once.
        bench.directory.start()
        await bench.directory.loaded()

        // Written outside the app: the directory hears of it from the store.
        let url = bench.folder.appending(path: "notes/SKILL.md")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(SkillBench.document("notes").utf8).write(to: url)
        #expect(bench.directory.entries.isEmpty)
        await bench.harness.skillStore?.reload()
        await eventually("the directory read the folder again") { bench.directory.entries.map(\.name) == ["notes"] }
        #expect(bench.directory.entry("notes")?.description == "Does a thing.")
        #expect(bench.directory.entry("other") == nil)
    }

    @Test("What a turn would be offered follows the switches")
    func offers() async throws {
        let bench = try await SkillBench()
        try await bench.add("alpha", "The first.")
        try await bench.add("beta", "The second.")
        try await bench.write("broken/SKILL.md", "# Not a skill")
        let directory = bench.directory
        #expect(directory.entries.map(\.name) == ["alpha", "beta", "broken"])
        #expect(directory.offered(SkillChoice()).map(\.name) == ["alpha", "beta"])
        #expect(directory.offered(SkillChoice(switchedOff: ["alpha"])).map(\.name) == ["beta"])

        let all = directory.offer(SkillChoice())
        #expect(
            all.skills == [
                OfferedSkill(name: "alpha", description: "The first."),
                OfferedSkill(name: "beta", description: "The second."),
            ]
        )
        #expect(all.tools == [.useSkill, .saveSkill, .removeSkill])
        #expect(directory.offer(SkillChoice(allowsSaving: false)).tools == [.useSkill])
        let none = directory.offer(SkillChoice(switchedOff: ["alpha", "beta"]))
        // With every skill switched off there is none to use, and there are folders to remove.
        #expect(none.skills.isEmpty && none.tools == [.saveSkill, .removeSkill])
        #expect(
            directory.offer(SkillChoice(switchedOff: ["alpha", "beta"], allowsSaving: false)).approximateTokens == 0
        )
    }

    @Test("A change made in the app is in the list when it returns")
    func changes() async throws {
        let bench = try await SkillBench()
        let directory = bench.directory
        #expect(try await directory.save(SkillBench.document("notes"), replacing: nil) == "notes")
        #expect(directory.entries.map(\.name) == ["notes"])

        let source = try await bench.source("browser", files: 2)
        #expect(try await directory.inspect(source).files == ["references/f0.md", "references/f1.md"])
        #expect(try await directory.importSkill(from: source, replacing: nil) == "browser")
        #expect(directory.entries.map(\.name) == ["browser", "notes"])

        try await directory.remove("notes")
        #expect(directory.entries.map(\.name) == ["browser"])
    }

    @Test("A request for Settings > Skills is acted on once")
    func settingsRequests() {
        let directory = SkillDirectory.empty()
        let first = directory.settingsRequest
        #expect(!directory.take(first))
        directory.requestSettings(for: "notes")
        let asked = directory.settingsRequest
        #expect(asked.skillName == "notes" && asked.count == 1)
        #expect(directory.take(asked))
        #expect(!directory.take(asked))
        directory.requestSettings()
        #expect(directory.settingsRequest.skillName == nil)
        #expect(directory.take(directory.settingsRequest))
    }
}

@MainActor
@Suite("Settings > Skills", .hangBackstop)
struct SkillsSettingsViewModelTests {
    // MARK: The list

    @Test("With no skills the section says so, once the folder has been read")
    func emptyList() async throws {
        let unread = SkillsSettingsViewModel(environment: Harness().environment)
        #expect(unread.emptyMessage == nil)
        #expect(!unread.isEmpty)
        #expect(unread.rows.isEmpty)
        await unread.load()
        #expect(unread.emptyMessage == "No skills yet.")

        let bench = try await SkillBench()
        #expect(bench.model.emptyMessage == "No skills yet.")
        #expect(bench.model.isEmpty)
        // Saving is on, so its tool is in every prompt even before there is a skill.
        #expect(bench.model.costNote?.hasPrefix("About ") == true)
        bench.model.agentSavesSkills = false
        #expect(!bench.preferences.agentSavesSkills)
        #expect(!bench.model.agentSavesSkills)
        #expect(bench.model.costNote == nil)
    }

    @Test("Each skill has its mark, its word and its switch; one that cannot be used says why")
    func rows() async throws {
        let bench = try await SkillBench()
        try await bench.add("alpha", "The first.")
        try await bench.add("beta", "The second.")
        try await bench.write("broken/notes.txt", "No SKILL.md")
        bench.model.setSkill("beta", isOn: false)

        let rows = bench.model.rows
        #expect(rows.map(\.id) == ["alpha", "beta", "broken"])
        #expect(rows.map(\.status) == ["On", "Switched off", "Not valid"])
        #expect(!bench.model.isEmpty)
        #expect(rows.map(\.symbolName) == ["checkmark.circle.fill", "pause.circle", "xmark.octagon.fill"])
        #expect(rows.map(\.isOn) == [true, false, true])
        #expect(rows[0].description == "The first." && rows[0].problem == nil)
        #expect(rows[2].problem == "This folder has no SKILL.md file.")
        #expect(bench.model.emptyMessage == nil)
        #expect(bench.preferences.disabledSkills == ["beta"])

        bench.model.setSkill("beta", isOn: true)
        #expect(bench.preferences.disabledSkills.isEmpty)
        #expect(bench.model.rows.map(\.isOn) == [true, true, true])
        try await bench.directory.remove("beta")
        try await bench.directory.remove("broken")
        #expect(bench.model.rows.map(\.name) == ["alpha"])
        #expect(bench.model.costNote?.contains("tokens in every prompt of an agent chat (approximate)") == true)
    }

    @Test("Selecting a skill shows its file: the instructions as Markdown, and its other files")
    func selection() async throws {
        let bench = try await SkillBench()
        try await bench.add("notes", body: "# Notes\n\nWrite it down.\n\n- one\n- two")
        try await bench.write("notes/references/a.md", "A")
        try await bench.write("notes/scripts/run.sh", "echo")
        try await bench.add("plain")
        let model = bench.model
        #expect(model.selected == nil)
        #expect(model.selectedBlocks.isEmpty)
        #expect(model.selectedFiles == nil)

        model.select("notes")
        #expect(model.selection == "notes")
        #expect(model.selected?.name == "notes")
        #expect(model.selectedBlocks.count == 3)
        #expect(model.selectedFiles == "references/a.md\nscripts/run.sh")
        model.select("plain")
        #expect(model.selectedFiles == nil)
        // A selection whose skill has gone shows nothing.
        model.select("gone")
        #expect(model.selected == nil)
        model.select(nil)
        #expect(model.selection == nil)
    }

    // MARK: Writing and editing

    @Test("A new skill starts from a template, and saving it adds it and shows it")
    func newSkill() async throws {
        let bench = try await SkillBench()
        let model = bench.model
        // With no sheet open there is nothing to save.
        model.saveEditor()
        #expect(model.changeTask == nil)

        model.newSkill()
        var editor = try #require(model.editor)
        #expect(editor.title == "New Skill")
        #expect(editor.text == SkillDocument.template)
        #expect(editor.editing == nil && editor.original == nil && editor.error == nil)
        editor.text = SkillBench.document("release-notes", "Writes the notes.")
        model.editor = editor
        model.saveEditor()
        await bench.settle()

        #expect(model.editor == nil)
        #expect(model.selection == "release-notes")
        #expect(model.statusMessage == "Added the skill \"release-notes\".")
        #expect(bench.read("release-notes/SKILL.md") == SkillBench.document("release-notes", "Writes the notes."))
        #expect(model.rows.map(\.name) == ["release-notes"])
    }

    @Test("The sheet stays open, and says why, when the text is not a skill or its name is taken")
    func saveRefused() async throws {
        let bench = try await SkillBench()
        try await bench.add("notes")
        let model = bench.model

        model.newSkill()
        model.editor?.text = "# Just Markdown"
        model.saveEditor()
        await bench.settle()
        #expect(model.editor?.error?.hasPrefix("SKILL.md must begin with a line of three hyphens") == true)
        #expect(model.editor?.text == "# Just Markdown")

        model.editor?.text = SkillBench.document("notes", "Another one.")
        model.saveEditor()
        await bench.settle()
        #expect(model.editor?.error == "There is already a skill named \"notes\".")
        #expect(bench.read("notes/SKILL.md") == SkillBench.document("notes"))

        model.cancelEditor()
        #expect(model.editor == nil)
    }

    @Test("Paste opens the sheet on the clipboard's text, and says so when there is none")
    func paste() async throws {
        let bench = try await SkillBench()
        let model = bench.model
        bench.harness.pasteboard.clearContents()
        model.paste()
        #expect(model.editor == nil)
        #expect(model.statusMessage == SkillsSettingsViewModel.emptyClipboard)
        bench.harness.pasteboard.setString("  \n", forType: .string)
        model.paste()
        #expect(model.editor == nil)

        let text = SkillBench.document("pasted", "Came from the clipboard.")
        bench.harness.pasteboard.setString(text, forType: .string)
        model.paste()
        #expect(model.editor?.text == text)
        #expect(model.editor?.editing == nil)
        #expect(model.statusMessage == nil)
        model.saveEditor()
        await bench.settle()
        #expect(bench.read("pasted/SKILL.md") == text)
    }

    @Test("Editing a skill rewrites its file; its name cannot be changed, and an outside change is not written over")
    func editing() async throws {
        let bench = try await SkillBench()
        try await bench.add("notes", "Before.")
        try await bench.write("notes/references/a.md", "Kept")
        let model = bench.model
        // A skill that is not there cannot be edited.
        model.edit("nothing")
        #expect(model.editor == nil)

        model.edit("notes")
        #expect(model.editor?.title == "Edit notes")
        #expect(model.editor?.text == SkillBench.document("notes", "Before."))
        model.editor?.text = SkillBench.document("renamed", "Before.")
        model.saveEditor()
        #expect(model.editor?.error == SkillsSettingsViewModel.renameRefused)
        #expect(model.changeTask == nil)

        model.editor?.text = SkillBench.document("notes", "After.")
        model.saveEditor()
        await bench.settle()
        #expect(model.editor == nil)
        #expect(model.statusMessage == "Saved \"notes\".")
        #expect(bench.read("notes/SKILL.md") == SkillBench.document("notes", "After."))
        #expect(bench.read("notes/references/a.md") == "Kept")

        // The file is changed outside while the sheet is open.
        model.edit("notes")
        try await bench.write("notes/SKILL.md", SkillBench.document("notes", "Changed outside."))
        model.editor?.text = SkillBench.document("notes", "Mine.")
        model.saveEditor()
        await bench.settle()
        #expect(model.editor?.error == "The skill \"notes\" was changed in the meantime, so nothing was written.")
        #expect(bench.read("notes/SKILL.md") == SkillBench.document("notes", "Changed outside."))
    }

    @Test("A folder with no SKILL.md yet is given one by editing it; text that is not a skill is edited as it is")
    func editingWhatIsNotValid() async throws {
        let bench = try await SkillBench()
        try await bench.write("bare/notes.txt", "x")
        try await bench.write("plain/SKILL.md", "# Only Markdown")
        let model = bench.model

        model.edit("plain")
        #expect(model.editor?.text == "# Only Markdown")
        model.cancelEditor()

        model.edit("bare")
        #expect(model.editor?.text == SkillDocument.template)
        model.editor?.text = SkillBench.document("bare")
        model.saveEditor()
        await bench.settle()
        #expect(model.editor == nil)
        #expect(bench.directory.entry("bare")?.isUsable == true)
    }

    @Test("A sheet that was closed, or opened anew, while its save was under way is left alone")
    func savedAfterClosing() async throws {
        let bench = try await SkillBench()
        let model = bench.model
        model.newSkill()
        model.editor?.text = SkillBench.document("first")
        model.saveEditor()
        // Another sheet is opened before the save has been made.
        model.newSkill()
        let second = try #require(model.editor)
        await bench.settle()
        #expect(model.editor == second)
        #expect(bench.directory.entry("first") != nil)

        // The same for a save that fails.
        model.editor?.text = "not a skill"
        model.saveEditor()
        model.cancelEditor()
        await bench.settle()
        #expect(model.editor == nil)
    }

    // MARK: Adding a folder

    @Test("Add from Folder copies the skill a folder holds, and says what came with it")
    func addFolder() async throws {
        let bench = try await SkillBench()
        let model = bench.model
        model.chooseFolder()
        #expect(model.isChoosingFolder)

        struct Cancelled: Error {}
        bench.harness.defaults.set("somewhere", forKey: "NSNavLastRootDirectory")
        model.folderChosen(.failure(Cancelled()))
        #expect(model.changeTask == nil)
        // Where the chooser was is not left in preferences.
        #expect(bench.harness.defaults.object(forKey: "NSNavLastRootDirectory") == nil)

        model.folderChosen(.success(try await bench.source("alone")))
        await bench.settle()
        #expect(model.statusMessage == "Added the skill \"alone\".")
        #expect(model.selection == "alone")

        model.add(folder: try await bench.source("one-file", files: 1))
        await bench.settle()
        #expect(model.statusMessage == "Added the skill \"one-file\", with 1 other file.")
        model.add(folder: try await bench.source("playwright-cli", files: 3))
        await bench.settle()
        #expect(model.statusMessage == "Added the skill \"playwright-cli\", with 3 other files.")
        #expect(bench.read("playwright-cli/references/f2.md") == "File 2")
        #expect(model.rows.map(\.name) == ["alone", "one-file", "playwright-cli"])

        model.add(folder: bench.root.appending(path: "outside/nothing-here"))
        await bench.settle()
        #expect(model.statusMessage == "That is not a folder. A skill is a folder that holds a SKILL.md file.")
    }

    @Test("A folder whose skill's name is taken replaces that skill only after the user says so")
    func replacing() async throws {
        let bench = try await SkillBench()
        try await bench.add("notes", "The one that is there.")
        try await bench.write("notes/old.md", "Old")
        let source = try await bench.source("notes", files: 1)
        let model = bench.model
        // With nothing waiting there is nothing to confirm.
        model.confirmReplacement()
        #expect(model.changeTask == nil)

        model.add(folder: source)
        await bench.settle()
        let pending = try #require(model.replacement)
        #expect(pending.id == "notes")
        #expect(pending.message.hasPrefix("There is already a skill named \"notes\"."))
        #expect(bench.read("notes/old.md") == "Old")
        model.cancelReplacement()
        #expect(model.replacement == nil)
        #expect(bench.read("notes/old.md") == "Old")

        model.add(folder: source)
        await bench.settle()
        model.confirmReplacement()
        await bench.settle()
        #expect(model.replacement == nil)
        #expect(bench.read("notes/old.md") == nil)
        #expect(bench.read("notes/references/f0.md") == "File 0")
        #expect(model.statusMessage == "Added the skill \"notes\", with 1 other file.")

        // The skill is changed outside between the question and the answer.
        model.add(folder: source)
        await bench.settle()
        try await bench.write("notes/SKILL.md", SkillBench.document("notes", "Changed outside."))
        model.confirmReplacement()
        await bench.settle()
        #expect(model.statusMessage == "The skill \"notes\" was changed in the meantime, so nothing was written.")
    }

    @Test("A project folder is looked through, and every skill an installer left in it is added")
    func addProjectFolder() async throws {
        let bench = try await SkillBench()
        try await bench.add("taken", "The one that is there.")
        let project = bench.root.appending(path: "outside/project", directoryHint: .isDirectory)
        try await bench.write(".agents/skills/web-design/SKILL.md", SkillBench.document("web-design"), in: project)
        try await bench.write(".agents/skills/web-design/rules/a.md", "A", in: project)
        try await bench.write(".claude/skills/frontend/SKILL.md", SkillBench.document("frontend"), in: project)
        try await bench.write(
            ".claude/skills/taken/SKILL.md",
            SkillBench.document("taken", "Another one."),
            in: project
        )
        // The same skill twice, as an installer that copies leaves it.
        try await bench.write("copies/web-design/SKILL.md", SkillBench.document("web-design"), in: project)
        try await bench.write("broken/SKILL.md", "---\nname: broken\n---\n", in: project)
        let model = bench.model

        model.add(folder: project)
        await bench.settle()
        #expect(model.replacement == nil)
        #expect(model.rows.map(\.name) == ["frontend", "taken", "web-design"])
        #expect(bench.read("web-design/rules/a.md") == "A")
        #expect(bench.read("taken/SKILL.md") == SkillBench.document("taken", "The one that is there."))
        #expect(model.selection == "web-design")
        let status = try #require(model.statusMessage)
        #expect(status.hasPrefix("Added 2 skills: web-design, frontend. "))
        #expect(
            status.contains(
                "Already there, and left as they are: taken, web-design. To replace one, choose its own folder."
            )
        )
        #expect(status.contains("Could not be added: broken (SKILL.md has no description."))

        // One found, and it is new; then the same folder again, where it is there.
        let single = bench.root.appending(path: "outside/single", directoryHint: .isDirectory)
        try await bench.write("deep/down/solo/SKILL.md", SkillBench.document("solo"), in: single)
        model.add(folder: single)
        await bench.settle()
        #expect(model.statusMessage == "Added 1 skill: solo.")
        model.add(folder: single)
        await bench.settle()
        #expect(model.statusMessage == "Already there, and left as it is: solo. To replace one, choose its own folder.")

        // A folder with no skill anywhere in it says what a skill's folder holds.
        let bare = bench.root.appending(path: "outside/bare", directoryHint: .isDirectory)
        try await bench.write("readme.md", "Nothing here", in: bare)
        model.add(folder: bare)
        await bench.settle()
        #expect(model.statusMessage == "This folder has no SKILL.md file.")
    }

    // MARK: Removing

    @Test("Removing a skill asks first, removes its folder, and forgets its switch")
    func removing() async throws {
        let bench = try await SkillBench()
        try await bench.add("notes")
        try await bench.add("other")
        let model = bench.model
        model.setSkill("notes", isOn: false)
        model.select("notes")
        // With nothing waiting there is nothing to confirm.
        model.confirmRemoval()
        #expect(model.changeTask == nil)

        model.requestRemoval(of: "notes")
        #expect(model.removal == "notes")
        model.cancelRemoval()
        #expect(model.removal == nil)
        #expect(bench.read("notes/SKILL.md") != nil)

        model.requestRemoval(of: "notes")
        model.confirmRemoval()
        await bench.settle()
        #expect(model.removal == nil)
        #expect(bench.read("notes/SKILL.md") == nil)
        #expect(model.selection == nil)
        #expect(model.statusMessage == "Removed \"notes\".")
        #expect(bench.preferences.disabledSkills.isEmpty)
        #expect(model.rows.map(\.name) == ["other"])

        // One that is not the selection leaves the selection; one that cannot be removed says so.
        model.select("other")
        chmod(bench.folder.path, 0o500)
        model.requestRemoval(of: "other")
        model.confirmRemoval()
        await bench.settle()
        chmod(bench.folder.path, 0o700)
        #expect(model.statusMessage?.hasPrefix("The skill could not be removed: ") == true)
        #expect(model.selection == "other")
    }

    // MARK: The folder

    @Test("The skills folder can be shown in the Finder, with a skill's own folder, and its path copied")
    func folder() async throws {
        let bench = try await SkillBench()
        try await bench.add("notes")
        let model = bench.model
        #expect(model.folderPath?.hasSuffix("/skills/") == true)
        model.reveal()
        model.reveal("notes")
        #expect(
            bench.harness.revealed.all.map { $0.path(percentEncoded: false) }
                == [bench.folder.path(percentEncoded: false), bench.folder.path(percentEncoded: false) + "notes/"]
        )
        model.copyFolderPath()
        #expect(bench.harness.pasteboard.string(forType: .string) == bench.folder.path(percentEncoded: false))

        // An app with no skills folder has nothing to show or copy.
        let harness = Harness()
        let none = SkillsSettingsViewModel(environment: harness.environment, pasteboard: harness.pasteboard)
        harness.pasteboard.clearContents()
        #expect(none.folderPath == nil)
        none.reveal()
        none.copyFolderPath()
        #expect(harness.revealed.all.isEmpty)
        #expect(harness.pasteboard.string(forType: .string) == nil)
    }
}
