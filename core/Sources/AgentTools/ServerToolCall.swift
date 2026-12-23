import AppCore
import Foundation
import MCPClient

/// What a tool session needs to use the tools of MCP servers: the app's one server
/// manager, and where "always allow" for a server's tool is saved.
public struct ServerToolAccess: Sendable {
    /// The owner of every server's process, shared by every chat.
    public var manager: MCPServerManager
    /// Where "always allow" is saved for persisted chats. Pass the app's one store whatever
    /// the chat's mode is; the session decides whether to use it.
    public var permissions: any ServerToolPermissionStore
    /// False while old grants for this name are awaiting revocation.
    var acceptsSavedGrants: @Sendable (UUID) async -> Bool

    public init(
        manager: MCPServerManager,
        permissions: any ServerToolPermissionStore,
        acceptsSavedGrants: @escaping @Sendable (UUID) async -> Bool = { _ in true }
    ) {
        self.manager = manager
        self.permissions = permissions
        self.acceptsSavedGrants = acceptsSavedGrants
    }

    /// No servers: a manager that has none configured, and so starts nothing.
    public static func none() -> ServerToolAccess {
        ServerToolAccess(
            manager: MCPServerManager(client: MCPClientInfo(name: "LocalAgent", version: "0")),
            permissions: InMemoryServerToolPermissionStore()
        )
    }
}

/// A server that a turn wanted tools from and could not get them from.
public struct ServerProblem: Identifiable, Hashable, Sendable {
    public var serverID: UUID
    public var serverName: String
    /// Why, in words fit to show.
    public var reason: String
    /// Whether the server was running all the same: it was there, and did not give its
    /// tool list when asked again (it answered with an error, or not in time). Such a
    /// problem is not over when the server is seen running, as one of starting is.
    public var isRunning: Bool

    public var id: UUID { serverID }

    public init(serverID: UUID, serverName: String, reason: String, isRunning: Bool = false) {
        self.serverID = serverID
        self.serverName = serverName
        self.reason = reason
        self.isRunning = isRunning
    }
}

/// A call to a tool of an MCP server, ready to go through the gate.
///
/// Every such call is a modifying call, whatever the server says about the tool: the app
/// cannot know what a server's tool does, as it cannot know what a command does
/// (docs/decisions.md, 0009).
struct PreparedServerCall: GatedAction, Hashable {
    let server: ToolCallServer
    /// The arguments as the model wrote them. This is what the user is shown and what the
    /// server is sent.
    let arguments: [String: JSONValue]
    let timeLimitSeconds: Int
    /// The configured program that supplied the offered tool.
    var serverDefinition: MCPServerManager.Definition?

    var permissionAction: PermissionAction {
        .callServerTool(
            ServerToolCallPreview(server: server, arguments: arguments, timeLimitSeconds: timeLimitSeconds)
        )
    }

    var serverTool: MCPToolDescriptor.ID? {
        MCPToolDescriptor.ID(serverID: server.serverID, name: server.toolName)
    }

}

enum ServerToolCall {
    /// Sends a call the gate allowed to its server and waits for the answer, the time
    /// limit, or the caller's cancellation.
    ///
    /// **The app cannot know what the tool does.** That is why the call cannot be sent
    /// without an authorization. This is the only place in the app that calls a server's tool.
    ///
    /// **A call that was stopped is not sent.** If the caller is cancelled already (Stop
    /// was pressed between the gate's answer and this), nothing is asked of the manager:
    /// no server is started for it and nothing is written. The client holds the same line
    /// once more at the last moment (`MCPConnection`): a call cancelled at any point before
    /// its request is handed to the server's transport fails with `MCPError.cancelled` and
    /// the server never sees it. Only a stop that comes after that can find the server
    /// already acting; ``stopped(after:)`` says which of the two happened.
    static func perform(
        _ authorization: Authorization<PreparedServerCall>,
        using manager: MCPServerManager
    ) async -> Result<MCPToolCallResult, MCPError> {
        let call = authorization.action
        guard !Task.isCancelled else { return .failure(.cancelled) }
        do throws(MCPError) {
            return .success(
                try await manager.callTool(
                    serverID: call.server.serverID,
                    name: call.server.toolName,
                    arguments: call.arguments,
                    timeout: .seconds(call.timeLimitSeconds),
                    // The program the user was asked about, and no other.
                    definition: call.serverDefinition
                )
            )
        } catch {
            return .failure(error)
        }
    }

    /// What a call that was stopped is answered with, which depends on how far it had got.
    ///
    /// A call that never reached the server was simply stopped. One that had been sent
    /// cannot be taken back: the server was told it is cancelled and its answer is ignored,
    /// but it may have done what was asked, and the transcript must not say otherwise.
    static func stopped(after outcome: Result<MCPToolCallResult, MCPError>) -> ToolFailure {
        if case .failure(let error) = outcome, !error.mayHaveReachedServer { return .stopped }
        return .stoppedAfterSending
    }

    /// What the model is given for a call: the tool's text, cut the way a command's output
    /// is, with a note of what was not text; or why the call itself failed.
    static func report(
        _ outcome: Result<MCPToolCallResult, MCPError>,
        for call: ToolCall,
        limits: ToolLimits
    ) -> ToolResult {
        switch outcome {
        case .success(let result):
            var kept = OutputBuffer(limit: limits.serverResultMaxBytes)
            kept.append(ArraySlice(Array(result.text.utf8)))
            let note = omissionNote(for: result).map { "\n" + $0 } ?? ""
            return ToolResult(callID: call.id, toolName: call.name, content: kept.text + note, isError: result.isError)
        case .failure(let error):
            return ToolResult(callID: call.id, toolName: call.name, content: error.message, isError: true)
        }
    }

    /// Says what a result held that the model is not shown. `nil` when it was all text.
    static func omissionNote(for result: MCPToolCallResult) -> String? {
        let kinds: [(count: Int, one: String, many: String)] = [
            (result.imageCount, "image", "images"),
            (result.audioCount, "audio clip", "audio clips"),
            (result.binaryResourceCount, "binary resource", "binary resources"),
            (result.unknownContentCount, "item of an unknown kind", "items of an unknown kind"),
        ]
        let parts = kinds.filter { $0.count > 0 }.map { "\($0.count) \($0.count == 1 ? $0.one : $0.many)" }
        guard !parts.isEmpty else { return nil }
        return "[Not shown: \(parts.joined(separator: ", ")). This app passes on only the text of a tool's result.]"
    }
}
