import AppCore
import Foundation
import MLX
import MLXLLM
import MLXLMCommon

/// Loads an Inkling 2 model (`Inkling2Model`) from its folder.
///
/// The library does not know the architecture, but its loader does everything else that is
/// needed: it reads the weights, packs the layers the checkpoint stores packed, builds the
/// tokenizer and the chat template. So the model is loaded by a factory of the library's
/// own that knows this one model type, as `YarnLlamaFallback` does. The library's shared
/// registry is not touched.
///
/// What that factory cannot give the model is a way in for images: it prepares every
/// request as text. A checkpoint with a vision tower is therefore given a processor of the
/// app's (`Inkling2InputProcessor`) in the factory's place.
///
/// Every checkpoint's processor also takes a request's tools out of the template context,
/// where the engine carries them round the library's reading of the reply, and hands them
/// to the chat template (`Inkling2ToolRouting`, `Inkling2ToolRoute`).
///
/// **No network.** Everything is read from the folder.
enum Inkling2Loader {
    /// Whether the model in `directory` is one this loader exists for.
    static func applies(to directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: directory.appending(path: "config.json")),
            let base = try? JSONDecoder.json5().decode(BaseConfiguration.self, from: data)
        else { return false }
        return base.modelType == Inkling2Configuration.modelType
    }

    /// A factory that knows one model type, for the checkpoint in `directory`.
    ///
    /// The model is built with a vision tower only when the checkpoint has one: when
    /// `config.json` describes it and the weight files hold its tensors
    /// (`Inkling2Checkpoint.hasVisionTower`, which the memory figure and `ImageSupport`
    /// ask too). The factory hands the model's creator `config.json` alone, so what the
    /// weight files hold is looked up here.
    static func factory(for directory: URL) -> LLMModelFactory {
        let hasVisionTowerTensors = Inkling2Checkpoint.holdsVisionTowerTensors(in: directory)
        return LLMModelFactory(
            typeRegistry: ModelTypeRegistry(creators: [
                Inkling2Configuration.modelType: { data in
                    Inkling2Model(
                        try Inkling2Configuration(configJSON: data, hasVisionTowerTensors: hasVisionTowerTensors)
                    )
                }
            ]),
            modelRegistry: LLMRegistry.shared
        )
    }

    /// Loads the model, and for one with a vision tower lets images in.
    ///
    /// **A check at load.** The chat template marks an image with a token it names as text,
    /// the processor's settings say which, and the model is told the token by number. A
    /// checkpoint in which the three do not agree, or whose image blocks are not the size
    /// its tower takes, would run and see something other than the image, so it is refused.
    static func loadContainer(
        from directory: URL,
        using tokenizerLoader: any TokenizerLoader
    ) async throws -> ModelContainer {
        var context = try await factory(for: directory).load(from: directory, using: tokenizerLoader)
        if let model = context.model as? Inkling2Model, let vision = model.configuration.vision {
            let settings = try Inkling2ImageSettings(
                processorConfigJSON: try? Data(contentsOf: directory.appending(path: "processor_config.json"))
            )
            guard settings.blockHeight == vision.blockSize, settings.blockWidth == vision.blockSize else {
                throw Inkling2ConfigurationError.invalid(
                    "the image processor's blocks are not the vision tower's \(vision.blockSize) pixels"
                )
            }
            guard context.tokenizer.convertTokenToId(settings.imageToken) == model.configuration.imageTokenID else {
                throw Inkling2ConfigurationError.invalid("the image token is not the one the model is told")
            }
            context.processor = Inkling2InputProcessor(
                text: context.processor,
                tokenizer: context.tokenizer,
                settings: settings,
                imageTokenID: model.configuration.imageTokenID
            )
        }
        context.processor = Inkling2ToolRouting(wrapped: context.processor)
        return ModelContainer(context: context)
    }
}

/// Hands the chat template the tools the engine carried round the library's reading of the
/// reply (`Inkling2ToolRoute`), then prepares the request as `wrapped` does. A request that
/// carries none, as a count of a prompt's tokens does, is prepared as it is.
struct Inkling2ToolRouting: UserInputProcessor {
    let wrapped: any UserInputProcessor

    func prepare(input: UserInput) async throws -> LMInput {
        var input = input
        let (tools, context) = Inkling2ToolRoute.split(input.additionalContext)
        if let tools { input.tools = tools }
        input.additionalContext = context
        return try await wrapped.prepare(input: input)
    }
}

/// Prepares a request for an Inkling 2 model that takes images.
///
/// A request without images is prepared by the library's own processor for language models,
/// unchanged. One with images is rendered through the same chat template, which writes one
/// placeholder token where each image goes; the placeholder is then repeated for every
/// token its image takes, and the images' pixels travel beside the tokens to
/// `Inkling2Model.prepare`, where the vision tower runs.
///
/// Images are read in memory (`Inkling2ImageReader`), from whatever the library's
/// `UserInput.Image` holds. Nothing is written to disk. An image is not resized to the
/// request's `processing.resize`, which the library's chat session sets to 512 by 512 for
/// every model: this model takes an image at its own size, in as many tokens as that needs,
/// and only one with a side longer than 2,048 pixels is reduced (`Inkling2ImageSettings`).
struct Inkling2InputProcessor: UserInputProcessor {
    /// The library's processor: the chat template and nothing else.
    let text: any UserInputProcessor
    let tokenizer: any Tokenizer
    let settings: Inkling2ImageSettings
    let imageTokenID: Int
    var messageGenerator = Inkling2MessageGenerator()

    func prepare(input: UserInput) async throws -> LMInput {
        guard !input.images.isEmpty else { return try await text.prepare(input: input) }
        let tokens = try tokenizer.applyChatTemplate(
            messages: messageGenerator.generate(from: input),
            tools: input.tools,
            additionalContext: input.additionalContext
        )
        let images = try input.images.map { settings.prepare(try Self.raster(of: $0)) }
        let expanded = try Inkling2ImageTokens.expanded(
            tokens,
            placeholder: imageTokenID,
            counts: images.map(\.tokenCount)
        )
        let pixels = MLXArray(
            images.flatMap(\.values),
            [images.reduce(0) { $0 + $1.tokenCount }, settings.blockHeight, settings.blockWidth, 3]
        )
        return LMInput(
            text: .init(tokens: MLXArray(expanded)),
            image: .init(pixels: pixels, frames: images.map { THW(1, $0.rows, $0.cols) })
        )
    }

    /// The pixels of an image of a request, whichever way the request holds it.
    static func raster(of image: UserInput.Image) throws -> Inkling2Raster {
        switch image.source {
        case .url(let url): try Inkling2ImageReader.raster(contentsOf: url)
        case .ciImage(let image): try Inkling2ImageReader.raster(of: image)
        case .array: try Inkling2ImageReader.raster(of: try image.asCIImage())
        }
    }
}

/// Hands the model's chat template a message as the fields it renders.
///
/// An earlier reply is taken apart into thinking, answer and tool calls: see
/// `Inkling2Reply`. A message with images is given as a list of parts, the images first and
/// then the text, which is how the reference lays one out (`LIST_WITH_IMAGE_FIRST` in
/// `mlx-vlm`, which oMLX registers for this model); the template writes a part of its own
/// for each. Every other message is passed as it is.
struct Inkling2MessageGenerator: MessageGenerator {
    func generate(message: MLXLMCommon.Chat.Message) -> MLXLMCommon.Message {
        var dictionary = DefaultMessageGenerator().generate(message: message)
        // The template takes images in what a user says and in what a tool returns.
        if !message.images.isEmpty, message.role == .user || message.role == .tool {
            dictionary["content"] = Self.parts(of: message)
        }
        guard message.role == .assistant else { return dictionary }
        let reply = Inkling2Reply(parsing: message.content)
        dictionary["content"] = reply.text
        if !reply.reasoning.isEmpty {
            dictionary["reasoning_content"] = reply.reasoning
        }
        // Calls read out of the reply's own text come before any that came with it.
        let written = reply.toolCalls.map { call -> [String: any Sendable] in
            [
                "type": "function",
                "function": [
                    "name": call.name,
                    "arguments": call.arguments.mapValues(Self.templateValue),
                ] as [String: any Sendable],
            ]
        }
        let given = dictionary["tool_calls"] as? [[String: any Sendable]] ?? []
        if !written.isEmpty || !given.isEmpty {
            dictionary["tool_calls"] = written + given
        }
        return dictionary
    }

    /// A message's images and then its text, as the parts a chat template is given. An
    /// image that has a name is preceded by the name in square brackets, as the library's
    /// own vision models write it, unless the name holds a character that image
    /// placeholders are made of.
    static func parts(of message: MLXLMCommon.Chat.Message) -> [[String: String]] {
        var parts: [[String: String]] = []
        for image in message.images {
            if let label = image.label, !label.contains(where: { "<>|[]".contains($0) }) {
                parts.append(["type": "text", "text": "[\(label)]"])
            }
            parts.append(["type": "image"])
        }
        return parts + [["type": "text", "text": message.content]]
    }

    /// A JSON value as the template engine takes it.
    private static func templateValue(_ value: AppCore.JSONValue) -> any Sendable {
        switch value {
        case .null: NSNull()
        case .bool(let value): value
        case .int(let value): value
        case .double(let value): value
        case .string(let value): value
        case .array(let values): values.map(templateValue)
        case .object(let members): members.mapValues(templateValue)
        }
    }
}
