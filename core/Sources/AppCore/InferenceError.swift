import Foundation

/// Failures shown in the chat where they happened. See docs/spec/inference.md, "Errors".
///
/// Associated strings are identifiers or engine diagnostics (a path, a model type). They
/// must never carry conversation content.
public enum InferenceError: Error, Hashable, Codable, Sendable {
    /// Model files are missing or incomplete. `detail` names what is missing.
    case modelFilesMissing(detail: String)
    /// The model's architecture is not implemented by the MLX library.
    case unsupportedArchitecture(modelType: String)
    /// The model will not fit in memory.
    case insufficientMemory(requiredBytes: Int64, availableBytes: Int64)
    /// The model has no chat template, so it cannot be used for chat.
    case noChatTemplate
    /// The model is listed as unavailable. `reason` is the catalog's explanation.
    case modelUnavailable(reason: String)
    /// Loading failed for another reason.
    case loadFailed(detail: String)
    /// Generation failed mid-stream.
    case generationFailed(detail: String)
    /// The latest message alone does not fit in the context window, so there is nothing
    /// left to drop. `limit` is the room the window has for a prompt.
    case promptTooLong(promptTokens: Int, limit: Int)
    /// The request offers tools, and the model's chat template has no way to describe them.
    case toolsNotSupported
    /// The message to be answered carries images, and the model cannot be shown them.
    case imagesNotSupported
    /// The conversation holds more than one image, and the model takes one.
    case singleImageOnly

    /// A plain explanation for the transcript.
    public var userMessage: String {
        switch self {
        case .modelFilesMissing(let detail):
            return "The model's files are missing or incomplete (\(detail))."
        case .unsupportedArchitecture(let modelType):
            return "This model's architecture (\(modelType)) is not supported by MLX."
        case .insufficientMemory(let required, let available):
            let formatter = ByteCountFormatter()
            formatter.countStyle = .memory
            let need = formatter.string(fromByteCount: required)
            let have = formatter.string(fromByteCount: available)
            return "Not enough memory to load this model: it needs about \(need) and this Mac has \(have)."
        case .noChatTemplate:
            return "This model has no chat template, so it cannot be used for chat."
        case .modelUnavailable(let reason):
            return reason
        case .loadFailed(let detail):
            return "The model could not be loaded (\(detail))."
        case .generationFailed(let detail):
            return "Generation stopped unexpectedly (\(detail))."
        case .promptTooLong(let promptTokens, let limit):
            return "This message is too long for the model's context window: "
                + "it takes \(promptTokens) tokens and there is room for \(limit)."
        case .toolsNotSupported:
            return "This model cannot use tools: its chat template has no tool support. "
                + "Choose another model for an agent chat."
        case .imagesNotSupported:
            return "This model cannot take images. Remove the image from the message, "
                + "or choose a model marked Images."
        case .singleImageOnly:
            return "This model takes only one image in a conversation, and this one has more. "
                + "Start a new chat for another image, or choose another model."
        }
    }
}

extension InferenceError: LocalizedError {
    public var errorDescription: String? { userMessage }
}
