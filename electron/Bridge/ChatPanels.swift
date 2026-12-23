import AgentTools
import AppCore
import AppKit
import Foundation
import Inference

// What the chat window shows beside the transcript, as data for the renderer: the chat's
// skills, its inspector, its generation settings, and the pictures the image tool and the
// videos the video tool made. Every label comes from the chat's view models, so the renderer
// rewords nothing. Nothing here is saved, logged or written to a file.

extension ElectronChatWindow {
    // MARK: Skills

    /// The skills in the message box's Tools menu. `nil` for a chat that shows nothing of
    /// skills: a plain chat, or a copy of the app without a skills folder.
    func skills(_ chat: ChatViewModel) -> Object? {
        guard chat.showsSkills else { return nil }
        var state: Object = [
            "label": chat.skillsLabel,
            "rows": chat.skillRows.map { skill -> Object in
                [
                    "name": skill.name, "used": skill.wasUsed,
                    // The menu's second line.
                    "detail": skill.wasUsed ? "Used in this chat · \(skill.description)" : skill.description,
                ]
            },
        ]
        state["notice"] = chat.skillsNotice
        return state
    }

    // MARK: Inspector

    /// Everything the inspector shows. `nil` for a plain chat, which has none.
    func inspector(_ chat: ChatViewModel) -> Object? {
        guard chat.isToolChat else { return nil }
        let tools = chat.tools
        return [
            "changedFiles": tools.changedFiles.map { file -> Object in
                var row: Object = [
                    "path": file.path, "name": tools.name(of: file), "change": file.change.rawValue,
                    "label": tools.changeLabel(for: file), "help": "Show \(file.path) in the Finder",
                ]
                row["folder"] = tools.folder(of: file)
                return row
            },
            "changedEmpty": "No files changed since this chat was opened.",
            "changedNote": "Files written or edited by the tools. What a command changed is not known.",
        ]
    }

    // MARK: Generation settings

    /// Everything the chat settings popover shows: this chat's system prompt and settings,
    /// each with the value in effect and where it comes from.
    func chatSettings(_ chat: ChatViewModel) -> Object {
        let prompt = chat.systemPromptEditor
        let editor = chat.settingsEditor
        return [
            "systemPrompt": [
                "text": prompt.text, "placeholder": prompt.placeholder, "off": prompt.isOff,
                "canTurnOff": prompt.canTurnOff, "overridden": prompt.isOverridden, "status": prompt.status,
                "offLabel": SystemPromptEditor.noPrompt,
            ] as Object,
            "settings": GenerationSettingsEditor.exposed.map { Self.settingRow($0, editor) },
            "canResetAll": chat.hasChatSettings,
        ]
    }

    private static func settingRow(_ setting: GenerationSetting, _ editor: GenerationSettingsEditor) -> Object {
        var row: Object = [
            "id": setting.rawValue, "title": GenerationSettingsEditor.title(for: setting),
            "valueLabel": editor.valueLabel(for: setting), "sourceLabel": editor.sourceLabel(for: setting),
            "overridden": editor.isOverridden(setting), "help": GenerationSettingsEditor.help(for: setting),
        ]
        func slider(_ value: Double, _ range: ClosedRange<Double>) {
            row["value"] = value
            row["min"] = range.lowerBound
            row["max"] = range.upperBound
            row["step"] = 0.01
        }
        switch setting {
        case .temperature:
            row["control"] = "slider"
            slider(editor.temperature, GenerationSettingsLimits.temperature)
        case .topP:
            row["control"] = "slider"
            // The slider runs from 0; the editor keeps the value just above it.
            slider(editor.topP, 0...GenerationSettingsLimits.topP.upperBound)
        case .repetitionPenalty:
            row["control"] = "optionalSlider"
            row["on"] = editor.isRepetitionPenaltyOn
            row["canTurnOn"] = true
            slider(editor.repetitionPenalty, GenerationSettingsLimits.repetitionPenalty)
        case .maxTokens:
            row["control"] = "optionalInteger"
            row["on"] = editor.isMaxTokensOn
            row["canTurnOn"] = true
            row["unit"] = "tokens"
            row["value"] = editor.maxTokens
            row["min"] = GenerationSettingsLimits.minimumMaxTokens
        case .contextWindow:
            row["control"] = "optionalInteger"
            row["on"] = editor.isContextWindowOn
            row["canTurnOn"] = editor.canLimitContextWindow
            row["unit"] = "tokens"
            row["value"] = editor.contextWindow
            row["min"] = editor.contextWindowRange.lowerBound
            // A model that states no maximum has no upper bound.
            if editor.contextMaximum != nil { row["max"] = editor.contextWindowRange.upperBound }
        case .seed:
            row["control"] = "optionalSeed"
            row["on"] = editor.isSeedOn
            row["canTurnOn"] = true
            // A seed is 64 bits wide, which a JavaScript number cannot hold.
            row["value"] = String(editor.seed)
        case .topK:
            // Not a user setting (`GenerationSettingsEditor.exposed`).
            break
        }
        return row
    }

    /// One change made in the settings panel: a value, a checkbox, or a reset. A value the
    /// editor does not accept (out of range, not a number) is kept in range by the editor
    /// itself.
    func changeSetting(_ args: [String: Any], in chat: ChatViewModel) throws {
        guard let name = args["setting"] as? String, let setting = GenerationSetting(rawValue: name),
            GenerationSettingsEditor.exposed.contains(setting)
        else { throw ChatBridgeError.badArguments }
        var editor = chat.settingsEditor
        if args["reset"] as? Bool == true {
            editor.reset(setting)
            chat.settingsEditor = editor
            return
        }
        if let on = args["on"] as? Bool {
            switch setting {
            case .repetitionPenalty: editor.isRepetitionPenaltyOn = on
            case .maxTokens: editor.isMaxTokensOn = on
            case .contextWindow: editor.isContextWindowOn = on
            case .seed: editor.isSeedOn = on
            case .temperature, .topP, .topK: throw ChatBridgeError.badArguments
            }
        }
        if let value = args["value"] {
            switch setting {
            case .temperature: editor.temperature = try Self.decimal(value)
            case .topP: editor.topP = try Self.decimal(value)
            case .repetitionPenalty: editor.repetitionPenalty = try Self.decimal(value)
            case .maxTokens: editor.maxTokens = try Self.integer(value)
            case .contextWindow: editor.contextWindow = try Self.integer(value)
            case .seed:
                guard let text = value as? String, let seed = UInt64(text) else { throw ChatBridgeError.badArguments }
                editor.seed = seed
            case .topK: throw ChatBridgeError.badArguments
            }
        }
        chat.settingsEditor = editor
    }

    /// One change to the chat's own system prompt: its text, "No system prompt", or a reset.
    func changeSystemPrompt(_ args: [String: Any], in chat: ChatViewModel) throws {
        var editor = chat.systemPromptEditor
        if args["reset"] as? Bool == true {
            editor.reset()
        } else if let text = args["text"] as? String {
            editor.text = text
        } else if let off = args["off"] as? Bool {
            editor.isOff = off
        } else {
            throw ChatBridgeError.badArguments
        }
        chat.systemPromptEditor = editor
    }

    private static func decimal(_ value: Any) throws -> Double {
        // JSON has one kind of number, and a whole one arrives as an integer.
        // A JSON true or false is a number to Foundation as well; it is not one here.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.doubleValue.isFinite
        else { throw ChatBridgeError.badArguments }
        return number.doubleValue
    }

    private static func integer(_ value: Any) throws -> Int {
        let number = try decimal(value)
        guard let whole = Int(exactly: number.rounded()) else { throw ChatBridgeError.badArguments }
        return whole
    }

    // MARK: Generated images

    /// The longer side of the picture a tool row carries in the snapshot. The picture
    /// itself is a megabyte or two and is asked for once, when its row is drawn
    /// (`toolImage`); this stands in for it until then.
    static let rowPictureSide = 192

    /// The pictures of a tool call's row (`ToolCallViewModel.images`): what to show at
    /// once, and the size to lay the row out at before the picture itself arrives. A picture
    /// the user hid (`setImageHidden`) is drawn as a gray box of that size, so its row
    /// carries no small picture of it.
    func pictures(of call: ToolCallViewModel) -> [Object] {
        call.images.map { image in
            var row: Object = [
                "id": image.id.uuidString, "label": ToolCallViewModel.pictureLabel, "hidden": image.isHidden,
            ]
            if let size = pictureSize(of: image) {
                row["width"] = size.width
                row["height"] = size.height
            }
            if !image.isHidden { row["thumbnail"] = smallPicture(of: image) }
            return row
        }
    }

    /// A generated image of this window's chat, in full, for the row that shows it. The
    /// bytes go to this window's renderer and nowhere else: no file is written for them,
    /// in either privacy mode.
    func toolImage(_ id: UUID) throws -> Object {
        guard let image = generatedImage(id), let bytes = image.data else { throw ChatBridgeError.badArguments }
        var picture: Object = [
            "id": id.uuidString, "label": ToolCallViewModel.pictureLabel,
            "image": "data:image/png;base64," + bytes.base64EncodedString(),
        ]
        if let size = pictureSize(of: image) {
            picture["width"] = size.width
            picture["height"] = size.height
        }
        return picture
    }

    /// The image a tool call of this window's chat made. An identifier from anywhere else
    /// finds nothing.
    func generatedImage(_ id: UUID) -> Attachment? {
        for message in target.chat.messages {
            for call in message.toolCalls {
                if let image = call.images.first(where: { $0.id == id }) { return image }
            }
        }
        return nil
    }

    // MARK: Generated videos

    /// The videos of a tool call's row (`ToolCallViewModel.videos`): their size and length,
    /// to lay the row out at before the video itself is asked for (`toolVideo`). The bytes
    /// are never in the snapshot. A video the user hid (`setImageHidden`) is drawn as a gray
    /// box of that size.
    func videos(of call: ToolCallViewModel) -> [Object] {
        call.videos.map { video in
            var row: Object = [
                "id": video.id.uuidString, "label": ToolCallViewModel.videoLabel, "hidden": video.isHidden,
            ]
            if let facts = facts(of: video) {
                row["width"] = facts.width
                row["height"] = facts.height
                row["seconds"] = facts.seconds
            }
            return row
        }
    }

    /// A generated video of this window's chat, in full, for the row that plays it: the MP4
    /// as a data address, with its size and length. The bytes go to this window's renderer
    /// and nowhere else: no file is written for them, in either privacy mode.
    func toolVideo(_ id: UUID) throws -> Object {
        guard let video = generatedVideo(id), let bytes = video.data else { throw ChatBridgeError.badArguments }
        var answer: Object = [
            "id": id.uuidString, "label": ToolCallViewModel.videoLabel,
            "video": "data:\(VideoTool.mediaType);base64," + bytes.base64EncodedString(),
        ]
        if let facts = facts(of: video) {
            answer["width"] = facts.width
            answer["height"] = facts.height
            answer["seconds"] = facts.seconds
        }
        return answer
    }

    /// The video a tool call of this window's chat made. An identifier from anywhere else
    /// finds nothing.
    func generatedVideo(_ id: UUID) -> Attachment? {
        for message in target.chat.messages {
            for call in message.toolCalls {
                if let video = call.videos.first(where: { $0.id == id }) { return video }
            }
        }
        return nil
    }

    /// What a generated video is, read once from its MP4's boxes (`MP4Encoder.facts(of:)`).
    private func facts(of video: Attachment) -> MP4Facts? {
        if let known = videoFacts[video.id] { return known }
        guard let data = video.data, let facts = MP4Encoder.facts(of: data) else { return nil }
        videoFacts[video.id] = facts
        return facts
    }

    private func pictureSize(of image: Attachment) -> (width: Int, height: Int)? {
        if let known = pictureSizes[image.id] { return known }
        guard let data = image.data,
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        pictureSizes[image.id] = (width, height)
        return (width, height)
    }

    private func smallPicture(of image: Attachment) -> String? {
        let key = image.id as NSUUID
        if let cached = thumbnails.object(forKey: key) { return cached as String }
        guard let data = image.data,
            let small = ImageNormalizer.image(from: data, maxSide: Self.rowPictureSide),
            let jpeg = NSBitmapImageRep(cgImage: small).representation(
                using: .jpeg,
                properties: [.compressionFactor: 0.7]
            )
        else { return nil }
        let url = "data:image/jpeg;base64," + jpeg.base64EncodedString()
        thumbnails.setObject(url as NSString, forKey: key, cost: url.utf8.count)
        return url
    }
}
