import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// A tool call's row is in the transcript from the moment the model starts writing the
/// call, and fills in as it is written. See docs/spec/agent-tools.md, "Display".
@MainActor
@Suite("Tool calls shown while the model writes them", .hangBackstop)
struct ToolCallDraftChatTests {
    @Test("The image call's row appears as the model starts the call, its prompt fills in, and it stays the same row")
    func theImageRowAppearsAsTheModelStartsTheCall() async throws {
        let call = ImageToolChatTests.draw()
        let drafts: [[String: JSONValue]] = [
            [:], ["prompt": "a red kite"], ["prompt": "a red kite over a beach", "shape": "land"],
        ]
        let engine = ScriptedEngine(responses: [
            .drafting(call, through: drafts, saying: "Making it."), .reply("Here is your kite."),
        ])
        let harness = Harness(models: [.tools, .imageModel], engine: engine, imageEngine: ScriptedImageEngine())
        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)
        await chat.saveTask?.value
        // The first response is held after the first draft, and again after the last.
        let started = ScriptedEngine.Gate()
        let written = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0, step.chunk == 3 { await started.wait() }
            if step.call == 0, step.chunk == 7 { await written.wait() }
        }

        chat.send("Draw a red kite")
        await eventually("the row appears as soon as the model starts the call") {
            harness.ticker.tick()
            return chat.messages.last?.toolCalls.isEmpty == false
        }
        let response = try #require(chat.messages.last)
        let row = try #require(response.toolCalls.first)
        #expect(response.isStreaming)
        #expect(row.state == .writing)
        #expect(row.statusLabel == "Writing the prompt")
        #expect(row.statusText() == "Writing the prompt")
        #expect(row.name == "generate_image")
        #expect(row.isImageCall)
        #expect(row.target == "")
        #expect(row.isInProgress)
        // The user opens the row to watch the prompt being written.
        row.toggle()

        started.open()
        await eventually("the prompt fills in as it is written") {
            harness.ticker.tick()
            return row.target == "a red kite over a beach"
        }
        #expect(row.state == .writing)
        #expect(row.arguments.map(\.value) == ["a red kite over a beach", "land"])

        written.open()
        await chat.generationTask?.value

        // The same row, now the call itself: run, done, with its picture, and still open.
        #expect(chat.messages.flatMap(\.toolCalls).count == 1)
        #expect(chat.messages.flatMap(\.toolCalls).first === row)
        #expect(row.call == call)
        #expect(row.state == .finished(.succeeded))
        #expect(row.images.count == 1)
        #expect(row.isExpanded)
        #expect(chat.messages.last?.content == "Here is your kite.")
    }

    @Test("Any other tool's row says Writing; the calls of a response keep their places")
    func otherToolsSayWriting() async throws {
        let list = ToolCall(id: "list-1", name: "list_files")
        let read = ToolCall(id: "read-1", name: "read_file", arguments: ["path": "notes.txt"])
        let engine = ScriptedEngine(responses: [
            .complete([
                .init("Looking."),
                .toolCall(list),
                .toolCallDraft(ToolCallDraft(name: "read_file", arguments: ["path": "no"])),
                .init("", tokens: 1),
                .toolCall(read),
            ]),
            .reply("Done."),
        ])
        let harness = Harness(models: [.tools], engine: engine)
        let folder = try WorkFolder()
        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)
        chat.setWorkingFolder(folder.url)
        await chat.saveTask?.value
        let held = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0, step.chunk == 4 { await held.wait() }
        }

        chat.send("Look around")
        await eventually("both calls are shown") {
            harness.ticker.tick()
            return chat.messages.last?.toolCalls.count == 2
        }
        let rows = try #require(chat.messages.last?.toolCalls)
        // The first was written whole; the second is being written.
        #expect(rows.map(\.state) == [.waiting, .writing])
        #expect(rows.map(\.statusLabel) == ["Waiting", "Writing"])
        #expect(rows.map(\.target) == [".", "no"])
        #expect(rows[0].call == list)
        #expect(rows[1].call.id.isEmpty)

        held.open()
        await chat.generationTask?.value
        #expect(chat.messages.flatMap(\.toolCalls).map(\.call) == [list, read])
        #expect(chat.messages.flatMap(\.toolCalls).map(\.state) == [.finished(.succeeded), .finished(.failed)])
        #expect(chat.messages.flatMap(\.toolCalls).first === rows[0])
    }

    @Test("A response that so far is only a call being written takes its place in the transcript")
    func aResponseThatIsOnlyACallIsShown() async throws {
        let call = ToolCall(id: "list-1", name: "list_files")
        let engine = ScriptedEngine(responses: [
            .complete([.toolCallDraft(ToolCallDraft(name: "list_files")), .init("", tokens: 1), .toolCall(call)]),
            .reply("Done."),
        ])
        let harness = Harness(models: [.tools], engine: engine)
        let folder = try WorkFolder()
        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)
        chat.setWorkingFolder(folder.url)
        await chat.saveTask?.value
        let held = ScriptedEngine.Gate()
        await engine.setChunkHook { step in
            if step.call == 0, step.chunk == 1 { await held.wait() }
        }

        chat.send("Look around")
        // No text, no thinking and no speed yet: the call being written is what there is to show.
        await eventually("the response is shown with its call") {
            harness.ticker.tick()
            return chat.transcriptMessages.last?.toolCalls.first?.state == .writing
        }
        let response = try #require(chat.transcriptMessages.last)
        #expect(response.role == .assistant)
        #expect(!response.hasOutput)
        #expect(chat.phase == .generating)

        held.open()
        await chat.generationTask?.value
        #expect(chat.messages.flatMap(\.toolCalls).map(\.state) == [.finished(.succeeded)])
        #expect(chat.messages.last?.content == "Done.")
    }

    // MARK: The parts

    @Test("A row shown while the response streams changes only while it is being written")
    func aRowChangesOnlyWhileItIsWritten() {
        let draft = ToolCall(id: "", name: "read_file", arguments: ["path": "no"])
        let call = ToolCall(id: "read-1", name: "read_file", arguments: ["path": "notes.txt"])

        let row = ToolCallViewModel(streaming: draft, isComplete: false)
        #expect(row.state == .writing)
        row.show(call, isComplete: true)
        #expect(row.state == .waiting)
        #expect(row.call == call)

        // A call that has begun to run is past being written.
        row.markRunning()
        row.show(draft, isComplete: false)
        #expect(row.state == .running)
        #expect(row.call == call)

        let finished = ToolCallViewModel(streaming: call, isComplete: true)
        finished.finish(with: ToolResult(callID: "read-1", toolName: "read_file", content: "hi"))
        finished.show(draft, isComplete: false)
        #expect(finished.state == .finished(.succeeded))
        #expect(finished.call == call)
    }

    @Test("A response keeps the rows it showed for its calls, in order, and drops one it did not make")
    func aResponseKeepsItsRows() {
        let list = ToolCall(id: "list-1", name: "list_files")
        let read = ToolCall(id: "read-1", name: "read_file", arguments: ["path": "a.txt"])
        let message = MessageViewModel(
            ChatMessage(role: .assistant, content: "", createdAt: Harness.now),
            isStreaming: true
        )
        message.showCall(ToolCall(id: "", name: "list_files"), at: 0, isComplete: false)
        message.showCall(list, at: 0, isComplete: true)
        message.showCall(ToolCall(id: "", name: "read_file"), at: 1, isComplete: false)
        let shown = message.toolCalls
        #expect(shown.map(\.state) == [.waiting, .writing])

        // The response failed while the second call was being written: it made one call.
        var finished = ChatMessage(id: message.id, role: .assistant, content: "", createdAt: Harness.now)
        finished.toolCalls = [list]
        message.complete(as: finished)
        #expect(message.toolCalls.count == 1)
        #expect(message.toolCalls.first === shown[0])
        #expect(message.toolCalls.first?.state == .waiting)

        // Once the response is over, nothing more is shown of its calls.
        message.showCall(read, at: 1, isComplete: true)
        #expect(message.toolCalls.count == 1)

        // A response whose calls were not shown while it streamed gets a row for each.
        let unseen = MessageViewModel(
            ChatMessage(role: .assistant, content: "", createdAt: Harness.now),
            isStreaming: true
        )
        var both = ChatMessage(id: unseen.id, role: .assistant, content: "", createdAt: Harness.now)
        both.toolCalls = [list, read]
        unseen.complete(as: both)
        #expect(unseen.toolCalls.map(\.call) == [list, read])
        #expect(unseen.toolCalls.map(\.state) == [.waiting, .waiting])
    }

    @Test("The buffer keeps the latest of each call, and gives them back in order")
    func theBufferKeepsTheLatestOfEachCall() {
        var buffer = StreamBuffer()
        let first = ToolCall(id: "", name: "list_files")
        let second = ToolCall(id: "", name: "read_file", arguments: ["path": "a"])
        let longer = ToolCall(id: "", name: "read_file", arguments: ["path": "a.txt"])

        buffer.noteCall(second, at: 1, isComplete: false)
        buffer.noteCall(first, at: 0, isComplete: true)
        buffer.noteCall(longer, at: 1, isComplete: false)
        #expect(!buffer.isEmpty)
        let drained = buffer.drain()
        #expect(drained?.orderedCalls.map(\.index) == [0, 1])
        #expect(drained?.orderedCalls.map(\.call.call) == [first, longer])
        #expect(drained?.orderedCalls.map(\.call.isComplete) == [true, false])
        #expect(drained?.text == "")
        #expect(buffer.isEmpty)
    }
}
