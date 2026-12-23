import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Testing

@testable import AgentTools

/// Two scripted MCP servers behind a real server manager, for the tests of the tool
/// session and the loop. Nothing is started: the launcher hands the client transports that
/// answer from a script.
///
/// - **Notes** (`notes`): `search` (requires `query`), `add` (requires `text`, has a
///   title), and `peek`, which the server marks read-only.
/// - **Files** (`files`): `echo`.
struct ServerFixture {
    static let notesTools: [JSONValue] = [
        ScriptedServer.tool(
            "search",
            description: "Search the notes. Returns the matching lines.\nSecond line.",
            properties: ["query": ["type": "string"], "limit": ["type": "integer"]],
            required: ["query"]
        ),
        ScriptedServer.tool(
            "add",
            title: "Add a Note",
            description: "Add a note",
            properties: ["text": ["type": "string"]],
            required: ["text"]
        ),
        .object([
            "name": "peek", "description": "Look at a note without changing anything.",
            "inputSchema": ["type": "object"],
            "annotations": ["readOnlyHint": true, "destructiveHint": false],
        ]),
    ]

    let launcher: ScriptedLauncher
    let clock = ManualClock()
    let manager: MCPServerManager
    let notes = MCPServerConfiguration(name: "Notes", command: "notes")
    let files = MCPServerConfiguration(name: "Files", command: "files")
    let toolStore: SpyToolStore

    /// - Parameter notes: How the Notes server answers calls, by tool name.
    init(
        notes replies: [String: ScriptedReply] = [:],
        toolStore: SpyToolStore = SpyToolStore(),
        limits: MCPLimits = MCPLimits()
    ) async {
        launcher = ScriptedLauncher([
            "notes": ScriptedServer(tools: Self.notesTools, replies: replies),
            "files": ScriptedServer(),
        ])
        manager = .scripted(launcher, clock: MCPClock(clock), limits: limits)
        self.toolStore = toolStore
        await manager.setConfigurations([notes, files])
    }

    var access: ServerToolAccess {
        ServerToolAccess(manager: manager, permissions: toolStore)
    }

    var serverIDs: [UUID] { [notes.id, files.id] }

    /// The identifier a Notes tool's permission is saved under.
    func tool(_ name: String) -> MCPToolDescriptor.ID {
        MCPToolDescriptor.ID(serverID: notes.id, name: name)
    }

    /// The Notes server's transport, once it has been started.
    var notesTransport: ScriptedTransport {
        get throws {
            // Not `#require`: tests poll this while they wait for the server to be started.
            guard let transport = launcher.transport(for: "notes") else { throw NotStarted() }
            return transport
        }
    }

    struct NotStarted: Error {}

    /// A session with both servers switched on and their tools prepared.
    func session(
        in sandbox: Sandbox,
        type: SessionType = .agent,
        privacy: PrivacyMode = .persisted,
        store: any PermissionStore = InMemoryPermissionStore(),
        limits: ToolLimits = ToolLimits(),
        prompter: Prompter = Prompter(),
        inference: (any InferenceServing)? = nil,
        withFolder: Bool = true
    ) async throws -> ToolSession {
        let session = try ToolSession.make(
            in: sandbox,
            type: type,
            privacy: privacy,
            store: store,
            limits: limits,
            prompter: prompter,
            servers: access,
            serverIDs: serverIDs,
            inference: inference,
            withFolder: withFolder
        )
        #expect(await session.prepareTools().unavailable.isEmpty)
        return session
    }
}

/// A store of server tools' permissions that records every use of it, and can be made to fail.
actor SpyToolStore: ServerToolPermissionStore {
    struct Unavailable: Error {}

    private(set) var reads: [MCPToolDescriptor.ID] = []
    private(set) var writes: [MCPToolDescriptor.ID: PermissionMode] = [:]
    private var modes: [MCPToolDescriptor.ID: PermissionMode]
    private let failsToRead: Bool
    private let failsToWrite: Bool

    init(
        modes: [MCPToolDescriptor.ID: PermissionMode] = [:],
        failsToRead: Bool = false,
        failsToWrite: Bool = false
    ) {
        self.modes = modes
        self.failsToRead = failsToRead
        self.failsToWrite = failsToWrite
    }

    var useCount: Int { reads.count + writes.count }

    func permissionMode(forTool tool: MCPToolDescriptor.ID) throws -> PermissionMode {
        reads.append(tool)
        if failsToRead { throw Unavailable() }
        return modes[tool] ?? .ask
    }

    func setPermissionMode(_ mode: PermissionMode, forTool tool: MCPToolDescriptor.ID) throws {
        writes[tool] = mode
        if failsToWrite { throw Unavailable() }
        modes[tool] = mode
    }
}
