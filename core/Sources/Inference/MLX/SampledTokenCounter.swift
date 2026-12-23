import MLX
import MLXLMCommon

/// Counts tokens as the library samples them, and credits them to the response.
///
/// `ChatSession` streams text, not tokens, and a chunk of text does not correspond to a
/// fixed number of tokens (part of a character can be held back; a stop string can swallow
/// several; the whole text of a tool call is withheld until the call is complete). The
/// library calls a logit processor exactly once per sampled token, so a processor that
/// changes nothing and only counts is the one place the engine can observe tokens without
/// giving up `ChatSession`. When to credit a token is `SampledTokenTally`'s rule; this type
/// only reports each sample to it and passes a credit on.
///
/// The token is never read: it is still being computed when this is called, and reading it
/// would stall the library's pipelining.
struct SampledTokenCounter: LogitProcessor {
    let tally: SampledTokenTally
    /// Called on the generation thread each time a token is credited.
    let credit: @Sendable () -> Void

    mutating func prompt(_ prompt: MLXArray) {}

    func process(logits: MLXArray) -> MLXArray {
        logits
    }

    mutating func didSample(token: MLXArray) {
        if tally.noteSample() { credit() }
    }
}
