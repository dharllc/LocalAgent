import AppCore
import Foundation
import Inference
import Testing

@testable import AgentTools

/// The M11 "done when" in miniature, with nothing faked: a real chat model from the Hugging
/// Face cache is asked for a video, writes a prompt of its own, and calls `generate_video`;
/// the real video model makes it.
///
/// Off by default, like the other tests in this folder: run with `LOCALAGENT_MODEL_TESTS=1`,
/// and `LOCALAGENT_TEST_TOOL_MODEL` to name the tool-capable chat model. The video model is
/// whichever the catalog finds whole with its text encoder. With
/// `LOCALAGENT_SCREENSHOT_DIR` set, the videos are written
/// there, to be watched.
@Suite(.enabled(if: LoopModelTests.isEnabled), .serialized)
struct VideoToolModelTests {
    func turn(
        _ text: String,
        model: ModelDescriptor,
        videoModel: ModelDescriptor,
        imageModel: ModelDescriptor? = nil
    ) async throws -> (TurnRecord, ToolLoop) {
        let loop = try ToolLoop(
            inference: LoopModelTests.service,
            workingFolder: nil,
            sessionType: .agent,
            privacyMode: .anonymous,
            permissionStore: InMemoryPermissionStore()
        )
        let request = GenerationRequest(
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, content: text)],
            settings: GenerationSettings(temperature: 0, maxTokens: 600, seed: 1)
        )
        let turn = await record(loop.run(request, using: model, imageModel: imageModel, videoModel: videoModel))
        return (turn, loop)
    }

    /// The video's MP4, written where the user asked for it to be looked at.
    func keep(_ video: Data, as name: String) throws {
        if let directory = ProcessInfo.processInfo.environment["LOCALAGENT_SCREENSHOT_DIR"] {
            try video.write(to: URL(filePath: directory).appending(path: name))
        }
    }

    @Test(
        .enabled(if: LoopModelTests.toolModel != nil && LoopModelTests.videoModel != nil),
        .timeLimit(.minutes(15))
    )
    func aRealModelAsksForAVideoAndARealVideoModelMakesIt() async throws {
        let model = try #require(LoopModelTests.toolModel)
        let videoModel = try #require(LoopModelTests.videoModel)
        let clock = ContinuousClock()
        let began = clock.now
        let (turn, loop) = try await turn(
            "Make a short video of a red fox trotting through the snow.",
            model: model,
            videoModel: videoModel
        )
        let calls = turn.replies.flatMap(\.toolCalls)
        LoopModelTests.note("video tool: ended \(String(describing: turn.ending)) after \(clock.now - began)")
        LoopModelTests.note("video tool: calls: \(calls.map(\.name))")
        LoopModelTests.note("video tool: arguments: \(calls.first.map { String(describing: $0.arguments) } ?? "")")
        LoopModelTests.note("video tool: ran for \(turn.results.first?.durationMs ?? -1) ms")
        LoopModelTests.note("video tool: answer: \(turn.replies.last?.content ?? "")")

        // The model was offered the one tool, and nobody was asked anything.
        #expect(loop.session.toolSpecs.map(\.name) == ["generate_video"])
        #expect(turn.permissionRequests.isEmpty)
        #expect(turn.ending == .answered)
        // It wrote a prompt of its own and called the tool.
        let call = try #require(calls.first { $0.name == VideoTool.name })
        let prompt = try #require(VideoTool.target(of: call))
        #expect(prompt.lowercased().contains("fox"))
        // The video is with the result, as an MP4 of the size and length asked for, with sound.
        let result = try #require(turn.results.first { $0.callID == call.id })
        #expect(result.isError == false)
        let video = try #require(result.attachments.first { $0.kind == .video })
        let mp4 = try #require(video.data)
        let facts = try #require(MP4Encoder.facts(of: mp4))
        let shape = VideoShape(rawValue: call.arguments["shape"]?.stringValue?.lowercased() ?? "") ?? .standard
        #expect(facts.width == shape.width)
        #expect(facts.height == shape.height)
        #expect(facts.hasSound)
        #expect(turn.runs.map(\.kind).contains(.generateVideo))
        expectCallsAndResultsPaired(turn.messages)
        try keep(mp4, as: "generated-video.mp4")
    }

    /// Asked for a length, the model gives it, and the video is that long.
    @Test(
        .enabled(if: LoopModelTests.toolModel != nil && LoopModelTests.videoModel != nil),
        .timeLimit(.minutes(15))
    )
    func aRealModelGivesTheLengthTheUserAsksFor() async throws {
        let model = try #require(LoopModelTests.toolModel)
        let videoModel = try #require(LoopModelTests.videoModel)
        let (turn, _) = try await turn(
            "Make a 3 second video of waves rolling onto a beach at sunset.",
            model: model,
            videoModel: videoModel,
            imageModel: LoopModelTests.imageModel
        )
        let calls = turn.replies.flatMap(\.toolCalls)
        LoopModelTests.note("video length: calls: \(calls.map(\.name))")
        LoopModelTests.note("video length: arguments: \(calls.first.map { String(describing: $0.arguments) } ?? "")")
        // With the image tool offered as well, the model chose the video tool.
        let call = try #require(calls.first { $0.name == VideoTool.name })
        #expect(!calls.contains { $0.name == ImageTool.name })
        let result = try #require(turn.results.first { $0.callID == call.id })
        let mp4 = try #require(result.attachments.first { $0.kind == .video }?.data)
        let facts = try #require(MP4Encoder.facts(of: mp4))
        #expect(facts.frameCount == VideoLength.frameCount(seconds: 3))
        try keep(mp4, as: "generated-video-3s.mp4")
    }
}
