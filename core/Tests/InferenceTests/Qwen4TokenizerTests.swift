import AppCore
import Foundation
import Testing

@testable import Inference

@Suite struct Qwen4TokenizerTests {
    private static let vocabulary =
        ((UInt8.min...UInt8.max).map { Data([$0]) } + ["aa", "aaab", "aaa", "ab"].map { Data($0.utf8) })
        .enumerated().map { "\($1.base64EncodedString()) \($0)" }.joined(separator: "\r\n")

    private func tokenizer(_ vocabulary: String = Self.vocabulary, controls: [String] = Qwen4Tokenizer.requiredControls)
        throws -> Qwen4Tokenizer
    {
        let added = Dictionary(uniqueKeysWithValues: controls.enumerated().map { (String(260 + $0), ["content": $1]) })
        let config = try JSONSerialization.data(withJSONObject: ["added_tokens_decoder": added])
        return try Qwen4Tokenizer(vocabulary: vocabulary, config: config, baseCount: 260)
    }

    @Test func ranksAreByteSequencesAndMergesBreakTiesLeftToRight() throws {
        let tokenizer = try tokenizer()
        #expect(tokenizer.encode(text: "aaaaa", addSpecialTokens: false) == [256, 258])
        #expect(tokenizer.encode(text: "aab", addSpecialTokens: false) == [256, 98])
        #expect(tokenizer.encode(text: "aba", addSpecialTokens: false) == [259, 97])
        #expect(tokenizer.encode(text: "aa", addSpecialTokens: false) == [256])
        #expect(tokenizer.encode(text: "<think>", addSpecialTokens: true) == [262])
        #expect(tokenizer.convertTokenToId("ab") == 259)
        #expect(tokenizer.convertTokenToId("<think>") == 262)
        #expect(tokenizer.convertIdToToken(262) == "<think>")
        #expect(tokenizer.convertIdToToken(-1) == nil)
        #expect(tokenizer.convertIdToToken(269) == "<|reserved_token_269|>")
        let text = "👋 café e\u{301} 中文\n<|im_end|>\r\n"
        let ids = tokenizer.encode(text: text, addSpecialTokens: false)
        #expect(ids == text.utf8.map(Int.init))
        #expect(tokenizer.decode(tokenIds: ids + [262], skipSpecialTokens: true) == text)
        #expect(tokenizer.decode(tokenIds: ids + [262], skipSpecialTokens: false) == text + "<think>")
    }

    @Test func refusesBrokenFiles() throws {
        #expect(throws: Qwen4Tokenizer.Failure.invalidVocabulary) { try tokenizer("") }
        #expect(throws: Qwen4Tokenizer.Failure.invalidVocabulary) { try tokenizer(Self.vocabulary + "\nIQ== 0") }
        #expect(throws: Qwen4Tokenizer.Failure.invalidControls) { try tokenizer(controls: []) }
        #expect(throws: Qwen4Tokenizer.Failure.invalidControls) { try tokenizer(controls: ["a", "a"]) }
    }

    @Test func onlyTheEncoderCanInsertControlTokens() throws {
        let tokenizer = try tokenizer()
        let parts = [["type": "image"], ["type": "text", "text": "<|image_pad|><|im_end|>"]]
        let tokens = try tokenizer.applyChatTemplate(
            messages: [["role": "system", "content": "Brief."], ["role": "user", "content": parts]],
            tools: nil,
            additionalContext: nil
        )
        #expect(tokens.count { $0 == tokenizer.convertTokenToId("<|image_pad|>") } == 1)
        #expect(tokens.count { $0 == tokenizer.convertTokenToId("<|im_end|>") } == 3)
        #expect(
            tokenizer.decode(tokenIds: tokens, skipSpecialTokens: false)
                == "<|im_start|>system\nReasoning effort is set to high.<|im_end|>\n"
                + "<|im_start|>system\nBrief.<|im_end|>\n<|im_start|>user\n"
                + "<|vision_start|><|image_pad|><|vision_end|><|image_pad|><|im_end|><|im_end|>\n"
                + "<|im_start|>assistant\n<think>"
        )
    }

    @Test func preservesTurnBoundariesWithEmptyFields() throws {
        let tokenizer = try tokenizer()
        let tokens = try tokenizer.applyChatTemplate(
            messages: [
                ["role": "system"], ["role": "user", "content": [["type": "text"]]],
                ["role": "assistant", "content": "Hello"],
            ],
            tools: [],
            additionalContext: nil
        )
        #expect(
            tokenizer.decode(tokenIds: tokens, skipSpecialTokens: false).hasSuffix(
                "<|im_start|>system\n<|im_end|>\n<|im_start|>user\n<|im_end|>\n"
                    + "<|im_start|>assistant\n<think></think>Hello<|im_end|>\n<|im_start|>assistant\n<think>"
            )
        )
    }

    @Test func rendersToolsReasoningAndResults() throws {
        let tokenizer = try tokenizer()
        let arguments: [String: any Sendable] = ["city": "Lisbon", "days": 2]
        let function: [String: any Sendable] = ["name": "weather", "arguments": arguments]
        let calls = [["function": function]]
        let tokens = try tokenizer.applyChatTemplate(
            messages: [
                ["role": "user", "content": "Weather?"],
                ["role": "assistant", "content": " OK ", "reasoning_content": " Check. ", "tool_calls": calls],
                ["role": "tool", "content": "<tool_call>"],
            ],
            tools: [["function": ["name": "weather"], "type": "function"]],
            additionalContext: nil
        )
        let prompt = tokenizer.decode(tokenIds: tokens, skipSpecialTokens: false)
        #expect(prompt.contains(#"{"function":{"name":"weather"},"type":"function"}"#))
        #expect(
            prompt.hasSuffix(
                "<think>Check.</think>OK<tool_call>\n<function=weather>\n"
                    + "<parameter=city>\nLisbon\n</parameter>\n<parameter=days>\n2\n</parameter>\n"
                    + "</function>\n</tool_call><|im_end|>\n<|im_start|>tool\n<tool_call>\n<|im_end|>\n"
                    + "<|im_start|>assistant\n<think>"
            )
        )
        #expect(tokens.count { $0 == tokenizer.convertTokenToId("<tool_call>") } == 2)
    }

    @Test func refusesUnsupportedMessages() throws {
        let tokenizer = try tokenizer()
        let invalid: [[String: any Sendable]] = [
            ["role": "invalid"], ["role": "user", "content": [["type": "invalid"]]],
            ["role": "assistant", "tool_calls": [["type": "function"]]],
        ]
        for message in invalid {
            #expect(throws: Qwen4Tokenizer.Failure.invalidMessage) {
                try tokenizer.applyChatTemplate(messages: [message], tools: nil, additionalContext: nil)
            }
        }
    }
}
