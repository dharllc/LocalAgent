import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// A fresh temporary folder for a tool chat to work in, removed when released. Tools change
/// real files, so no test touches anything outside one of these.
final class WorkFolder: Sendable {
    /// With symbolic links resolved (`/var` is a link on macOS), which is how a tool
    /// session names its working folder.
    let path: String

    init(_ name: String = "work") throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "AppUIToolTests-\(UUID().uuidString)/\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let resolved = try #require(realpath(url.path(percentEncoded: false), nil))
        defer { free(resolved) }
        path = String(cString: resolved)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }

    var url: URL { URL(filePath: path, directoryHint: .isDirectory) }

    func write(_ relativePath: String, _ content: String) throws {
        try Data(content.utf8).write(to: URL(filePath: path + "/" + relativePath))
    }

    /// The text of a file in the folder; `nil` if there is none.
    func read(_ relativePath: String) -> String? {
        FileManager.default.contents(atPath: path + "/" + relativePath).map { String(decoding: $0, as: UTF8.self) }
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: path + "/" + relativePath)
    }

    /// Everything in the folder, sorted. Two listings being equal shows nothing was created.
    func listing() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: path).sorted()
    }
}

extension ToolCall {
    static func read(_ path: String, id: String = "read-1") -> ToolCall {
        ToolCall(id: id, name: "read_file", arguments: ["path": .string(path)])
    }

    static func write(_ path: String, _ content: String, id: String = "write-1") -> ToolCall {
        ToolCall(id: id, name: "write_file", arguments: ["path": .string(path), "content": .string(content)])
    }

    static func edit(_ path: String, _ old: String, _ new: String, id: String = "edit-1") -> ToolCall {
        ToolCall(
            id: id,
            name: "edit_file",
            arguments: ["path": .string(path), "old_text": .string(old), "new_text": .string(new)]
        )
    }

    static func run(_ command: String, id: String = "run-1") -> ToolCall {
        ToolCall(id: id, name: "run_command", arguments: ["command": .string(command)])
    }

    static func list(id: String = "list-1") -> ToolCall {
        ToolCall(id: id, name: "list_files")
    }
}

/// A tool chat over the real tool loop, a real tool session in a temporary folder and the
/// real inference service. Only the model is scripted; the stores are the harness's fakes,
/// so a test can see every call made to them.
@MainActor
struct ToolChat {
    let harness: Harness
    let engine: ScriptedEngine
    let folder: WorkFolder
    let chat: ChatViewModel
    let store: FakeChatStore

    /// - Parameters:
    ///   - responses: What the model answers, one entry per step.
    ///   - allowed: Whether the working folder is already set to "always allow" in the
    ///     saved settings.
    ///   - skills: Whether the app has a skills folder (``skillsPath``), beside the
    ///     working folder. Without one there are no skills and neither skill tool.
    init(
        _ responses: [ScriptedEngine.Response] = [],
        type: SessionType = .agent,
        mode: PrivacyMode = .persisted,
        allowed: Bool = false,
        models: [ModelDescriptor] = [.tools, .primary],
        skills: Bool = false
    ) async throws {
        engine = ScriptedEngine(responses: responses)
        folder = try WorkFolder()
        harness = Harness(
            models: models,
            engine: engine,
            skillsFolder: skills
                ? URL(filePath: folder.path).deletingLastPathComponent().appending(path: "skills") : nil
        )
        await harness.skills.loaded()
        if allowed { harness.permissions.seed(alwaysAllow: folder.path) }
        (chat, store) = await harness.makeChat(mode: mode, selecting: .tools)
        chat.setSessionType(type)
        chat.setWorkingFolder(folder.url)
        await chat.saveTask?.value
        await settle()
    }

    var tools: ToolSessionViewModel { chat.tools }

    /// The skills folder of a chat made with `skills: true`.
    var skillsPath: String { (folder.path as NSString).deletingLastPathComponent + "/skills" }

    /// Puts a skill in the skills folder, as if it had been there before, and has the
    /// app's directory read it.
    func addSkill(_ name: String, _ description: String = "Does a thing.", body: String = "Do the thing.") async throws
    {
        let url = URL(filePath: skillsPath).appending(path: "\(name)/SKILL.md")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: \(name)\ndescription: \(description)\n---\n\n\(body)\n".utf8).write(to: url)
        await harness.skills.reload()
    }

    /// Lets the session's setting and changed files reach the view model.
    func settle() async {
        await tools.modeTask?.value
        await tools.refresh()
    }

    /// Sends a message and waits for the turn to end.
    func run(_ text: String = "Do the thing") async {
        chat.send(text)
        await chat.generationTask?.value
    }

    /// Sends a message and waits until the turn asks for permission.
    func runUntilAsked(_ text: String = "Do the thing") async {
        chat.send(text)
        await eventually("the turn asked for permission") { tools.pendingRequest != nil }
    }

    /// The tool rows of the transcript, in order.
    var rows: [ToolCallViewModel] { chat.messages.flatMap(\.toolCalls) }

    /// What the model was sent at each step, without the system prompt.
    func requests() async -> [[ChatMessage]] {
        await engine.requests.map { $0.messages.filter { $0.role != .system } }
    }
}
