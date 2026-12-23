import Foundation
import Testing

@testable import AppUI

/// What a chat window's commands act on (`CommandRouter.Target`), which the bridge keeps for
/// each chat window it opened, and the session type "New Agent Chat…" asks for.
@MainActor
@Suite("Command router", .hangBackstop)
struct CommandRouterTests {
    let harness = Harness()

    @Test("A saved chat's window is its chat, its picker and its sidebar's window; an anonymous one has no sidebar")
    func targets() {
        let window = harness.session.makeWindow(chatID: UUID())
        let persisted = CommandRouter.Target.persisted(window)
        #expect(persisted.chat === window.chat)
        #expect(persisted.picker === window.picker)
        #expect(persisted.chatWindow === window)

        let anonymousWindow = harness.session.makeAnonymousWindow()
        let anonymous = CommandRouter.Target.anonymous(anonymousWindow)
        #expect(anonymous.chat === anonymousWindow.chat)
        #expect(anonymous.picker === anonymousWindow.picker)
        #expect(anonymous.chatWindow == nil)

        window.close()
        anonymousWindow.close()
    }

    @Test("A session type asked for a chat is taken once, and only for that chat")
    func sessionTypeRequests() {
        let router = CommandRouter()
        let id = UUID()
        #expect(router.takeRequestedSessionType(forChat: id) == nil)
        router.requestSessionType(.agent, forChat: id)
        #expect(router.takeRequestedSessionType(forChat: UUID()) == nil)
        #expect(router.takeRequestedSessionType(forChat: id) == .agent)
        #expect(router.takeRequestedSessionType(forChat: id) == nil)
    }
}
