import AgentTools
import AppCore
import Foundation

/// One line of a unified diff, as the permission prompt shows it.
struct DiffLine: Identifiable, Hashable {
    enum Kind: Hashable {
        /// `--- a/path` and `+++ b/path`.
        case fileHeader
        /// `@@ -1,3 +1,4 @@`.
        case hunkHeader
        case added
        case removed
        case context
        /// Not part of either file: "\ No newline at end of file", the notice that the diff
        /// was cut off, or the note that a binary file is replaced.
        case note
    }

    /// The line's position in the diff.
    let id: Int
    let kind: Kind
    /// The line as it is in the diff, marker included.
    let text: String

    /// The `+`, `-` or space a line of a file begins with in a diff. Empty for the other kinds.
    var marker: String {
        switch kind {
        case .added, .removed, .context: String(text.prefix(1))
        case .fileHeader, .hunkHeader, .note: ""
        }
    }

    /// The line without its marker: the text of the file's line, or the whole line for a
    /// header or a note.
    var content: String {
        marker.isEmpty ? text : String(text.dropFirst())
    }

    /// Splits a diff made by the tool session (`FileChangePreview.diff`) into lines.
    ///
    /// The file header ends at the first hunk. From there on a line is what its first
    /// character says, so a removed line whose text begins with `--` is still a removed
    /// line and not a header.
    static func parse(_ diff: String) -> [DiffLine] {
        var inHunks = false
        return diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { index, line in
            let kind: Kind
            if line.hasPrefix("@@") {
                inHunks = true
                kind = .hunkHeader
            } else if !inHunks {
                kind = line.hasPrefix("--- ") || line.hasPrefix("+++ ") ? .fileHeader : .note
            } else if line.hasPrefix("+") {
                kind = .added
            } else if line.hasPrefix("-") {
                kind = .removed
            } else if line.hasPrefix(" ") || line.isEmpty {
                kind = .context
            } else {
                kind = .note
            }
            return DiffLine(id: index, kind: kind, text: String(line))
        }
    }
}

/// What a permission prompt says: exactly what the call will do, in the words the window
/// uses. Everything shown comes from the request the permission gate made, which is made
/// from the very action that is then carried out (docs/spec/agent-tools.md, "The prompt").
struct PermissionPromptContent: Hashable {
    enum Detail: Hashable {
        /// `write_file` or `edit_file`: the diff, line by line.
        case diff([DiffLine], isTruncated: Bool)
        /// `run_command`: the exact command line, never shortened.
        case command(String)
        /// A tool of an MCP server: the arguments exactly as they will be sent, as indented
        /// JSON, never shortened.
        case serverCall(argumentsJSON: String)
    }

    static let allowOnceTitle = "Allow Once"
    static let alwaysAllowTitle = "Always Allow in This Folder"
    static let alwaysAllowToolTitle = "Always Allow This Tool"
    static let skillCaution =
        "A skill is offered to the model in every agent chat from then on. Saving one always asks."
    static let skillRemovalCaution =
        "The skill's folder and everything in it is removed. This cannot be undone. Removing one always asks."
    static let denyTitle = "Deny"
    static let serverToolCaution =
        "This tool is provided by a program you added. LocalAgent cannot know what it does."
    static let truncatedNotice =
        "This diff is too long to show in full. The counts above cover the whole change."

    let title: String
    /// The file's path, the folder the command runs in, or the server tool's name (with its
    /// title, when it has one).
    let subject: String
    /// Lines added and removed, or the call's time limit.
    let summary: String
    let detail: Detail
    /// What "always allow" would apply to: the working folder, or one tool of a server.
    /// Nothing, for saving a skill.
    let scope: PermissionScope
    /// The name of the server whose tool is called. `nil` for a built-in tool.
    let serverName: String?
    /// Said under an "always allow" choice, so the choice is made knowingly. Empty where
    /// there is no such choice.
    let alwaysAllowExplanation: String
    /// The files copied with a skill that is added from a folder, or the other files that
    /// go with a skill that is removed. Empty otherwise.
    let copiedFiles: [String]
    /// What is said under the detail, so the choice is made knowingly. `nil` for a file
    /// change and a command.
    let caution: String?

    /// - Parameter privacyMode: The chat's mode. "Always allow" for a server's tool is saved
    ///   for a persisted chat and lasts for the chat alone in an anonymous one, and the
    ///   prompt says which.
    init(_ request: PermissionRequest, privacyMode: PrivacyMode = .persisted) {
        scope = request.scope
        switch request.action {
        case .removeSkill(let preview):
            title = "Remove this skill?"
            serverName = nil
            alwaysAllowExplanation = ""
            caution = Self.skillRemovalCaution
            subject = preview.name
            let files = preview.files.count
            summary =
                "−\(preview.document.linesRemoved) \(preview.document.linesRemoved == 1 ? "line" : "lines") of SKILL.md"
                + (files == 0 ? "" : " and \(files) other \(files == 1 ? "file" : "files")")
            copiedFiles = preview.files
            detail = .diff(DiffLine.parse(preview.document.diff), isTruncated: preview.document.isDiffTruncated)
        case .saveSkill(let preview):
            title = preview.replacesSkill ? "Replace this skill?" : "Add this skill?"
            caution = Self.skillCaution
            serverName = nil
            alwaysAllowExplanation = ""
            subject = preview.name
            let lines = Self.lineCounts(added: preview.document.linesAdded, removed: preview.document.linesRemoved)
            if let folder = preview.sourceFolder {
                let files = preview.files.count
                summary =
                    lines + " in SKILL.md · copied from \(folder)"
                    + (files == 0 ? "" : " with \(files) other \(files == 1 ? "file" : "files")")
            } else {
                summary = lines
            }
            copiedFiles = preview.files
            detail = .diff(DiffLine.parse(preview.document.diff), isTruncated: preview.document.isDiffTruncated)
        case .changeFile(let preview):
            title = preview.change == .created ? "Create a new file?" : "Change this file?"
            copiedFiles = []
            caution = nil
            serverName = nil
            alwaysAllowExplanation = Self.alwaysAllowExplanation(for: Self.folder(of: request.scope))
            subject = preview.path
            summary = Self.lineCounts(added: preview.linesAdded, removed: preview.linesRemoved)
            detail = .diff(DiffLine.parse(preview.diff), isTruncated: preview.isDiffTruncated)
        case .runCommand(let command, let timeLimitSeconds):
            title = "Run this command?"
            copiedFiles = []
            caution = nil
            serverName = nil
            alwaysAllowExplanation = Self.alwaysAllowExplanation(for: Self.folder(of: request.scope))
            subject = Self.folder(of: request.scope)
            summary = Self.timeLimit(timeLimitSeconds)
            detail = .command(command)
        case .callServerTool(let call):
            title = "Call this tool?"
            copiedFiles = []
            caution = Self.serverToolCaution
            serverName = call.server.serverName
            let grant = "The model will call \(call.server.toolName) of \(call.server.serverName) without asking"
            switch privacyMode {
            case .persisted:
                alwaysAllowExplanation =
                    grant + ", in every saved chat. Other tools of the server still ask. Change it in Settings > "
                    + "MCP Servers, or take it back with Ask Again for Every Tool in this chat's Tools menu."
            case .anonymous:
                alwaysAllowExplanation =
                    grant + ", for the rest of this zero retention chat only. It is not saved and is not listed in "
                    + "Settings. Ask Again for Every Tool in the Tools menu takes it back."
            }
            subject = Self.toolLabel(call.server)
            summary = Self.timeLimit(call.timeLimitSeconds)
            detail = .serverCall(argumentsJSON: call.argumentsJSON)
        }
    }

    /// The working folder "always allow" would apply to. `nil` for a server's tool.
    var workingFolder: String? {
        if case .workingFolder(let folder) = scope { folder } else { nil }
    }

    /// What the "always allow" button is called: it names what the choice covers. `nil`
    /// for saving a skill, which is asked about every time, so there is no such button.
    var alwaysAllowLabel: String? {
        switch scope {
        case .workingFolder: Self.alwaysAllowTitle
        case .serverTool: Self.alwaysAllowToolTitle
        case .skills: nil
        }
    }

    /// The folder a scope names. A server tool's names none.
    private static func folder(of scope: PermissionScope) -> String {
        if case .workingFolder(let folder) = scope { folder } else { "" }
    }

    /// A server tool's own name, with its name for people after it when it has one.
    static func toolLabel(_ server: ToolCallServer) -> String {
        guard let title = server.toolTitle, !title.isEmpty, title != server.toolName else { return server.toolName }
        return "\(server.toolName) (\(title))"
    }

    static func timeLimit(_ seconds: Int) -> String {
        "Time limit: \(seconds) \(seconds == 1 ? "second" : "seconds")"
    }

    static func alwaysAllowExplanation(for folder: String) -> String {
        "The model will change files and run commands in \(folder) without asking. "
            + "Commands are not confined to that folder."
    }

    static func lineCounts(added: Int, removed: Int) -> String {
        "+\(added) −\(removed) \(added + removed == 1 ? "line" : "lines")"
    }
}
