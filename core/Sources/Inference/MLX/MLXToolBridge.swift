import AppCore
import CoreImage
import MLXLMCommon

/// Converts between the app's message and tool types and the library's. Nothing is decided
/// here: every function is a case-by-case copy. Both modules have a `ToolCall` and a
/// `JSONValue`, so every use of either is written with its module.
enum MLXToolBridge {
    /// How the library is to treat the images it is handed: as they are. The session's own
    /// default first scales every image to fit 512 by 512 pixels, which is too coarse to
    /// read a screenshot's text. Each model's image processor already sizes an image the
    /// way the model was trained to take it, and the app has bounded the image when it was
    /// attached (`AttachmentLimits.maxImageSide`). The same value is used for a session
    /// and for counting a prompt's tokens, so the two agree.
    static let imageProcessing = UserInput.Processing()

    /// A turn of the conversation as the library's chat template input.
    ///
    /// An assistant turn carries its tool calls, and a tool turn says which call it answers
    /// and which tool it came from: templates differ in which of the two they render. A
    /// user turn's text already holds the message's attached files (`PromptHistory`), and
    /// its images go with it as images: where in the prompt they are written is up to the
    /// model's own message generator.
    static func message(_ turn: PromptTurn) throws -> MLXLMCommon.Chat.Message {
        switch turn.role {
        case .system:
            .system(turn.content)
        case .user:
            .user(turn.content, images: try turn.images.map(image))
        case .assistant:
            .assistant(turn.content, toolCalls: turn.toolCalls.isEmpty ? nil : turn.toolCalls.map(libraryCall))
        case .tool:
            .tool(turn.content, id: turn.toolCallID, name: turn.toolName)
        }
    }

    /// An image as the library takes it: decoded from the stored bytes in memory. No file
    /// is written or read, so an anonymous chat's image never touches the disk on its way
    /// to the model. The image is given no label: the library would write a label into the
    /// prompt as text, and the names of pasted images say nothing.
    ///
    /// Bytes that are not an image are an error, not an image left out: the model's prompt
    /// must not silently differ from what the transcript shows.
    static func image(_ image: PromptImage) throws -> UserInput.Image {
        guard let decoded = CIImage(data: image.data) else {
            throw InferenceError.generationFailed(detail: "an attached image could not be decoded")
        }
        return .ciImage(decoded)
    }

    static func libraryCall(_ call: AppCore.ToolCall) -> MLXLMCommon.ToolCall {
        MLXLMCommon.ToolCall(
            function: .init(name: call.name, arguments: call.arguments.mapValues(libraryValue)),
            id: call.id
        )
    }

    /// The library gives every call it parses an identifier. One that has none gets a
    /// fresh one, so that it can be answered.
    static func appCall(_ call: MLXLMCommon.ToolCall) -> AppCore.ToolCall {
        let arguments = call.function.arguments.mapValues(appValue)
        guard let id = call.id else { return AppCore.ToolCall(name: call.function.name, arguments: arguments) }
        return AppCore.ToolCall(id: id, name: call.function.name, arguments: arguments)
    }

    /// Only the reason and the tool name are taken. The library also keeps a preview of
    /// what the model wrote, which the app has no use for.
    static func rejection(_ rejection: MLXLMCommon.RejectedToolCall) -> AppCore.RejectedToolCall {
        let reason: AppCore.RejectedToolCall.Reason =
            switch rejection.reason {
            case .malformedSyntax: .malformed
            case .incompleteOutput: .incomplete
            case .missingToolName: .missingName
            case .undeclaredTool: .unknownTool
            case .invalidArguments: .invalidArguments
            case .resourceLimitExceeded: .tooLarge
            }
        return AppCore.RejectedToolCall(reason: reason, toolName: rejection.toolName)
    }

    static func libraryValue(_ value: AppCore.JSONValue) -> MLXLMCommon.JSONValue {
        switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .int(let value): .int(value)
        case .double(let value): .double(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(libraryValue))
        case .object(let members): .object(members.mapValues(libraryValue))
        }
    }

    static func appValue(_ value: MLXLMCommon.JSONValue) -> AppCore.JSONValue {
        switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .int(let value): .int(value)
        case .double(let value): .double(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(appValue))
        case .object(let members): .object(members.mapValues(appValue))
        }
    }
}
