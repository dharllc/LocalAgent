import Foundation

/// One pair of tags a model wraps its reasoning in.
struct ThinkingTag: Hashable, Sendable {
    var open: String
    var close: String

    /// The tag pairs recognized in a response. These are the same three reasoning markers
    /// `mlx-swift-lm` itself knows about (see its `TextToolCallRecoveryScanner`); every
    /// reasoning protocol its language models declare uses the first.
    static let known: [ThinkingTag] = [
        ThinkingTag(open: "<think>", close: "</think>"),
        ThinkingTag(open: "<thinking>", close: "</thinking>"),
        ThinkingTag(open: "[THINK]", close: "[/THINK]"),
    ]
}

/// Separates a model's reasoning from its answer while the response streams.
///
/// Feed it each raw chunk with `consume(_:)` and call `finish()` when the stream ends, for
/// any reason. The result does not depend on how the text was cut into chunks: a tag split
/// across chunks is held back until it can be told apart from ordinary text.
///
/// Rules:
/// - A thinking block is only recognized before the answer has started, so an answer that
///   merely mentions `<think>` is left alone. Several blocks in a row are all recognized.
/// - The tags themselves are dropped, with the whitespace just inside them and the
///   whitespace between a closing tag and the answer.
/// - A stream that ends inside a block (cancelled, or out of tokens) yields what it had as
///   thinking. A tag that never completes is ordinary text.
///
/// A model whose template opens the tag in the prompt only ever emits the closing tag. The
/// MLX engine restores the opening tag in that case (see `TurnLedger`), so this type always
/// sees balanced tags.
struct ThinkingSplitter: Sendable {
    enum Piece: Hashable, Sendable {
        case thinking(String)
        case text(String)
    }

    private enum Mode {
        /// Nothing but whitespace and thinking blocks so far; a tag may still open.
        case preamble
        case thinking(ThinkingTag)
        /// The answer has started. Everything from here on is answer text.
        case answer
    }

    private let tags: [ThinkingTag]
    private var mode = Mode.preamble
    /// Text not yet emitted: held whitespace, or the possible start of a tag.
    private var buffer = ""
    /// Set after a tag, so the whitespace that follows it is dropped.
    private var dropsLeadingWhitespace = false
    private var hasEmittedThinking = false
    /// Set when a later block opens, so its text is set apart from the block before.
    private var needsBlockSeparator = false

    init(tags: [ThinkingTag] = ThinkingTag.known) {
        self.tags = tags
    }

    /// Takes the next raw chunk and returns what can be emitted now.
    mutating func consume(_ chunk: String) -> [Piece] {
        buffer += chunk
        var pieces: [Piece] = []
        while advance(into: &pieces) {}
        return pieces
    }

    /// Flushes whatever was held back. Call once, when the stream has ended.
    mutating func finish() -> [Piece] {
        var pieces: [Piece] = []
        let rest = buffer
        buffer = ""
        switch mode {
        case .thinking:
            emitThinking(Self.droppingTrailingWhitespace(Substring(rest)), into: &pieces)
        case .preamble, .answer:
            let body = rest.drop(while: \.isWhitespace)
            if !body.isEmpty {
                pieces.append(.text(dropsLeadingWhitespace ? String(body) : rest))
            }
        }
        return pieces
    }

    /// Splits a complete response in one go.
    static func split(_ raw: String) -> (thinking: String, text: String) {
        var splitter = ThinkingSplitter()
        var thinking = ""
        var text = ""
        for piece in splitter.consume(raw) + splitter.finish() {
            switch piece {
            case .thinking(let part): thinking += part
            case .text(let part): text += part
            }
        }
        return (thinking, text)
    }

    /// Processes as much of the buffer as possible. Returns true when the mode changed and
    /// the rest of the buffer needs another pass.
    private mutating func advance(into pieces: inout [Piece]) -> Bool {
        switch mode {
        case .answer:
            if !buffer.isEmpty {
                pieces.append(.text(buffer))
                buffer = ""
            }
            return false

        case .preamble:
            let body = buffer.drop(while: \.isWhitespace)
            if body.isEmpty { return false }
            if let tag = tags.first(where: { body.hasPrefix($0.open) }) {
                buffer = String(body.dropFirst(tag.open.count))
                mode = .thinking(tag)
                dropsLeadingWhitespace = true
                needsBlockSeparator = hasEmittedThinking
                return true
            }
            if tags.contains(where: { $0.open.hasPrefix(body) }) { return false }
            pieces.append(.text(dropsLeadingWhitespace ? String(body) : buffer))
            buffer = ""
            mode = .answer
            return false

        case .thinking(let tag):
            if dropsLeadingWhitespace {
                buffer = String(buffer.drop(while: \.isWhitespace))
                if buffer.isEmpty { return false }
                dropsLeadingWhitespace = false
            }
            if let close = buffer.range(of: tag.close) {
                emitThinking(Self.droppingTrailingWhitespace(buffer[..<close.lowerBound]), into: &pieces)
                buffer = String(buffer[close.upperBound...])
                mode = .preamble
                dropsLeadingWhitespace = true
                return true
            }
            // Hold back what could be the start of the closing tag, and the whitespace
            // before it, which is dropped if the tag does follow.
            let partial = Self.partialTagLength(atEndOf: buffer, tag: tag.close)
            let ready = Self.droppingTrailingWhitespace(buffer.dropLast(partial))
            emitThinking(ready, into: &pieces)
            buffer = String(buffer[ready.endIndex...])
            return false
        }
    }

    private mutating func emitThinking(_ text: Substring, into pieces: inout [Piece]) {
        if text.isEmpty { return }
        pieces.append(.thinking(needsBlockSeparator ? "\n\n" + text : String(text)))
        needsBlockSeparator = false
        hasEmittedThinking = true
    }

    private static func droppingTrailingWhitespace(_ text: Substring) -> Substring {
        var end = text.endIndex
        while end > text.startIndex, text[text.index(before: end)].isWhitespace {
            end = text.index(before: end)
        }
        return text[..<end]
    }

    /// Length of the longest ending of `text` that is the beginning, but not all, of `tag`.
    private static func partialTagLength(atEndOf text: String, tag: String) -> Int {
        var length = min(text.count, tag.count - 1)
        while length > 0, !text.hasSuffix(tag.prefix(length)) {
            length -= 1
        }
        return length
    }
}
