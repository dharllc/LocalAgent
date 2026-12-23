import Foundation
import Testing

@testable import Inference

/// How a prompt is put to FLUX.2 [klein]'s text encoder, against the reference.
///
/// `Fixtures/Flux2Klein/prompts.json` holds, for a few prompts, what the released
/// checkpoint's own chat template writes and what the reference's tokenizer makes of it
/// (`make_fixtures.py --tokenizer`): for the released tokenizer, which only the opt-in test
/// can load, and for the fixture model's small one.
struct Flux2PromptTests {
    struct Fixture: Decodable {
        struct Case: Decodable {
            var prompt: String
            /// The released template's output.
            var formatted: String
            var releasedIDs: [Int]
            var releasedPadID: Int
            var tinyIDs: [Int]
            var tinyPadID: Int

            private enum CodingKeys: String, CodingKey {
                case prompt, formatted
                case releasedIDs = "released_ids"
                case releasedPadID = "released_pad_id"
                case tinyIDs = "tiny_ids"
                case tinyPadID = "tiny_pad_id"
            }
        }

        var maxLength: Int
        var cases: [Case]

        private enum CodingKeys: String, CodingKey {
            case cases
            case maxLength = "max_length"
        }
    }

    static func fixture() throws -> Fixture {
        let url = try #require(
            Bundle.module.url(forResource: "prompts", withExtension: "json", subdirectory: "Fixtures/Flux2Klein")
        )
        return try JSONDecoder().decode(Fixture.self, from: try Data(contentsOf: url))
    }

    /// The conversation is written as the released checkpoint's template writes it: for a
    /// plain prompt, one with a line break, quotes and angle brackets, an empty one, one in
    /// Japanese with an emoji, and one far longer than the encoder reads.
    @Test func writesTheConversationAsTheReleasedTemplateDoes() throws {
        let fixture = try Self.fixture()
        #expect(fixture.cases.count == 5)
        #expect(fixture.maxLength == Flux2KleinSettings.released.maximumTextTokens)
        for reference in fixture.cases {
            #expect(Flux2Prompt.formatted(reference.prompt) == reference.formatted)
        }
        #expect(
            Flux2Prompt.formatted("a cat")
                == "<|im_start|>user\na cat<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        )
    }

    /// The fixture model's tokenizer, loaded from its files as the engine loads it, makes
    /// the reference's tokens of every prompt, padded or cut to 512.
    @Test func tokenizesAsTheReferenceDoes() async throws {
        let fixture = try Self.fixture()
        let directory = try #require(
            Bundle.module.url(forResource: "tiny", withExtension: nil, subdirectory: "Fixtures/Flux2Klein")
        ).appending(path: "tokenizer")
        let tokenizer = try await LocalTokenizerLoader().load(from: directory)
        let padToken = try #require(
            Flux2Prompt.paddingToken(
                tokenizerConfigJSON: try Data(contentsOf: directory.appending(path: "tokenizer_config.json"))
            )
        )
        #expect(padToken == "<|endoftext|>")
        let padding = try #require(tokenizer.convertTokenToId(padToken))
        for reference in fixture.cases {
            #expect(padding == reference.tinyPadID)
            let ids = tokenizer.encode(text: Flux2Prompt.formatted(reference.prompt), addSpecialTokens: true)
            let tokens = Flux2Prompt.padded(ids, to: fixture.maxLength, padding: padding)
            #expect(tokens.ids.count == 512)
            #expect(tokens.isReal.count == 512)
            let real = reference.tinyIDs.count
            #expect(Array(tokens.ids.prefix(real)) == reference.tinyIDs.map(Int32.init))
            #expect(tokens.ids.dropFirst(real).allSatisfy { $0 == Int32(padding) })
            #expect(tokens.isReal == (0..<512).map { $0 < real })
        }
        // The long prompt fills all 512 and loses its end; the others are padded.
        #expect(fixture.cases.map(\.tinyIDs.count).max() == 512)
        #expect(fixture.cases.map(\.releasedIDs.count) == [25, 35, 12, 24, 512])
    }

    @Test func padsOrCutsToTheLengthTheEncoderReads() {
        let padded = Flux2Prompt.padded([5, 6, 7], to: 5, padding: 9)
        #expect(padded == Flux2Prompt.Tokens(ids: [5, 6, 7, 9, 9], isReal: [true, true, true, false, false]))
        let exact = Flux2Prompt.padded([5, 6, 7], to: 3, padding: 9)
        #expect(exact == Flux2Prompt.Tokens(ids: [5, 6, 7], isReal: [true, true, true]))
        let cut = Flux2Prompt.padded([5, 6, 7], to: 2, padding: 9)
        #expect(cut == Flux2Prompt.Tokens(ids: [5, 6], isReal: [true, true]))
    }

    /// A token attends to itself and the real tokens before it: never to a later token,
    /// and never to padding.
    @Test func attentionIsCausalAndSkipsPadding() {
        let none = -Float.infinity
        #expect(
            Flux2Prompt.attentionBias(isReal: [true, true, false])
                == [
                    0, none, none,
                    0, 0, none,
                    0, 0, none,
                ]
        )
        #expect(Flux2Prompt.attentionBias(isReal: [true]) == [0])
        #expect(Flux2Prompt.attentionBias(isReal: []).isEmpty)
    }

    @Test func readsThePaddingTokenOfATokenizerConfig() {
        func token(_ json: String) -> String? {
            Flux2Prompt.paddingToken(tokenizerConfigJSON: Data(json.utf8))
        }
        #expect(token(#"{"pad_token": "<|endoftext|>"}"#) == "<|endoftext|>")
        #expect(token(#"{"pad_token": {"content": "<pad>", "lstrip": false}}"#) == "<pad>")
        #expect(token(#"{"pad_token": null}"#) == nil)
        #expect(token(#"{"eos_token": "<|im_end|>"}"#) == nil)
        #expect(token(#"{"pad_token": 7}"#) == nil)
        #expect(token("not json") == nil)
    }
}
