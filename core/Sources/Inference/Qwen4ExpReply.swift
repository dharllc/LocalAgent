import Foundation

/// An earlier reply of a Qwen4-Exp model, taken apart into the two fields its chat
/// template renders.
///
/// The model thinks before it answers: its turn is opened with `<think>` by the template,
/// and the model writes its thinking, `</think>`, and then the answer. When that reply is
/// shown to the model again on a later turn, the template writes the thinking only from a
/// field of its own, `reasoning_content`. Given the reply as one piece of text it writes
/// an empty thinking block and the whole text after it, which is not what the model
/// wrote: the prompt no longer continues what the prompt cache holds, and the whole
/// conversation is processed again on every turn. Taken apart, the template reproduces
/// the model's own tokens. Checked against the released tokenizer and template.
struct Qwen4ExpReply: Equatable, Sendable {
    /// What the model wrote before `</think>`, or `nil` when the reply has no thinking
    /// (a reply from the app's history, which keeps answers without it).
    var reasoning: String?
    /// The answer. The template trims both fields, so neither is trimmed here.
    var text: String

    init(parsing reply: String) {
        guard let close = reply.range(of: "</think>") else {
            reasoning = nil
            text = reply
            return
        }
        let thinking = reply[..<close.lowerBound]
        // The opening tag is in the prompt, not the reply, unless something put it back.
        reasoning = String(thinking.range(of: "<think>").map { thinking[$0.upperBound...] } ?? thinking)
        text = String(reply[close.upperBound...])
    }
}
