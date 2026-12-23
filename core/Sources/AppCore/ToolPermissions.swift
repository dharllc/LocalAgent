/// How modifying tool calls are treated in one working folder, and how calls to one tool of
/// an MCP server are. See docs/spec/agent-tools.md. Raw values are the `mode` column values
/// of `folder_permissions` and `mcp_tool_permissions`.
public enum PermissionMode: String, Codable, Sendable, CaseIterable {
    /// Every modifying tool call pauses and shows what it will do. The default.
    case ask
    /// Modifying tool calls in this folder run without pausing.
    case alwaysAllow = "always_allow"
}

/// Where "always allow" is remembered, per working folder.
///
/// Declared here, beside the other shared types, so that `Persistence` can provide the
/// database-backed store and `AgentTools` can use it without either knowing the other.
///
/// A store is only ever used for a persisted chat. An anonymous chat's tool session keeps
/// its grant in memory and neither reads nor writes the store it was handed (hard rule 3:
/// saving a folder path would leave a trace of the chat).
public protocol PermissionStore: Sendable {
    /// The setting for a folder. A folder nobody has set is `.ask`.
    ///
    /// - Parameter path: The folder's absolute path with symbolic links resolved, which is
    ///   what a tool session reports as its working folder.
    func permissionMode(forWorkingFolder path: String) async throws -> PermissionMode

    /// Saves the setting for a folder. Setting `.ask` revokes "always allow".
    func setPermissionMode(_ mode: PermissionMode, forWorkingFolder path: String) async throws
}

/// Where "always allow" is remembered for the tools of MCP servers: per tool of a server,
/// never per server and never per folder. See docs/spec/mcp.md, "Permissions".
///
/// Like ``PermissionStore``, a store is only ever used for a persisted chat. An anonymous
/// chat's tool session keeps its grants in memory and neither reads nor writes the store it
/// was handed.
public protocol ServerToolPermissionStore: Sendable {
    /// The setting for a tool. A tool nobody has set is `.ask`.
    func permissionMode(forTool tool: MCPToolDescriptor.ID) async throws -> PermissionMode

    /// Saves the setting for a tool. Setting `.ask` revokes "always allow".
    ///
    /// The app's store saves "always allow" only for a tool whose server is defined now,
    /// and throws otherwise: a grant is never left for a server that is not there, where a
    /// later server of the same name would inherit it.
    func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) async throws

    /// Saves "always allow" for a tool, given in answer to a prompt about a call to it.
    ///
    /// The user was asked about a call to one program. `launch` says which:
    /// `MCPServerConfiguration.launchFingerprint` of the server as it was configured when
    /// the call was prepared. The app's store saves nothing, and throws, when the server is
    /// no longer defined or now starts something else: the answer was about the program
    /// that was there when the question was put, and must not become a grant to another.
    ///
    /// A store that does not know the servers (an anonymous chat's own, which lives and
    /// dies with its session) saves it as ``setPermissionMode(_:forTool:)`` does.
    func allowAlways(_ tool: MCPToolDescriptor.ID, ofServerLaunching launch: String) async throws

    /// A prompt also identifies the lifetime of the definition that supplied the tool.
    /// The app's store checks it before and after writing the grant.
    func allowAlways(_ tool: MCPToolDescriptor.ID, ofServerLaunching launch: String, whileCurrent: @Sendable () -> Bool)
        async throws
}

extension ServerToolPermissionStore {
    public func allowAlways(_ tool: MCPToolDescriptor.ID, ofServerLaunching launch: String) async throws {
        try await setPermissionMode(.alwaysAllow, forTool: tool)
    }

    public func allowAlways(
        _ tool: MCPToolDescriptor.ID,
        ofServerLaunching launch: String,
        whileCurrent: @Sendable () -> Bool
    ) async throws {
        if whileCurrent() { try await allowAlways(tool, ofServerLaunching: launch) }
    }
}
