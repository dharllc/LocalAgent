import AppCore
import Foundation

/// The video tool, `generate_video`: the chat model writes a description, the video model
/// makes one short video of it with its sound, and the video is shown in the chat. See
/// docs/spec/video-generation.md.
///
/// It is not one of the six basic tools (``ToolKind``): those work in a folder, and this
/// one works without. An agent chat has it whenever a video model and its text encoder are
/// installed and the tool is left on, with or without a working folder. It changes nothing
/// on the Mac (the video is kept with the chat, as the model's own words are), so it does
/// not go through the permission gate.
public enum VideoTool {
    /// The name the model calls the tool by.
    public static let name = "generate_video"

    /// A call whose name and arguments have been checked.
    struct Request: Hashable, Sendable {
        var prompt: String
        /// How long the video should be, in seconds, or `nil` for the standard length.
        var seconds: Double?
        /// The shape asked for, or `nil` for the standard one.
        var shape: VideoShape?

        /// The shape the video is made in: the one asked for, or landscape.
        var madeShape: VideoShape { shape ?? .standard }

        /// The video to ask the video model for, with `seed`.
        func generation(seed: UInt64) -> VideoGenerationRequest {
            VideoGenerationRequest(
                prompt: prompt,
                shape: madeShape,
                seconds: seconds ?? VideoLength.standardSeconds,
                seed: seed
            )
        }
    }

    static let prompt = ToolArgument(
        name: "prompt",
        type: .string,
        isRequired: true,
        description: "The full description of the one video to make, written by you."
    )
    static let seconds = ToolArgument(
        name: "seconds",
        type: .number,
        isRequired: false,
        description: "How long the video is, in seconds, from 1 to 10. Leave it out for 5."
    )
    static let shape = ToolArgument(
        name: "shape",
        type: .string,
        isRequired: false,
        choices: VideoShape.allCases.map(\.rawValue),
        description: "landscape (896 by 512 pixels), portrait (512 by 896) or square (640 by 640). Defaults to"
            + " landscape."
    )

    /// The arguments a call takes.
    static let arguments = [prompt, seconds, shape]

    /// The tool in a few words, for the list in the system prompt.
    static let brief = "make one short video with sound from a description you write, and show it to the user"

    /// How long a video takes, as the model is told: the one place the app says so.
    static let timeTaken = "It takes a few minutes."

    /// What the tool does, as the model reads it in the tool's definition. It says what a
    /// chat model most needs to know: one video a call, with its sound, that it writes the
    /// whole prompt itself, what the video model sees, how long a video is, and that it will
    /// not see it.
    static let summary =
        "Make one short video with sound from a text description and show it to the user in the chat. Each call"
        + " makes exactly one video: for several videos, call it once for each. You write the prompt: describe the"
        + " whole video in plain English, with the subject, what moves and how, the setting, the style (realistic"
        + " footage, an animation, a painting), the lighting, the camera's movement, and what is heard: speech in"
        + " quotation marks, music, noises. The video is made from this prompt alone: the video model sees nothing"
        + " else of the conversation and remembers no earlier video, so a changed video needs the whole description"
        + " again. A video is about five seconds long; give seconds only when the user asks for another length."
        + " \(timeTaken) You cannot see or hear the video afterwards."

    /// The tool as it is described to the model.
    static var spec: ToolSpec {
        ToolSpec(name: name, description: summary, parameters: ToolArgument.schema(for: arguments))
    }

    /// What the call is about, for its row in the transcript: the prompt.
    public static func target(of call: ToolCall) -> String? {
        call.arguments[prompt.name]?.stringValue
    }

    /// Checks a call's arguments. The failure names every problem and lists the arguments,
    /// so the model can correct the call.
    static func parse(_ call: ToolCall, limits: ToolLimits) throws(ToolFailure) -> Request {
        var reader = ArgumentReader(
            name: name,
            arguments: arguments,
            usage: ToolArgument.usage(of: name, arguments),
            values: call.arguments
        )
        let prompt = reader.string(prompt)
        if let prompt, prompt.count > limits.videoPromptMaxCharacters {
            reader.reject(
                "\"prompt\" is \(prompt.count) characters long. Describe the video in at most"
                    + " \(limits.videoPromptMaxCharacters)."
            )
        }
        var length: Double?
        if let written = call.arguments[seconds.name], !written.isNull {
            switch Self.seconds(written) {
            case let number? where Self.lengths.contains(number):
                length = number
            case let number?:
                reader.reject("\"seconds\" must be from 1 to 10, but is \(Self.written(number)).")
            case nil:
                reader.reject("\"seconds\" must be a number of seconds, from 1 to 10.")
            }
        }
        let shape = reader.choice(shape).flatMap(VideoShape.init(rawValue:))
        return try reader.finish(prompt.map { Request(prompt: $0, seconds: length, shape: shape) })
    }

    /// The lengths that can be asked for, in seconds.
    static let lengths = VideoLength.minimumSeconds...VideoLength.maximumSeconds

    /// The length a `seconds` argument asks for. A model is loose with how it writes a
    /// number, so `5`, `2.5`, `"5"`, `" 5 "`, `"5 seconds"`, `"5 sec"` and `"5s"` are all
    /// read. `nil` for anything that is not a number of seconds.
    static func seconds(_ written: JSONValue) -> Double? {
        if let number = written.doubleValue { return number.isFinite ? number : nil }
        guard var text = written.stringValue?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        if let unit = ["seconds", "second", "secs", "sec", "s"].first(where: text.hasSuffix) {
            text = text.dropLast(unit.count).trimmingCharacters(in: .whitespaces)
        }
        guard let number = Double(text), number.isFinite else { return nil }
        return number
    }

    /// A number as a person writes it: `12`, `0.5`.
    static func written(_ number: Double) -> String {
        number == number.rounded() && abs(number) < 1e15 ? String(Int(number)) : String(number)
    }

    /// How long a video plays, as the model is told: to a tenth of a second. `1 second`,
    /// `2.5 seconds`, `5 seconds`; a video of 121 frames at 24 a second is 5 seconds.
    static func length(_ seconds: Double) -> String {
        let tenths = (seconds * 10).rounded() / 10
        return tenths == 1 ? "1 second" : "\(written(tenths)) seconds"
    }

    /// What the model is told when the video has been made. It cannot see the video, so it
    /// is told what it may say about it.
    ///
    /// - Parameters:
    ///   - width, height: The size the video was made at.
    ///   - seconds: How long it plays.
    static func madeResult(_ request: Request, width: Int, height: Int, seconds: Double) -> String {
        "One \(request.madeShape.rawValue) video with sound (\(width) by \(height) pixels, \(length(seconds))) was made"
            + " from your prompt and is shown to the user in the chat. You cannot see or hear it: tell the user in a"
            + " sentence what you asked for, and do not describe details you did not ask for. For another video or a"
            + " change, call generate_video again with a full new prompt."
    }

    /// What the model is told when the video could not be made. `reason` is the app's own
    /// explanation, which holds nothing of the conversation.
    static func failedResult(_ reason: String) -> String {
        "No video was made. \(reason) Tell the user so. Do not call generate_video again unless something changed."
    }

    static let notEncodedReason = "The video model's output could not be written as an MP4."

    /// The file name a generated video is kept under. It has no path and says nothing of
    /// the prompt.
    static let fileName = "video.mp4"

    /// The media type of a generated video.
    public static let mediaType = "video/mp4"

    /// The attachment a generated video is kept as, with the tool's result.
    static func attachment(mp4: Data) -> Attachment {
        Attachment(kind: .video, fileName: fileName, data: mp4, mediaType: mediaType, byteCount: mp4.count)
    }
}
