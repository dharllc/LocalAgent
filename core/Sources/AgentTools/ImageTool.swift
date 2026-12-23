import AppCore
import Foundation
import ImageIO

/// The image tool, `generate_image`: the chat model writes a description, the image model
/// makes one picture of it, and the picture is shown in the chat. See
/// docs/spec/image-generation.md.
///
/// With an image model that can change a picture (`ModelDescriptor.editsImages`), the call
/// can also name an image of the conversation to start from: one the user attached, or one
/// the tool made. The image model then keeps that picture and changes what the prompt says
/// ("Changing a picture" in the spec).
///
/// It is not one of the six basic tools (``ToolKind``): those work in a folder, and this
/// one works without. An agent chat has it whenever an image model is installed and the
/// tool is left on, with or without a working folder. It changes nothing on the Mac (the
/// image is kept with the chat, as the model's own words are), so it does not go through
/// the permission gate.
public enum ImageTool {
    /// The name the model calls the tool by.
    public static let name = "generate_image"

    /// A call whose name and arguments have been checked.
    struct Request: Hashable, Sendable {
        var prompt: String
        /// The shape asked for, or `nil` for none: square for a new image, the picture's own
        /// proportions for a changed one.
        var shape: ImageShape?
        /// The picture to start from, or `nil` to make a new image.
        var source: Source?
    }

    /// Which image of the conversation a call starts from (``ConversationImages``).
    enum Source: Hashable, Sendable {
        /// The most recent one.
        case latest
        /// The one with this number, counting from 1.
        case number(Int)
    }

    static let prompt = ToolArgument(
        name: "prompt",
        type: .string,
        isRequired: true,
        description: "The full description of the one picture to make, written by you."
    )
    static let shape = ToolArgument(
        name: "shape",
        type: .string,
        isRequired: false,
        choices: ImageShape.allCases.map(\.rawValue),
        description: "square (1024 by 1024 pixels), landscape (1344 by 768) or portrait (768 by 1344)."
            + " Defaults to square."
    )
    /// The prompt and the shape say more when a picture can be changed.
    static let changingPrompt = ToolArgument(
        name: "prompt",
        type: .string,
        isRequired: true,
        description: "The full description of the one picture to make, written by you; or, with image, the change"
            + " to make to that picture."
    )
    static let changingShape = ToolArgument(
        name: "shape",
        type: .string,
        isRequired: false,
        choices: ImageShape.allCases.map(\.rawValue),
        description: "square (1024 by 1024 pixels), landscape (1344 by 768) or portrait (768 by 1344). Defaults to"
            + " square, or with image to that picture's own proportions."
    )
    static let image = ToolArgument(
        name: "image",
        type: .string,
        isRequired: false,
        description: "A picture in this chat to change instead of making a new one: \"latest\" for the most recent"
            + " image, or an image's number. Images are numbered from 1 in the order they appeared in the chat,"
            + " the user's attached images and the ones you made alike. Leave it out to make a new image."
    )

    /// The arguments a call takes: `image` only when the image model can change a picture.
    static func arguments(editing: Bool) -> [ToolArgument] {
        editing ? [changingPrompt, changingShape, image] : [prompt, shape]
    }

    /// The tool in a few words, for the list in the system prompt.
    static func brief(editing: Bool) -> String {
        editing
            ? "make one image from a description you write, or change a picture in this chat, and show it to the user"
            : "make one image from a description you write, and show it to the user"
    }

    /// What the tool does, as the model reads it in the tool's definition. It says what a
    /// chat model most needs to know: one image a call, that it writes the whole prompt
    /// itself, what the image model sees, and that it will not see the result.
    static func summary(editing: Bool) -> String {
        guard editing else {
            return "Make one image from a text description and show it to the user in the chat. Each call makes"
                + " exactly one image: for several images, or for variations, call it once for each. You write the"
                + " prompt: describe the whole picture in plain English, with the subject, the setting, the style (a"
                + " photo, an illustration, a painting), the lighting, the colours and the framing, and put any words"
                + " that should appear in the picture in quotation marks. The image is made from this prompt alone:"
                + " the image model sees nothing else of the conversation and remembers no earlier image, so a"
                + " changed image needs the whole description again. It takes up to a minute. You cannot see the"
                + " image afterwards."
        }
        return "Make one image and show it to the user in the chat: a new one from a text description, or a changed"
            + " version of a picture in this chat. Each call makes exactly one image: for several images, or for"
            + " variations, call it once for each. For a new image, describe the whole picture in plain English, with"
            + " the subject, the setting, the style (a photo, an illustration, a painting), the lighting, the colours"
            + " and the framing, and put any words that should appear in the picture in quotation marks. To change a"
            + " picture the user attached or one you made, name it as image and write the prompt as the change to"
            + " make, for example \"Make his hair fully gray. Keep everything else the same.\": the image model sees"
            + " that picture and keeps what the prompt does not change. The image model sees nothing else of the"
            + " conversation. It takes up to a minute. You cannot see the image afterwards."
    }

    /// The tool as it is described to the model.
    static func spec(editing: Bool) -> ToolSpec {
        ToolSpec(
            name: name,
            description: summary(editing: editing),
            parameters: ToolArgument.schema(for: arguments(editing: editing))
        )
    }

    /// What the call is about, for its row in the transcript: the prompt.
    public static func target(of call: ToolCall) -> String? {
        call.arguments[prompt.name]?.stringValue
    }

    /// The shape a call asked for, for its row. `nil` for a call that names none it knows,
    /// which is made square, or for a changed picture at that picture's proportions.
    public static func shape(of call: ToolCall) -> ImageShape? {
        call.arguments[shape.name]?.stringValue.flatMap { ImageShape(rawValue: $0.lowercased()) }
    }

    /// Checks a call's arguments. The failure names every problem and lists the arguments,
    /// so the model can correct the call.
    ///
    /// - Parameter editing: Whether the image model can change a picture. Without it,
    ///   `image` is an argument the tool does not have.
    static func parse(_ call: ToolCall, limits: ToolLimits, editing: Bool) throws(ToolFailure) -> Request {
        let arguments = arguments(editing: editing)
        var reader = ArgumentReader(
            name: name,
            arguments: arguments,
            usage: ToolArgument.usage(of: name, arguments),
            values: call.arguments
        )
        let prompt = reader.string(prompt)
        if let prompt, prompt.count > limits.imagePromptMaxCharacters {
            reader.reject(
                "\"prompt\" is \(prompt.count) characters long. Describe the picture in at most"
                    + " \(limits.imagePromptMaxCharacters)."
            )
        }
        let shape = reader.choice(shape).flatMap(ImageShape.init(rawValue:))
        var source: Source?
        if editing, let written = call.arguments[image.name], !written.isNull {
            source = Self.source(written)
            if source == nil {
                reader.reject("\"image\" must be \"latest\" or the number of an image in this chat, from 1.")
            }
        }
        return try reader.finish(prompt.map { Request(prompt: $0, shape: shape, source: source) })
    }

    /// The picture an `image` argument names: `latest` (or `last`), or a number from 1. A
    /// model is loose with how it writes one, so `"2"`, `2`, `"image 2"` and `"#2"` are all
    /// image 2. `nil` for anything else.
    static func source(_ written: JSONValue) -> Source? {
        if let number = written.intValue { return number >= 1 ? .number(number) : nil }
        guard var text = written.stringValue?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        if text == "latest" || text == "last" { return .latest }
        if text.hasPrefix("image") { text = text.dropFirst("image".count).trimmingCharacters(in: .whitespaces) }
        if text.hasPrefix("#") { text.removeFirst() }
        guard let number = Int(text), number >= 1 else { return nil }
        return .number(number)
    }

    /// The width and height of a picture's pixels, read from its header. A picture the app
    /// keeps is upright, so no orientation needs undoing. `nil` when it cannot be read.
    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    /// What the model is told when the image has been made. It cannot see the picture, so
    /// it is told what it may say about it, and, when pictures can be changed, the new
    /// image's number, by which it can change this one later.
    ///
    /// - Parameters:
    ///   - width, height: The size the image was made at.
    ///   - number: The new image's number in the conversation, or `nil` when the image model
    ///     cannot change a picture: the text is then what it always was.
    ///   - source: The number of the picture it was changed from, or `nil` for a new image.
    static func madeResult(_ request: Request, width: Int, height: Int, number: Int?, from source: Int?) -> String {
        let kind = request.shape.map { "\($0.rawValue) image" } ?? (source == nil ? "square image" : "image")
        let size = "(\(width) by \(height) pixels)"
        guard let number else {
            return "One \(kind) \(size) was made from your prompt and is shown to the user in the chat. You cannot"
                + " see it: tell the user in a sentence what you asked for, and do not describe details you did not"
                + " ask for. For another image or a change, call generate_image again with a full new prompt."
        }
        guard let source else {
            return "One \(kind) \(size) was made from your prompt and is shown to the user in the chat. It is image"
                + " \(number) of this chat. You cannot see it: tell the user in a sentence what you asked for, and do"
                + " not describe details you did not ask for. To change it, call generate_image with image \(number)"
                + " and a prompt that says what to change; for a new image, call it with a full new prompt."
        }
        return "One \(kind) \(size) was made from image \(source) and your prompt, and is shown to the user in the"
            + " chat. It is image \(number) of this chat. You cannot see it: tell the user in a sentence what you"
            + " changed, and do not describe details you did not ask for. To change it again, call generate_image"
            + " with image \(number)."
    }

    /// What the model is told when the image could not be made. `reason` is the app's own
    /// explanation, which holds nothing of the conversation.
    static func failedResult(_ reason: String) -> String {
        "No image was made. \(reason) Tell the user so. Do not call generate_image again unless something changed."
    }

    static let notEncodedReason = "The image model's output could not be written as a PNG."

    /// What the model is told when the picture it named is not there to start from. It can
    /// correct the call: these are not failures of the image model.
    static let noImageToChange =
        "There is no image in this chat to change. Leave image out to make a new image from your prompt."

    static func noSuchImage(_ number: Int, count: Int) -> String {
        "There is no image \(number) in this chat: it has \(count) \(count == 1 ? "image" : "images"), numbered from 1."
            + " Name one of them, or \"latest\"."
    }

    static let unreadableImage =
        "The picture to change could not be read. Make a new image instead, or ask the user to attach it again."

    static let tooSmallImage =
        "The picture to change is too small to start from: it needs at least 16 pixels on each side."

    /// The file name a generated image is kept under. It has no path and says nothing of
    /// the prompt.
    static let fileName = "image.png"

    /// The attachment a generated image is kept as, with the tool's result.
    static func attachment(png: Data) -> Attachment {
        Attachment(kind: .image, fileName: fileName, data: png, mediaType: "image/png", byteCount: png.count)
    }
}

/// The images of a conversation a call to `generate_image` can start from, in the order
/// they appeared: the images a user message has, in the order they were attached, and the
/// image each call to the tool made, with its result. See docs/spec/image-generation.md,
/// "Changing a picture".
///
/// The numbers the model names them by are their places in this list, from 1. It is worked
/// out from the conversation as the turn has it, so a message left out to fit the context
/// window takes its images with it.
enum ConversationImages {
    static func of(_ messages: [ChatMessage]) -> [Attachment] {
        messages.flatMap { message -> [Attachment] in
            let held: [Attachment] =
                switch message.role {
                case .user: message.attachments
                case .tool: message.toolResult?.attachments ?? []
                case .assistant, .system: []
                }
            return held.filter { $0.kind == .image && $0.data != nil }
        }
    }

    /// The image `source` names, among `images`, and its number. A failure the model can
    /// correct when there is none.
    static func pick(
        _ source: ImageTool.Source,
        in images: [Attachment]
    ) throws(ToolFailure) -> (image: Attachment, number: Int) {
        guard !images.isEmpty else { throw ToolFailure(ImageTool.noImageToChange) }
        switch source {
        case .latest:
            return (images[images.count - 1], images.count)
        case .number(let number):
            guard number <= images.count else {
                throw ToolFailure(ImageTool.noSuchImage(number, count: images.count))
            }
            return (images[number - 1], number)
        }
    }
}
