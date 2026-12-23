import AppCore
import MCPClient
import Foundation

// The permission gate (AGENTS.md hard rule 5: anything that modifies needs permission).
//
// How the rule is kept by construction, not by care:
//
// - The code that writes a file, starts a command, sends a call to an MCP server or saves
//   a skill takes an `Authorization`, and takes what to do from inside it. It has no other
//   way to learn what to write, run, send or save.
// - An `Authorization` can only be made in this file (its initializer is `fileprivate`),
//   and this file makes one in exactly one place: `PermissionGate.authorize`, after the
//   setting for the folder (or, for a server's tool, for that tool) or the user allowed
//   that very action. Saving a skill has no setting: the user is asked every time.
// - What the user is shown is derived from the same value that is then carried out, so the
//   prompt cannot describe one thing while another happens.

/// The user's answer to a permission prompt.
public enum PermissionDecision: String, Hashable, Sendable, CaseIterable {
    /// Carry out this one call.
    case allowOnce
    /// Carry out this call, and stop asking: in this working folder, or, for a call to an
    /// MCP server's tool, for that tool. Saving a skill cannot be allowed for good: there
    /// this is the same as ``allowOnce``.
    case alwaysAllow
    /// Do not carry it out. The model is told it was denied.
    case deny
}

/// A file a tool session created or changed.
public struct ChangedFile: Identifiable, Hashable, Sendable {
    public enum Change: String, Hashable, Sendable {
        /// The file did not exist before the session wrote it.
        case created
        case modified
    }

    /// Relative to the working folder.
    public let path: String
    public let change: Change

    public var id: String { path }

    public init(path: String, change: Change) {
        self.path = path
        self.change = change
    }
}

/// What a `write_file` or `edit_file` call will do to a file.
public struct FileChangePreview: Hashable, Sendable {
    /// The file's path relative to the working folder.
    public let path: String
    /// Whether the call creates the file or changes an existing one.
    public let change: ChangedFile.Change
    /// A unified diff from the file as it is now to the file as it will be. A very long
    /// diff is cut off, and its last line says so.
    public let diff: String
    /// Lines added and removed over the whole change, including any part cut off from ``diff``.
    public let linesAdded: Int
    public let linesRemoved: Int
    public let isDiffTruncated: Bool
}

/// Exactly what a modifying tool call will do.
public enum PermissionAction: Hashable, Sendable {
    /// `write_file` or `edit_file`: the path and the diff.
    case changeFile(FileChangePreview)
    /// `run_command`: the exact command line, and the time it is given.
    case runCommand(command: String, timeLimitSeconds: Int)
    /// A call to a tool of an MCP server: the server, the tool and the exact arguments.
    case callServerTool(ServerToolCallPreview)
    /// `save_skill`: the skill, the change to its `SKILL.md`, and what is copied with it.
    case saveSkill(SkillSavePreview)
    /// `remove_skill`: the skill, its `SKILL.md`, and the other files that go with it.
    case removeSkill(SkillRemovalPreview)
}

/// What a call to an MCP server's tool will send.
public struct ServerToolCallPreview: Hashable, Sendable {
    /// The server and the tool, by the names the user knows them under.
    public let server: ToolCallServer
    /// The arguments exactly as they will be sent.
    public let arguments: [String: JSONValue]
    /// How long the call may take.
    public let timeLimitSeconds: Int

    /// The arguments as indented JSON, keys in sorted order. Nothing is left out. A call
    /// with no arguments reads `{}`.
    public var argumentsJSON: String {
        arguments.isEmpty ? "{}" : JSONValue.object(arguments).jsonString(pretty: true)
    }
}

/// What "always allow" applies to when it is given in answer to a request.
public enum PermissionScope: Hashable, Sendable {
    /// Every modifying built-in tool in this working folder.
    case workingFolder(String)
    /// This one tool of an MCP server, in every chat. Never the server as a whole, and
    /// never a folder.
    case serverTool(MCPToolDescriptor.ID)
    /// Nothing: the skills. A skill changes what every later agent chat is told, so saving
    /// one asks every time, whatever the folder's setting is.
    case skills
}

/// A modifying tool call waiting for the user's decision.
public struct PermissionRequest: Identifiable, Hashable, Sendable {
    /// The ``AppCore/ToolCall/id`` of the call.
    public let callID: String
    public let toolName: String
    /// What "always allow" would apply to.
    public let scope: PermissionScope
    public let action: PermissionAction
    /// The server definition that supplied the tool shown in this request.
    var serverDefinition: MCPServerManager.Definition?

    public var id: String { callID }

    /// The session's working folder, for a call to a built-in tool.
    public var workingFolder: String? {
        if case .workingFolder(let path) = scope { path } else { nil }
    }
}

extension PermissionRequest {
    /// A request about a built-in tool's call: "always allow" would apply to the working folder.
    init(callID: String, toolName: String, workingFolder: String, action: PermissionAction) {
        self.init(callID: callID, toolName: toolName, scope: .workingFolder(workingFolder), action: action)
    }
}

/// Asks the user about one modifying tool call. The session waits for the answer.
///
/// If the task running the call is cancelled while this is waiting (the user pressed Stop),
/// return promptly with any decision. It is ignored: a stopped call is never carried out,
/// and "always allow" is not saved from it.
public typealias PermissionPrompt = @Sendable (PermissionRequest) async -> PermissionDecision

/// Something that changes the user's machine, and can say exactly how.
protocol GatedAction: Sendable {
    var permissionAction: PermissionAction { get }
    /// The server's tool the action calls. `nil` for the built-in tools, whose setting is
    /// the working folder's.
    var serverTool: MCPToolDescriptor.ID? { get }
    var serverDefinition: MCPServerManager.Definition? { get }
    /// Whether the user is asked about the action every time, whatever is set to "always
    /// allow". True for saving a skill.
    var asksEveryTime: Bool { get }
}

extension GatedAction {
    var serverTool: MCPToolDescriptor.ID? { nil }
    var serverDefinition: MCPServerManager.Definition? { nil }
    var asksEveryTime: Bool { false }
}

/// Proof that the gate allowed `action`. See the note at the top of this file.
struct Authorization<Action: GatedAction>: Sendable {
    let action: Action

    fileprivate init(_ action: Action) {
        self.action = action
    }
}

/// Decides whether a modifying tool call may run: the setting for the working folder (for
/// a server's tool: the setting for that tool), or else the user.
///
/// The two kinds of setting are separate. A folder's "always allow" does not cover a
/// server's tools, and a tool's does not cover the folder.
struct PermissionGate: Sendable {
    /// `nil` in a chat that has no working folder, which has no built-in tools either.
    let workingFolder: String?
    private let store: any PermissionStore
    private let serverTools: any ServerToolPermissionStore
    private let acceptsSavedGrants: @Sendable (UUID) async -> Bool
    /// An anonymous chat's own grants to servers' tools, which live and die with the
    /// session. `nil` for a persisted chat, whose grants are the saved ones.
    private let sessionGrants: InMemoryServerToolPermissionStore?
    private let prompt: PermissionPrompt

    /// - Parameter persistentStore: Where "always allow" is saved for a persisted chat. An
    ///   anonymous chat does not keep it: it gets a store of its own that lives and dies
    ///   with the session, so its folder path cannot reach the disk and a saved setting
    ///   cannot be read into it either (hard rule 3).
    /// - Parameter serverToolStore: The same for the tools of MCP servers, and treated the
    ///   same way: an anonymous chat neither reads nor writes it.
    init(
        workingFolder: String?,
        privacyMode: PrivacyMode,
        persistentStore: any PermissionStore,
        serverToolStore: any ServerToolPermissionStore,
        acceptsSavedGrants: @escaping @Sendable (UUID) async -> Bool = { _ in true },
        prompt: @escaping PermissionPrompt
    ) {
        self.workingFolder = workingFolder
        self.prompt = prompt
        self.acceptsSavedGrants = acceptsSavedGrants
        switch privacyMode {
        case .persisted:
            store = persistentStore
            serverTools = serverToolStore
            sessionGrants = nil
        case .anonymous:
            let grants = InMemoryServerToolPermissionStore()
            store = InMemoryPermissionStore()
            serverTools = grants
            sessionGrants = grants
        }
    }

    /// The folder's setting. A store that cannot be read counts as "ask", and so does a
    /// chat with no folder.
    func mode() async -> PermissionMode {
        guard let workingFolder else { return .ask }
        return await mode(of: .workingFolder(workingFolder))
    }

    /// Sets the folder's setting. Does nothing in a chat with no folder.
    func setMode(_ mode: PermissionMode) async throws {
        guard let workingFolder else { return }
        try await setMode(mode, of: .workingFolder(workingFolder))
    }

    /// Takes back every "always allow" this session gave a server's tool. Only an anonymous
    /// chat has grants of its own; a persisted chat's are the saved ones, changed where
    /// they are saved.
    func forgetSessionGrants() async {
        await sessionGrants?.removeAll()
    }

    /// The setting for a folder or for a server's tool. One that cannot be read counts as "ask".
    func mode(of scope: PermissionScope) async -> PermissionMode {
        switch scope {
        case .workingFolder(let path): (try? await store.permissionMode(forWorkingFolder: path)) ?? .ask
        case .serverTool(let tool): (try? await serverTools.permissionMode(forTool: tool)) ?? .ask
        case .skills: .ask
        }
    }

    func setMode(_ mode: PermissionMode, of scope: PermissionScope) async throws {
        switch scope {
        case .workingFolder(let path): try await store.setPermissionMode(mode, forWorkingFolder: path)
        case .serverTool(let tool): try await serverTools.setPermissionMode(mode, forTool: tool)
        // There is nothing to save: saving a skill always asks.
        case .skills: break
        }
    }

    /// Allows `action` if what it falls under is set to always allow (the working folder,
    /// or for a call to a server's tool that tool), or else if the user says so. An action
    /// that asks every time (saving a skill) falls under nothing, and is the user's to allow.
    ///
    /// - Returns: The authorization to carry the action out, or `nil` if the user denied
    ///   it. Also `nil` for a built-in tool's action in a chat with no working folder:
    ///   there is nothing such an action could apply to.
    func authorize<Action: GatedAction>(_ action: Action, for call: ToolCall) async -> Authorization<Action>? {
        let folder = workingFolder.map(PermissionScope.workingFolder)
        let settled = action.asksEveryTime ? PermissionScope.skills : nil
        guard let scope = settled ?? action.serverTool.map(PermissionScope.serverTool) ?? folder else { return nil }
        let request = PermissionRequest(
            callID: call.id,
            toolName: call.name,
            scope: scope,
            action: action.permissionAction,
            serverDefinition: action.serverDefinition
        )
        guard await allows(request) else { return nil }
        return Authorization(action)
    }

    private func allows(_ request: PermissionRequest) async -> Bool {
        var scope = request.scope
        var acceptsGrants = true
        if case .serverTool(let tool) = scope {
            if sessionGrants == nil {
                acceptsGrants = await acceptsSavedGrants(tool.serverID)
            } else if let definition = request.serverDefinition {
                // The key exists only inside this anonymous session. Removing or
                // replacing the definition gives its tools a fresh key.
                scope = .serverTool(MCPToolDescriptor.ID(serverID: definition.id, name: tool.name))
            }
        }
        if acceptsGrants, await mode(of: scope) == .alwaysAllow { return true }
        let decision = await prompt(request)
        // A call stopped while the user was being asked is not carried out, and whatever
        // answer the closing prompt gave is not acted on or saved.
        guard !Task.isCancelled else { return false }
        switch decision {
        case .deny:
            return false
        case .allowOnce:
            return true
        case .alwaysAllow:
            // If the setting cannot be saved, this call still runs: the user allowed it.
            // The next one asks again. That is also what happens when the store refuses
            // the grant because the server was removed, or given another program, while
            // the user was being asked.
            if acceptsGrants { try? await grant(scope, definition: request.serverDefinition) }
            return true
        }
    }

    /// Saves "always allow" given in answer to a prompt. For a server's tool the store is
    /// told which program the prompt was about.
    private func grant(_ scope: PermissionScope, definition: MCPServerManager.Definition?) async throws {
        guard case .serverTool(let tool) = scope, let definition else {
            return try await setMode(.alwaysAllow, of: scope)
        }
        try await serverTools.allowAlways(tool, ofServerLaunching: definition.launchFingerprint) {
            definition.isCurrent
        }
    }
}

/// Permission settings held in memory only. An anonymous chat's tool session makes its own;
/// it is also what tests and previews use in place of the database.
public actor InMemoryPermissionStore: PermissionStore {
    private var modes: [String: PermissionMode] = [:]

    public init() {}

    public func permissionMode(forWorkingFolder path: String) -> PermissionMode {
        modes[path] ?? .ask
    }

    public func setPermissionMode(_ mode: PermissionMode, forWorkingFolder path: String) {
        modes[path] = mode
    }
}

/// Permission settings for the tools of MCP servers, held in memory only. An anonymous
/// chat's tool session makes its own; it is also what tests use in place of the database.
public actor InMemoryServerToolPermissionStore: ServerToolPermissionStore {
    private var allowed: Set<MCPToolDescriptor.ID> = []

    public init() {}

    public func permissionMode(forTool tool: MCPToolDescriptor.ID) -> PermissionMode {
        allowed.contains(tool) ? .alwaysAllow : .ask
    }

    public func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) {
        switch mode {
        case .alwaysAllow: allowed.insert(tool)
        case .ask: allowed.remove(tool)
        }
    }

    /// Every tool asks again.
    public func removeAll() {
        allowed = []
    }
}
