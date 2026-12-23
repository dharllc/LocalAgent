import AppCore
import CoreGraphics
import Foundation
import ImageIO
import Inference
import Testing

@testable import AgentTools

/// The M10 "done when" in miniature, with nothing faked: a real chat model from the Hugging
/// Face cache is asked for a picture, writes a prompt of its own, and calls
/// `generate_image`; the real image model makes the picture.
///
/// Off by default, like the other tests in this folder: run with `LOCALAGENT_MODEL_TESTS=1`,
/// and `LOCALAGENT_TEST_TOOL_MODEL` to name the tool-capable chat model. The image model is
/// whichever the catalog finds (`black-forest-labs/FLUX.2-klein-4B`). With
/// `LOCALAGENT_SCREENSHOT_DIR` set, the picture is written there as `generated-image.png`,
/// to be looked at.
@Suite(.enabled(if: LoopModelTests.isEnabled), .serialized)
struct ImageToolModelTests {
    @Test(
        .enabled(if: LoopModelTests.toolModel != nil && LoopModelTests.imageModel != nil),
        .timeLimit(.minutes(15))
    )
    func aRealModelAsksForAPictureAndARealImageModelMakesIt() async throws {
        let model = try #require(LoopModelTests.toolModel)
        let imageModel = try #require(LoopModelTests.imageModel)
        // An agent chat with no working folder and no server: the image tool is all it has.
        let loop = try ToolLoop(
            inference: LoopModelTests.service,
            workingFolder: nil,
            sessionType: .agent,
            privacyMode: .anonymous,
            permissionStore: InMemoryPermissionStore()
        )
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: "Draw me a picture of a red fox sitting in the snow.")],
            settings: GenerationSettings(temperature: 0, maxTokens: 600, seed: 1)
        )

        let clock = ContinuousClock()
        let began = clock.now
        // When the call was shown while the response streamed, and as what.
        var shown: [(at: ContinuousClock.Instant, call: ToolCall, isComplete: Bool)] = []
        let turn = await record(loop.run(request, using: model, imageModel: imageModel)) { event in
            if case .toolCallDraft(let call, _, let isComplete) = event, call.name == ImageTool.name {
                shown.append((clock.now, call, isComplete))
            }
        }
        let calls = turn.replies.flatMap(\.toolCalls)
        LoopModelTests.note("image tool: ended \(String(describing: turn.ending)) after \(clock.now - began)")
        LoopModelTests.note("image tool: calls: \(calls.map(\.name))")
        LoopModelTests.note("image tool: prompt: \(calls.first.flatMap(ImageTool.target(of:)) ?? "")")
        LoopModelTests.note("image tool: ran for \(turn.results.first?.durationMs ?? -1) ms")
        LoopModelTests.note("image tool: answer: \(turn.replies.last?.content ?? "")")
        let writing = shown.filter { !$0.isComplete }
        let written = shown.first { $0.isComplete }
        if let first = writing.first, let written {
            LoopModelTests.note(
                "image tool: shown \(written.at - first.at) before the call was written, in \(writing.count) drafts"
            )
        }

        // The model was offered the one tool, and nobody was asked anything.
        #expect(loop.session.toolSpecs.map(\.name) == ["generate_image"])
        #expect(turn.permissionRequests.isEmpty)
        #expect(turn.ending == .answered)
        // It wrote a prompt of its own and called the tool.
        let call = try #require(calls.first { $0.name == ImageTool.name })
        let prompt = try #require(ImageTool.target(of: call))
        #expect(prompt.lowercased().contains("fox"))
        // The picture is with the result, as a PNG of the size the shape asked for.
        let result = try #require(turn.results.first { $0.callID == call.id })
        #expect(result.isError == false)
        let picture = try #require(result.attachments.first?.data)
        let source = try #require(CGImageSourceCreateWithData(picture as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let shape = ImageTool.shape(of: call) ?? .square
        #expect(image.width == shape.width)
        #expect(image.height == shape.height)
        #expect(turn.runs.map(\.kind).contains(.generateImage))
        expectCallsAndResultsPaired(turn.messages)
        // The call was shown as soon as it was written, for any model. Inkling 2's was shown
        // from the moment the model named the tool, and its prompt grew into the call's.
        #expect(written?.call == call)
        if model.modelType?.hasPrefix("inkling2") == true {
            let prompts = writing.map { ImageTool.target(of: $0.call) ?? "" }
            #expect(prompts.first == "")
            #expect(Set(prompts).count > 5, "the prompt was shown as it grew")
            #expect(prompts.allSatisfy { prompt.hasPrefix($0) })
        }

        if let directory = ProcessInfo.processInfo.environment["LOCALAGENT_SCREENSHOT_DIR"] {
            try picture.write(to: URL(filePath: directory).appending(path: "generated-image.png"))
        }
    }
    /// Changing a picture, with nothing faked (docs/spec/image-generation.md, "Changing a
    /// picture"): the chat model makes a picture, is asked to change it, and calls
    /// `generate_image` naming it; FLUX.2 klein starts from that picture. With
    /// `LOCALAGENT_SCREENSHOT_DIR` set, both pictures are written there, to be looked at.
    @Test(
        .enabled(if: LoopModelTests.toolModel != nil && LoopModelTests.editingImageModel != nil),
        .timeLimit(.minutes(20))
    )
    func aRealModelChangesThePictureItMade() async throws {
        let model = try #require(LoopModelTests.toolModel)
        let imageModel = try #require(LoopModelTests.editingImageModel)
        let loop = try ToolLoop(
            inference: LoopModelTests.service,
            workingFolder: nil,
            sessionType: .agent,
            privacyMode: .anonymous,
            permissionStore: InMemoryPermissionStore()
        )
        let conversation = UUID()
        let settings = GenerationSettings(temperature: 0, maxTokens: 600, seed: 1)
        func turn(_ messages: [ChatMessage]) async -> TurnRecord {
            await record(
                loop.run(
                    GenerationRequest(conversationID: conversation, messages: messages, settings: settings),
                    using: model,
                    imageModel: imageModel
                )
            )
        }

        var messages = [ChatMessage(role: .user, content: "Draw me a picture of a red fox sitting in the snow.")]
        let first = await turn(messages)
        let made = try #require(first.results.first { !$0.isError }?.attachments.first?.data)
        messages += first.messages
        messages.append(
            ChatMessage(role: .user, content: "Now make the fox's fur black. Keep everything else the same.")
        )
        let clock = ContinuousClock()
        let began = clock.now
        let second = await turn(messages)

        let call = try #require(second.replies.flatMap(\.toolCalls).first { $0.name == ImageTool.name })
        let result = try #require(second.results.first { $0.callID == call.id })
        LoopModelTests.note("changing: ended \(String(describing: second.ending)) after \(clock.now - began)")
        LoopModelTests.note("changing: image \(call.arguments["image"].map { $0.jsonString() } ?? "none")")
        LoopModelTests.note("changing: prompt: \(ImageTool.target(of: call) ?? "")")
        LoopModelTests.note("changing: ran for \(result.durationMs ?? -1) ms")
        LoopModelTests.note("changing: answer: \(second.replies.last?.content ?? "")")
        // It named the picture it made, and the image model started from it.
        #expect(call.arguments["image"] != nil)
        #expect(!result.isError)
        #expect(result.content.contains("was made from image 1 and your prompt"))
        let changed = try #require(result.attachments.first?.data)
        #expect(changed != made)
        // At the picture's own size, as no shape was asked for.
        func size(_ png: Data) throws -> (Int, Int) {
            let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return (image.width, image.height)
        }
        if ImageTool.shape(of: call) == nil { #expect(try size(changed) == size(made)) }
        expectCallsAndResultsPaired(second.messages)

        if let directory = ProcessInfo.processInfo.environment["LOCALAGENT_SCREENSHOT_DIR"] {
            try made.write(to: URL(filePath: directory).appending(path: "before-change.png"))
            try changed.write(to: URL(filePath: directory).appending(path: "after-change.png"))
        }
    }
}
