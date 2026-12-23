import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

@MainActor
@Suite("Remote Control", .hangBackstop)
struct RemoteControlTests {
    @Test func phoneAndWindowShareOneWriter() async throws {
        let harness = Harness()
        let session = harness.session
        let id = UUID()
        let first = harness.inference.enqueueRun()
        #expect(await session.sendRemote("Hello", id: id, model: ModelDescriptor.primary.ref) == nil)
        let chat = try #require(session.liveSavedChat(id))
        #expect(session.isKeptInBackground(id))
        #expect(await session.sendRemote("busy", id: id, after: UUID()) != nil)
        let window = session.makeWindow(chatID: id)
        #expect(window.chat === chat)
        await window.picker.reloadModels()
        await first.emit(.started, .text("One"))
        await first.end(.finished(.fixture()))
        await chat.generationTask?.value
        let last = try #require(chat.transcriptMessages.last?.id)
        chat.draft = "Mac draft"
        #expect(await session.sendRemote("stale", id: id, after: UUID()) != nil)
        let second = harness.inference.enqueueRun()
        #expect(await session.sendRemote("Again", id: id, after: last) == nil)
        #expect(chat.draft == "Mac draft")
        await second.emit(.started, .text("Two"))
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value
        let next = try #require(chat.transcriptMessages.last?.id)
        await chat.shutdown()
        #expect(session.liveSavedChat(id) == nil)
        let third = harness.inference.enqueueRun()
        #expect(await session.sendRemote("Reopen", id: id, after: next) == nil)
        let reopened = try #require(session.liveSavedChat(id))
        await third.emit(.started, .text("Three"))
        await third.end(.finished(.fixture()))
        await reopened.generationTask?.value
        #expect(reopened.messages.map(\.content) == ["Hello", "One", "Again", "Two", "Reopen", "Three"])
    }

    @Test func oneDecisionForOneToolCall() async throws {
        let fixture = try await ToolChat([
            .calling(.write("note.txt", "saved"), .write("denied.txt", "no", id: "two")), .reply("Finished"),
        ])
        let session = fixture.harness.session
        let id = UUID()
        let refusal = await session.sendRemote(
            "Write notes",
            id: id,
            model: ModelDescriptor.tools.ref,
            type: .agent,
            expectedFolder: fixture.folder.path
        )
        try #require(refusal == nil)
        let chat = try #require(session.liveSavedChat(id))
        await eventually { chat.needsPermission }
        let rows = try #require(chat.messages.last?.toolCalls)
        try #require(rows.count == 2)
        #expect(!chat.answerRemote(row: rows[1].id, decision: .allowOnce))
        #expect(!chat.answerRemote(row: rows[0].id, decision: .alwaysAllow))
        #expect(!fixture.folder.exists("note.txt"))
        #expect(chat.answerRemote(row: rows[0].id, decision: .allowOnce))
        await eventually { chat.permissionPrompt(for: rows[1]) != nil }
        #expect(!chat.answerRemote(row: rows[0].id, decision: .allowOnce))
        #expect(chat.answerRemote(row: rows[1].id, decision: .deny))
        await chat.generationTask?.value
        #expect(fixture.folder.read("note.txt") == "saved")
        #expect(!fixture.folder.exists("denied.txt"))
        #expect(fixture.harness.permissions.writes.isEmpty)
    }

    @Test func aMissingFolderIsNotOfferedAndAChangedFolderIsNeverSubstituted() async throws {
        let harness = Harness(models: [.tools])
        let folder = try WorkFolder()
        let missing = folder.path + "/missing"
        harness.preferences.defaultWorkingFolder = missing
        let offered = harness.preferences.existingDefaultWorkingFolder
        #expect(offered == nil)
        func start(_ expected: String?) async -> String? {
            await harness.session.sendRemote(
                "Start",
                id: UUID(),
                model: ModelDescriptor.tools.ref,
                type: .agent,
                expectedFolder: expected
            )
        }
        #expect(await start(offered) == ChatViewModel.noFolderNotice)
        #expect(await start(missing) == ChatViewModel.noFolderNotice)
        harness.preferences.defaultWorkingFolder = folder.path
        #expect(harness.preferences.existingDefaultWorkingFolder == folder.path)
        #expect(await start(offered) == ChatViewModel.remoteUnavailable)
        #expect(harness.inference.calls.isEmpty)
    }

    @Test func refusesUnsafeStarts() async {
        let big = ModelDescriptor.fixture("big", size: Int64.max / 8)
        let harness = Harness(models: [.primary, .tools, big])
        let session = harness.session
        let anonymous = session.makeAnonymousWindow()
        #expect(session.liveSavedChat(anonymous.chat.chat.id) == nil)
        let id = UUID()
        #expect(await session.sendRemote("Missing", id: id, after: UUID()) != nil)
        #expect(await session.sendRemote("No model", id: id, model: ModelDescriptor.unavailable.ref) != nil)
        #expect(await session.sendRemote("Too big", id: id, model: big.ref) != nil)
        #expect(await session.sendRemote("Agent", id: id, model: ModelDescriptor.tools.ref, type: .agent) != nil)
        #expect(
            await session.sendRemote(
                "Stale",
                id: id,
                model: ModelDescriptor.tools.ref,
                type: .agent,
                expectedFolder: "/not-the-default"
            ) != nil
        )
        #expect(!session.isKeptInBackground(id))
        await session.deleteChat(id) {
            #expect(session.liveSavedChat(id) == nil)
            #expect(await session.sendRemote("Deleting", id: id, after: UUID()) != nil)
        }
        #expect(harness.inference.calls.isEmpty)
    }
}
