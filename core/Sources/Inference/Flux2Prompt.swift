import Foundation

// How a prompt is put to FLUX.2 [klein]'s text encoder.
//
// Derived from mflux (github.com/filipstrand/mflux, MIT: `LanguageTokenizer.tokenize`,
// `Flux2KleinWeightDefinition.get_tokenizers` and `Qwen3TextEncoder.__call__`), which follow
// diffusers' `Flux2KleinPipeline._get_qwen3_prompt_embeds` (Apache-2.0). The chat format is
// that of the checkpoint's own template (Qwen3, Apache-2.0).

/// The text encoder is a chat model, and reads the prompt as one: a single user message,
/// then the start of a reply with thinking switched off. It never writes the reply; what is
/// used is what its layers make of the conversation so far.
enum Flux2Prompt {
    /// The prompt as the conversation the text encoder reads.
    ///
    /// This is what the checkpoint's chat template (`tokenizer/chat_template.jinja`) writes
    /// for one user message with a generation prompt and `enable_thinking` false, which is
    /// how the reference calls it. The template is not run: `Flux2PromptTests` holds the
    /// released template's own output for several prompts, and this is checked against it.
    static func formatted(_ prompt: String) -> String {
        "<|im_start|>user\n\(prompt)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    }

    /// A prompt's tokens at the length the encoder is always given.
    struct Tokens: Equatable, Sendable {
        var ids: [Int32]
        /// Which of `ids` are the prompt's: the rest are padding.
        var isReal: [Bool]
    }

    /// Cuts `ids` to `length` tokens, or fills them up to it with `padding` at the end.
    ///
    /// A prompt longer than `length` loses its end, the start of the reply included, as it
    /// does in the reference.
    static func padded(_ ids: [Int], to length: Int, padding: Int) -> Tokens {
        let kept = ids.prefix(length)
        let fill = length - kept.count
        return Tokens(
            ids: kept.map(Int32.init) + Array(repeating: Int32(padding), count: fill),
            isReal: Array(repeating: true, count: kept.count) + Array(repeating: false, count: fill)
        )
    }

    /// What is added to attention's scores, a row for each token asking and a column for
    /// each token asked: minus infinity where the column is a later token or padding, and 0
    /// elsewhere. A padding token still asks, of the real tokens before it.
    static func attentionBias(isReal: [Bool]) -> [Float] {
        let count = isReal.count
        var bias = [Float](repeating: 0, count: count * count)
        for row in 0..<count {
            for column in 0..<count where column > row || !isReal[column] {
                bias[row * count + column] = -.infinity
            }
        }
        return bias
    }

    /// The padding token a tokenizer's `tokenizer_config.json` names, as text or as an
    /// object with the text under `content`.
    static func paddingToken(tokenizerConfigJSON: Data) -> String? {
        struct File: Decodable {
            var token: Token?

            private enum CodingKeys: String, CodingKey {
                case token = "pad_token"
            }
        }
        struct Token: Decodable {
            var text: String

            init(from decoder: any Decoder) throws {
                struct Described: Decodable {
                    var content: String
                }
                if let text = try? decoder.singleValueContainer().decode(String.self) {
                    self.text = text
                } else {
                    text = try Described(from: decoder).content
                }
            }
        }
        return (try? JSONDecoder().decode(File.self, from: tokenizerConfigJSON))?.token?.text
    }
}
