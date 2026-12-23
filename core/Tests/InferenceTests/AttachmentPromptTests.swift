import AppCore
import Foundation
import Testing

@testable import Inference

/// Swift Testing has an `Attachment` of its own. In this target the name means the app's.
typealias Attachment = AppCore.Attachment

/// A message's attachments reach the model as part of the message's text, through the one
/// function that renders them (`ChatMessage.promptText`), and everything that reasons about
/// a prompt sees the same text: the prompt cache, the token counts and the context trimmer.
/// See docs/spec/attachments.md, "What the model is shown".
@Suite struct AttachmentPromptTests {
    static let notes = Attachment(kind: .text, fileName: "notes.txt", text: "milk\neggs\n", byteCount: 10)
    static let report = Attachment(kind: .pdf, fileName: "report.pdf", text: "Sales rose.", byteCount: 9000)

    static let question = ChatMessage(role: .user, content: "What should I buy?", attachments: [notes, report])
    static let rendered = """
        <attachment name="notes.txt">
        milk
        eggs
        </attachment>

        <attachment name="report.pdf">
        Sales rose.
        </attachment>

        What should I buy?
        """

    func turn(_ role: MessageRole, _ content: String) -> PromptTurn {
        PromptTurn(role: role, content: content)
    }

    func request(_ messages: [ChatMessage], conversation: UUID = UUID()) -> GenerationRequest {
        GenerationRequest(conversationID: conversation, messages: messages, settings: GenerationSettings())
    }

    // MARK: The turns a chat template is given

    @Test func aUserTurnIsTheMessageWithItsAttachments() {
        #expect(Self.question.promptText == Self.rendered)
        let (system, turns) = PromptHistory.normalize([
            ChatMessage(role: .system, content: "Be brief."),
            Self.question,
            ChatMessage(role: .assistant, content: "Milk and eggs."),
            ChatMessage(role: .user, content: "Thanks."),
        ])

        #expect(system == "Be brief.")
        #expect(
            turns == [turn(.user, Self.rendered), turn(.assistant, "Milk and eggs."), turn(.user, "Thanks.")]
        )
    }

    @Test func attachmentsWithNothingTypedAreATurnOfTheirOwn() {
        let onlyFile = ChatMessage(role: .user, content: "", attachments: [Self.notes])
        let block = "<attachment name=\"notes.txt\">\nmilk\neggs\n</attachment>"

        #expect(PromptHistory.normalize([onlyFile]).turns == [turn(.user, block)])
        // Joined to a neighbouring user message like any other.
        let joined = PromptHistory.normalize([ChatMessage(role: .user, content: "First."), onlyFile]).turns
        #expect(joined == [turn(.user, "First.\n\n" + block)])
    }

    // MARK: The prompt cache

    @Test func aFollowUpExtendsACacheThatHoldsAnAttachment() {
        // What the engine holds after the first turn: the turns it was given and its reply.
        let held = PromptHistory.normalize([Self.question]).turns + [turn(.assistant, "Milk and eggs.\n")]
        // The next request hands the whole history back, the attachments with it.
        let followUp = ChatMessage(role: .user, content: "Anything else?")
        let incoming = PromptHistory.normalize([
            Self.question, ChatMessage(role: .assistant, content: "Milk and eggs."), followUp,
        ]).turns

        #expect(PromptHistory.plan(held: held, incoming: incoming) == .extend(pending: [turn(.user, "Anything else?")]))
        // And what is counted for it is the session's own transcript and the new turn.
        #expect(
            PromptHistory.renderedTurns(held: held, transcript: held, incoming: incoming)
                == held + [turn(.user, "Anything else?")]
        )
    }

    @Test func theSameMessageFromStorageStillExtends() throws {
        let held = PromptHistory.normalize([Self.question]).turns + [turn(.assistant, "Milk and eggs.")]
        // The message as a store hands it back after a relaunch: equal in value, with
        // attachments that were encoded and decoded on the way.
        let reloaded = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(Self.question))
        let incoming = PromptHistory.normalize([
            reloaded, ChatMessage(role: .assistant, content: "Milk and eggs."),
            ChatMessage(role: .user, content: "Next."),
        ]).turns

        #expect(PromptHistory.plan(held: held, incoming: incoming) == .extend(pending: [turn(.user, "Next.")]))
    }

    @Test func removingOrChangingAnAttachmentRebuilds() {
        let held = PromptHistory.normalize([Self.question]).turns + [turn(.assistant, "Milk and eggs.")]
        var without = Self.question
        without.attachments.removeLast()
        var changed = Self.question
        changed.attachments[0].text = "milk\nbread\n"
        var renamed = Self.question
        renamed.attachments[0].fileName = "list.txt"

        for edited in [without, changed, renamed] {
            let incoming = PromptHistory.normalize([
                edited, ChatMessage(role: .assistant, content: "Milk and eggs."),
                ChatMessage(role: .user, content: "Next."),
            ]).turns
            #expect(PromptHistory.plan(held: held, incoming: incoming) == .rebuild(all: incoming))
        }
    }

    // MARK: The scripted engine

    @Test func theScriptedEngineIsShownTheAttachmentsThroughTheService() async throws {
        let engine = ScriptedEngine(responses: [.reply("Milk ", "and eggs."), .reply("No.")])
        let service = InferenceService(engine: engine, idleUnloadInterval: nil, clock: TestClock())
        let conversation = UUID()
        let system = ChatMessage(role: .system, content: "Be brief.")

        _ = await allEvents(
            service.generate(request([system, Self.question], conversation: conversation), using: Fixture.model())
        )
        let followUp = [
            system, Self.question, ChatMessage(role: .assistant, content: "Milk and eggs."),
            ChatMessage(role: .user, content: "Anything else?"),
        ]
        _ = await allEvents(service.generate(request(followUp, conversation: conversation), using: Fixture.model()))

        let requests = await engine.requests
        let first = ScriptedEngine.promptText(for: try #require(requests.first))
        #expect(
            first
                == """
                [system]
                Be brief.
                [user]
                <attachment name="notes.txt">
                milk
                eggs
                </attachment>

                <attachment name="report.pdf">
                Sales rose.
                </attachment>

                What should I buy?

                """
        )
        // The second turn's prompt is the first one's, byte for byte, then the reply and
        // the new message: nothing before the new turn changed.
        let second = ScriptedEngine.promptText(for: try #require(requests.last))
        #expect(second == first + "[assistant]\nMilk and eggs.\n[user]\nAnything else?\n")
        #expect(Data(second.utf8).starts(with: Data(first.utf8)))
        // The messages reach the engine whole, attachments and all.
        #expect(requests.map(\.messages) == [[system, Self.question], followUp])
    }

    @Test func thePromptTextShowsToolCallsAndTheirResults() {
        let call = ToolCall(id: "call-1", name: "read_file", arguments: ["path": "a.txt"])
        let request = request([
            ChatMessage(role: .user, content: "Read it.", attachments: [Self.notes]),
            ChatMessage(role: .assistant, content: "Looking.", toolCalls: [call]),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "call-1", toolName: "read_file", content: "1\thello")
            ),
        ])

        #expect(
            ScriptedEngine.promptText(for: request)
                == """
                [user]
                <attachment name="notes.txt">
                milk
                eggs
                </attachment>

                Read it.
                [assistant]
                Looking.
                call read_file {"path":"a.txt"}
                [tool read_file]
                1\thello

                """
        )
        #expect(ScriptedEngine.promptText(for: self.request([])) == "")
    }

    // MARK: Token counts

    @Test func theScriptedEngineCountsAnAttachmentsWords() {
        // Two tags and a name for each attachment, the words of its text, and the typed ones.
        let blocks = (3 + 2) + (3 + 2)
        #expect(ScriptedEngine.wordCount(request([Self.question])) == blocks + 4)
        #expect(ScriptedEngine.wordCount(request([ChatMessage(role: .user, content: "What should I buy?")])) == 4)
    }

    @Test func aMessagesBoundCountsItsAttachments() {
        let allowance = ContextFootprint.templateAllowance
        #expect(ContextFootprint.tokenBound(of: Self.question) == Self.rendered.utf8.count + allowance)
        #expect(Self.rendered.utf8.count > 100)
        let plain = ChatMessage(role: .user, content: "What should I buy?")
        #expect(ContextFootprint.tokenBound(of: plain) == 18 + allowance)
    }

    @Test func aFootprintTellsAMessageFromTheSameWordsWithAnotherFile() {
        let model = Fixture.model().ref
        let reply = ChatMessage(role: .assistant, content: "Milk and eggs.")
        let footprint = ContextFootprint(
            model: model,
            messages: [Self.question],
            reply: reply.content,
            promptTokens: 40,
            outputTokens: 10
        )
        let next = ChatMessage(role: .user, content: "ok", attachments: [Self.report])

        // The conversation continued: the new message's attachment is in the bound.
        let allowance = ContextFootprint.templateAllowance
        #expect(
            footprint.upperBound(for: [Self.question, reply, next], model: model)
                == 50 + allowance + next.promptText.utf8.count + allowance
        )
        // The first message with an attachment taken off, or changed, is another message.
        var without = Self.question
        without.attachments = []
        var changed = Self.question
        changed.attachments[1].text = "Sales fell."
        #expect(footprint.upperBound(for: [without, reply, next], model: model) == nil)
        #expect(footprint.upperBound(for: [changed, reply, next], model: model) == nil)
    }

    // MARK: The context window

    /// A window of 400 tokens: 100 kept for the response, 300 for the prompt, 150 after a trim.
    let small = Fixture.model(contextLength: 400)

    func file(words: Int, name: String = "long.txt") -> Attachment {
        let text = Array(repeating: "w", count: words).joined(separator: " ")
        return Attachment(kind: .text, fileName: name, text: text, byteCount: text.utf8.count)
    }

    @Test func anAttachmentTooLongForTheWindowFailsAndNothingIsSent() async {
        let engine = ScriptedEngine(responses: [.reply("never")])
        let service = InferenceService(engine: engine, idleUnloadInterval: nil, clock: TestClock())
        let message = ChatMessage(role: .user, content: "Summarize this.", attachments: [file(words: 400)])

        let events = await allEvents(service.generate(request([message]), using: small))

        // 400 words of file, the two tags and the name, and the two words typed.
        #expect(events.last == .failed(.promptTooLong(promptTokens: 405, limit: 300), nil))
        #expect(await engine.requests.isEmpty)
    }

    @Test func anOldExchangeIsDroppedWithItsAttachment() async throws {
        let engine = ScriptedEngine(responses: [.reply("ok")])
        let service = InferenceService(engine: engine, idleUnloadInterval: nil, clock: TestClock())
        let messages = [
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "Summarize this.", attachments: [file(words: 250)]),
            ChatMessage(role: .assistant, content: "It is long."),
            ChatMessage(role: .user, content: "And this?", attachments: [file(words: 60, name: "short.txt")]),
        ]

        let events = await allEvents(service.generate(request(messages), using: small))

        // 2 + 255 + 3 + 65 tokens do not fit in 300. The first exchange goes, file and all.
        #expect(events.contains(.contextTrimmed(firstIncludedMessageID: messages[3].id)))
        let sent = try #require(await engine.requests.first)
        #expect(sent.messages == [messages[0], messages[3]])
        #expect(!ScriptedEngine.promptText(for: sent).contains("long.txt"))
        #expect(ScriptedEngine.promptText(for: sent).contains("<attachment name=\"short.txt\">"))
    }

    /// The service skips counting a follow-up whose size is bounded by its bytes
    /// (`ContextFootprint`). An attachment's bytes are part of that bound.
    @Test(arguments: [(3, 1), (150, 2)])
    func aFollowUpIsCountedWhenItsAttachmentMightNotFit(words: Int, counts: Int) async throws {
        let engine = ScriptedEngine(responses: [.reply("a", "b", promptTokens: 50), .reply("ok")])
        let service = InferenceService(engine: engine, idleUnloadInterval: nil, clock: TestClock())
        let conversation = UUID()
        let history = [ChatMessage(role: .user, content: "Hello there"), ChatMessage(role: .assistant, content: "ab")]
        _ = await allEvents(service.generate(request([history[0]], conversation: conversation), using: small))
        #expect(await engine.tokenCountRequests.count == 1)

        // Three words of file clearly fit by their bytes, so nothing is counted again. 150
        // words are 299 bytes, which could overflow, so that prompt is counted.
        let followUp = history + [ChatMessage(role: .user, content: "x", attachments: [file(words: words)])]
        let events = await allEvents(service.generate(request(followUp, conversation: conversation), using: small))

        #expect(await engine.tokenCountRequests.count == counts)
        #expect(events.contains(.text("ok")))
        #expect(await engine.requests.last?.messages == followUp)
    }
}
