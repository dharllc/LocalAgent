import Foundation

/// What the engine library's vision input processors make of a conversation: a record of
/// what was read in the library's source, kept as data so that it is read again on every
/// upgrade.
///
/// A vision model of the library's is given its prompt by an input processor, which the
/// library picks by the `processor_class` in the model's processor configuration. The app
/// hands a processor the whole conversation on every turn (the system prompt, every earlier
/// message, the tools). Most processors render all of it through the model's chat template.
/// Three do not: they build the prompt from the text of the last message alone. A model
/// loaded with one of those would answer every message as if it were the first, with no
/// system prompt, and the app would not know. So the app shows images only to a model
/// whose processor is recorded here as carrying the whole conversation (`ImageSupport`).
///
/// **Read from `mlx-swift-lm` 3.32.3** (`Libraries/MLXVLM`): each processor's
/// `prepare(input:)`, the processor registry (`VLMProcessorTypeRegistry`) and the loading
/// rules (`VLMProcessorLoadingRegistry`). A test holds `libraryVersion` to the version in
/// use, so an upgrade fails until this is read again, and another runs every processor
/// here on a conversation, with a tokenizer that records what it is asked, and compares
/// what it does with what is recorded (`LibraryVisionProcessorTests`). None of it has run
/// against a model's weights. See docs/spec/inference.md, "The library's vision processors".
public enum LibraryVisionProcessors {
    /// The library version the entries were read from.
    public static let libraryVersion = "mlx-swift-lm 3.32.3"

    /// What a processor makes the prompt from.
    public enum Conversation: Equatable, Sendable {
        /// Every message, rendered by the model's chat template, with the request's tools:
        /// the system prompt, the history and the tool definitions all reach the model.
        case whole
        /// The text of the last message alone, tokenized as it is. The system prompt, every
        /// earlier message and the tools are dropped, and no chat template is applied.
        case lastMessageOnly
    }

    /// When a processor's output carries an attention mask. The library's chat session
    /// rebuilds its prompt cache on every turn whose input has one
    /// (docs/spec/inference.md, "The library's vision processors").
    public enum AttentionMask: Equatable, Sendable {
        /// On every input, a conversation in words included.
        case always
        /// Only when the conversation holds an image or a video. A conversation in words
        /// has none, and continues the prompt cache as with a language model.
        case withMediaOnly
    }

    /// How many images a processor takes in one input, which for a chat is the whole
    /// conversation.
    public enum ImageLimit: Equatable, Sendable {
        case any
        /// More than one is refused (`VLMError.singleImageAllowed`).
        case one
        /// Exactly one: an input with no image is refused too (`VLMError.imageRequired`).
        case exactlyOne
    }

    public struct Entry: Equatable, Sendable {
        /// The processor's name in the library's registry, which is what a model's
        /// processor configuration names as `processor_class`.
        public var processor: String
        /// The `model_type`s whose model the library defines beside this processor, or
        /// gives this processor whatever their files name.
        public var modelTypes: [String]
        public var conversation: Conversation
        public var attentionMask: AttentionMask
        public var images: ImageLimit
        /// What else was read, in a sentence.
        public var note: String
    }

    /// Every processor in the library's registry, in the registry's order.
    public static let entries: [Entry] = [
        Entry(
            processor: "PaliGemmaProcessor",
            modelTypes: ["paligemma"],
            conversation: .lastMessageOnly,
            attentionMask: .always,
            images: .exactlyOne,
            note: "The prompt is the image placeholders, the start token, the last message and a line feed. "
                + "The source says so: \"this doesn't have a chat template so just use the last message\"."
        ),
        Entry(
            processor: "Qwen2VLProcessor",
            modelTypes: ["qwen2_vl"],
            conversation: .whole,
            attentionMask: .withMediaOnly,
            images: .any,
            note: "Takes video too."
        ),
        Entry(
            processor: "Qwen2_5_VLProcessor",
            modelTypes: ["qwen2_5_vl"],
            conversation: .whole,
            attentionMask: .withMediaOnly,
            images: .any,
            note: "Its model is the one that can divide a prepared prompt (PreparedInputSplitting), "
                + "so a turn that adds an image can continue the prompt cache."
        ),
        Entry(
            processor: "Qwen3VLProcessor",
            modelTypes: ["qwen3_vl"],
            conversation: .whole,
            attentionMask: .withMediaOnly,
            images: .any,
            note: "Also what the library makes up for qwen3_5 and qwen3_5_moe when the folder has no "
                + "processor configuration."
        ),
        Entry(
            processor: "Idefics3Processor",
            modelTypes: ["idefics3"],
            conversation: .lastMessageOnly,
            attentionMask: .always,
            images: .one,
            note: "The last message is tokenized as it is, and with an image one image token, of a fixed "
                + "number, is put in the middle of its tokens."
        ),
        Entry(
            processor: "Gemma3Processor",
            modelTypes: ["gemma3"],
            conversation: .whole,
            attentionMask: .always,
            images: .any,
            note: "Every image is scaled to the one size the model takes."
        ),
        Entry(
            processor: "Gemma4Processor",
            modelTypes: ["gemma4"],
            conversation: .whole,
            attentionMask: .always,
            images: .any,
            note: "Takes video too. A system message is handed to the template as text, the others as parts."
        ),
        Entry(
            processor: "Gemma4UnifiedProcessor",
            modelTypes: ["gemma4_unified"],
            conversation: .whole,
            attentionMask: .always,
            images: .any,
            note: "The library builds it for gemma4_unified whatever the processor configuration names."
        ),
        Entry(
            processor: "SmolVLMProcessor",
            modelTypes: ["smolvlm"],
            conversation: .whole,
            attentionMask: .always,
            images: .one,
            note: "With an image the rendered prompt is turned back into text and tokenized again. "
                + "Takes one video in place of the image."
        ),
        Entry(
            processor: "FastVLMProcessor",
            modelTypes: ["fastvlm", "llava_qwen2"],
            conversation: .whole,
            attentionMask: .always,
            images: .one,
            note: "A system message with no text is left out. With an image the rendered prompt is turned "
                + "back into text and tokenized again in pieces."
        ),
        Entry(
            processor: "PixtralProcessor",
            modelTypes: ["pixtral"],
            conversation: .lastMessageOnly,
            attentionMask: .always,
            images: .one,
            note: "The last message is tokenized as it is, and an image's tokens are put before it."
        ),
        Entry(
            processor: "Mistral3Processor",
            modelTypes: ["mistral3"],
            conversation: .whole,
            attentionMask: .always,
            images: .one,
            note: "The library builds it for mistral3 whatever the processor configuration names. With an "
                + "image the rendered prompt is turned back into text and tokenized again in pieces."
        ),
        Entry(
            processor: "Lfm2VlProcessor",
            modelTypes: ["lfm2_vl", "lfm2-vl"],
            conversation: .whole,
            attentionMask: .withMediaOnly,
            images: .any,
            note: "A large image is cut into tiles."
        ),
        Entry(
            processor: "Glm46VProcessor",
            modelTypes: ["glm_ocr"],
            conversation: .whole,
            attentionMask: .withMediaOnly,
            images: .any,
            note: "Writes a message's text before its images, where the others write the images first."
        ),
        Entry(
            processor: "MuseGlimmerProcessor",
            modelTypes: ["muse_glimmer"],
            conversation: .whole,
            attentionMask: .always,
            images: .any,
            note: "Refuses video."
        ),
    ]

    /// The processor the library builds for a `model_type` whatever the model's processor
    /// configuration names (`ModelTypeProcessorResolver` in `VLMProcessorLoadingRegistry`).
    public static let forcedByModelType = [
        "mistral3": "Mistral3Processor",
        "gemma4_unified": "Gemma4UnifiedProcessor",
    ]

    /// The vision `model_type`s for which the library has no processor of their own: the
    /// class is whatever the folder's processor configuration names (for the two Qwen3.5
    /// types, `Qwen3VLProcessor` when there is no such file).
    public static let modelTypesWithoutAProcessorOfTheirOwn = ["qwen3_vl_moe", "qwen3_5", "qwen3_5_moe"]

    /// What is recorded of a processor, or `nil` for a name the library does not have.
    public static func entry(for processor: String) -> Entry? {
        entries.first { $0.processor == processor }
    }

    /// The processor the library builds for a model, as `resolveProcessorConfiguration`
    /// decides it: the one forced for the model's type, or else the one its processor
    /// configuration names. `nil` when neither says.
    ///
    /// - Parameter declared: The `processor_class` of the processor configuration the
    ///   library reads: the folder's file, or the one the library makes up when the folder
    ///   has none.
    public static func processor(modelType: String, declared: String?) -> String? {
        forcedByModelType[modelType] ?? declared
    }
}
