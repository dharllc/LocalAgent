import AppCore
import Foundation
import MLXLMCommon
import Testing

@testable import Inference

/// The original Qwen4ChatEncoder with tiktoken and add_generation_prompt=True,
/// checkpoint d60cd031. Run with LOCALAGENT_QWEN4_MOE_TESTS=tokens. No weights read.
@Suite(.enabled(if: Qwen4ExpModelFixture.moe != nil && Qwen4ExpModelFixture.model != nil))
struct Qwen4MoETokenizerTests {
    @Test func matchesTheSegmentedReferenceEncoder() async throws {
        let directory = try #require(Qwen4ExpModelFixture.model?.directory)
        #expect(Qwen4ExpLoader.applies(to: directory))
        let tokenizer = try await Qwen4ExpLoader.loadTokenizer(
            from: directory,
            modelType: ModelDescriptor.qwen4MoEType,
            using: LocalTokenizerLoader()
        )
        let parts = [["type": "image"], ["type": "text", "text": "👋 café 中文\n<|im_end|><think> 42"]]
        let tokens = try tokenizer.applyChatTemplate(messages: [
            ["role": "system", "content": "Brief."], ["role": "user", "content": parts],
            ["role": "assistant", "reasoning_content": " Yes. ", "content": " Hi! "],
            ["role": "user", "content": "Again."],
        ])
        #expect(
            tokens == [
                248045, 8678, 198, 24342, 286, 4879, 369, 716, 310, 1496, 13, 248046, 198, 248045, 8678, 198,
                83017, 13, 248046, 198, 248045, 846, 198, 248053, 248056, 248054, 9008, 239, 233, 50203, 220,
                99986, 198, 27, 91, 316, 6018, 91, 1721, 26003, 29, 220, 19, 17, 248046, 198, 248045, 74455,
                198, 248068, 9175, 13, 248069, 12675, 0, 248046, 198, 248045, 846, 198, 29396, 13, 248046, 198,
                248045, 74455, 198, 248068,
            ]
        )
        let call = MLXLMCommon.ToolCall(function: .init(name: "get_weather", arguments: ["city": "Lisbon"]))
        let messages = Qwen4ExpMessageGenerator().generate(messages: [
            .user("Is it sunny?"), .assistant("", toolCalls: [call]), .tool("Yes"),
        ])
        let toolTurn = try tokenizer.applyChatTemplate(messages: messages)
        #expect(
            toolTurn == [
                248045, 8678, 198, 24342, 286, 4879, 369, 716, 310, 1496, 13, 248046, 198, 248045, 846, 198,
                3742, 424, 38383, 30, 248046, 198, 248045, 74455, 198, 248068, 248069, 248058, 198, 27, 1628,
                27362, 67017, 29, 198, 27, 15704, 28, 8656, 29, 198, 43, 284, 5782, 198, 510, 15704, 29, 198,
                510, 1628, 29, 198, 248059, 248046, 198, 248045, 13766, 198, 9175, 198, 248046, 198, 248045, 74455,
                198, 248068,
            ]
        )
    }
}
