import AgentTools
import AppCore
import AppKit
import Foundation
import Observation

/// Settings > Skills: the skills there are, each with a switch; a skill's `SKILL.md`, shown
/// and edited as the plain Markdown file it is; and the ways to add one: write it, paste
/// it, or choose a folder that holds one. See docs/spec/skills.md, "Settings".
///
/// What it changes is the skills folder, through the app's one directory of skills, and two
/// preferences: which skills are switched off, and whether the agent may save one.
@MainActor
@Observable
final class SkillsSettingsViewModel {
    /// One skill in the list.
    struct Row: Identifiable, Hashable {
        var name: String
        var description: String
        var isOn: Bool
        /// Why the folder cannot be used as a skill. `nil` for one that can.
        var problem: String?
        var id: String { name }

        /// The word for the row's state: whether the skill is offered to the model.
        var status: String {
            if problem != nil { return "Not valid" }
            return isOn ? "On" : "Switched off"
        }

        /// A symbol of its own for each state, so that colour is never the only sign.
        var symbolName: String {
            if problem != nil { return "xmark.octagon.fill" }
            return isOn ? "checkmark.circle.fill" : "pause.circle"
        }
    }

    /// The sheet a skill is written or edited in: the whole `SKILL.md`, as text.
    struct Editor: Identifiable, Hashable {
        /// Tells one opening of the sheet from the next.
        let id: UUID
        /// The skill being edited. `nil` for a new one.
        var editing: String?
        /// The `SKILL.md` that was there when the sheet opened; `nil` for a new skill.
        var original: String?
        var text: String
        /// Why the text could not be saved.
        var error: String?

        init(editing: String? = nil, original: String? = nil, text: String) {
            id = UUID()
            self.editing = editing
            self.original = original
            self.text = text
        }

        var title: String { editing.map { "Edit \($0)" } ?? "New Skill" }
    }

    /// A folder that would take the place of a skill that is there, waiting for the user to say so.
    struct Replacement: Identifiable, Hashable {
        var source: URL
        var found: SkillSource
        /// The `SKILL.md` of the skill that is there now.
        var existing: String
        var id: String { found.name }

        var message: String {
            "There is already a skill named \"\(found.name)\". Adding this folder puts it in that skill's place,"
                + " with everything in its folder."
        }
    }

    static let emptyMessage = "No skills yet."
    static let setupNote =
        "A skill is instructions for one kind of task, which the agent reads when a task calls for them. Write one"
        + " here, paste a SKILL.md, or add a folder that holds one."
    static let agentNote =
        "Or ask the agent, in a chat with a working folder: \u{201C}Create a skill for writing release notes\u{201D},"
        + " \u{201C}Run npx skills add \u{2026} and add the skill it installs\u{201D}, or \u{201C}Remove the"
        + " release-notes skill\u{201D}. It shows what it would do and asks first."
    static let agentToggleTitle = "Let the agent add and remove skills"
    static let agentToggleNote =
        "Offers the model the save_skill and remove_skill tools in saved agent chats. Each asks every time, showing"
        + " the skill first. A zero retention chat never changes a skill."
    static let emptyClipboard =
        "The clipboard has no text. Copy a SKILL.md file's text (it begins with a line of three hyphens) and try again."
    static let renameRefused =
        "A skill's name is its folder's name, so it cannot be changed here. Keep the name, or add this as a new skill."
    static let footer =
        "A skill is a folder with a SKILL.md file: a name, a description, and instructions in Markdown. In an"
        + " agent chat with a working folder the model sees each skill's name and description, and reads the"
        + " instructions when a task calls for them. A skill only tells the model what to do: what it then does"
        + " still asks first, as always. LocalAgent itself downloads nothing."

    @ObservationIgnored private let environment: AppEnvironment
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private(set) var changeTask: Task<Void, Never>?

    /// The skill whose file is shown.
    private(set) var selection: String?
    /// The sheet for writing or editing a skill, while it is open.
    var editor: Editor?
    /// The folder chooser for "Add from Folder…".
    var isChoosingFolder = false
    /// The replacement waiting to be confirmed.
    var replacement: Replacement?
    /// The skill whose removal is waiting to be confirmed.
    var removal: String?
    /// What the last action came to, or why it could not be done. Shown under the buttons.
    private(set) var statusMessage: String?

    init(environment: AppEnvironment, pasteboard: NSPasteboard = .general) {
        self.environment = environment
        self.pasteboard = pasteboard
    }

    private var directory: SkillDirectory { environment.skills }
    private var preferences: Preferences { environment.preferences }

    // MARK: The list

    var rows: [Row] {
        directory.entries.map { entry in
            Row(
                name: entry.name,
                description: entry.description,
                isOn: preferences.isSkillOn(entry.name),
                problem: entry.problem
            )
        }
    }

    /// What to say while there is no skill. `nil` when there are skills, or before the first read.
    var emptyMessage: String? {
        directory.hasLoaded && directory.entries.isEmpty ? Self.emptyMessage : nil
    }

    /// Whether the ways to add a skill are front and centre: there is none yet.
    var isEmpty: Bool { emptyMessage != nil }

    /// About what the skills cost in every prompt of an agent chat. `nil` when they cost nothing.
    var costNote: String? {
        let tokens = directory.offer(preferences.skillChoice).approximateTokens
        guard tokens > 0 else { return nil }
        return "About \(tokens.formatted(.number)) tokens in every prompt of an agent chat (approximate):"
            + " the skill tools and the name and description of each skill that is on. Instructions are read"
            + " only when used."
    }

    func setSkill(_ name: String, isOn: Bool) {
        preferences.setSkill(name, isOn: isOn)
    }

    /// Whether an agent chat offers the model `save_skill`.
    var agentSavesSkills: Bool {
        get { preferences.agentSavesSkills }
        set { preferences.agentSavesSkills = newValue }
    }

    // MARK: One skill

    /// The selected skill, while it is still there.
    var selected: SkillEntry? {
        selection.flatMap(directory.entry)
    }

    func select(_ name: String?) {
        selection = name
    }

    /// The selected skill's instructions as Markdown blocks, for showing.
    var selectedBlocks: [MarkdownBlock] {
        BlockParser.parse(selected?.instructions ?? "")
    }

    /// The selected skill's other files, in a line, or `nil` when it has none.
    var selectedFiles: String? {
        guard let files = selected?.files, !files.isEmpty else { return nil }
        return files.joined(separator: "\n")
    }

    // MARK: Writing and editing

    /// Opens the sheet on a new skill, to be filled in.
    func newSkill() {
        editor = Editor(text: SkillDocument.template)
    }

    /// Opens the sheet on what is on the clipboard: the text of a `SKILL.md`.
    func paste() {
        guard let text = pasteboard.string(forType: .string), !text.allSatisfy(\.isWhitespace) else {
            statusMessage = Self.emptyClipboard
            return
        }
        statusMessage = nil
        editor = Editor(text: text)
    }

    /// Opens the sheet on a skill's own `SKILL.md`.
    func edit(_ name: String) {
        guard let entry = directory.entry(name) else { return }
        editor = Editor(
            editing: name,
            original: entry.text,
            text: entry.text.isEmpty ? SkillDocument.template : entry.text
        )
    }

    func cancelEditor() {
        editor = nil
    }

    /// Saves what is in the sheet. The sheet stays open, and says why, when the text is not
    /// a skill, when its name is taken, or when the skill was changed outside meanwhile.
    func saveEditor() {
        guard var draft = editor else { return }
        if let editing = draft.editing, let name = try? SkillDocument(parsing: draft.text).name, name != editing {
            draft.error = Self.renameRefused
            editor = draft
            return
        }
        // A folder that holds no SKILL.md yet is "edited" by writing its first one.
        let expected = draft.editing == nil ? nil : draft.original
        run { [self] in
            do throws(SkillStoreError) {
                let name = try await directory.save(draft.text, replacing: expected)
                // Still the sheet that was saved: it may have been closed meanwhile.
                if editor?.id == draft.id { editor = nil }
                selection = name
                statusMessage = draft.editing == nil ? "Added the skill \"\(name)\"." : "Saved \"\(name)\"."
            } catch {
                draft.error = error.message
                if editor?.id == draft.id { editor = draft }
            }
        }
    }

    // MARK: Adding a folder

    /// "Add from Folder…": shows the system's folder chooser.
    func chooseFolder() {
        isChoosingFolder = true
    }

    /// The folder chooser finished. A cancelled choice changes nothing. Where the chooser
    /// was is not left in preferences.
    func folderChosen(_ result: Result<URL, any Error>) {
        preferences.forgetOpenPanelFolder()
        guard case .success(let url) = result else { return }
        add(folder: url)
    }

    /// Adds the skill a folder holds. One whose name is taken is not written over unseen:
    /// the user is asked first (``replacement``).
    ///
    /// A folder that is not a skill itself is looked through for skills, so that a project
    /// an installer wrote into (`.claude/skills`, `.agents/skills`, both hidden in the
    /// chooser) can be chosen as it is. Every skill found whose name is free is added.
    func add(folder source: URL) {
        run { [self] in
            do throws(SkillStoreError) {
                let found = try await directory.inspect(source)
                if let existing = directory.entry(found.name) {
                    replacement = Replacement(source: source, found: found, existing: existing.text)
                    return
                }
                try await finishAdding(source, found: found, replacing: nil)
            } catch {
                let inside = await directory.skillFolders(below: source)
                guard !inside.isEmpty else {
                    statusMessage = error.message
                    return
                }
                await addAll(inside.map { source.appending(path: $0, directoryHint: .isDirectory) })
            }
        }
    }

    /// Adds each folder as a skill, leaving alone the ones whose name is taken, and says
    /// what became of each.
    private func addAll(_ sources: [URL]) async {
        var added: [String] = []
        var taken: [String] = []
        var failed: [String] = []
        for source in sources {
            do throws(SkillStoreError) {
                let found = try await directory.inspect(source)
                if directory.entry(found.name) != nil || added.contains(found.name) {
                    taken.append(found.name)
                } else {
                    added.append(try await directory.importSkill(from: source, replacing: nil))
                }
            } catch {
                failed.append("\(source.lastPathComponent) (\(error.message))")
            }
        }
        if let first = added.first { selection = first }
        var parts: [String] = []
        if !added.isEmpty {
            parts.append(
                "Added \(added.count) \(added.count == 1 ? "skill" : "skills"): \(added.joined(separator: ", "))."
            )
        }
        if !taken.isEmpty {
            parts.append(
                "Already there, and left as \(taken.count == 1 ? "it is" : "they are"): \(taken.joined(separator: ", "))."
                    + " To replace one, choose its own folder."
            )
        }
        if !failed.isEmpty { parts.append("Could not be added: \(failed.joined(separator: "; ")).") }
        statusMessage = parts.joined(separator: " ")
    }

    /// The user agreed to put the folder in the place of the skill that is there.
    func confirmReplacement() {
        guard let pending = replacement else { return }
        replacement = nil
        run { [self] in
            do throws(SkillStoreError) {
                try await finishAdding(pending.source, found: pending.found, replacing: pending.existing)
            } catch {
                statusMessage = error.message
            }
        }
    }

    func cancelReplacement() {
        replacement = nil
    }

    private func finishAdding(_ source: URL, found: SkillSource, replacing: String?) async throws(SkillStoreError) {
        let name = try await directory.importSkill(from: source, replacing: replacing)
        selection = name
        let files = found.files.count
        statusMessage =
            "Added the skill \"\(name)\""
            + (files == 0 ? "." : ", with \(files) other \(files == 1 ? "file" : "files").")
    }

    // MARK: Removing

    /// Asks before a skill's folder is removed.
    func requestRemoval(of name: String) {
        removal = name
    }

    func cancelRemoval() {
        removal = nil
    }

    func confirmRemoval() {
        guard let name = removal else { return }
        removal = nil
        run { [self] in
            do throws(SkillStoreError) {
                try await directory.remove(name)
                if selection == name { selection = nil }
                // Its switch goes with it, so a skill of that name added later starts on.
                preferences.setSkill(name, isOn: true)
                statusMessage = "Removed \"\(name)\"."
            } catch {
                statusMessage = error.message
            }
        }
    }

    // MARK: The folder

    /// The skills folder's path, with the home folder shortened to `~`.
    var folderPath: String? {
        directory.folder.map {
            ModelPickerViewModel.abbreviate($0.path(percentEncoded: false), home: NSHomeDirectory())
        }
    }

    /// Shows the skills folder in the Finder, or a skill's own folder.
    func reveal(_ name: String? = nil) {
        guard let folder = directory.folder else { return }
        environment.fileRevealer.reveal(name.map { folder.appending(path: $0, directoryHint: .isDirectory) } ?? folder)
    }

    /// Puts the skills folder's path on the clipboard, for handing to a coding agent.
    func copyFolderPath() {
        guard let folder = directory.folder else { return }
        pasteboard.clearContents()
        pasteboard.setString(folder.path(percentEncoded: false), forType: .string)
    }

    /// Reads the skills when the tab is shown, in case the first read is still under way.
    func load() async {
        await directory.loaded()
    }

    /// One change at a time, each after the one asked for before it.
    private func run(_ change: @escaping @MainActor () async -> Void) {
        let previous = changeTask
        changeTask = Task {
            await previous?.value
            await change()
        }
    }
}
