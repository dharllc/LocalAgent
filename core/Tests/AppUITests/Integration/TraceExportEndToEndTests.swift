import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// Copy Trace through the whole app, over a real database in a sandbox: the trace holds the
/// chat that was asked for, raw and whole from what is saved, and nothing of another chat or
/// of an anonymous one; and nothing is written to disk. See docs/spec/trace-export.md.
/// Every conversation here is made up for the test.
@MainActor
@Suite("Copy Trace, end to end", .hangBackstop)
struct TraceExportEndToEndTests {
    static let question = "P7T2-FIRST question about the parser"
    static let thinking = "P7T2-THINKING the model's reasoning"
    static let answer = "P7T2-FIRST answer: it is fixed"
    static let other = "P7T2-OTHER another saved chat"
    static let anonymous = "P7T2-ANON an anonymous chat"

    @Test("A copied trace holds the chat asked for, raw and whole from the database, and nothing else")
    func copy() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()

        let window = await harness.openWindow()
        try await harness.selectChatModel(in: window.chat)
        await harness.exchange(
            in: window.chat,
            Self.question,
            reply: .reply("<think>", Self.thinking, "</think>\n\n", Self.answer, promptTokens: 9)
        )
        let chatID = window.chatID
        let model = try #require(window.chat.chat.modelRef)

        // Another saved chat and an anonymous one, in the same app and database.
        let second = await harness.openWindow()
        try await harness.selectChatModel(in: second.chat)
        await harness.exchange(in: second.chat, Self.other, reply: .reply("Noted.", promptTokens: 9))
        let anonymousWindow = await harness.openAnonymousWindow()
        try await harness.selectChatModel(in: anonymousWindow.chat)
        await harness.exchange(in: anonymousWindow.chat, Self.anonymous, reply: .reply("Gone soon.", promptTokens: 9))
        let before = try sandbox.files()

        // The window shows another chat by then: the trace is of the chat named.
        window.newChat()
        await window.traces.copy(chatID: chatID)

        let text = try #require(harness.pasteboard.string(forType: .string))
        let lines = try text.split(separator: "\n").map { try #require(JSONValue(jsonString: String($0))) }
        #expect(lines.count == 4)
        let header = try #require(lines.first?.objectValue)
        #expect(header["format"] == "localagent-trace")
        #expect(header["version"] == 2)
        #expect(header["app"]?.objectValue?["version"] == .string(LiveHarness.appVersion))
        let chat = try #require(header["chat"]?.objectValue)
        // The model, and where it was found on this Mac.
        #expect(model.sourceFolder.hasPrefix("/"))
        #expect(
            chat["model"] == [
                "repo": .string(LiveSandbox.chatModel), "revision": .string(LiveSandbox.revision),
                "folder": .string(model.sourceFolder),
            ]
        )
        #expect(header["counts"]?.objectValue?["messages"] == 2)
        #expect(header["working"] == false)
        #expect(header["omitted"] == ["media": ["items": 0, "bytes": 0]])

        let (asked, answered) = try (#require(lines[1].objectValue), #require(lines[2].objectValue))
        #expect(asked["text"] == .string(Self.question))
        #expect(answered["text"] == .string(Self.answer))
        // The model's thinking is in the trace.
        #expect(answered["thinking"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) == Self.thinking)
        let generation = try #require(answered["generation"]?.objectValue)
        #expect(generation["model"] == .string("\(LiveSandbox.chatModel)@\(LiveSandbox.revision)"))
        #expect(generation["appVersion"] == .string(LiveHarness.appVersion))
        #expect(generation["promptTokens"] == 9)
        #expect(lines[3] == ["type": "end", "messages": 2])
        #expect(window.traces.notice?.text.hasPrefix("Copied the trace of “") == true)

        // Nothing of the other chat, or of the anonymous one.
        for absent in [Self.other, Self.anonymous] {
            #expect(!text.contains(absent), "\(absent)")
        }
        // Nothing is written: the trace is on the pasteboard, and the conversation is in
        // the database and nowhere else.
        #expect(try sandbox.files() == before)
        #expect(try sandbox.filesContaining(Self.question) == ["Database/localagent.sqlite"])
        #expect(try sandbox.filesContaining(Self.anonymous).isEmpty)
        // An anonymous chat is never read: there is nothing of it to read.
        #expect(try await harness.environment.traces.traceSource(forChatID: anonymousWindow.chat.chat.id) == nil)
        #expect(try await harness.environment.traces.traceSource(forChatID: chatID) != nil)
        await harness.endWindowTasks()
    }
}
