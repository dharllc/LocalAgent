import AppCore
import Foundation
import Inference
import Synchronization
import Testing

@testable import AgentTools

/// What a tool loop reported for one turn, sorted out the way a chat would use it.
struct TurnRecord: Sendable {
    var events: [ToolLoopEvent] = []
    /// The messages handed over, in the order they arrived: what the chat would store.
    var messages: [ChatMessage] = []
    /// One per model response that was measured.
    var metrics: [GenerationMetrics] = []
    var permissionRequests: [PermissionRequest] = []
    var started: [ToolCall] = []
    /// What analytics may know of each tool call, in the order the calls got their results.
    var runs: [ToolRun] = []
    var ending: ToolLoopEnding?

    /// The results of the tool calls, in order.
    var results: [ToolResult] { messages.compactMap(\.toolResult) }
    /// The assistant messages, in order.
    var replies: [ChatMessage] { messages.filter { $0.role == .assistant } }

    /// The events without the live speed readings, whose number depends on timing, and
    /// without the calls shown while a response streams.
    var steadyEvents: [ToolLoopEvent] {
        events.filter {
            switch $0 {
            case .progress, .toolCallDraft: false
            default: true
            }
        }
    }

    mutating func note(_ event: ToolLoopEvent) {
        events.append(event)
        switch event {
        case .responseFinished(let message, let measured):
            if let message { messages.append(message) }
            if let measured { metrics.append(measured) }
        case .toolFinished(let message, let run):
            messages.append(message)
            runs.append(run)
        case .toolStarted(let call):
            started.append(call)
        case .permissionRequested(let request):
            permissionRequests.append(request)
        case .ended(let ending):
            self.ending = ending
        default:
            break
        }
    }
}

/// Reads a turn to its end. `react` sees every event as it arrives, which is where a test
/// answers a permission request or presses Stop.
func record(
    _ turn: AsyncStream<ToolLoopEvent>,
    react: (ToolLoopEvent) async -> Void = { _ in }
) async -> TurnRecord {
    var record = TurnRecord()
    for await event in turn {
        record.note(event)
        await react(event)
    }
    return record
}

/// Checks what a chat relies on when it appends a turn's messages as they arrive: every
/// tool call of an assistant message is answered, once and in order, by the tool messages
/// right after it, and no tool message answers anything else.
func expectCallsAndResultsPaired(_ messages: [ChatMessage], sourceLocation: SourceLocation = #_sourceLocation) {
    var index = 0
    while index < messages.count {
        let message = messages[index]
        index += 1
        guard message.role == .assistant else {
            #expect(message.role != .tool, "a tool message with no call before it", sourceLocation: sourceLocation)
            continue
        }
        for call in message.toolCalls {
            let result = index < messages.count ? messages[index].toolResult : nil
            #expect(result?.callID == call.id, "the call \(call.name) has no result", sourceLocation: sourceLocation)
            #expect(result?.toolName == call.name, sourceLocation: sourceLocation)
            index += 1
        }
    }
}

/// Passes everything on to another inference service and keeps the requests it was given,
/// so a test can see exactly what the model was shown at each step.
final class RecordingInference: InferenceServing {
    private let base: any InferenceServing
    private let seen = Mutex<[GenerationRequest]>([])

    init(_ base: any InferenceServing) {
        self.base = base
    }

    var requests: [GenerationRequest] { seen.withLock { $0 } }
    var engineVersion: String { base.engineVersion }

    func generate(_ request: GenerationRequest, using model: ModelDescriptor) -> AsyncStream<GenerationEvent> {
        seen.withLock { $0.append(request) }
        return base.generate(request, using: model)
    }

    func memoryAssessment(for model: ModelDescriptor) -> MemoryAssessment {
        base.memoryAssessment(for: model)
    }

    func generateImage(
        _ request: ImageGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws -> GeneratedPixels {
        try await base.generateImage(request, using: model, progress: progress)
    }

    func generateVideo(
        _ request: VideoGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> GeneratedVideo {
        try await base.generateVideo(request, using: model, progress: progress)
    }

    func cancelGeneration(conversationID: UUID) async {
        await base.cancelGeneration(conversationID: conversationID)
    }

    func discardConversation(_ id: UUID) async {
        await base.discardConversation(id)
    }

    func unloadModel() async {
        await base.unloadModel()
    }

    func setIdleUnloadInterval(_ interval: Duration?) async {
        await base.setIdleUnloadInterval(interval)
    }

    func setResponsesAtOnce(_ count: Int) async {
        await base.setResponsesAtOnce(count)
    }
}
