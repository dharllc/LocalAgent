import AppCore
import Foundation

/// Decides whether the engine can show a model images. See docs/spec/models.md, "Image
/// support".
///
/// A model takes images when its files describe a vision model and the engine has an
/// implementation that reads them:
///
/// 1. `config.json` names a `model_type` that the engine library's vision factory
///    implements,
/// 2. and has a vision configuration (`vision_config`, an object that is not empty),
/// 3. and the folder has a processor configuration (`preprocessor_config.json` or
///    `processor_config.json`), or the library makes one up for this kind of model from
///    `config.json`,
/// 4. and the input processor the library builds from it is one that hands the model the
///    whole conversation (`LibraryVisionProcessors`).
///
/// The first three are what the library's vision factory reads before it can load a model
/// (`VLMModelFactory._load` in `mlx-swift-lm`). The fourth is the app's: the library will
/// load a model whose processor builds its prompt from the last message alone, and such a
/// model, used for chat, never sees the system prompt or an earlier turn. It is not loaded
/// as a vision model here. It is a language model if the library has one of its type, and
/// otherwise cannot be used, for a reason `refusal(of:library:)` gives. Only small JSON
/// files are read; no weights are opened.
///
/// The architectures the app implements itself are a list of their own,
/// `inAppArchitecturesTakingImages`, because nothing in the library knows them. A model of
/// one of those takes images when its `config.json` has a vision configuration: the app's
/// own loader builds the tower from it and brings the processor with it.
///
/// This file holds the decision and is free of MLX. What the library implements is asked
/// through `Library`, which `MLXSupport` fills in and tests replace.
public enum ImageSupport {
    /// The architectures the app implements itself that are shown images: those whose
    /// vision tower is ported and has been compared with its reference on the released
    /// weights. Inkling 2's is (`Inkling2VisionTower`), and so is Qwen4-Exp's
    /// (`Qwen4ExpVisionTower`).
    /// Being listed here is all it takes for the catalog to mark a model "Images" and for
    /// the service to hand it the images of a request; the model's own loader must then
    /// make something of the `images` on each `Chat.Message` it is given, as
    /// `Inkling2InputProcessor` and `Qwen4ExpInputProcessor` do.
    static let inAppArchitecturesTakingImages = Qwen4ExpConfiguration.modelTypes.union([
        Inkling2Configuration.modelType
    ])

    /// The architectures the app implements itself.
    static let inAppArchitectures = inAppArchitecturesTakingImages

    /// What is asked of the engine library.
    public struct Library: Sendable {
        /// Whether the library's vision factory implements a `model_type`.
        public var implementsVisionModel: @Sendable (_ modelType: String) async -> Bool
        /// The input processor of the processor configuration the library makes up for a
        /// model of this type whose folder has none, from the model's `config.json`. `nil`
        /// when it makes none up.
        public var reconstructedProcessor: @Sendable (_ modelType: String, _ configJSON: Data) -> String?

        public init(
            implementsVisionModel: @escaping @Sendable (_ modelType: String) async -> Bool,
            reconstructedProcessor: @escaping @Sendable (_ modelType: String, _ configJSON: Data) -> String?
        ) {
            self.implementsVisionModel = implementsVisionModel
            self.reconstructedProcessor = reconstructedProcessor
        }
    }

    /// The names the library's vision factory looks for a processor configuration under,
    /// in the order it looks.
    static let processorFiles = ["preprocessor_config.json", "processor_config.json"]

    /// What the engine makes of a model's files, as far as images go.
    public enum Verdict: Equatable, Sendable {
        /// The engine shows the model images.
        case takesImages
        /// The files do not describe a vision model the engine has. The model is a
        /// language model, if the engine has one of its type.
        case noImages
        /// The files describe a vision model of the library's that the app does not load
        /// as one, because of its input processor. `reason` is a whole sentence for the
        /// picker. The model is a language model if the library has one of its type, and
        /// cannot be used otherwise.
        case notShownImages(reason: String)
    }

    /// Whether the engine can show `model` images.
    public static func takesImages(_ model: ModelDescriptor, library: Library) async -> Bool {
        await verdict(on: model, library: library) == .takesImages
    }

    /// Why the engine does not load `model` as the vision model its files describe, when
    /// the reason is its input processor: a sentence for the picker, which a model that
    /// the engine cannot run as a language model either is listed with. `nil` for a model
    /// that takes images and for one whose files describe no vision model of the engine's.
    public static func refusal(of model: ModelDescriptor, library: Library) async -> String? {
        guard case .notShownImages(let reason) = await verdict(on: model, library: library) else { return nil }
        return reason
    }

    /// The decision, in full.
    public static func verdict(on model: ModelDescriptor, library: Library) async -> Verdict {
        guard let directory = model.directory, let modelType = model.modelType else { return .noImages }
        let config = try? Data(contentsOf: directory.appending(path: "config.json"))
        if inAppArchitectures.contains(modelType) {
            // A checkpoint of such an architecture that has no tower is a language model.
            let hasTower =
                inAppArchitecturesTakingImages.contains(modelType) && config.map(hasVisionConfiguration) == true
                && hasInAppVisionTower(modelType: modelType, directory: directory)
            return hasTower ? .takesImages : .noImages
        }
        guard let config, hasVisionConfiguration(config), await library.implementsVisionModel(modelType)
        else { return .noImages }
        // The processor configuration the library reads: the folder's, under the first of
        // its two names, or else the one the library makes up.
        let file = processorFiles.map { directory.appending(path: $0) }.first { file in
            FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
        }
        let declared: String?
        if let file {
            declared = processorClass(inFile: file)
        } else if let madeUp = library.reconstructedProcessor(modelType, config) {
            declared = madeUp
        } else {
            return .noImages
        }
        return verdict(modelType: modelType, declaredProcessor: declared)
    }

    /// Whether a vision model of the library's is shown images, by the input processor the
    /// library would build for it. Only a processor recorded as rendering the whole
    /// conversation passes (`LibraryVisionProcessors`): one that is recorded as using the
    /// last message alone does not, and neither does one that is not recorded at all,
    /// which is one the pinned library does not have.
    static func verdict(modelType: String, declaredProcessor: String?) -> Verdict {
        guard let name = LibraryVisionProcessors.processor(modelType: modelType, declared: declaredProcessor) else {
            return .notShownImages(
                reason: "Model type \"\(modelType)\" has a processor configuration that names no image processor, "
                    + "so the MLX engine cannot load it as a vision model."
            )
        }
        guard let entry = LibraryVisionProcessors.entry(for: name) else {
            return .notShownImages(
                reason: "Model type \"\(modelType)\" needs the image processor \(name), "
                    + "which the MLX engine does not implement."
            )
        }
        switch entry.conversation {
        case .whole:
            return .takesImages
        case .lastMessageOnly:
            return .notShownImages(
                reason: "Model type \"\(modelType)\" cannot be used for chat: the MLX engine's image processor "
                    + "for it (\(name)) passes on only the last message, without the system prompt or the "
                    + "conversation before it."
            )
        }
    }

    /// The `processor_class` a processor configuration file names, or `nil` when it names
    /// none or cannot be read.
    static func processorClass(inFile file: URL) -> String? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let root = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any]
        return root?["processor_class"] as? String
    }

    /// Whether a checkpoint of an architecture the app implements itself has the vision
    /// tower its loader would build. Each architecture answers for itself from its files,
    /// so that this, the model that is loaded and the memory it is said to take cannot
    /// disagree. Inkling 2 wants the tower described in `config.json` and its tensors in
    /// the weight files (`Inkling2Checkpoint.hasVisionTower`). A Qwen4-Exp conversion can
    /// keep the description and leave the tower's weights out, and is then loaded as a
    /// language model; the weight files' tables of contents say which it is
    /// (`Qwen4ExpCheckpoint.hasVisionTower`).
    static func hasInAppVisionTower(modelType: String, directory: URL) -> Bool {
        (modelType != Inkling2Configuration.modelType || Inkling2Checkpoint.hasVisionTower(in: directory))
            && (!Qwen4ExpConfiguration.modelTypes.contains(modelType)
                || Qwen4ExpCheckpoint.hasVisionTower(in: directory))
    }

    /// Whether a `config.json` has a vision configuration: a `vision_config` object with
    /// something in it. A text model converted from a vision model can keep the key with
    /// nothing under it.
    static func hasVisionConfiguration(_ configJSON: Data) -> Bool {
        let root = try? JSONSerialization.jsonObject(with: configJSON, options: [.json5Allowed]) as? [String: Any]
        guard let vision = root?["vision_config"] as? [String: Any] else { return false }
        return !vision.isEmpty
    }
}
