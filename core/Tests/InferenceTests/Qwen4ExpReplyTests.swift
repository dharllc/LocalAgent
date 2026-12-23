import Testing

@testable import Inference

@Suite struct Qwen4ExpReplyTests {
    @Test func separatesThinkingFromTheAnswer() {
        let reply = Qwen4ExpReply(parsing: "The user wants a prime.\n</think>\n\n23")
        #expect(reply == Qwen4ExpReply(parsing: "<think>The user wants a prime.\n</think>\n\n23"))
        #expect(reply.reasoning == "The user wants a prime.\n")
        #expect(reply.text == "\n\n23")
    }

    @Test func leavesAReplyWithoutThinkingAsItIs() {
        let reply = Qwen4ExpReply(parsing: "23")
        #expect(reply.reasoning == nil)
        #expect(reply.text == "23")
    }

    /// Only the first closing tag ends the thinking; an answer may mention the tag.
    @Test func splitsAtTheFirstClosingTag() {
        let reply = Qwen4ExpReply(parsing: "</think>The tag is </think>.")
        #expect(reply.reasoning == "")
        #expect(reply.text == "The tag is </think>.")
    }
}
