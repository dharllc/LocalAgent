import AppCore
import Foundation

// What the three skill tools do (docs/spec/skills.md, "In a chat").
//
// Reading a skill changes nothing and asks nothing. Saving or removing one changes what
// every later agent chat is told, so it goes through the permission gate, and it asks
// every time: there is no "always allow" for it. As for the other modifying tools, the code that saves
// takes an `Authorization` and takes what to save from inside it. It does not write a file
// itself: the skills folder is the store's (`SkillStore`), and this is the only place in
// the module that asks the store to change anything.

/// What saving a skill will do, for the prompt.
public struct SkillSavePreview: Hashable, Sendable {
    /// The skill's name.
    public let name: String
    /// The skill's `SKILL.md`: whether it is new, and the diff from what is there now.
    public let document: FileChangePreview
    /// The folder of the working folder the skill is copied from, relative to it. `nil`
    /// when the model wrote the skill out.
    public let sourceFolder: String?
    /// The other files that are copied with it, as paths below that folder.
    public let files: [String]
    /// The size of everything copied, in bytes. Zero when nothing is copied.
    public let totalBytes: Int

    /// Whether a skill of this name is there already, and is replaced.
    public var replacesSkill: Bool { document.change == .modified }
}

/// What removing a skill will do, for the prompt.
public struct SkillRemovalPreview: Hashable, Sendable {
    /// The skill's name.
    public let name: String
    /// The skill's `SKILL.md`, as a diff in which every line goes.
    public let document: FileChangePreview
    /// The other files in its folder, which go with it.
    public let files: [String]
}

/// A `remove_skill` call that has been checked, and not yet carried out.
struct PreparedSkillRemoval: GatedAction, Hashable {
    let name: String
    /// The `SKILL.md` the skill had when the removal was prepared.
    let text: String
    let preview: SkillRemovalPreview

    var permissionAction: PermissionAction { .removeSkill(preview) }
    var asksEveryTime: Bool { true }
}

/// A `save_skill` call that has been checked and worked out, and not yet carried out.
struct PreparedSkillSave: GatedAction, Hashable {
    enum Source: Hashable {
        /// The model wrote the skill: this is its `SKILL.md`.
        case text
        /// A folder of the working folder, by the path the model gave and where it leads.
        case folder(requestedPath: String, resolved: ResolvedPath, found: SkillSource)
    }

    let name: String
    let source: Source
    /// The `SKILL.md` the skill will have.
    let text: String
    /// The `SKILL.md` the skill of this name had when the change was prepared; `nil` if
    /// there was no such skill.
    let original: String?
    let preview: SkillSavePreview

    var permissionAction: PermissionAction { .saveSkill(preview) }
    var asksEveryTime: Bool { true }
}

enum SkillAccess {
    // MARK: use_skill

    /// The failure for a name that is no skill the chat may use.
    static func unknownSkill(_ name: String, among skills: [SkillEntry]) -> ToolFailure {
        let names = skills.map(\.name)
        return ToolFailure(
            names.isEmpty
                ? "There is no skill named \"\(name)\". There are no skills to use right now."
                : "There is no skill named \"\(name)\". The skills are: \(names.joined(separator: ", "))."
        )
    }

    /// What `use_skill` returns: the skill's instructions, with where its folder is and
    /// what else is in it; or one of its other files.
    static func read(_ skill: SkillEntry, file: String?, limits: ToolLimits) throws(ToolFailure) -> String {
        guard let file else {
            var heading = ["Skill: \(skill.name)", "Its folder: \(skill.folderPath)"]
            if !skill.files.isEmpty {
                let listed = skill.files.prefix(limits.skillListedFiles)
                let more = skill.files.count - listed.count
                heading.append(
                    "Its other files: \(listed.joined(separator: ", "))" + (more > 0 ? ", and \(more) more" : "")
                        + ". Read one by calling use_skill with file."
                )
            }
            let body = skill.instructions.isEmpty ? "(This skill has no instructions.)" : skill.instructions
            return heading.joined(separator: "\n") + "\n\n" + cut(body, limits: limits)
        }
        // The same check the file tools make, with the skill's folder as the boundary.
        let folder: WorkingFolder
        do {
            folder = try WorkingFolder(path: skill.folderPath)
        } catch {
            throw ToolFailure("The skill \"\(skill.name)\" is no longer where it was.")
        }
        let target: ResolvedPath
        do throws(ToolFailure) {
            target = try folder.resolve(file)
        } catch {
            throw ToolFailure(
                "\"\(file)\" is not a file of the skill \"\(skill.name)\". Give a path below the skill's own"
                    + " folder, such as references/forms.md."
            )
        }
        let data = try TextFile.load(target, maxBytes: limits.readMaxFileBytes)
        guard let text = TextFile.decode(data) else {
            throw ToolFailure(
                "\(target.relativePath) is a binary file (\(data.count) bytes) and cannot be shown as text."
            )
        }
        return "File \(target.relativePath) of the skill \(skill.name):\n\n" + cut(text, limits: limits)
    }

    /// `text`, or its beginning with a notice when it is longer than one call returns.
    static func cut(_ text: String, limits: ToolLimits) -> String {
        let total = text.utf8.count
        guard total > limits.skillMaxBytes else { return text }
        var bytes = 0
        let kept = text.unicodeScalars.prefix { scalar in
            bytes += UTF8.width(scalar)
            return bytes <= limits.skillMaxBytes
        }
        let beginning = String(String.UnicodeScalarView(kept))
        return beginning + "\n[Cut off here: \(total - beginning.utf8.count) more bytes are not shown.]"
    }

    // MARK: save_skill

    enum Preparation: Hashable {
        case save(PreparedSkillSave)
        /// The skill already is what the call asks for. The message says so.
        case unchanged(String)
    }

    /// Works out what a `save_skill` call would do. Reads, and changes nothing.
    static func prepare(
        _ request: SkillRequest,
        in folder: WorkingFolder,
        store: any SkillStore,
        limits: ToolLimits
    ) async throws(ToolFailure) -> Preparation {
        let name: String
        let text: String
        var source = PreparedSkillSave.Source.text
        var copied: SkillSource?
        var sourceFolder: String?
        switch request {
        case .use, .remove:
            throw ToolFailure("Only save_skill saves a skill.")
        case .write(let written, let description, let instructions):
            if let problem = SkillName.problem(with: written) { throw ToolFailure(problem) }
            name = written
            text = SkillDocument.text(name: written, description: description, instructions: instructions)
        case .copy(let path, let expectedName):
            let resolved = try folder.resolve(path)
            let found: SkillSource
            do throws(SkillStoreError) {
                found = try await store.inspect(resolved.url)
            } catch {
                // A project folder, or the folder an installer filled: say where the
                // skills in it are, so the next call can name one.
                let inside = await store.skillFolders(below: resolved.url).map {
                    resolved.relativePath == "." ? $0 : resolved.relativePath + "/" + $0
                }
                let hint =
                    inside.isEmpty
                    ? ""
                    : " Skill folders found inside it: \(inside.joined(separator: ", ")). Give one of them as folder."
                throw ToolFailure("\(resolved.relativePath) cannot be added as a skill. \(error.message)\(hint)")
            }
            if let expectedName, expectedName != found.name {
                throw ToolFailure(
                    "The skill in \(resolved.relativePath) is named \"\(found.name)\", not \"\(expectedName)\"."
                        + " Leave name out, or give that name."
                )
            }
            name = found.name
            text = found.text
            source = .folder(requestedPath: path, resolved: resolved, found: found)
            copied = found
            sourceFolder = resolved.relativePath
        }

        let existing = await store.skills().first { $0.name == name }
        // Written out again exactly as it is: there is nothing to ask about. A folder is
        // always copied, since its other files may differ.
        if copied == nil, let existing, existing.text == text {
            return .unchanged("The skill \"\(name)\" already says exactly this. Nothing was written.")
        }
        let diff = UnifiedDiff.make(
            old: existing?.text,
            new: text,
            path: "\(name)/\(SkillDocument.fileName)",
            limits: limits
        )
        let preview = SkillSavePreview(
            name: name,
            document: FileChangePreview(
                path: "\(name)/\(SkillDocument.fileName)",
                change: existing == nil ? .created : .modified,
                diff: diff.text,
                linesAdded: diff.linesAdded,
                linesRemoved: diff.linesRemoved,
                isDiffTruncated: diff.isTruncated
            ),
            sourceFolder: sourceFolder,
            files: copied?.files ?? [],
            totalBytes: copied?.totalBytes ?? 0
        )
        return .save(
            PreparedSkillSave(name: name, source: source, text: text, original: existing?.text, preview: preview)
        )
    }

    /// Works out what a `remove_skill` call would do. Reads, and changes nothing. Any folder
    /// of the skills folder can be removed, also one that cannot be used as a skill.
    static func prepareRemoval(
        of name: String,
        store: any SkillStore,
        limits: ToolLimits
    ) async throws(ToolFailure) -> PreparedSkillRemoval {
        let skills = await store.skills()
        guard let skill = skills.first(where: { $0.name == name }) else { throw unknownSkill(name, among: skills) }
        let path = "\(name)/\(SkillDocument.fileName)"
        let diff = UnifiedDiff.make(old: skill.text, new: "", path: path, limits: limits)
        let preview = SkillRemovalPreview(
            name: name,
            document: FileChangePreview(
                path: path,
                change: .modified,
                diff: diff.text,
                linesAdded: diff.linesAdded,
                linesRemoved: diff.linesRemoved,
                isDiffTruncated: diff.isTruncated
            ),
            files: skill.files
        )
        return PreparedSkillRemoval(name: name, text: skill.text, preview: preview)
    }

    /// Removes the skill's folder. Like ``apply(_:in:to:)`` it cannot be called without
    /// the gate's authorization, and it removes only the skill the user was shown: if its
    /// `SKILL.md` is no longer what the prompt showed, nothing is removed.
    ///
    /// - Returns: The message for the model.
    static func remove(
        _ authorization: Authorization<PreparedSkillRemoval>,
        from store: any SkillStore
    ) async throws(ToolFailure) -> String {
        let removal = authorization.action
        do throws(SkillStoreError) {
            let now = await store.skills().first { $0.name == removal.name }
            guard now?.text == removal.text else { throw SkillStoreError.changedMeanwhile(removal.name) }
            try await store.remove(removal.name)
        } catch {
            throw ToolFailure("The skill was not removed. \(error.message)")
        }
        return "Removed the skill \"\(removal.name)\". It is no longer offered from the user's next message on."
    }

    /// Saves the skill. Beside ``remove(_:from:)`` this is the only code in the module that
    /// changes the skills, and it cannot be called without the gate's authorization.
    ///
    /// The user may have looked at the prompt for a while. The store writes only if the
    /// skill of that name is still what the diff was made from, and a folder is copied
    /// only if it still leads to the same place and still holds what the prompt listed.
    ///
    /// - Returns: The message for the model.
    static func apply(
        _ authorization: Authorization<PreparedSkillSave>,
        in folder: WorkingFolder,
        to store: any SkillStore
    ) async throws(ToolFailure) -> String {
        let save = authorization.action
        do throws(SkillStoreError) {
            switch save.source {
            case .text:
                try await store.save(save.text, replacing: save.original)
            case .folder(let requestedPath, let resolved, let found):
                let now = try? folder.resolve(requestedPath)
                guard now == resolved, try await store.inspect(resolved.url) == found else {
                    throw SkillStoreError.changedMeanwhile(save.name)
                }
                try await store.importSkill(from: resolved.url, replacing: save.original)
            }
        } catch {
            throw ToolFailure("The skill was not saved. \(error.message)")
        }
        let verb = save.original == nil ? "Saved" : "Replaced"
        let files = save.preview.files.count
        let extra = files == 0 ? "" : ", with \(files) other \(files == 1 ? "file" : "files")"
        return "\(verb) the skill \"\(save.name)\"\(extra). It is offered from the user's next message on,"
            + " in this chat and in every other agent chat."
    }
}
