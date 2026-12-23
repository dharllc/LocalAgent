import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// A tool chat's turn, through the chat view model, the real tool loop, a real tool
/// session in a temporary folder and the real inference service. Only the model is scripted.
@MainActor
@Suite("Tool chats: a turn", .hangBackstop)
struct ToolChatTests {
    // MARK: Ask, then Allow Once

    @Test("Under Ask a write waits for the user; Allow Once writes the file and the turn carries on")
    func askThenAllowOnce() async throws {
        let call = ToolCall.write("notes.txt", "hello\n")
        let fixture = try await ToolChat([.calling(call, saying: "I will write it."), .reply("Done.")])
        let chat = fixture.chat

        await fixture.runUntilAsked("Write a note")

        // The turn is paused on the prompt. Nothing has been written.
        #expect(!fixture.folder.exists("notes.txt"))
        #expect(chat.phase == .runningTools)
        #expect(chat.isBusy)
        #expect(chat.footer == .none, "nothing is working while the user reads the prompt")
        #expect(chat.composerNotice == ChatViewModel.permissionNotice)
        let row = try #require(fixture.rows.first)
        #expect(row.state == .awaitingPermission)
        #expect(row.statusLabel == "Needs permission")
        let prompt = try #require(chat.permissionPrompt(for: row))
        #expect(prompt.title == "Create a new file?")
        #expect(prompt.subject == "notes.txt")
        #expect(prompt.summary == "+1 −0 line")
        #expect(prompt.workingFolder == fixture.folder.path)
        // Regenerate and edit are not offered while the prompt is up.
        let response = try #require(chat.messages.last)
        #expect(!chat.canRegenerate(response))
        #expect(!chat.canEdit(chat.messages[0]))
        // The response that made the call is already saved; its result is not there yet.
        #expect(fixture.store.storedMessages.map(\.role) == [.user, .assistant])
        #expect(fixture.store.storedMessages[1].toolCalls == [call])

        chat.answerPermission(.allowOnce)
        #expect(row.state == .running)
        #expect(fixture.tools.pendingRequest == nil)
        #expect(chat.permissionPrompt(for: row) == nil)
        await chat.generationTask?.value

        #expect(fixture.folder.read("notes.txt") == "hello\n")
        #expect(chat.phase == .idle)
        #expect(chat.footer == .none)
        #expect(chat.turnNotice == nil)
        #expect(chat.generationError == nil)
        #expect(row.state == .finished(.succeeded))
        #expect(row.statusLabel == "Done")
        #expect(row.output == "Created notes.txt (1 lines).")
        // Four messages, in order. The tool message has no row of its own.
        #expect(chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(chat.transcriptMessages.map(\.role) == [.user, .assistant, .assistant])
        #expect(chat.messages[1].content == "I will write it.")
        #expect(chat.messages[3].content == "Done.")
        #expect(chat.messages.allSatisfy { !$0.isStreaming })
        // A response that only called tools shows its rows, not "no text".
        #expect(chat.placeholder(for: chat.messages[1]) == nil)
        #expect(chat.canCopy(chat.messages[1]))
        #expect(chat.canRegenerate(chat.messages[3]))
        #expect(!chat.canRegenerate(chat.messages[1]))

        // Saved as they arrived. The tool message's output is saved once, in its result.
        let saved = fixture.store.storedMessages
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(saved[2].content.isEmpty)
        #expect(saved[2].toolResult?.callID == "write-1")
        #expect(saved[2].toolResult?.content == "Created notes.txt (1 lines).")
        #expect(saved[1].toolCalls == [call])
        #expect(fixture.store.storedChat.sessionType == .agent)
        #expect(fixture.store.storedChat.workingDirectory == fixture.folder.path)

        // One metrics row per response, exactly as a plain chat records them.
        let records = fixture.harness.recorder.records
        #expect(records.count == 2)
        #expect(records.allSatisfy { !$0.anonymous })
        #expect(records.allSatisfy { $0.modelRef == ModelDescriptor.tools.ref.analyticsKey })
        #expect(records.allSatisfy { $0.engineVersion == "scripted-engine" && $0.appVersion == "0.1-test" })
        #expect(records.map(\.id) == [saved[1].generationID, saved[3].generationID])
        #expect(records.map(\.metrics.outputTokens) == [1 + ScriptedEngine.Response.tokensPerToolCall, 1])
        #expect(chat.messages[1].metrics == records[0].metrics)
        #expect(chat.statsLine(for: chat.messages[1]) != nil)

        // The model was told the result, and asked under the session's system prompt.
        let requests = await fixture.engine.requests
        #expect(requests.count == 2)
        #expect(requests[0].tools.map(\.name).contains("write_file"))
        #expect(requests[0].messages.first?.content.contains(fixture.folder.path) == true)
        #expect(requests[1].messages.last?.toolResult?.content == "Created notes.txt (1 lines).")

        // The inspector lists the file, and a click shows it in the Finder.
        #expect(fixture.tools.changedFiles == [ChangedFile(path: "notes.txt", change: .created)])
        #expect(fixture.tools.permissionMode == .ask)
        #expect(fixture.harness.permissions.writes.isEmpty)
        let file = try #require(fixture.tools.changedFiles.first)
        #expect(fixture.tools.symbolName(for: file) == "plus.square")
        #expect(fixture.tools.changeLabel(for: file) == "Created")
        #expect(fixture.tools.name(of: file) == "notes.txt")
        #expect(fixture.tools.folder(of: file) == nil, "It is in the working folder itself")
        let deeper = ChangedFile(path: "docs/notes/today.md", change: .modified)
        #expect(fixture.tools.name(of: deeper) == "today.md")
        #expect(fixture.tools.folder(of: deeper) == "docs/notes")
        fixture.tools.reveal(file)
        chat.revealWorkingFolder()
        #expect(
            fixture.harness.revealed.all.map { $0.path(percentEncoded: false) } == [
                fixture.folder.path + "/notes.txt", fixture.folder.path,
            ]
        )
    }

    @Test("Hard rule 5: with no answer, nothing is written or run, however long the prompt waits")
    func nothingHappensWithoutAnAnswer() async throws {
        let fixture = try await ToolChat([
            .calling(.write("made.txt", "content\n"), .run("touch ran.txt", id: "run-1"), .edit("old.txt", "a", "b"))
        ])
        try fixture.folder.write("old.txt", "a\n")
        let before = try fixture.folder.listing()

        await fixture.runUntilAsked()
        // Give the turn every chance to carry on by itself.
        for _ in 0..<200 { await Task.yield() }
        await fixture.settle()

        // The first call is waiting. It has not been carried out, and the two behind it
        // have not been started.
        #expect(fixture.tools.pendingRequest?.callID == "write-1")
        #expect(fixture.rows.map(\.state) == [.awaitingPermission, .waiting, .waiting])
        #expect(try fixture.folder.listing() == before)
        #expect(fixture.folder.read("old.txt") == "a\n")
        #expect(fixture.tools.changedFiles.isEmpty)
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant])
        #expect(fixture.chat.phase == .runningTools)

        // Denying each in turn leaves the folder as it was. Each call asks separately.
        fixture.chat.answerPermission(.deny)
        await eventually { fixture.tools.pendingRequest?.callID == "run-1" }
        #expect(try fixture.folder.listing() == before)
        fixture.chat.answerPermission(.deny)
        await eventually { fixture.tools.pendingRequest?.callID == "edit-1" }
        fixture.chat.answerPermission(.deny)
        await fixture.chat.generationTask?.value

        #expect(try fixture.folder.listing() == before)
        #expect(fixture.folder.read("old.txt") == "a\n")
        #expect(fixture.rows.map(\.state) == [.finished(.denied), .finished(.denied), .finished(.denied)])
        #expect(fixture.harness.permissions.writes.isEmpty)
    }

    @Test("A command's prompt shows the exact command and its time limit; allowed, it runs")
    func commandPrompt() async throws {
        let command = "printf 'one\\ntwo\\n' > out.txt && cat out.txt"
        let fixture = try await ToolChat([.calling(.run(command)), .reply("It printed two lines.")])

        await fixture.runUntilAsked("Run it")

        let row = try #require(fixture.rows.first)
        let prompt = try #require(fixture.chat.permissionPrompt(for: row))
        #expect(prompt.title == "Run this command?")
        #expect(prompt.detail == .command(command))
        #expect(prompt.summary == "Time limit: 120 seconds")
        #expect(prompt.subject == fixture.folder.path)
        #expect(row.target == command)
        #expect(!fixture.folder.exists("out.txt"))

        fixture.chat.answerPermission(.allowOnce)
        await fixture.chat.generationTask?.value

        #expect(fixture.folder.read("out.txt") == "one\ntwo\n")
        #expect(row.state == .finished(.succeeded))
        #expect(row.output == "Exit status: 0\none\ntwo\n")
        // What a command changed is not known, so the inspector does not list it.
        #expect(fixture.tools.changedFiles.isEmpty)
    }

    // MARK: Always allow

    @Test("Always Allow in a persisted chat is saved, and later calls run without asking")
    func alwaysAllowIsSavedForAPersistedChat() async throws {
        let fixture = try await ToolChat([
            .calling(.write("a.txt", "one\n")),
            .calling(.write("b.txt", "two\n", id: "write-2")),
            .reply("Both written."),
        ])

        await fixture.runUntilAsked()
        #expect(fixture.tools.permissionMode == .ask)
        fixture.chat.answerPermission(.alwaysAllow)
        await fixture.chat.generationTask?.value

        // The second write did not ask.
        #expect(fixture.folder.read("a.txt") == "one\n")
        #expect(fixture.folder.read("b.txt") == "two\n")
        #expect(fixture.rows.map(\.state) == [.finished(.succeeded), .finished(.succeeded)])
        // Saved through the session, under the folder as the session names it.
        #expect(fixture.harness.permissions.allowed == [fixture.folder.path])
        #expect(fixture.harness.permissions.writes == ["set \(fixture.folder.path) always_allow"])
        #expect(fixture.tools.permissionMode == .alwaysAllow)
        #expect(fixture.tools.permissionLabel == "Always Allow")
        #expect(
            fixture.tools.changedFiles == [
                ChangedFile(path: "a.txt", change: .created), ChangedFile(path: "b.txt", change: .created),
            ]
        )
    }

    @Test("Always Allow in an anonymous chat lasts for the chat and never reaches the store")
    func alwaysAllowStaysInMemoryForAnAnonymousChat() async throws {
        let fixture = try await ToolChat(
            [
                .calling(.write("a.txt", "one\n")),
                .calling(.write("b.txt", "two\n", id: "write-2")),
                .reply("Both written."),
            ],
            mode: .anonymous
        )

        await fixture.runUntilAsked()
        fixture.chat.answerPermission(.alwaysAllow)
        await fixture.chat.generationTask?.value

        #expect(fixture.folder.read("b.txt") == "two\n")
        #expect(fixture.tools.permissionMode == .alwaysAllow)
        // The saved settings were neither read nor written, and nobody listens to them.
        #expect(fixture.harness.permissions.calls.isEmpty)
        #expect(fixture.harness.permissions.subscriberCount == 0)
        // The metrics rows are flagged anonymous; nothing else left the chat's own store.
        #expect(fixture.harness.recorder.records.count == 3)
        #expect(fixture.harness.recorder.records.allSatisfy { $0.anonymous })
        #expect(!fixture.harness.defaultsDump.contains(fixture.folder.path))
        #expect(!fixture.harness.defaultsDump.contains("AppUIToolTests"))

        // Closing the window drops the conversation, the folder and the grant.
        await fixture.chat.shutdown()
        #expect(fixture.chat.messages.isEmpty)
        #expect(fixture.chat.chat.workingDirectory == nil)
        #expect(fixture.chat.chat.sessionType == .chat)
        #expect(fixture.tools.loop == nil)
        #expect(fixture.tools.permissionMode == .ask)
        #expect(fixture.tools.changedFiles.isEmpty)
        #expect(fixture.store.storedMessages.isEmpty)
        #expect(fixture.store.storedChat.workingDirectory == nil)
        #expect(fixture.harness.permissions.calls.isEmpty)
    }

    @Test("In a folder already set to always allow, a persisted chat runs through without pausing")
    func alwaysAllowFolderRunsThrough() async throws {
        let fixture = try await ToolChat(
            [.calling(.write("a.txt", "one\n"), .run("cat a.txt")), .reply("Done.")],
            allowed: true
        )
        #expect(fixture.tools.permissionMode == .alwaysAllow)

        await fixture.run()

        #expect(fixture.tools.pendingRequest == nil)
        #expect(fixture.rows.map(\.state) == [.finished(.succeeded), .finished(.succeeded)])
        #expect(fixture.rows[1].output == "Exit status: 0\none\n")
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool, .tool, .assistant])
    }

    // MARK: Deny

    @Test("Deny writes nothing, and the model is told it was denied")
    func deny() async throws {
        let fixture = try await ToolChat([.calling(.write("notes.txt", "hello\n")), .reply("Understood.")])

        await fixture.runUntilAsked()
        let row = try #require(fixture.rows.first)
        fixture.chat.answerPermission(.deny)
        #expect(row.state == .awaitingPermission, "a denied call is never shown as running")
        await fixture.chat.generationTask?.value

        #expect(!fixture.folder.exists("notes.txt"))
        #expect(row.state == .finished(.denied))
        #expect(row.statusLabel == "Denied")
        #expect(fixture.tools.changedFiles.isEmpty)
        let result = try #require(fixture.chat.messages[2].toolResult)
        #expect(result.wasDenied)
        // The denial went back to the model, which answered.
        let requests = await fixture.engine.requests
        #expect(requests[1].messages.last?.toolResult == result)
        #expect(fixture.chat.messages.last?.content == "Understood.")
        #expect(fixture.chat.footer == .none)
    }

    // MARK: Stop

    @Test("Stop while a command is running kills it and ends the turn")
    func stopWhileACommandRuns() async throws {
        let fixture = try await ToolChat([.calling(.run("touch started; sleep 60; touch finished"))], allowed: true)

        fixture.chat.send("Run it")
        // The command starts as soon as the loop gets to it, which can be before the window
        // has caught up with the events of the turn: wait for both.
        await eventually("the command started") {
            fixture.folder.exists("started") && fixture.rows.first?.state == .running
        }
        let row = try #require(fixture.rows.first)
        #expect(row.isInProgress)
        #expect(fixture.chat.footer == .preparing)

        fixture.chat.stop()
        await fixture.chat.generationTask?.value

        #expect(!fixture.folder.exists("finished"))
        #expect(row.state == .finished(.stopped))
        #expect(row.statusLabel == "Stopped")
        #expect(row.output?.hasPrefix("Stopped by the user before it finished.") == true)
        #expect(fixture.chat.phase == .idle)
        #expect(fixture.chat.turnNotice == .stopped)
        #expect(fixture.chat.footer == .turn(.stopped))
        // The stopped result is part of the conversation, so the chat can carry on.
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool])
        #expect(fixture.store.storedMessages.map(\.role) == [.user, .assistant, .tool])
        #expect(await fixture.engine.requests.count == 1)
    }

    @Test("Stop while a prompt is waiting withdraws the prompt, and nothing runs")
    func stopWhileAPromptWaits() async throws {
        let fixture = try await ToolChat([
            .calling(.write("notes.txt", "hello\n"), .run("touch ran.txt"))
        ])

        await fixture.runUntilAsked()
        let request = try #require(fixture.tools.pendingRequest)
        fixture.chat.stop()
        await fixture.chat.generationTask?.value

        #expect(fixture.tools.pendingRequest == nil)
        #expect(fixture.tools.pendingPrompt == nil)
        #expect(!fixture.folder.exists("notes.txt"))
        #expect(!fixture.folder.exists("ran.txt"))
        // Both calls are answered as stopped: the one that was waiting and the one behind it.
        #expect(fixture.rows.map(\.state) == [.finished(.stopped), .finished(.stopped)])
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool, .tool])
        #expect(fixture.chat.footer == .turn(.stopped))
        #expect(fixture.chat.composerNotice == nil)

        // An answer that comes late does nothing.
        fixture.chat.answerPermission(.alwaysAllow)
        #expect(fixture.tools.loop?.answer(.allowOnce, to: request) == false)
        await fixture.settle()
        #expect(!fixture.folder.exists("notes.txt"))
        #expect(fixture.harness.permissions.writes.isEmpty)
        #expect(fixture.tools.permissionMode == .ask)
    }

    @Test("Each step waits out of the transcript while the model reads, and the line says so")
    func readingInAToolTurn() async throws {
        var first = ScriptedEngine.Response.calling(.list(), saying: "Looking.")
        first.chunks.insert(.promptProgress(processed: 1, total: 4), at: 0)
        let second = ScriptedEngine.Response.complete([
            .promptProgress(processed: 2, total: 4), ScriptedEngine.Chunk("Nothing there."),
        ])
        let fixture = try await ToolChat([first, second])
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { step in
            if step.call == 1, step.chunk == 1 { await hold.wait() }
        }

        fixture.chat.send("What is in the folder?")
        // The second step: the first response and its call are shown, and the line after
        // them says that the model is reading what the tool gave back.
        await eventually { fixture.chat.footer == .reading(0.5) }
        #expect(fixture.chat.transcriptMessages.map(\.role) == [.user, .assistant])
        #expect(fixture.chat.messages.last?.role == .assistant)
        #expect(fixture.chat.messages.last?.isStreaming == true)

        hold.open()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.transcriptMessages.map(\.role) == [.user, .assistant, .assistant])
        #expect(fixture.chat.transcriptMessages.last?.content == "Nothing there.")
        #expect(fixture.chat.footer == .none)
    }

    @Test("Stop while the model is answering keeps what it had written")
    func stopWhileGenerating() async throws {
        let fixture = try await ToolChat([.reply("One", " two", " three")])
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { step in
            if step.chunk == 2 { await hold.wait() }
        }

        fixture.chat.send("Count")
        await eventually { fixture.chat.messages.last?.role == .assistant && fixture.harness.ticker.hasPending }
        fixture.harness.ticker.tick()
        let reply = try #require(fixture.chat.messages.last)
        #expect(reply.isStreaming)
        #expect(fixture.chat.phase == .generating)
        #expect(fixture.chat.liveSpeed(for: reply) != nil || reply.liveTokensPerSecond == nil)

        // Cancelling reaches the response where it waits, and lets it go.
        fixture.chat.stop()
        await fixture.chat.generationTask?.value

        #expect(reply.status == .cancelled)
        #expect(!reply.isStreaming)
        #expect(reply.content == "One two")
        #expect(fixture.chat.turnNotice == .stopped)
        // The stopped marker is the response's own; there is no turn to continue.
        #expect(fixture.chat.footer == .none)
        #expect(fixture.chat.statsLine(for: reply)?.contains("stopped") == true)
        #expect(fixture.store.storedMessages.map(\.status) == [.complete, .cancelled])
        #expect(fixture.harness.recorder.records.count == 1)
    }

    @Test("Stop before the model has produced anything leaves no empty response")
    func stopBeforeAnyOutput() async throws {
        let fixture = try await ToolChat([.reply("Never shown")])
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { _ in await hold.wait() }

        fixture.chat.send("Go")
        await eventually { fixture.chat.messages.last?.role == .assistant }
        fixture.chat.stop()
        await fixture.chat.generationTask?.value

        #expect(fixture.chat.messages.map(\.role) == [.user])
        #expect(fixture.chat.footer == .unanswered)
        #expect(fixture.store.storedMessages.map(\.role) == [.user])
        // The response was measured, so its row is recorded; no message points at it.
        #expect(fixture.harness.recorder.records.count == 1)
    }

    @Test("Stop before the request goes out sends nothing")
    func stopBeforeTheRequest() async throws {
        let fixture = try await ToolChat([.reply("Never asked for")])

        fixture.chat.send("Go")
        fixture.chat.stop()
        await fixture.chat.generationTask?.value

        #expect(await fixture.engine.requests.isEmpty)
        #expect(fixture.chat.messages.map(\.role) == [.user])
        #expect(fixture.chat.phase == .idle)
    }

    @Test("Closing the window while a prompt waits stops the turn, and nothing runs afterwards")
    func closingWhileAPromptWaits() async throws {
        let fixture = try await ToolChat([.calling(.write("notes.txt", "hello\n"))])

        await fixture.runUntilAsked()
        await fixture.chat.shutdown()

        #expect(fixture.chat.isClosed)
        #expect(!fixture.folder.exists("notes.txt"))
        #expect(fixture.tools.loop == nil)
        #expect(fixture.tools.pendingRequest == nil)
        // A persisted chat keeps what the turn had produced, the stopped result included.
        #expect(fixture.store.storedMessages.map(\.role) == [.user, .assistant, .tool])
        #expect(fixture.store.storedMessages.last?.toolResult?.outcome == .stopped)
        // Nothing can be answered or changed any more.
        fixture.chat.answerPermission(.allowOnce)
        fixture.tools.choosePermissionMode(.alwaysAllow)
        #expect(!fixture.tools.isConfirmingAlwaysAllow)
        #expect(!fixture.folder.exists("notes.txt"))
    }

    // MARK: Step limit

    @Test("At the step limit the chat offers Continue, which carries on with no new message")
    func stepLimitThenContinue() async throws {
        let fixture = try await ToolChat(
            [
                .calling(.list(id: "list-1"), saying: "Looking."),
                .calling(.list(id: "list-2"), saying: "Looking again."),
                .reply("All done."),
            ]
        )
        fixture.harness.preferences.setStepLimit(1, for: .agent)

        await fixture.run("Look around")

        #expect(fixture.chat.turnNotice == .stepLimit(1))
        #expect(fixture.chat.footer == .turn(.stepLimit(1)))
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool])
        #expect(fixture.chat.phase == .idle)

        fixture.chat.continueTurn()
        #expect(fixture.chat.turnNotice == nil)
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.footer == .turn(.stepLimit(1)))
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant, .tool])

        // A higher limit, changed in Settings, applies from the next turn.
        fixture.harness.preferences.setStepLimit(5, for: .agent)
        fixture.chat.continueTurn()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.footer == .none)
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant, .tool, .assistant])
        #expect(fixture.chat.messages.last?.content == "All done.")

        // One user message throughout: continuing sends the stored conversation as it is.
        let requests = await fixture.requests()
        #expect(requests.map { $0.filter { $0.role == .user }.count } == [1, 1, 1])
        #expect(requests.map(\.count) == [1, 3, 5])
        #expect(fixture.harness.recorder.records.count == 3)
        #expect(fixture.store.storedMessages.count == 6)
    }

    @Test("Continue does nothing in a plain chat, or while a turn is running")
    func continueIsForUnfinishedToolTurns() async throws {
        let harness = Harness()
        let (plain, _) = await harness.makeChat()
        plain.continueTurn()
        #expect(plain.phase == .idle)
        #expect(harness.inference.calls.isEmpty)

        let fixture = try await ToolChat([.calling(.write("a.txt", "x"))])
        await fixture.runUntilAsked()
        fixture.chat.continueTurn()
        fixture.chat.retry()
        fixture.chat.regenerate()
        #expect(await fixture.engine.requests.count == 1)
        fixture.chat.stop()
        await fixture.chat.generationTask?.value
    }

    // MARK: Malformed calls

    @Test("After three malformed calls in a row the turn ends, with a way to try again")
    func malformedCallLimit() async throws {
        let bad = { (id: String) in ToolCall(id: id, name: "read_file", arguments: [:]) }
        let fixture = try await ToolChat([
            .calling(bad("bad-1")), .calling(bad("bad-2")), .calling(bad("bad-3")), .reply("Sorry."),
        ])

        await fixture.run()

        #expect(fixture.chat.turnNotice == .malformedCalls(3))
        #expect(fixture.chat.footer == .turn(.malformedCalls(3)))
        #expect(ToolTurnNotice.malformedCalls(3).actionTitle == "Try Again")
        #expect(fixture.rows.map(\.state) == [.finished(.failed), .finished(.failed), .finished(.failed)])
        #expect(fixture.rows[0].statusLabel == "Error")
        #expect(fixture.rows[0].output?.contains("path") == true)

        // Trying again asks the model once more, with the errors in front of it.
        fixture.chat.continueTurn()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.messages.last?.content == "Sorry.")
        #expect(fixture.chat.footer == .none)
    }

    // MARK: Failures

    @Test("A response that fails part-way is kept with its error; Retry replaces only that response")
    func failureMidRun() async throws {
        let fixture = try await ToolChat(
            [
                .calling(.write("a.txt", "one\n"), saying: "Writing."),
                .failing(after: "Half an ans", with: CocoaError(.fileReadCorruptFile)),
                .reply("The file is written."),
            ],
            allowed: true
        )

        await fixture.run()

        // The first step and its effect stand. The second response is kept, interrupted.
        #expect(fixture.folder.read("a.txt") == "one\n")
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant])
        let failed = try #require(fixture.chat.messages.last)
        #expect(failed.status == .interrupted)
        #expect(failed.content == "Half an ans")
        #expect(failed.errorDescription != nil)
        #expect(fixture.chat.generationError == nil, "the error is on the response, not shown twice")
        #expect(fixture.chat.footer == .none)
        #expect(fixture.chat.canRegenerate(failed))
        #expect(fixture.store.storedMessages.last?.status == .interrupted)

        fixture.chat.retry()
        await fixture.chat.generationTask?.value

        // Only the failed response went; the write was not made again.
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(fixture.chat.messages.last?.content == "The file is written.")
        #expect(fixture.chat.messages.last?.status == .complete)
        #expect(fixture.store.storedMessages.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(fixture.store.calls.filter { $0 == .removeMessages }.count == 1)
        #expect(fixture.rows.count == 1)
        let requests = await fixture.requests()
        #expect(requests.count == 3)
        #expect(requests[2].map(\.role) == [.user, .assistant, .tool])
    }

    @Test("A failed response that made calls answers them as not run, and says so on the response")
    func failureAfterACall() async throws {
        let fixture = try await ToolChat(
            [
                ScriptedEngine.Response(
                    chunks: [ScriptedEngine.Chunk("Starting."), .toolCall(.write("a.txt", "one\n"))],
                    failure: CocoaError(.fileReadCorruptFile)
                ),
                .reply("Recovered."),
            ],
            allowed: true
        )

        await fixture.run()

        #expect(!fixture.folder.exists("a.txt"))
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant, .tool])
        #expect(fixture.chat.messages[1].status == .interrupted)
        #expect(fixture.rows.map(\.state) == [.finished(.failed)])
        // The response carries the error and Retry; the footer does not offer Continue too.
        #expect(fixture.chat.footer == .none)
        #expect(fixture.chat.canRegenerate(fixture.chat.messages[1]))

        fixture.chat.retry()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.messages.map(\.role) == [.user, .assistant])
        #expect(fixture.chat.messages.last?.content == "Recovered.")
    }

    @Test("A turn that fails before the model answers shows the error with Retry")
    func failureBeforeAnyResponse() async throws {
        let fixture = try await ToolChat([.reply("Loaded at last.")])
        await fixture.engine.setLoadFailure(CocoaError(.fileNoSuchFile))

        await fixture.run()

        let error = try #require(fixture.chat.generationError)
        #expect(fixture.chat.footer == .error(error))
        #expect(fixture.chat.messages.map(\.role) == [.user])
        #expect(fixture.harness.recorder.records.isEmpty)

        await fixture.engine.setLoadFailure(nil)
        fixture.chat.retry()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.generationError == nil)
        #expect(fixture.chat.messages.map(\.content) == ["Do the thing", "Loaded at last."])
        #expect(await fixture.requests().last?.map(\.role) == [.user])
    }

    @Test("A model without tool support cannot be sent to in a tool chat, and the chat says why")
    func modelWithoutToolSupport() async throws {
        let fixture = try await ToolChat([.reply("Never asked")])
        #expect(fixture.chat.sessionNotice == nil)

        fixture.chat.selectModel(.primary)
        await fixture.chat.saveTask?.value

        #expect(fixture.chat.sessionNotice == InferenceError.toolsNotSupported.userMessage)
        #expect(fixture.chat.composerNotice == ChatViewModel.noToolSupportNotice)
        #expect(!fixture.chat.offersFolderChoice)
        fixture.chat.draft = "Hello"
        #expect(!fixture.chat.canSend)
        fixture.chat.send()
        #expect(fixture.chat.draft == "Hello", "the message stays in the composer")
        #expect(fixture.chat.messages.isEmpty)
        #expect(await fixture.engine.requests.isEmpty)

        // The picker marks the model, and in this chat says it cannot run it.
        let entries = fixture.chat.picker.availableEntries
        let plain = try #require(entries.first { $0.descriptor == .primary })
        let capable = try #require(entries.first { $0.descriptor == .tools })
        #expect(plain.toolNote == "No tools")
        #expect(capable.toolNote == nil)
        #expect(fixture.chat.pickerNotice(for: plain) == ChatViewModel.pickerToolNotice)
        #expect(fixture.chat.pickerNotice(for: capable) == nil)

        fixture.chat.selectModel(.tools)
        await fixture.chat.saveTask?.value
        #expect(fixture.chat.canSend)
    }

    // MARK: Waiting, loading, context

    @Test("A tool turn waits its turn behind another chat's response, and loads the model")
    func queuedBehindAnotherChat() async throws {
        let fixture = try await ToolChat([.reply("First chat's answer"), .reply("Tool chat's answer")])
        let (other, _) = await fixture.harness.makeChat(selecting: .tools)
        other.setSessionType(.chat)
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { step in
            if step.call == 0, step.chunk == 0 { await hold.wait() }
        }
        other.send("Hello from a plain chat")
        await eventually { other.phase == .reading(nil) }

        fixture.chat.send("Hello from the tool chat")
        await eventually { fixture.chat.phase == .waitingForModel }
        #expect(fixture.chat.footer == .waitingForModel)

        hold.open()
        await other.generationTask?.value
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.messages.last?.content == "Tool chat's answer")
        #expect(other.messages.last?.content == "First chat's answer")
    }

    @Test("The model's load is shown while a tool turn waits for it")
    func loadingProgress() async throws {
        let fixture = try await ToolChat([.reply("Ready.")])
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setLoadHook { await hold.wait() }

        fixture.chat.send("Hello")
        await eventually { fixture.chat.loadingProgress == 1 }
        #expect(fixture.chat.footer == .loadingModel(1))
        hold.open()
        await fixture.chat.generationTask?.value
        #expect(fixture.chat.messages.last?.content == "Ready.")
    }

    @Test("A tool chat that outgrows the context window is marked where the model's view now begins")
    func contextTrim() async throws {
        let earlier = [
            ChatMessage(role: .user, content: "First question"),
            ChatMessage(role: .assistant, content: "First answer"),
            ChatMessage(role: .user, content: "Second question"),
            ChatMessage(role: .assistant, content: "Second answer"),
        ]
        let engine = ScriptedEngine(responses: [.reply("Third answer")])
        let harness = Harness(models: [.tools], engine: engine)
        let folder = try WorkFolder()
        let stored = Chat(sessionType: .agent, workingDirectory: folder.path)
        let store = FakeChatStore(mode: .persisted, chat: stored, messages: earlier, log: harness.log)
        let (chat, _) = await harness.makeChat(store: store, selecting: .tools)
        // 8,192 tokens of context leave 7,168 for a prompt. At 1,500 a message, the six of
        // this turn do not fit, and only the new question fits under the trim target.
        await engine.setPromptTokenCounter { $0.messages.count * 1_500 }

        chat.send("Third question")
        await chat.generationTask?.value

        let question = try #require(chat.messages.first { $0.content == "Third question" })
        #expect(chat.chat.contextStartMessageID == question.id)
        #expect(chat.contextMarkerMessageID == question.id)
        #expect(store.storedChat.contextStartMessageID == question.id)
        #expect(chat.messages.count == 6, "nothing is removed from the transcript")
        #expect(chat.messages.last?.content == "Third answer")
    }

    // MARK: The user's system prompt and settings

    @Test("A reasoning model's thinking streams in a tool turn, apart from the answer and the calls")
    func thinkingInAToolTurn() async throws {
        let fixture = try await ToolChat(
            [.calling(.list(), saying: "<think>I should look first.</think>", "Looking."), .reply("Nothing there.")]
        )
        let hold = ScriptedEngine.Gate()
        await fixture.engine.setChunkHook { step in
            if step.call == 0, step.chunk == 2 { await hold.wait() }
        }

        fixture.chat.send("What is here?")
        await eventually { fixture.harness.ticker.hasPending }
        fixture.harness.ticker.tick()
        let response = try #require(fixture.chat.messages.last)
        #expect(response.isStreaming)
        #expect(response.thinking == "I should look first.")
        hold.open()
        await fixture.chat.generationTask?.value

        #expect(fixture.chat.messages[1].thinking == "I should look first.")
        #expect(fixture.chat.messages[1].content == "Looking.")
        #expect(fixture.store.storedMessages[1].thinking == "I should look first.")
        #expect(fixture.rows.map(\.state) == [.finished(.succeeded)])
        #expect(fixture.chat.messages.last?.content == "Nothing there.")
    }

    @Test("A tool turned off in Settings is gone from the next turn of an open chat, and cannot run")
    func toolsTurnedOffInSettings() async throws {
        let write = ToolCall.write("b.txt", "beta\n")
        let fixture = try await ToolChat(
            [.reply("Hello."), .calling(write), .reply("I cannot write here.")],
            allowed: true
        )
        let all = ["list_files", "read_file", "search", "write_file", "edit_file", "run_command"]

        await fixture.run("Hello")
        #expect(await fixture.engine.requests.last?.tools.map(\.name) == all)

        // Settings > Agent, while the chat is open: two switches.
        let settings = fixture.harness.session.makeSettings().agent
        settings.setTool(.writeFile, isOn: false)
        settings.setTool(.runCommand, isOn: false)

        // The model is no longer shown the two tools, its prompt no longer names them, and
        // the call it makes anyway comes back as an error without touching the folder.
        await fixture.run("Write b.txt")
        let requests = await fixture.engine.requests
        let sent = try #require(requests.dropFirst().first)
        #expect(sent.tools.map(\.name) == ["list_files", "read_file", "search", "edit_file"])
        let system = try #require(sent.messages.first { $0.role == .system })
        #expect(!system.content.contains("write_file"))
        #expect(!system.content.contains("run_command"))
        #expect(system.content.contains("- edit_file: "))
        let row = try #require(fixture.rows.first)
        #expect(row.state == .finished(.failed))
        #expect(row.result?.content.contains("There is no tool named \"write_file\"") == true)
        #expect(!fixture.folder.exists("b.txt"))
        #expect(fixture.tools.pendingRequest == nil)
        #expect(fixture.chat.messages.last?.content == "I cannot write here.")
    }

    @Test("The user's system prompt and generation settings apply to a tool turn")
    func systemPromptAndSettings() async throws {
        let fixture = try await ToolChat([.reply("Bonjour.")])
        fixture.chat.systemPromptEditor.text = "Answer in French."
        fixture.chat.settingsEditor.maxTokens = 77
        await fixture.chat.saveTask?.value

        await fixture.run("Hello")

        let request = try #require(await fixture.engine.requests.first)
        let system = try #require(request.messages.first)
        #expect(system.role == .system)
        #expect(system.content.contains(fixture.folder.path))
        #expect(system.content.hasSuffix("The user's own instructions for this chat:\nAnswer in French."))
        #expect(request.settings.maxTokens == 77)
        #expect(request.conversationID == fixture.chat.chat.id)
    }
}
