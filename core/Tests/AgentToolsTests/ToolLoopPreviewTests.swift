import AppCore
import Foundation
import Inference
import Testing

@testable import AgentTools

/// The request a turn would send first, known before the turn runs, which is what the
/// context meter counts in an agent chat. docs/spec/ui.md, "Context meter".
@Suite struct ToolLoopPreviewTests {
    /// The user's own system prompt, and a question.
    private func messages(_ text: String) -> [ChatMessage] {
        [
            ChatMessage(id: UUID(), role: .system, content: "Answer in French.", createdAt: LoopHarness.date),
            ChatMessage(role: .user, content: text, createdAt: LoopHarness.date),
        ]
    }

    @Test func aPreviewIsWhatTheNextTurnSendsFirst() async throws {
        let harness = try await LoopHarness([.reply("Fini."), .reply("Encore.")])
        let loop = harness.loop
        let next = harness.request(messages("Do the thing"))

        // No turn has prepared the tools: knowing them would mean starting servers.
        #expect(loop.session.lastPreparation == nil)
        #expect(loop.preview(next, servers: [], skills: SkillChoice()) == nil)

        _ = await harness.turn()
        #expect(
            loop.session.lastPreparation == ToolSession.PreparedSelection(servers: [], skills: SkillChoice(), number: 1)
        )
        let preview = try #require(loop.preview(next, servers: [], skills: SkillChoice()))

        // The next turn sends exactly that first.
        _ = await record(loop.run(next, using: harness.model))
        #expect(harness.inference.requests.last == preview)
        #expect(preview.tools == loop.session.toolSpecs)
        #expect(preview.messages.count == 2)
        #expect(preview.messages.first?.content.hasPrefix(loop.session.systemPrompt) == true)
        #expect(preview.messages.first?.content.hasSuffix("Answer in French.") == true)
        #expect(loop.session.lastPreparation?.number == 2)

        // Other servers or other skills would be prepared again first, so they are not known.
        #expect(loop.preview(next, servers: [UUID()], skills: SkillChoice()) == nil)
        #expect(loop.preview(next, servers: [], skills: SkillChoice(allowsSaving: false)) == nil)
    }

    @Test func aPreviewOffersWhatItIsGivenAndChangesNothing() async throws {
        let harness = try await LoopHarness([.reply("Done.")])
        let loop = harness.loop
        _ = await harness.turn()
        let next = harness.request(messages("Read it"))

        // Only the built-in tools the user left on, and the system prompt names only those.
        let reading = try #require(loop.preview(next, servers: [], skills: SkillChoice(), tools: [.readFile]))
        #expect(reading.tools.map(\.name) == ["read_file"])
        #expect(reading.messages.first?.content.contains("write_file") == false)

        // The image tool for a turn that would have an image model, which the session is
        // not given by a preview.
        let model = ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/image", revision: "i"),
            directory: URL(fileURLWithPath: "/models/org/image"),
            format: .imageGeneration,
            availability: .unavailable(reason: "An image model."),
            modelType: "Flux2KleinPipeline"
        )
        let session = loop.session
        let drawing = try #require(loop.preview(next, servers: [], skills: SkillChoice(), imageModel: model))
        let offer = session.offer(nil, imageModel: model, videoModel: nil)
        #expect(offer.imageTool)
        #expect(drawing.tools == offer.specs)
        #expect(drawing.tools.contains { $0.name == ImageTool.name })
        #expect(!session.offersImageTool)
        #expect(session.offer() == session.offer(nil, imageModel: nil, videoModel: nil))
    }
}
