import AppCore
import Foundation
import Testing

@testable import AgentTools
@testable import AppUI

/// What a tool call's row and a permission prompt say, worked out from the call, the
/// result and the request alone.
@MainActor
@Suite("Tool rows and permission prompts", .hangBackstop)
struct ToolDisplayTests {
    // MARK: Tool rows

    @Test("A row names the tool, says what it does and what it acts on")
    func rowNamesToolAndTarget() {
        let cases: [(ToolCall, title: String, target: String, symbol: String)] = [
            (.list(), "List", ".", "folder"),
            (.read("src/main.swift"), "Read", "src/main.swift", "doc.text"),
            (
                ToolCall(name: "search", arguments: ["regex": "TODO", "glob": "*.swift"]), "Search", "TODO",
                "magnifyingglass"
            ),
            (.write("notes.txt", "hello"), "Write", "notes.txt", "square.and.pencil"),
            (.edit("notes.txt", "a", "b"), "Edit", "notes.txt", "pencil.line"),
            (.run("swift build"), "Run", "swift build", "terminal"),
            // A tool there is none of has the name the model wrote.
            (ToolCall(name: "unreadable_tool_call"), "unreadable_tool_call", "", "questionmark.square.dashed"),
        ]
        for (call, title, target, symbol) in cases {
            let row = ToolCallViewModel(call, isLive: true)
            #expect(row.name == call.name)
            #expect(row.title == title)
            #expect(row.target == target, "\(call.name)")
            #expect(row.symbolName == symbol, "\(call.name)")
        }
    }

    @Test("A row follows its call from waiting to a result, and a saved call with no result says so")
    func rowStates() {
        let row = ToolCallViewModel(.run("make"), isLive: true)
        #expect(row.state == .waiting)
        #expect(row.statusLabel == "Waiting")
        #expect(row.isInProgress)
        #expect(row.output == nil)

        row.markAwaitingPermission()
        #expect(row.statusLabel == "Needs permission")
        #expect(!row.isInProgress)
        row.markRunning()
        #expect(row.statusLabel == "Running")
        #expect(row.isInProgress)

        row.finish(with: ToolResult(callID: row.call.id, toolName: "run_command", content: "Exit status: 0\nok"))
        #expect(row.state == .finished(.succeeded))
        #expect(row.output == "Exit status: 0\nok")
        #expect(!row.isInProgress)
        // A row that has its result keeps it.
        row.abandon()
        #expect(row.state == .finished(.succeeded))

        let failed = ToolCallViewModel(.run("make"), isLive: true)
        failed.finish(with: ToolResult(callID: "x", toolName: "run_command", content: "Exit status: 2", isError: true))
        #expect(failed.statusLabel == "Error")

        let saved = ToolCallViewModel(.run("make"), isLive: false)
        #expect(saved.state == .unanswered)
        #expect(saved.statusLabel == "No result")

        // A live call whose turn ended without a result stops spinning.
        let abandoned = ToolCallViewModel(.run("make"), isLive: true)
        abandoned.markRunning()
        abandoned.abandon()
        #expect(abandoned.state == .unanswered)
    }

    @Test("An opened row lists the arguments, what the call acts on first, as the model wrote them")
    func rowArguments() {
        let call = ToolCall(
            name: "edit_file",
            arguments: [
                "replace_all": true, "new_text": "let b = 2\n", "old_text": "let a = 1\n", "path": "Sources/a.swift",
                "count": 3, "extra": ["k": "v"],
            ]
        )
        let row = ToolCallViewModel(call, isLive: true)

        #expect(row.arguments.map(\.name) == ["path", "old_text", "new_text", "count", "extra", "replace_all"])
        #expect(row.arguments.map(\.id) == row.arguments.map(\.name))
        #expect(row.arguments[0].value == "Sources/a.swift")
        // A string is shown as it is, line breaks and all; anything else as JSON.
        #expect(row.arguments[1].value == "let a = 1\n")
        #expect(row.arguments[3].value == "3")
        #expect(row.arguments[4].value == #"{"k":"v"}"#)
        #expect(row.arguments[5].value == "true")

        #expect(!row.isExpanded)
        row.toggle()
        #expect(row.isExpanded)
        row.toggle()
        #expect(!row.isExpanded)
        #expect(ToolCallViewModel(.list(), isLive: true).arguments.isEmpty)
    }

    @Test("A message carries its tool calls and its tool result into what is saved")
    func messageSnapshots() {
        let call = ToolCall.write("a.txt", "one")
        let response = MessageViewModel(ChatMessage(role: .assistant, content: "Writing.", toolCalls: [call]))
        #expect(response.snapshot.toolCalls == [call])
        #expect(response.storedSnapshot == response.snapshot)
        #expect(response.toolCalls.map(\.state) == [.unanswered])
        #expect(response.toolCall(awaiting: "write-1") != nil)
        #expect(response.toolCall(awaiting: "other") == nil)

        let result = ToolResult(callID: "write-1", toolName: "write_file", content: "Created a.txt (1 lines).")
        let answer = MessageViewModel(ChatMessage(role: .tool, content: result.content, toolResult: result))
        #expect(answer.snapshot.content == result.content)
        // Saved, the output is kept once: in the result.
        #expect(answer.storedSnapshot.content.isEmpty)
        #expect(answer.storedSnapshot.toolResult == result)
        #expect(answer.toolCalls.isEmpty)

        // A call that has its result is not found again, so two calls with one id pair up in order.
        response.toolCalls[0].finish(with: result)
        #expect(response.toolCall(awaiting: "write-1") == nil)

        // A streamed response takes the loop's finished message whole.
        let streaming = MessageViewModel(ChatMessage(role: .assistant, content: "Wri"), isStreaming: true)
        streaming.liveTokensPerSecond = 40
        var finished = ChatMessage(id: streaming.id, role: .assistant, content: "Writing.", thinking: "Hm.")
        finished.toolCalls = [call]
        finished.status = .interrupted
        finished.errorDescription = "It broke."
        finished.metrics = .fixture()
        streaming.complete(as: finished)
        #expect(streaming.content == "Writing.")
        #expect(streaming.thinking == "Hm.")
        #expect(streaming.status == .interrupted)
        #expect(streaming.errorDescription == "It broke.")
        #expect(streaming.metrics == .fixture())
        #expect(!streaming.isStreaming)
        #expect(streaming.liveTokensPerSecond == nil)
        #expect(streaming.toolCalls.map(\.state) == [.waiting])
    }

    @Test("Stored messages become rows with each result on the row of its call")
    func transcriptPairsResultsWithCalls() {
        let first = ToolCall.read("a.txt", id: "same")
        let second = ToolCall.read("b.txt", id: "same")
        let stored = [
            ChatMessage(role: .user, content: "Read them"),
            // A result with no call before it is kept in the conversation and shown nowhere.
            ChatMessage(role: .tool, content: "", toolResult: ToolResult(callID: "stray", toolName: "x", content: "?")),
            ChatMessage(role: .assistant, content: "", toolCalls: [first, second]),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "same", toolName: "read_file", content: "A")
            ),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "same", toolName: "read_file", content: "Not run", isError: true)
            ),
            ChatMessage(role: .assistant, content: "Both read."),
        ]

        let rows = ChatViewModel.transcript(from: stored)

        #expect(rows.map(\.id) == stored.map(\.id))
        #expect(rows[2].toolCalls.map(\.output) == ["A", "Not run"])
        #expect(rows[2].toolCalls.map(\.state) == [.finished(.succeeded), .finished(.failed)])
        #expect(rows[5].toolCalls.isEmpty)
    }

    // MARK: The diff

    @Test("A diff is read line by line: headers, hunks, added, removed, context and notes")
    func diffLines() {
        let diff = """
            Binary file logo.png (120 bytes) will be replaced.
            --- a/notes.txt
            +++ b/notes.txt
            @@ -1,4 +1,4 @@
             kept
            --- a removed line that looks like a header
            +++ an added line that looks like a header
            -old

            \\ No newline at end of file
            [Diff cut off: 12 more lines are not shown.]
            """

        let lines = DiffLine.parse(diff)

        #expect(
            lines.map(\.kind) == [
                .note, .fileHeader, .fileHeader, .hunkHeader, .context, .removed, .added, .removed, .context, .note,
                .note,
            ]
        )
        #expect(lines.map(\.id) == Array(0..<11))
        #expect(lines.map(\.marker) == ["", "", "", "", " ", "-", "+", "-", "", "", ""])
        #expect(lines[4].content == "kept")
        #expect(lines[5].content == "-- a removed line that looks like a header")
        #expect(lines[1].content == "--- a/notes.txt")
        #expect(lines[8].content.isEmpty)
        #expect(lines[9].content == "\\ No newline at end of file")
        #expect(lines.map(\.text).joined(separator: "\n") == diff)
        #expect(DiffLine.parse("--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1 @@\n+one").map(\.kind).last == .added)
    }

    // MARK: The prompt

    @Test("A prompt for a file change says whether the file is new, and how much changes")
    func promptForAFileChange() {
        let created = PermissionRequest(
            callID: "c1",
            toolName: "write_file",
            workingFolder: "/work/project",
            action: .changeFile(
                FileChangePreview(
                    path: "docs/new.md",
                    change: .created,
                    diff: "--- /dev/null\n+++ b/docs/new.md\n@@ -0,0 +1,2 @@\n+one\n+two",
                    linesAdded: 2,
                    linesRemoved: 0,
                    isDiffTruncated: false
                )
            )
        )
        let prompt = PermissionPromptContent(created)
        #expect(prompt.title == "Create a new file?")
        #expect(prompt.subject == "docs/new.md")
        #expect(prompt.summary == "+2 −0 lines")
        #expect(prompt.workingFolder == "/work/project")
        #expect(prompt.alwaysAllowExplanation.contains("/work/project"))
        #expect(prompt.alwaysAllowExplanation.contains("not confined"))
        guard case .diff(let lines, let isTruncated) = prompt.detail else {
            Issue.record("a file change shows a diff")
            return
        }
        #expect(lines.count == 5)
        #expect(!isTruncated)

        let modified = PermissionRequest(
            callID: "c2",
            toolName: "edit_file",
            workingFolder: "/work/project",
            action: .changeFile(
                FileChangePreview(
                    path: "a.swift",
                    change: .modified,
                    diff: "--- a/a.swift\n+++ b/a.swift\n@@ -1 +1 @@\n-a\n[Diff cut off: 9 more lines are not shown.]",
                    linesAdded: 4000,
                    linesRemoved: 1,
                    isDiffTruncated: true
                )
            )
        )
        let long = PermissionPromptContent(modified)
        #expect(long.title == "Change this file?")
        #expect(long.summary == "+4000 −1 lines")
        #expect(
            long.detail
                == .diff(
                    DiffLine.parse(
                        "--- a/a.swift\n+++ b/a.swift\n@@ -1 +1 @@\n-a\n[Diff cut off: 9 more lines are not shown.]"
                    ),
                    isTruncated: true
                )
        )
        #expect(PermissionPromptContent.lineCounts(added: 0, removed: 1) == "+0 −1 line")
    }

    @Test("A prompt for a command shows the whole command, however long, and its time limit")
    func promptForACommand() {
        let command = String(repeating: "echo a-very-long-command && ", count: 200) + "rm -rf build"
        let request = PermissionRequest(
            callID: "c3",
            toolName: "run_command",
            workingFolder: "/work/project",
            action: .runCommand(command: command, timeLimitSeconds: 1)
        )
        let prompt = PermissionPromptContent(request)
        #expect(prompt.title == "Run this command?")
        #expect(prompt.detail == .command(command), "the command is never shortened")
        #expect(prompt.summary == "Time limit: 1 second")
        #expect(prompt.subject == "/work/project")
        // The three choices, in the words of the spec.
        #expect(PermissionPromptContent.allowOnceTitle == "Allow Once")
        #expect(PermissionPromptContent.alwaysAllowTitle == "Always Allow in This Folder")
        #expect(PermissionPromptContent.denyTitle == "Deny")
    }

    // MARK: Turn notices

    @Test("A turn that ended early says how, and offers to carry on")
    func turnNotices() {
        #expect(ToolTurnNotice.stepLimit(40).message == "The model has taken 40 steps and is still working.")
        #expect(ToolTurnNotice.stepLimit(1).message == "The model has taken 1 step and is still working.")
        #expect(ToolTurnNotice.malformedCalls(3).message.contains("3 tool calls in a row"))
        #expect(ToolTurnNotice.stopped.message == "Stopped.")
        #expect(ToolTurnNotice.unfinished.message == "This turn did not finish.")
        #expect(ToolTurnNotice.stepLimit(40).actionTitle == "Continue")
        #expect(ToolTurnNotice.stopped.actionTitle == "Continue")
        #expect(ToolTurnNotice.malformedCalls(3).actionTitle == "Try Again")
    }
}
