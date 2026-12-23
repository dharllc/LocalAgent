import AppCore
import Foundation
import Inference
import MCPClient
import Testing

@testable import AgentTools

/// The M5 "done when" in miniature, with nothing faked: a real model from the Hugging Face
/// cache calls a tool of a real MCP server, a child process started through the login
/// shell, after the call is approved.
///
/// Off by default, like the other tests in this folder: run with `LOCALAGENT_MODEL_TESTS=1`,
/// and `LOCALAGENT_TEST_TOOL_MODEL` to name the tool-capable model. The server is the
/// client's own fixture (`Tests/MCPClientTests/Fixtures/fixture-server.sh`), a shell script
/// that uses nothing outside the repository.
@Suite(.enabled(if: LoopModelTests.isEnabled), .serialized)
struct ServerToolModelTests {
    /// What the fixture's `arguments` tool returns cannot be guessed: it is these.
    static let serverArguments = ["K7-ALPHA", "two words"]

    static var fixture: String {
        URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "MCPClientTests/Fixtures/fixture-server.sh")
            .path(percentEncoded: false)
    }

    @Test(.enabled(if: LoopModelTests.toolModel != nil), .timeLimit(.minutes(10)))
    func aRealModelCallsARealServersTool() async throws {
        let model = try #require(LoopModelTests.toolModel)
        let server = MCPServerConfiguration(
            name: "Fixture",
            command: "/bin/sh",
            arguments: [Self.fixture, "legacy"] + Self.serverArguments
        )
        let manager = MCPServerManager(client: MCPClientInfo(name: "LocalAgent Tests", version: "1"))
        await manager.setConfigurations([server])
        let permissions = InMemoryServerToolPermissionStore()

        // A chat with tools and no working folder: the server's tools are all it has.
        let loop = try ToolLoop(
            inference: LoopModelTests.service,
            workingFolder: nil,
            sessionType: .agent,
            privacyMode: .persisted,
            permissionStore: InMemoryPermissionStore(),
            servers: ServerToolAccess(manager: manager, permissions: permissions),
            serverIDs: [server.id]
        )
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [
                ChatMessage(
                    role: .user,
                    content:
                        "Use your tool to find out which arguments the server was started with, and tell me what they are."
                )
            ],
            settings: GenerationSettings(temperature: 0, maxTokens: 400, seed: 1)
        )

        let turn = await record(loop.run(request, using: model)) { event in
            if case .permissionRequested(let asked) = event {
                LoopModelTests.note("server tool: asked about \(asked.toolName)")
                loop.answer(.allowOnce, to: asked)
            }
        }
        await manager.stopAll()

        let calls = turn.replies.flatMap(\.toolCalls)
        LoopModelTests.note("server tool: ended \(String(describing: turn.ending)); calls: \(calls.map(\.name))")
        LoopModelTests.note("server tool: answer: \(turn.replies.last?.content ?? "")")
        // The model was offered the server's two tools and nothing else.
        #expect(loop.session.toolSpecs.map(\.name) == ["Fixture__arguments", "Fixture__environment"])
        #expect(turn.ending == .answered)
        // It called the tool, was asked first, and got the server's real answer.
        let call = try #require(calls.first { $0.name == "Fixture__arguments" })
        #expect(call.server?.toolName == "arguments")
        #expect(turn.permissionRequests.contains { $0.callID == call.id })
        let result = try #require(turn.results.first { $0.callID == call.id })
        #expect(result.content == "[K7-ALPHA][two words]")
        #expect(result.isError == false)
        // And its answer says what the tool returned.
        #expect(turn.replies.last?.content.contains("K7-ALPHA") == true)
        expectCallsAndResultsPaired(turn.messages)
    }
}
