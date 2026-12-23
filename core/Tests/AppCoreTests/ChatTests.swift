import AppCore
import Foundation
import Testing

/// Raw values are what the database stores, so they are pinned here. Renaming a case is
/// fine; changing a raw value needs a migration.
@Suite struct ChatEnumTests {
    @Test(arguments: [(PrivacyMode.persisted, "persisted"), (.anonymous, "anonymous")])
    func privacyModeRawValue(mode: PrivacyMode, raw: String) {
        #expect(mode.rawValue == raw)
        #expect(PrivacyMode(rawValue: raw) == mode)
    }

    @Test func privacyModeHasExactlyTwoCases() {
        #expect(PrivacyMode.allCases == [.persisted, .anonymous])
    }

    /// The `chats.session_type` values in docs/spec/privacy-and-storage.md.
    @Test(arguments: [
        (SessionType.chat, "chat"),
        (.agent, "agent"),
    ])
    func sessionTypeRawValue(type: SessionType, raw: String) {
        #expect(type.rawValue == raw)
        #expect(SessionType(rawValue: raw) == type)
    }

    @Test func sessionTypeHasExactlyTwoCases() {
        #expect(SessionType.allCases == [.chat, .agent])
    }

    /// There were two tool types once. Their names are no longer session types: a database
    /// that has them is rewritten when it is opened, and the names are kept for that.
    @Test func theFormerToolTypesAreNotSessionTypes() {
        #expect(SessionType.formerToolRawValues == ["chat_with_tools", "coding_agent"])
        for former in SessionType.formerToolRawValues {
            #expect(SessionType(rawValue: former) == nil)
        }
        #expect(SessionType(rawValue: "Agent") == nil)
    }

    @Test(arguments: [
        (MessageRole.system, "system"),
        (.user, "user"),
        (.assistant, "assistant"),
        (.tool, "tool"),
    ])
    func messageRoleRawValue(role: MessageRole, raw: String) {
        #expect(role.rawValue == raw)
        #expect(MessageRole(rawValue: raw) == role)
    }

    @Test func messageRoleHasExactlyFourCases() {
        #expect(MessageRole.allCases == [.system, .user, .assistant, .tool])
    }

    @Test(arguments: [
        (MessageStatus.complete, "complete"),
        (.cancelled, "cancelled"),
        (.interrupted, "interrupted"),
    ])
    func messageStatusRawValue(status: MessageStatus, raw: String) {
        #expect(status.rawValue == raw)
        #expect(MessageStatus(rawValue: raw) == status)
    }

    @Test func messageStatusHasExactlyThreeCases() {
        #expect(MessageStatus.allCases == [.complete, .cancelled, .interrupted])
    }

    @Test func enumsEncodeAsTheirRawValues() throws {
        #expect(
            try decode([SessionType].self, from: #"["agent","chat"]"#)
                == [.agent, .chat]
        )
        #expect(try roundTrip(PrivacyMode.allCases) == PrivacyMode.allCases)
        #expect(try roundTrip(SessionType.allCases) == SessionType.allCases)
        #expect(try roundTrip(MessageRole.allCases) == MessageRole.allCases)
        #expect(try roundTrip(MessageStatus.allCases) == MessageStatus.allCases)
    }

    @Test func unknownRawValuesFailToDecode() {
        #expect(throws: DecodingError.self) { try decode([SessionType].self, from: #"["coding_agent"]"#) }
        #expect(throws: DecodingError.self) { try decode([PrivacyMode].self, from: #"["private"]"#) }
        #expect(throws: DecodingError.self) { try decode([MessageRole].self, from: #"["developer"]"#) }
        #expect(throws: DecodingError.self) { try decode([MessageStatus].self, from: #"["failed"]"#) }
    }
}

@Suite struct ChatMessageTests {
    let id = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    let generationID = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

    /// Every field set to a non-default value.
    var full: ChatMessage {
        ChatMessage(
            id: id,
            role: .assistant,
            content: "partial answer",
            thinking: "some reasoning",
            createdAt: Fixture.date,
            status: .interrupted,
            errorDescription: "Generation stopped unexpectedly (test).",
            generationID: generationID,
            metrics: Fixture.metrics
        )
    }

    @Test func initStoresEveryField() {
        let message = full
        #expect(message.id == id)
        #expect(message.role == .assistant)
        #expect(message.content == "partial answer")
        #expect(message.thinking == "some reasoning")
        #expect(message.createdAt == Fixture.date)
        #expect(message.status == .interrupted)
        #expect(message.errorDescription == "Generation stopped unexpectedly (test).")
        #expect(message.generationID == generationID)
        #expect(message.metrics == Fixture.metrics)
    }

    /// A message built from just a role and text is a finished one with no thinking, no
    /// error, and no link to a metrics row.
    @Test func defaultsDescribeAPlainCompleteMessage() {
        let before = Date()
        let message = ChatMessage(role: .user, content: "hello")
        let after = Date()

        #expect(message.role == .user)
        #expect(message.content == "hello")
        #expect(message.thinking.isEmpty)
        #expect(message.status == .complete)
        #expect(message.errorDescription == nil)
        #expect(message.generationID == nil)
        #expect(message.metrics == nil)
        #expect(message.createdAt >= before && message.createdAt <= after)
    }

    @Test func eachMessageGetsItsOwnIDByDefault() {
        let first = ChatMessage(role: .user, content: "hello")
        let second = ChatMessage(role: .user, content: "hello")
        #expect(first.id != second.id)
        #expect(first != second)
    }

    @Test func equalityComparesEveryField() {
        var edited = full
        #expect(edited == full)
        edited.content += " and more"
        #expect(edited != full)
        #expect(edited.id == full.id)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        #expect(try roundTrip(full) == full)

        let plain = ChatMessage(id: id, role: .user, content: "hello", createdAt: Fixture.date)
        #expect(try roundTrip(plain) == plain)
    }

    @Test func roleAndStatusEncodeAsTheirRawValues() throws {
        let object = try jsonObject(full)
        #expect(object["role"] as? String == "assistant")
        #expect(object["status"] as? String == "interrupted")
    }
}

@Suite struct ChatTests {
    let id = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000003")!

    /// Every field set to a non-default value.
    var full: Chat {
        Chat(
            id: id,
            title: "Proof sketch",
            createdAt: Fixture.date,
            updatedAt: Fixture.laterDate,
            sessionType: .agent,
            modelRef: Fixture.ref,
            systemPrompt: "Be brief.",
            settings: Fixture.overrides,
            workingDirectory: "/Users/test/project",
            contextStartMessageID: Self.contextStart
        )
    }

    static let contextStart = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000009")!

    @Test func initStoresEveryField() {
        let chat = full
        #expect(chat.id == id)
        #expect(chat.title == "Proof sketch")
        #expect(chat.createdAt == Fixture.date)
        #expect(chat.updatedAt == Fixture.laterDate)
        #expect(chat.sessionType == .agent)
        #expect(chat.modelRef == Fixture.ref)
        #expect(chat.systemPrompt == "Be brief.")
        #expect(chat.settings == Fixture.overrides)
        #expect(chat.workingDirectory == "/Users/test/project")
        #expect(chat.contextStartMessageID == Self.contextStart)
    }

    /// A new chat is a plain chat with no model chosen, no system prompt, no overrides and
    /// no working folder. Tools are never on by default.
    @Test func defaultsDescribeANewPlainChat() {
        let before = Date()
        let chat = Chat()
        let after = Date()

        #expect(chat.title.isEmpty)
        #expect(chat.sessionType == .chat)
        #expect(chat.modelRef == nil)
        #expect(chat.systemPrompt.isEmpty)
        #expect(chat.settings.isEmpty)
        #expect(chat.workingDirectory == nil)
        // The whole conversation is sent to the model until it outgrows the context window.
        #expect(chat.contextStartMessageID == nil)
        #expect(chat.createdAt >= before && chat.createdAt <= after)
        #expect(chat.updatedAt >= before && chat.updatedAt <= after)
    }

    @Test func eachChatGetsItsOwnIDByDefault() {
        #expect(Chat().id != Chat().id)
    }

    @Test func equalityComparesEveryField() {
        var renamed = full
        #expect(renamed == full)
        renamed.title = "Renamed"
        #expect(renamed != full)
        #expect(renamed.id == full.id)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        #expect(try roundTrip(full) == full)

        let empty = Chat(id: id, createdAt: Fixture.date, updatedAt: Fixture.date)
        #expect(try roundTrip(empty) == empty)
    }

    @Test func sessionTypeEncodesAsTheColumnValue() throws {
        #expect(try jsonObject(full)["sessionType"] as? String == "agent")

        var plain = full
        plain.sessionType = .chat
        #expect(try jsonObject(plain)["sessionType"] as? String == "chat")
    }

    /// With the chat's own overrides as the last layer, a chat's settings resolve in spec order.
    @Test func chatSettingsAreTheLastLayerWhenResolving() {
        var chat = Chat()
        chat.settings = .init(temperature: 0.1)
        let resolved = GenerationSettings.resolve(
            modelDefaults: .init(temperature: 0.9, topP: 0.8),
            perModel: .init(temperature: 0.5),
            perChat: chat.settings
        )
        #expect(resolved.temperature == 0.1)
        #expect(resolved.topP == 0.8)
    }
}

@Suite struct ChatSummaryTests {
    let id = UUID(uuidString: "DDDDDDDD-0000-0000-0000-000000000004")!

    @Test func initStoresEveryField() {
        let summary = ChatSummary(id: id, title: "Proof sketch", updatedAt: Fixture.date)
        #expect(summary.id == id)
        #expect(summary.title == "Proof sketch")
        #expect(summary.updatedAt == Fixture.date)
        #expect(summary.sessionType == .chat, "a summary is of a plain chat unless it says otherwise")
        let agent = ChatSummary(id: id, title: "Proof sketch", updatedAt: Fixture.date, sessionType: .agent)
        #expect(agent.sessionType == .agent)
        #expect(agent != summary)
    }

    @Test func equalityComparesEveryField() {
        let summary = ChatSummary(id: id, title: "Proof sketch", updatedAt: Fixture.date)
        let same = ChatSummary(id: id, title: "Proof sketch", updatedAt: Fixture.date)
        let renamed = ChatSummary(id: id, title: "Renamed", updatedAt: Fixture.date)
        let touched = ChatSummary(id: id, title: "Proof sketch", updatedAt: Fixture.laterDate)

        #expect(summary == same)
        #expect(summary != renamed)
        #expect(summary != touched)
        #expect(Set([summary, same, renamed, touched]).count == 3)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        let summary = ChatSummary(id: id, title: "Proof sketch", updatedAt: Fixture.date)
        #expect(try roundTrip(summary) == summary)
        let tools = ChatSummary(id: id, title: "Proof sketch", updatedAt: Fixture.date, sessionType: .agent)
        #expect(try roundTrip(tools) == tools)
    }
}

@Suite("Chat messages with tools")
struct ChatMessageToolTests {
    @Test("An ordinary message carries no tool calls and no tool result")
    func defaults() {
        let message = ChatMessage(role: .assistant, content: "Hello")
        #expect(message.toolCalls.isEmpty)
        #expect(message.toolResult == nil)
    }

    @Test("Tool calls and results survive a Codable round trip")
    func roundTrip() throws {
        let call = ToolCall(id: "call-1", name: "read_file", arguments: ["path": "README.md"])
        let request = ChatMessage(role: .assistant, content: "", toolCalls: [call])
        let result = ChatMessage(
            role: .tool,
            content: "",
            toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: "# Title")
        )
        for message in [request, result] {
            let decoded = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message))
            #expect(decoded == message)
        }
        #expect(request.toolCalls == [call])
        #expect(result.toolResult?.callID == "call-1")
    }
}
