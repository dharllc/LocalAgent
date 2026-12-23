import AppCore
import CoreGraphics
import Foundation
import ImageIO
import MLXLMCommon
import Testing

@testable import Inference

/// How an image is handed to the engine library: decoded in memory from the stored bytes,
/// on the chat message it belongs to. No weights are needed for this. See
/// docs/spec/inference.md, "Images".
@Suite struct MLXImageBridgeTests {

    static func png(width: Int = 6, height: Int = 4) -> Data {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }

    @Test func aTurnsImagesBecomeTheLibrarysInMemoryImagesOnThatMessage() throws {
        let first = PromptImage(id: UUID(), data: Self.png(width: 6, height: 4))
        let second = PromptImage(id: UUID(), data: Self.png(width: 3, height: 9))
        let turn = PromptTurn(role: .user, content: "Compare these.", images: [first, second])

        let message = try MLXToolBridge.message(turn)

        #expect(message.role == .user)
        #expect(message.content == "Compare these.")
        #expect(message.images.count == 2)
        let sizes = try message.images.map { try $0.asCIImage().extent.size }
        #expect(sizes == [CGSize(width: 6, height: 4), CGSize(width: 3, height: 9)])
        #expect(message.images.allSatisfy { $0.label == nil }, "No name is written into the prompt")
        for image in message.images {
            guard case .ciImage = image.source else {
                Issue.record("An image is handed over from memory, never as a file's address")
                continue
            }
        }
        // The library gathers a conversation's images from its messages, in order.
        let input = UserInput(
            chat: [try MLXToolBridge.message(PromptTurn(role: .user, content: "Hello.")), message],
            processing: MLXToolBridge.imageProcessing
        )
        #expect(input.images.count == 2)
        // Images are handed over as they are: the library is not asked to scale them first.
        #expect(MLXToolBridge.imageProcessing.resize == nil)
        #expect(MLXToolBridge.imageProcessing.maxPixels == nil)
        #expect(try MLXToolBridge.message(PromptTurn(role: .assistant, content: "Hi.")).images.isEmpty)
        #expect(try MLXToolBridge.message(PromptTurn(role: .system, content: "Be brief.")).images.isEmpty)
        #expect(
            try MLXToolBridge.message(PromptTurn(role: .tool, content: "x", toolCallID: "c", toolName: "t")).images
                .isEmpty
        )
    }

    @Test func bytesThatAreNotAnImageAreAnErrorNotAnImageLeftOut() {
        let turn = PromptTurn(role: .user, content: "Look.", images: [PromptImage(id: UUID(), data: Data([1, 2, 3]))])
        #expect(throws: InferenceError.generationFailed(detail: "an attached image could not be decoded")) {
            try MLXToolBridge.message(turn)
        }
    }
}
