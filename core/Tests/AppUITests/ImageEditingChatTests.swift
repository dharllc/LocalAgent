import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// An agent chat that changes a picture: the real tool loop, tool session and inference
/// service under the chat's view model, with the chat model and the image engine scripted.
/// See docs/spec/image-generation.md, "Changing a picture".
@MainActor
@Suite("Changing a picture in an agent chat", .hangBackstop)
struct ImageEditingChatTests {
    /// A picture as the app keeps an attached one: a PNG of `width` by `height` pixels.
    static func picture(_ width: Int, _ height: Int) throws -> AppCore.Attachment {
        let rgb = Data(repeating: 90, count: width * height * 3)
        let png = try #require(PNGEncoder.encode(GeneratedPixels(width: width, height: height, rgb: rgb)))
        return AppCore.Attachment(
            kind: .image,
            fileName: "photo.png",
            data: png,
            mediaType: "image/png",
            byteCount: png.count
        )
    }

    @Test("The user attaches a picture and asks for a change: the image model starts from that picture")
    func changingAnAttachedPicture() async throws {
        let call = ToolCall(
            id: "edit-1",
            name: "generate_image",
            arguments: ["prompt": "Make his hair fully gray. Keep everything else the same.", "image": "latest"]
        )
        let images = ScriptedImageEngine()
        let engine = ScriptedEngine(responses: [
            .calling(call, saying: "Changing it."), .reply("His hair is gray now."),
        ])
        let harness = Harness(models: [.vision, .imageModel], engine: engine, imageEngine: images)
        let (chat, store) = await harness.makeChat(selecting: .vision)
        chat.setSessionType(.agent)
        await chat.saveTask?.value
        let photo = try Self.picture(40, 24)

        chat.send("Make his hair gray", attachments: [photo])
        await chat.generationTask?.value

        #expect(chat.generationError == nil)
        // The image model was given the picture, and made the new one at its proportions.
        let request = try #require(await images.requests.first)
        #expect(request.references == [try #require(photo.data)])
        #expect((request.width, request.height) == (32, 16))
        // The chat model was offered image, and was told what it changed.
        #expect(try #require(await engine.requests.first).tools.contains { $0.name == "generate_image" })
        let row = try #require(chat.messages.flatMap(\.toolCalls).first)
        #expect(row.state == .finished(.succeeded))
        #expect(row.arguments.map(\.name).contains("image"))
        #expect(row.output?.contains("was made from image 1 and your prompt") == true)
        #expect(row.images.count == 1)
        #expect(chat.messages.last?.content == "His hair is gray now.")
        // Kept as any picture the tool makes; the attached one is not kept again.
        let saved = store.storedMessages
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(saved[0].attachments == [photo])
        #expect(saved[2].toolResult?.attachments.count == 1)
    }

    @Test("While the picture is read, the row says so")
    func theRowSaysItReadsThePicture() {
        let row = ToolCallViewModel(
            ToolCall(name: "generate_image", arguments: ["prompt": "gray hair", "image": "latest"]),
            isLive: true
        )
        row.markRunning()
        row.note(.encodingImages)
        #expect(row.statusLabel == "Reading the picture")
    }
}
