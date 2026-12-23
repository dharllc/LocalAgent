import AppCore

/// What has arrived from the model but has not been shown yet.
///
/// Chunks pile up here between display frames and are applied to the transcript in one go.
struct StreamBuffer: Equatable {
    /// A tool call of the response, as far as it has been written
    /// (`ToolLoopEvent.toolCallDraft`).
    struct Call: Equatable {
        var call: ToolCall
        var isComplete: Bool
    }

    private(set) var text = ""
    private(set) var thinking = ""
    /// The latest of each tool call, by its place in the response. Only the latest is
    /// shown: a call written over several chunks in one frame is shown once.
    private(set) var calls: [Int: Call] = [:]

    var isEmpty: Bool { text.isEmpty && thinking.isEmpty && calls.isEmpty }

    mutating func appendText(_ chunk: String) {
        text += chunk
    }

    mutating func appendThinking(_ chunk: String) {
        thinking += chunk
    }

    mutating func noteCall(_ call: ToolCall, at index: Int, isComplete: Bool) {
        calls[index] = Call(call: call, isComplete: isComplete)
    }

    /// Returns everything buffered and empties the buffer. `nil` when there is nothing.
    mutating func drain() -> StreamBuffer? {
        guard !isEmpty else { return nil }
        defer { self = StreamBuffer() }
        return self
    }

    /// The buffered tool calls, in the order of the response.
    var orderedCalls: [(index: Int, call: Call)] {
        calls.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
}
