import AgentTools
import AppCore
import Foundation
import Inference
import MCPClient
import MCPTestSupport
import Synchronization
import Testing

@testable import AppUI

/// Keeps a chat's tool session busy, so that whatever needs the session next waits for
/// it. A turn hands the chat's servers to the session before it begins, so with this in
/// place a turn that was just started stays exactly there, between everything it prepares
/// and its first step, until `release()`.
///
/// It uses nothing but the session's own interface: it asks the session to prepare its
/// tools, and does not come back from the question the session asks while doing so.
final class SessionHold: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let isHeld = Mutex(false)
    private let work = Mutex<Task<Void, Never>?>(nil)

    /// Returns once the session is held.
    ///
    /// - Parameter server: A server of the chat. The session only asks while it has one.
    @MainActor
    init(_ session: ToolSession, server: UUID) async {
        await session.setServers([server])
        let task = Task.detached { [self] in
            _ = await session.prepareTools(isStopped: {
                self.isHeld.withLock { $0 = true }
                self.gate.wait()
                return false
            })
        }
        work.withLock { $0 = task }
        await eventually("the tool session is held") { isHeld.withLock { $0 } }
    }

    func release() async {
        gate.signal()
        await work.withLock { $0 }?.value
    }
}

/// Stop, and the window closing, at the moments before a tool turn's first response:
/// while the turn is being prepared, while its servers start, and while the model has
/// been asked and has not answered. After either, nothing of the turn may run: no
/// response is asked for, no tool is called, no permission prompt appears, and the
/// conversation is left as a stopped one (docs/spec/agent-tools.md, "Stopping a turn").
@MainActor
@Suite("Stopping a tool turn before its first response", .hangBackstop)
struct ToolTurnStopTests {
    /// A response that calls the server's `add`, which always asks first.
    private static func adding(_ number: Int) -> ScriptedEngine.Response {
        .calling(ServerChat.add("note \(number)", id: "add-\(number)"), saying: "Adding.")
    }

    /// A chat with tools, a working folder and the Notes server, whose every response
    /// calls a tool of the server. One step to a turn, so a turn is one response and one
    /// call, and ends at the step limit once the call is answered.
    private func makeChat(mode: PrivacyMode = .persisted) async throws -> ServerChat {
        let session = try await ServerChat((1...4).map(Self.adding), mode: mode, withFolder: true)
        session.harness.preferences.setStepLimit(1, for: .agent)
        return session
    }

    /// Lets a turn that was just started get as far as it can while its session is held:
    /// to where it hands the chat's servers over.
    private func reachTheHandOver(_ session: ServerChat, readsBefore: Int) async {
        await eventually("the request's settings were read") { settingsReads(session) > readsBefore }
        for _ in 0..<300 { await Task.yield() }
    }

    private func settingsReads(_ session: ServerChat) -> Int {
        session.harness.modelSettings.calls.count { $0.hasPrefix("get ") }
    }

    /// Waits until the turn is over, or is seen to have gone on: a prompt is showing.
    private func turnOverOrAsking(_ session: ServerChat) async {
        await eventually("the turn ended") { session.chat.phase == .idle || session.tools.pendingRequest != nil }
    }

    /// A turn that runs as a turn should: it asks, and once allowed the call is sent.
    private func runATurn(_ session: ServerChat, start: () -> Void) async {
        let callsBefore = session.launcher.calls.count
        start()
        await eventually("the turn asked for permission") { session.tools.pendingRequest != nil }
        #expect(session.launcher.calls.count == callsBefore, "Nothing is sent before the answer")
        session.chat.answerPermission(.allowOnce)
        await session.chat.generationTask?.value
        #expect(session.launcher.calls.count == callsBefore + 1)
        #expect(session.chat.phase == .idle)
        #expect(session.chat.footer == .turn(.stepLimit(1)))
        #expect(session.rows.last?.state == .finished(.succeeded))
    }

    /// Every tool call in the stored conversation has its result right behind it.
    private func expectEveryCallAnswered(_ messages: [ChatMessage], sourceLocation: SourceLocation = #_sourceLocation) {
        let calls = messages.flatMap(\.toolCalls).map(\.id)
        let results = messages.compactMap(\.toolResult?.callID)
        #expect(calls == results, sourceLocation: sourceLocation)
    }

    // MARK: While the turn is being prepared

    @Test("Stop while the turn hands its servers to the session: the turn does not begin, and the next one runs")
    func stopAtTheHandOver() async throws {
        let session = try await makeChat()
        let chat = session.chat
        let hold = await SessionHold(try #require(chat.tools.loop).session, server: session.notes.id)
        let reads = settingsReads(session)

        chat.send("Add a note")
        await reachTheHandOver(session, readsBefore: reads)
        #expect(chat.isBusy)
        chat.stop()
        await hold.release()
        await turnOverOrAsking(session)

        // Nothing of the turn ran.
        #expect(chat.phase == .idle)
        #expect(await session.engine.requests.isEmpty, "No response was asked for after Stop")
        #expect(session.tools.pendingRequest == nil, "No permission prompt after Stop")
        #expect(session.rows.isEmpty)
        #expect(session.launcher.calls.isEmpty)
        #expect(chat.messages.map(\.role) == [.user])
        #expect(session.store.storedMessages.map(\.role) == [.user])
        #expect(chat.footer == .unanswered)
        #expect(session.harness.recorder.records.isEmpty)

        // The stopped turn does not come back to life, and the next one runs normally.
        await runATurn(session) { chat.send("Now add it") }
        #expect(await session.engine.requests.count == 1)
        #expect(chat.messages.map(\.role) == [.user, .user, .assistant, .tool])
        #expect(session.launcher.calls.map(\.arguments) == [["text": "note 1"]])
    }

    @Test("Stop while a continued turn hands its servers over: it stays stopped, and Continue carries on")
    func stopAtTheHandOverOfAContinuedTurn() async throws {
        let session = try await makeChat()
        let chat = session.chat
        await runATurn(session) { chat.send("Add a note") }
        #expect(chat.messages.map(\.role) == [.user, .assistant, .tool])

        let hold = await SessionHold(try #require(chat.tools.loop).session, server: session.notes.id)
        let reads = settingsReads(session)
        chat.continueTurn()
        await reachTheHandOver(session, readsBefore: reads)
        chat.stop()
        await hold.release()
        await turnOverOrAsking(session)

        #expect(chat.phase == .idle)
        #expect(await session.engine.requests.count == 1, "No response was asked for after Stop")
        #expect(session.tools.pendingRequest == nil)
        #expect(session.launcher.calls.count == 1)
        #expect(chat.messages.map(\.role) == [.user, .assistant, .tool])
        // It was stopped among its tool calls, and says so, with Continue.
        #expect(chat.turnNotice == .stopped)
        #expect(chat.footer == .turn(.stopped))

        await runATurn(session) { chat.continueTurn() }
        #expect(await session.engine.requests.count == 2)
        #expect(chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant, .tool])
        expectEveryCallAnswered(session.store.storedMessages)
    }

    @Test("The window closes while the turn hands its servers over: the turn does not begin")
    func closeAtTheHandOver() async throws {
        let session = try await makeChat()
        let chat = session.chat
        let hold = await SessionHold(try #require(chat.tools.loop).session, server: session.notes.id)
        let reads = settingsReads(session)

        chat.send("Add a note")
        await reachTheHandOver(session, readsBefore: reads)
        chat.close()
        // The closing gets as far as it can: it has stopped the loop and waits for the turn.
        for _ in 0..<300 { await Task.yield() }
        await hold.release()
        await eventually("the chat closed, or the turn went on") {
            chat.isClosed || session.tools.pendingRequest != nil
        }

        #expect(chat.isClosed)
        #expect(await session.engine.requests.isEmpty, "No response was asked for after the window closed")
        #expect(session.tools.pendingRequest == nil)
        #expect(session.tools.loop == nil)
        #expect(session.launcher.calls.isEmpty)
        #expect(session.store.storedMessages.map(\.role) == [.user])
    }

    // MARK: While the servers start

    @Test("Stop while a continued turn waits for its servers: it ends stopped, with Continue")
    func stopWhileServersStartForAContinuedTurn() async throws {
        let session = try await makeChat()
        let chat = session.chat
        await runATurn(session) { chat.send("Add a note") }

        // The server is stopped, and does not answer when it is started again.
        await session.harness.servers.manager.stopAll()
        session.launcher.setScript(ScriptedServer(tools: ServerChat.notesTools, isSilent: true), for: "notes")
        chat.continueTurn()
        await eventually("the turn waits for the server") { chat.phase == .startingServers(["Notes"]) }
        chat.stop()
        await chat.generationTask?.value

        #expect(chat.phase == .idle)
        #expect(await session.engine.requests.count == 1)
        #expect(session.tools.pendingRequest == nil)
        #expect(chat.footer == .turn(.stopped))
        #expect(session.launcher.calls.count == 1)
        await session.harness.servers.manager.stopAll()
    }

    @Test("The window closes while the turn waits for its servers: nothing is asked for")
    func closeWhileServersStart() async throws {
        let session = try await ServerChat(
            [Self.adding(1)],
            script: ScriptedServer(tools: ServerChat.notesTools, isSilent: true)
        )
        let chat = session.chat
        chat.send("Add a note")
        await eventually("the turn waits for the server") { chat.phase == .startingServers(["Notes"]) }

        chat.close()
        await chat.closeTask?.value

        #expect(chat.isClosed)
        #expect(await session.engine.requests.isEmpty)
        #expect(session.tools.pendingRequest == nil)
        #expect(session.tools.loop == nil)
        #expect(session.launcher.calls.isEmpty)
        #expect(session.store.storedMessages.map(\.role) == [.user])
        await session.harness.servers.manager.stopAll()
    }

    // MARK: Between the servers and the first response

    @Test("Stop once the servers are ready and the model has not answered: no response, no call, no prompt")
    func stopBeforeTheFirstResponse() async throws {
        let session = try await makeChat()
        let chat = session.chat
        let hold = ScriptedEngine.Gate()
        await session.engine.setLoadHook { await hold.wait() }

        chat.send("Add a note")
        // The servers are ready and the response was asked for: the model is loading.
        await eventually("the model is loading") { chat.loadingProgress != nil }
        // The load is not let go of: the turn ends because it was stopped, not because the
        // model arrived.
        chat.stop()
        await chat.generationTask?.value
        await session.engine.setLoadHook(nil)
        hold.open()

        #expect(chat.phase == .idle)
        #expect(await session.engine.requests.isEmpty, "The model was never run")
        #expect(session.tools.pendingRequest == nil)
        #expect(session.rows.isEmpty)
        #expect(session.launcher.calls.isEmpty)
        #expect(chat.messages.map(\.role) == [.user])
        #expect(chat.footer == .unanswered)

        await runATurn(session) { chat.send("Now add it") }
        #expect(await session.engine.requests.count == 1)
    }

    @Test("The window closes once the servers are ready and the model has not answered: nothing runs")
    func closeBeforeTheFirstResponse() async throws {
        let session = try await makeChat()
        let chat = session.chat
        let hold = ScriptedEngine.Gate()
        await session.engine.setLoadHook { await hold.wait() }

        chat.send("Add a note")
        await eventually("the model is loading") { chat.loadingProgress != nil }
        chat.close()
        await chat.closeTask?.value
        hold.open()

        #expect(chat.isClosed)
        #expect(await session.engine.requests.isEmpty)
        #expect(session.tools.pendingRequest == nil)
        #expect(session.launcher.calls.isEmpty)
        #expect(session.store.storedMessages.map(\.role) == [.user])
    }

    // MARK: At every moment

    @Test("Stop at any moment of a turn's start: the turn ends stopped, and the next one runs normally")
    func stopAtAnyMoment() async throws {
        // Each round stops the turn a little later: after so many of the main actor's
        // jobs. The rounds between them stop it while it is saved, prepared, handed its
        // servers, started, answered, and asking for permission.
        for delay in 0..<36 {
            let session = try await makeChat()
            let chat = session.chat
            chat.send("Add a note")
            for _ in 0..<delay { await Task.yield() }
            #expect(chat.isBusy, "A turn cannot end by itself here: its call waits for an answer")
            chat.stop()
            // A prompt may be showing at this moment, and is then withdrawn. A turn that
            // went on instead would wait at its prompt for good, which ends the test.
            let moment: Comment = "stopped after \(delay) jobs"
            await eventually(moment) { chat.phase == .idle }
            guard chat.phase == .idle else { return }

            #expect(session.tools.pendingRequest == nil, moment)
            #expect(session.launcher.calls.isEmpty, moment)
            #expect(try session.folder?.listing() == [], moment)
            // What is left is a stopped conversation: the question alone, or the response
            // kept with its stopped marker, or its calls answered as stopped.
            let footer = chat.footer
            #expect(
                footer == .unanswered || footer == .turn(.stopped) || chat.messages.last?.status == .cancelled,
                moment
            )
            #expect(session.rows.allSatisfy { $0.state == .finished(.stopped) }, moment)
            expectEveryCallAnswered(session.store.storedMessages)
            let asked = await session.engine.requests.count
            #expect(asked <= 1, moment)

            // Nothing more comes of the stopped turn, and the next one runs as usual.
            await runATurn(session) { chat.send("Now add it") }
            #expect(await session.engine.requests.count == asked + 1, moment)
            #expect(session.harness.permissions.writes.isEmpty, moment)
            #expect(await session.harness.serverStore.toolsWithAlwaysAllow().isEmpty, moment)
        }
    }

    @Test("The window closes at any moment of a turn's start: nothing runs afterwards, in either mode")
    func closeAtAnyMoment() async throws {
        for delay in 0..<36 {
            let session = try await makeChat(mode: delay.isMultiple(of: 2) ? .persisted : .anonymous)
            let chat = session.chat
            chat.send("Add a note")
            for _ in 0..<delay { await Task.yield() }
            chat.close()
            await eventually("the chat closed") { chat.isClosed }

            let moment: Comment = "closed after \(delay) jobs"
            #expect(chat.isClosed, moment)
            #expect(chat.phase == .idle, moment)
            #expect(session.tools.pendingRequest == nil, moment)
            #expect(session.tools.loop == nil, moment)
            #expect(session.launcher.calls.isEmpty, moment)
            #expect(try session.folder?.listing() == [], moment)
            #expect(await session.engine.requests.count <= 1, moment)
            expectEveryCallAnswered(session.store.storedMessages)
            if chat.isAnonymous {
                #expect(session.store.storedMessages.isEmpty, moment)
            }
            // An answer that comes after the window is gone does nothing.
            chat.answerPermission(.alwaysAllow)
            #expect(await session.harness.serverStore.toolsWithAlwaysAllow().isEmpty, moment)
            #expect(session.launcher.calls.isEmpty, moment)
        }
    }
}
