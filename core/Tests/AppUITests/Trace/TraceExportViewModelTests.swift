import AppCore
import AppKit
import Foundation
import Persistence
import Testing

@testable import AppUI

/// Copy Trace in a window (docs/spec/trace-export.md, "In the window" and "Which chat, and
/// how much of it"), over a scripted database.
@MainActor
@Suite("Copy Trace", .hangBackstop)
struct TraceExportViewModelTests {
    typealias Notice = TraceExportViewModel.Notice

    struct ReadFailure: Error {}

    static func source(
        _ id: UUID = UUID(),
        title: String = "Refactor the parser",
        text: String = "TRACE-A the first chat's question",
        messages count: Int = 2
    ) -> ChatTraceSource {
        let messages = (0..<count).map { index in
            ChatMessage(
                role: index.isMultiple(of: 2) ? .user : .assistant,
                content: index == 0 ? text : "An answer.",
                createdAt: Harness.now
            )
        }
        return ChatTraceSource(
            chat: Chat(id: id, title: title, createdAt: Harness.now, updatedAt: Harness.now),
            messages: messages,
            generations: [:]
        )
    }

    /// A window over the harness, showing a chat of its own.
    static func window(_ harness: Harness, showing id: UUID = UUID()) -> ChatWindowModel {
        harness.session.makeWindow(chatID: id)
    }

    static func size(_ text: String) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file)
    }

    // MARK: Copy

    @Test("Copy Trace puts the chat's raw trace on the pasteboard at once, and the line names the chat")
    func copy() async throws {
        let harness = Harness()
        let window = Self.window(harness)
        let question = "TRACE-A question, api_key=" + "q1w2e3r4t5y6"
        let source = Self.source(text: question)
        harness.traces.set(source)

        await window.traces.copy(chatID: source.chat.id)

        let text = try #require(harness.pasteboard.string(forType: .string))
        #expect(text.hasPrefix(#"{"type":"header","format":"localagent-trace","version":2,"#))
        // Nothing is masked.
        #expect(text.contains(#""text":"\#(question)""#))
        #expect(!text.contains("REDACTED"))
        #expect(text.hasSuffix(#"{"type":"end","messages":2}"# + "\n"))
        #expect(
            window.traces.notice
                == Notice(
                    tone: .info,
                    text: "Copied the trace of “Refactor the parser”: 2 messages, \(Self.size(text))."
                )
        )
        #expect(!window.traces.isBusy)
        #expect(harness.traces.reads == [source.chat.id])

        window.traces.dismissNotice()
        #expect(window.traces.notice == nil)
    }

    @Test("The line counts one message in words, and names an untitled chat by its name")
    func wording() async throws {
        let harness = Harness()
        let window = Self.window(harness)
        let one = Self.source(title: "", text: "TOKEN=" + "abcdef123456", messages: 1)
        harness.traces.set(one)

        await window.traces.copy(chatID: one.chat.id)

        let text = try #require(harness.pasteboard.string(forType: .string))
        #expect(text.contains("TOKEN=" + "abcdef123456"))
        #expect(window.traces.notice?.text == "Copied the trace of “New Chat”: 1 message, \(Self.size(text)).")
    }

    @Test("A trace of any size is copied whole: there is no limit")
    func noLimit() async throws {
        let harness = Harness()
        let window = Self.window(harness)
        // More than the 8 MiB that once stopped a copy.
        let large = Self.source(text: String(repeating: "word ", count: (9 << 20) / 5))
        harness.traces.set(large)

        await window.traces.copy(chatID: large.chat.id)

        let text = try #require(harness.pasteboard.string(forType: .string))
        #expect(text.utf8.count > 9 << 20)
        #expect(text.hasSuffix(#"{"type":"end","messages":2}"# + "\n"))
        #expect(window.traces.notice?.tone == .info)
        #expect(window.traces.notice?.text.hasPrefix("Copied the trace of “Refactor the parser”: 2 messages, ") == true)
    }

    // MARK: Nothing to make a trace of

    @Test("A chat that cannot be read is reported, and nothing is copied")
    func readFailure() async throws {
        let harness = Harness()
        let window = Self.window(harness)
        let source = Self.source()
        harness.traces.set(source)
        harness.traces.fail(with: ReadFailure())

        await window.traces.copy(chatID: source.chat.id)

        #expect(
            window.traces.notice == Notice(tone: .error, text: "The chat could not be read, so its trace was not made.")
        )
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(!window.traces.isBusy)
    }

    @Test("A chat with nothing saved, or deleted meanwhile, has no trace, and the line says so")
    func nothingSaved() async throws {
        let harness = Harness()
        let window = Self.window(harness)
        harness.pasteboard.clearContents()
        harness.pasteboard.setString("left alone", forType: .string)

        await window.traces.copy(chatID: window.chatID)

        #expect(
            window.traces.notice
                == Notice(
                    tone: .warning,
                    text:
                        "There is no saved conversation to make a trace of: the chat has no messages yet, or it was deleted."
                )
        )
        #expect(!window.traces.isBusy)
        #expect(harness.pasteboard.string(forType: .string) == "left alone")
        // What an environment without the database reads from.
        #expect(try await NoSavedTraces().traceSource(forChatID: UUID()) == nil)
    }

    @Test("A read that was cancelled says nothing")
    func cancelledRead() async {
        let harness = Harness()
        let window = Self.window(harness)
        harness.traces.fail(with: CancellationError())

        await window.traces.copy(chatID: UUID())

        #expect(window.traces.notice == nil)
        #expect(!window.traces.isBusy)
    }

    // MARK: Which chat

    @Test("One at a time: while a trace is made, the window's other copies do nothing")
    func oneAtATime() async throws {
        let harness = Harness()
        let window = Self.window(harness)
        let (first, second) = (Self.source(), Self.source(text: "TRACE-B the second chat"))
        harness.traces.set(first)
        harness.traces.set(second)
        harness.traces.hold()

        let copying = Task { await window.traces.copy(chatID: first.chat.id) }
        await eventually { harness.traces.held == 1 }
        #expect(window.traces.isBusy)
        #expect(window.traces.notice == Notice(tone: .info, text: "Preparing the trace…"))
        await window.traces.copy(chatID: second.chat.id)
        #expect(harness.traces.reads == [first.chat.id])

        harness.traces.release()
        await copying.value
        let text = try #require(harness.pasteboard.string(forType: .string))
        #expect(text.contains("TRACE-A"))
        #expect(!text.contains("TRACE-B"))
        #expect(!window.traces.isBusy)
    }

    @Test("Switching the window to another chat while a trace is made changes nothing about which chat it is")
    func switchingWhileCopying() async throws {
        let harness = Harness()
        let first = Self.source(title: "First chat")
        let window = Self.window(harness, showing: first.chat.id)
        let second = Self.source(title: "Second chat", text: "TRACE-B the second chat")
        harness.traces.set(first)
        harness.traces.set(second)
        harness.traces.hold()

        let copying = Task { await window.traces.copy(chatID: first.chat.id) }
        await eventually { harness.traces.held == 1 }
        window.newChat()
        #expect(window.chatID != first.chat.id)
        harness.traces.release()
        await copying.value

        let text = try #require(harness.pasteboard.string(forType: .string))
        #expect(text.contains("TRACE-A"))
        #expect(!text.contains("TRACE-B"))
        #expect(window.traces.notice?.text.hasPrefix("Copied the trace of “First chat”") == true)
        #expect(harness.traces.reads == [first.chat.id])
    }

    @Test("A chat that is answering, or waiting for permission, is traced as working; one with a new response is not")
    func working() async throws {
        let harness = Harness()
        let window = Self.window(harness)
        let (running, asking, unread, idle) = (Self.source(), Self.source(), Self.source(), Self.source())
        for source in [running, asking, unread, idle] { harness.traces.set(source) }
        harness.session.activity.report(running.chat.id, isRunning: true, needsPermission: false)
        harness.session.activity.report(asking.chat.id, isRunning: true, needsPermission: true)
        harness.session.activity.markUnread(unread.chat.id)

        var working: [Bool] = []
        for source in [running, asking, unread, idle] {
            await window.traces.copy(chatID: source.chat.id)
            let text = try #require(harness.pasteboard.string(forType: .string))
            working.append(text.contains(#""working":true"#))
        }
        #expect(working == [true, true, false, false])
    }
}
