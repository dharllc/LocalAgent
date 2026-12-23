import AppCore
import Foundation
import Inference
import MCPTestSupport
import Testing

@testable import AgentTools

/// The calls of a response are shown while it streams: as the model writes them, when the
/// engine can see that, and as soon as each is written, whatever the engine.
@Suite("Tool calls shown while the model writes them")
struct ToolCallDraftLoopTests {
    /// The calls as the turn showed them: each draft's call and whether it was written.
    private func shown(_ turn: TurnRecord) -> [(call: ToolCall, index: Int, isComplete: Bool)] {
        turn.events.compactMap { event in
            guard case .toolCallDraft(let call, let index, let isComplete) = event else { return nil }
            return (call, index, isComplete)
        }
    }

    @Test("A call is shown from the moment the model starts it, as it grows, and once it is written")
    func aCallIsShownWhileItIsWritten() async throws {
        let call = ToolCall.read("notes.txt")
        let harness = try await LoopHarness([
            .drafting(call, through: [[:], ["path": "no"], ["path": "notes.txt"]], saying: "Let me look."),
            .reply("It says hi."),
        ])
        try harness.sandbox.write("notes.txt", "hi\n")

        let turn = await harness.turn()

        #expect(
            turn.drafts == [
                "writing 0: read_file {}",
                #"writing 0: read_file {"path":"no"}"#,
                #"writing 0: read_file {"path":"notes.txt"}"#,
                #"wrote 0: read_file {"path":"notes.txt"}"#,
            ]
        )
        // Until it is written the call has no identifier; then it is the call itself.
        let drafts = shown(turn)
        #expect(drafts.filter { !$0.isComplete }.allSatisfy { $0.call.id.isEmpty })
        #expect(drafts.last?.call == call)
        // All of it before the response is over. Then the turn goes on as it did before.
        let labels = turn.events.map(\.label)
        let written = try #require(labels.lastIndex { $0.hasPrefix("wrote") })
        let finished = try #require(labels.firstIndex(of: "finished: complete"))
        #expect(written < finished)
        #expect(
            turn.story == [
                "response 1", "text: Let me look.", "finished: complete",
                "run read_file", "result of read_file",
                "response 2", "text: It says hi.", "finished: complete",
                "ended: answered",
            ]
        )
        #expect(turn.messages[0].toolCalls == [call])
    }

    @Test("Each call has its place in the response; one the engine refuses is shown as the call that stands in for it")
    func eachCallHasItsPlace() async throws {
        let list = ToolCall.list()
        let refused = RejectedToolCall(id: "r1", reason: .malformed, toolName: "read_file")
        let harness = try await LoopHarness([
            .complete([
                .init("Looking."),
                .toolCallDraft(ToolCallDraft(name: "list_files")),
                .toolCall(list),
                .toolCallDraft(ToolCallDraft(name: "read_file", arguments: ["path": "a"])),
                .rejectedToolCall(refused),
            ]),
            .reply("Done."),
        ])

        let turn = await harness.turn()

        #expect(
            turn.drafts == [
                "writing 0: list_files {}",
                "wrote 0: list_files {}",
                #"writing 1: read_file {"path":"a"}"#,
                "wrote 1: read_file {}",
            ]
        )
        #expect(shown(turn).filter(\.isComplete).map(\.call.id) == ["list-1", "r1"])
        #expect(turn.messages[0].toolCalls.map(\.id) == ["list-1", "r1"])
        #expect(turn.ending == .answered)
    }

    @Test("A call an engine sees only once it is complete is shown when it is written")
    func aCallSeenWholeIsShownWhenItIsWritten() async throws {
        let harness = try await LoopHarness([.calling(.list(), .read("a.txt"), saying: "Two."), .reply("Done.")])
        try harness.sandbox.write("a.txt", "a\n")

        let turn = await harness.turn()

        #expect(turn.drafts == ["wrote 0: list_files {}", #"wrote 1: read_file {"path":"a.txt"}"#])
    }

    @Test("A server's tool being written is shown as that server's tool")
    func aServersToolIsShownAsItsServers() async throws {
        let fixture = await ServerFixture()
        let add = ToolCall(id: "add-1", name: "Notes__add", arguments: ["text": "bread"])
        let harness = try await ServerToolLoopTests.harness(
            [.drafting(add, through: [["text": "bre"]]), .reply("Added.")],
            fixture: fixture
        )

        let turn = await harness.turn { event in
            if case .permissionRequested(let request) = event { harness.loop.answer(.allowOnce, to: request) }
        }

        let server = ToolCallServer(
            serverID: fixture.notes.id,
            serverName: "Notes",
            toolName: "add",
            toolTitle: "Add a Note"
        )
        let drafts = shown(turn)
        #expect(drafts.map(\.call.server) == [server, server])
        #expect(drafts.map(\.call.arguments) == [["text": "bre"], ["text": "bread"]])
        #expect(turn.ending == .answered)
    }
}
