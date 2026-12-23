import AppCore
import Foundation

// How Inkling 2 writes a reply, and how that is turned into what the rest of the app
// expects of a model. Kept free of MLX so it can be tested without one.
//
// The model's chat template gives the model no opening: the model writes its whole turn,
// as one or more messages, each wrapped in the model's own special tokens:
//
//     <|message_model|><|content_thinking|>...<|end_message|>
//     <|message_model|><|content_text|>...<|end_message|>
//     <|message_model|>get_weather<|content_invoke_tool_json|>{"name":"get_weather","args":{...}}<|end_message|>
//
// and then the token that ends its turn. `mlx-swift-lm` knows none of this: it has no
// parser for the call syntax and passes the text through with its markers. So the MLX
// engine reads a reply with `Inkling2ResponseDecoder`, and when the conversation is shown
// to the model again, `Inkling2Reply` takes an earlier reply apart into the fields the
// model's chat template renders, which reproduces what the model wrote token for token.

/// The model's special tokens, as text. All of them are taken out of a reply, the ones
/// the model has no business writing too.
enum Inkling2Markup {
    /// What opens a message. Only the first is the model's to write.
    static let messages = ["<|message_model|>", "<|message_user|>", "<|message_system|>", "<|message_tool|>"]
    /// What ends a message, a turn, or a text.
    static let ends = ["<|end_message|>", "<|content_model_end_sampling|>", "<|endoftext|>", "<|begin_of_text|>"]
    static let thinking = "<|content_thinking|>"
    static let toolCall = "<|content_invoke_tool_json|>"
    /// Content shown as answer text: the kinds the model's own response template treats
    /// so, and the two the model only ever reads.
    static let text = [
        "<|content_text|>", "<|content_tool_error|>", "<|content_invoke_tool_text|>", "<|content_xml|>",
        "<|content_image|>",
    ]

    static let all = messages + ends + [thinking, toolCall] + text
    static let longest = all.reduce(0) { max($0, $1.count) }
}

/// Takes a reply apart while it streams.
///
/// Feed it each chunk of raw text with `consume(_:)` and call `finish()` when the stream
/// ends, for any reason. The result does not depend on how the text was cut into chunks: a
/// marker split across chunks is held back until it is whole.
///
/// Nothing the model writes is dropped except the markers and a message's header (the
/// tool's name, which a call repeats in its JSON).
///
/// **Drafts.** A call is held until it is complete, and only then read. A decoder made with
/// `reportsDrafts` also says, after each chunk that changes it, what has been written of the
/// call so far (`toolCallDraft`), so that the call can be shown while the model writes it.
/// The tool's name is the message's header, which the model writes before the call's JSON:
/// a call without one has no drafts. The draft's arguments are the JSON's `args` as far as
/// they go (`PartialJSON`).
struct Inkling2ResponseDecoder: Sendable {
    enum Piece: Hashable, Sendable {
        case thinking(String)
        case text(String)
        /// Text outside any message. The model does not write any; a reply stored in
        /// another form (plain text from the app's history) arrives this way.
        case loose(String)
        case toolCall(ToolCall)
        /// What has been written of the call in progress. Only with `reportsDrafts`.
        case toolCallDraft(ToolCallDraft)
        case rejectedToolCall(RejectedToolCall)
    }

    private enum Mode {
        /// Outside any message.
        case between
        /// In a message's header, before its content marker.
        case header
        case thinking
        case text
        case toolCall
    }

    /// The tools the model was offered, or `nil` to accept a call to any name.
    private let declaredTools: Set<String>?
    private let reportsDrafts: Bool
    private var mode = Mode.between
    /// Text not yet emitted: a header, a tool call's JSON, or the possible start of a marker.
    private var buffer = ""
    /// The current message's header: the name of the tool, in a tool call.
    private var header = ""
    /// The draft last reported of the call in progress, so that one is reported only when
    /// it has changed.
    private var lastDraft: ToolCallDraft?

    /// - Parameter reportsDrafts: Whether to report a call while it is being written. A
    ///   reply read whole, as `Inkling2Reply` reads one, has no use for drafts.
    init(declaredTools: Set<String>?, reportsDrafts: Bool = false) {
        self.declaredTools = declaredTools
        self.reportsDrafts = reportsDrafts
    }

    mutating func consume(_ chunk: String) -> [Piece] {
        buffer += chunk
        var pieces: [Piece] = []
        while let (range, marker) = firstMarker() {
            let before = String(buffer[..<range.lowerBound])
            buffer = String(buffer[range.upperBound...])
            let next: Mode =
                switch marker {
                case Inkling2Markup.thinking: .thinking
                case Inkling2Markup.toolCall: .toolCall
                case let marker where Inkling2Markup.text.contains(marker): .text
                case let marker where Inkling2Markup.messages.contains(marker): .header
                default: .between
                }
            switch (mode, next) {
            case (.toolCall, _):
                pieces.append(call(json: before))
                lastDraft = nil
            case (.header, .thinking), (.header, .text), (.header, .toolCall):
                header = before
            default:
                emit(before, into: &pieces)
            }
            if next == .between || next == .header { header = "" }
            mode = next
        }
        // Text streams out as it arrives, except what could be the start of a marker. A
        // header and a tool call are held until the marker that ends them.
        if mode != .header, mode != .toolCall {
            let ready = String(buffer.dropLast(partialMarkerLength()))
            buffer = String(buffer.dropFirst(ready.count))
            emit(ready, into: &pieces)
        }
        if mode == .toolCall, let draft = draft(), draft != lastDraft {
            lastDraft = draft
            pieces.append(.toolCallDraft(draft))
        }
        return pieces
    }

    /// Flushes whatever was held back. Call once, when the stream has ended.
    mutating func finish() -> [Piece] {
        var pieces: [Piece] = []
        if mode == .toolCall {
            pieces.append(.rejectedToolCall(RejectedToolCall(reason: .incomplete, toolName: toolName(nil))))
        } else {
            emit(buffer, into: &pieces)
        }
        buffer = ""
        mode = .between
        lastDraft = nil
        return pieces
    }

    /// What has been written of the call in progress: the header's name and the JSON's
    /// `args` so far. `nil` without drafts, and for a call with no header.
    private func draft() -> ToolCallDraft? {
        let name = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard reportsDrafts, !name.isEmpty else { return nil }
        // The end of the buffer may be the start of the marker that ends the call.
        let written = PartialJSON.value(of: buffer.dropLast(partialMarkerLength()))
        return ToolCallDraft(name: name, arguments: written?.objectValue?["args"]?.objectValue ?? [:])
    }

    private func emit(_ text: String, into pieces: inout [Piece]) {
        if text.isEmpty { return }
        switch mode {
        case .thinking: pieces.append(.thinking(text))
        case .text: pieces.append(.text(text))
        default: pieces.append(.loose(text))
        }
    }

    /// A call is written as `{"name": ..., "args": {...}}`.
    private func call(json: String) -> Piece {
        struct Payload: Decodable {
            var name: String?
            var args: [String: JSONValue]?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(json.utf8)) else {
            return .rejectedToolCall(RejectedToolCall(reason: .malformed, toolName: toolName(nil)))
        }
        guard let name = toolName(payload.name) else {
            return .rejectedToolCall(RejectedToolCall(reason: .missingName))
        }
        guard declaredTools?.contains(name) ?? true else {
            return .rejectedToolCall(RejectedToolCall(reason: .unknownTool, toolName: name))
        }
        return .toolCall(ToolCall(name: name, arguments: payload.args ?? [:]))
    }

    /// The tool a call is for: the name in its JSON, or else the one in its header.
    private func toolName(_ written: String?) -> String? {
        [written ?? "", header].lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    /// The first marker in the buffer, and where it is.
    private func firstMarker() -> (Range<String.Index>, String)? {
        Inkling2Markup.all
            .compactMap { marker in buffer.range(of: marker).map { ($0, marker) } }
            .min { $0.0.lowerBound < $1.0.lowerBound }
    }

    /// Length of the longest ending of the buffer that is the beginning, but not all, of a
    /// marker.
    private func partialMarkerLength() -> Int {
        var length = min(buffer.count, Inkling2Markup.longest - 1)
        while length > 0, !Inkling2Markup.all.contains(where: { $0.hasPrefix(buffer.suffix(length)) }) {
            length -= 1
        }
        return length
    }
}

/// Turns a streaming reply into what the engine reports for any other model: text in which
/// thinking is wrapped in `<think>` tags (which `ThinkingSplitter` separates again), and
/// tool calls.
struct Inkling2ResponseTranslator: Sendable {
    enum Event: Hashable, Sendable {
        case text(String)
        case toolCall(ToolCall)
        case toolCallDraft(ToolCallDraft)
        case rejectedToolCall(RejectedToolCall)
    }

    static let thinkingTag = ThinkingTag.known[0]

    private var decoder: Inkling2ResponseDecoder
    private var isThinking = false

    /// - Parameter reportsDrafts: Whether to report each call while it is being written
    ///   (`Inkling2ResponseDecoder`).
    init(declaredTools: Set<String>?, reportsDrafts: Bool = false) {
        decoder = Inkling2ResponseDecoder(declaredTools: declaredTools, reportsDrafts: reportsDrafts)
    }

    mutating func consume(_ chunk: String) -> [Event] {
        events(for: decoder.consume(chunk))
    }

    mutating func finish() -> [Event] {
        events(for: decoder.finish())
    }

    private mutating func events(for pieces: [Inkling2ResponseDecoder.Piece]) -> [Event] {
        var events: [Event] = []
        for piece in pieces {
            var isThought = false
            if case .thinking = piece { isThought = true }
            if isThought != isThinking {
                events.append(.text(isThought ? Self.thinkingTag.open : Self.thinkingTag.close))
                isThinking = isThought
            }
            switch piece {
            case .thinking(let text), .text(let text), .loose(let text): events.append(.text(text))
            case .toolCall(let call): events.append(.toolCall(call))
            case .toolCallDraft(let draft): events.append(.toolCallDraft(draft))
            case .rejectedToolCall(let rejection): events.append(.rejectedToolCall(rejection))
            }
        }
        return events
    }
}

/// An earlier reply as the fields the model's chat template renders.
///
/// The reply may be in any of the three forms the app holds one in: as the model wrote it,
/// markers and all (the library's chat session); with thinking in `<think>` tags (what the
/// engine reported); or as plain text (the app's history).
struct Inkling2Reply: Equatable, Sendable {
    var reasoning = ""
    var text = ""
    var toolCalls: [ToolCall] = []

    init(parsing content: String) {
        var decoder = Inkling2ResponseDecoder(declaredTools: nil)
        var loose = ""
        for piece in decoder.consume(content) + decoder.finish() {
            switch piece {
            case .thinking(let part): reasoning += part
            case .text(let part): text += part
            case .loose(let part): loose += part
            case .toolCall(let call): toolCalls.append(call)
            case .toolCallDraft, .rejectedToolCall: break
            }
        }
        // Text outside the model's markup is a reply in one of the other two forms.
        let split = ThinkingSplitter.split(loose)
        reasoning += split.thinking
        text += split.text
    }
}
