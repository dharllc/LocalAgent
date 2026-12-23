import AppCore
import Foundation
import Synchronization
import Testing

@testable import Inference

/// Which models the engine can show images, decided from made-up model folders: the rule
/// (`ImageSupport`) with a library that answers as a test says, and then with the real
/// library's own registries (`MLXSupport.takesImages`). No weights are involved.
/// See docs/spec/models.md, "Image support".
@Suite struct ImageSupportTests {
    /// A scratch folder for one model's files, removed when released.
    final class ModelFolder: Sendable {
        let url: URL

        init(config: String?, files: [String: String] = [:]) throws {
            url = FileManager.default.temporaryDirectory
                .appending(path: "image-support-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var all = files
            all["config.json"] = config
            for (name, text) in all {
                try Data(text.utf8).write(to: url.appending(path: name))
            }
        }

        deinit {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// What the library was asked, and what it answers.
    final class Asked: Sendable {
        let types = Mutex<[String]>([])
        let reconstructions = Mutex<[String]>([])
    }

    func library(
        implementing types: Set<String> = ["vision_type"],
        reconstructing: Set<String> = [],
        asked: Asked = Asked()
    ) -> ImageSupport.Library {
        ImageSupport.Library(
            implementsVisionModel: { type in
                asked.types.withLock { $0.append(type) }
                return types.contains(type)
            },
            reconstructedProcessor: { type, config in
                asked.reconstructions.withLock { $0.append(type) }
                return reconstructing.contains(type) && !config.isEmpty ? "Qwen3VLProcessor" : nil
            }
        )
    }

    func model(_ type: String?, in folder: ModelFolder?) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/\(type ?? "none")", revision: "r1"),
            directory: folder?.url,
            format: .mlx,
            availability: .available,
            hasChatTemplate: true,
            modelType: type
        )
    }

    static func config(_ type: String, vision: String? = #"{"hidden_size": 1152, "patch_size": 14}"#) -> String {
        let visionPart = vision.map { #", "vision_config": \#($0)"# } ?? ""
        return #"{"model_type": "\#(type)", "text_config": {"hidden_size": 2048}\#(visionPart)}"#
    }

    /// A processor configuration that names a processor the library has, and which hands
    /// the model the whole conversation.
    static let processor = ["preprocessor_config.json": #"{"processor_class": "Qwen2VLProcessor"}"#]

    // MARK: The rule

    @Test func aVisionModelTakesImages() async throws {
        let asked = Asked()
        let folder = try ModelFolder(config: Self.config("vision_type"), files: Self.processor)

        #expect(await ImageSupport.takesImages(model("vision_type", in: folder), library: library(asked: asked)))
        #expect(asked.types.withLock { $0 } == ["vision_type"])
        #expect(asked.reconstructions.withLock { $0 }.isEmpty, "A processor file is there, so nothing is made up")
    }

    @Test func theProcessorConfigurationMayHaveEitherName() async throws {
        let other = try ModelFolder(
            config: Self.config("vision_type"),
            files: ["processor_config.json": #"{"processor_class": "Qwen2VLProcessor"}"#]
        )
        #expect(await ImageSupport.takesImages(model("vision_type", in: other), library: library()))
        #expect(ImageSupport.processorFiles == ["preprocessor_config.json", "processor_config.json"])
    }

    // MARK: The input processor

    /// A folder of a vision model of `type` whose processor configuration is `processor`.
    func folder(_ type: String, processorFile: String, named name: String = "preprocessor_config.json") throws
        -> ModelFolder
    {
        try ModelFolder(config: Self.config(type), files: [name: processorFile])
    }

    func verdict(_ type: String, processorFile: String) async throws -> ImageSupport.Verdict {
        let folder = try folder(type, processorFile: processorFile)
        return await ImageSupport.verdict(on: model(type, in: folder), library: library(implementing: [type]))
    }

    /// The decision rule: a vision model of the library's is shown images only when the
    /// input processor the library builds for it hands the model the whole conversation.
    /// One whose processor uses the last message alone is not loaded as a vision model,
    /// and the reason says why.
    @Test(arguments: LibraryVisionProcessors.entries)
    func aModelIsShownImagesOnlyWhenItsProcessorCarriesTheConversation(
        entry: LibraryVisionProcessors.Entry
    ) async throws {
        let type = try #require(entry.modelTypes.first)
        let folder = try folder(type, processorFile: #"{"processor_class": "\#(entry.processor)"}"#)
        let model = model(type, in: folder)
        let library = library(implementing: Set(entry.modelTypes))

        let verdict = await ImageSupport.verdict(on: model, library: library)
        let refusal = await ImageSupport.refusal(of: model, library: library)

        switch entry.conversation {
        case .whole:
            #expect(verdict == .takesImages)
            #expect(refusal == nil)
            #expect(await ImageSupport.takesImages(model, library: library))
        case .lastMessageOnly:
            #expect(
                verdict
                    == .notShownImages(
                        reason: "Model type \"\(type)\" cannot be used for chat: the MLX engine's image processor "
                            + "for it (\(entry.processor)) passes on only the last message, without the system "
                            + "prompt or the conversation before it."
                    )
            )
            #expect(refusal?.contains(entry.processor) == true)
            #expect(await ImageSupport.takesImages(model, library: library) == false)
        }
    }

    /// The three processors that cannot carry a conversation, by name: a change to this
    /// list is a change to which models the app will load.
    @Test func threeProcessorsUseTheLastMessageAlone() {
        let lastMessageOnly = LibraryVisionProcessors.entries.filter { $0.conversation == .lastMessageOnly }
        #expect(lastMessageOnly.map(\.processor) == ["PaliGemmaProcessor", "Idefics3Processor", "PixtralProcessor"])
        #expect(lastMessageOnly.flatMap(\.modelTypes) == ["paligemma", "idefics3", "pixtral"])
        #expect(LibraryVisionProcessors.entry(for: "PixtralProcessor")?.images == .one)
        #expect(LibraryVisionProcessors.entry(for: "PaliGemmaProcessor")?.images == .exactlyOne)
        #expect(LibraryVisionProcessors.entry(for: "NoSuchProcessor") == nil)
        #expect(LibraryVisionProcessors.entries.allSatisfy { !$0.note.isEmpty && !$0.modelTypes.isEmpty })
    }

    /// The processor is the one the library would build: the class the file names, unless
    /// the library forces one for the model's type.
    @Test func theProcessorIsTheOneTheLibraryWouldBuild() async throws {
        // The model type alone does not decide: a type recorded beside a processor that
        // carries the conversation, with a file that names one that does not.
        guard
            case .notShownImages(let reason) = try await verdict(
                "smolvlm",
                processorFile: #"{"processor_class": "Idefics3Processor"}"#
            )
        else {
            Issue.record("A model whose file names Idefics3Processor is not shown images")
            return
        }
        #expect(reason.contains("smolvlm") && reason.contains("Idefics3Processor"))
        // And the other way round.
        #expect(
            try await verdict("pixtral", processorFile: #"{"processor_class": "Mistral3Processor"}"#) == .takesImages
        )

        // For these two types the library builds its own processor whatever the file says.
        #expect(
            LibraryVisionProcessors.forcedByModelType == [
                "mistral3": "Mistral3Processor", "gemma4_unified": "Gemma4UnifiedProcessor",
            ]
        )
        #expect(
            try await verdict("mistral3", processorFile: #"{"processor_class": "PixtralProcessor"}"#) == .takesImages
        )
        #expect(try await verdict("gemma4_unified", processorFile: "{}") == .takesImages)
        #expect(LibraryVisionProcessors.processor(modelType: "mistral3", declared: nil) == "Mistral3Processor")
        #expect(
            LibraryVisionProcessors.processor(modelType: "gemma3", declared: "Gemma3Processor") == "Gemma3Processor"
        )
        #expect(LibraryVisionProcessors.processor(modelType: "gemma3", declared: nil) == nil)

        // The first of the two file names wins, as in the library.
        let both = try ModelFolder(
            config: Self.config("vision_type"),
            files: [
                "preprocessor_config.json": #"{"processor_class": "PixtralProcessor"}"#,
                "processor_config.json": #"{"processor_class": "Qwen2VLProcessor"}"#,
            ]
        )
        #expect(await ImageSupport.takesImages(model("vision_type", in: both), library: library()) == false)
        let second = try folder(
            "vision_type",
            processorFile: #"{"processor_class": "Qwen2VLProcessor", /* a comment */ }"#,
            named: "processor_config.json"
        )
        #expect(await ImageSupport.takesImages(model("vision_type", in: second), library: library()))
    }

    /// A processor the library does not have, and a configuration that names none: the
    /// library could not load such a model as a vision model, so it is not one here.
    @Test func aProcessorTheLibraryLacksOrDoesNotNameIsNotShownImages() async throws {
        #expect(
            try await verdict("vision_type", processorFile: #"{"processor_class": "FutureProcessor"}"#)
                == .notShownImages(
                    reason: "Model type \"vision_type\" needs the image processor FutureProcessor, "
                        + "which the MLX engine does not implement."
                )
        )
        let unnamed = ImageSupport.Verdict.notShownImages(
            reason: "Model type \"vision_type\" has a processor configuration that names no image processor, "
                + "so the MLX engine cannot load it as a vision model."
        )
        for file in ["{}", #"{"processor_class": 7}"#, "{ not json", "[1]"] {
            #expect(try await verdict("vision_type", processorFile: file) == unnamed, "\(file)")
        }
        #expect(ImageSupport.processorClass(inFile: URL(filePath: "/nonexistent/preprocessor_config.json")) == nil)
    }

    /// With no processor file, the processor is the one of the configuration the library
    /// makes up.
    @Test func aMadeUpProcessorConfigurationIsJudgedByItsProcessorToo() async throws {
        let folder = try ModelFolder(config: Self.config("vision_type"))
        let model = model("vision_type", in: folder)
        func library(makingUp processor: String?) -> ImageSupport.Library {
            ImageSupport.Library(implementsVisionModel: { _ in true }, reconstructedProcessor: { _, _ in processor })
        }
        #expect(await ImageSupport.verdict(on: model, library: library(makingUp: "Qwen3VLProcessor")) == .takesImages)
        #expect(await ImageSupport.takesImages(model, library: library(makingUp: "PixtralProcessor")) == false)
        #expect(await ImageSupport.refusal(of: model, library: library(makingUp: "PixtralProcessor")) != nil)
        // None made up: the files describe no vision model the engine can load, and there
        // is nothing particular to say.
        #expect(await ImageSupport.verdict(on: model, library: library(makingUp: nil)) == .noImages)
        #expect(await ImageSupport.refusal(of: model, library: library(makingUp: nil)) == nil)
    }

    @Test func aTextModelDoesNot() async throws {
        let asked = Asked()
        // No vision configuration at all, one that is empty, and one that is not an object.
        for vision in [nil, "{}", "null", "[]", "\"siglip\""] {
            let folder = try ModelFolder(config: Self.config("vision_type", vision: vision), files: Self.processor)
            let takes = await ImageSupport.takesImages(model("vision_type", in: folder), library: library(asked: asked))
            #expect(!takes, "vision_config: \(vision ?? "absent")")
        }
        #expect(
            asked.types.withLock { $0 }.isEmpty,
            "The library is not asked about a model with no vision configuration"
        )
    }

    @Test func aVisionConfigurationOfATypeTheLibraryLacksDoesNot() async throws {
        let folder = try ModelFolder(config: Self.config("future_vlm"), files: Self.processor)
        #expect(await ImageSupport.takesImages(model("future_vlm", in: folder), library: library()) == false)
    }

    @Test func withoutAProcessorConfigurationItDependsOnWhetherTheLibraryMakesOneUp() async throws {
        let asked = Asked()
        let folder = try ModelFolder(config: Self.config("vision_type"))

        #expect(
            await ImageSupport.takesImages(model("vision_type", in: folder), library: library(asked: asked)) == false
        )
        let reconstructing = library(reconstructing: ["vision_type"], asked: asked)
        #expect(await ImageSupport.takesImages(model("vision_type", in: folder), library: reconstructing))
        #expect(asked.reconstructions.withLock { $0 } == ["vision_type", "vision_type"])
    }

    /// A weight file with one tensor of a Qwen4-Exp vision tower, or of its language model.
    static func writeWeights(in folder: ModelFolder, tower: Bool) throws {
        let name = tower ? "vision_tower.pos_embed.weight" : "language_model.lm_head.weight"
        try SafetensorsFixture.file([.init(name: name, dtype: "F32", shape: [4], bytes: Array(repeating: 0, count: 16))]
        )
        .write(to: folder.url.appending(path: "model.safetensors"))
    }

    /// The architectures the app implements itself take images, their vision towers being
    /// ported, when a checkpoint has a tower. The library is asked about neither.
    @Test func theArchitecturesTheAppImplementsItselfTakeImages() async throws {
        let asked = Asked()
        let everything = library(
            implementing: ["qwen4_exp", "inkling2_loop"],
            reconstructing: ["qwen4_exp"],
            asked: asked
        )
        // Their checkpoints have a vision tower, and say so.
        for type in ["qwen4_exp", "qwen4_moe"] {
            let qwen = try ModelFolder(config: Self.config(type), files: Self.processor)
            try Self.writeWeights(in: qwen, tower: true)
            #expect(await MLXSupport.isArchitectureSupported(type))
            #expect(await ImageSupport.takesImages(model(type, in: qwen), library: everything))
        }
        // The app's loader needs no processor file: the model's defaults are the released
        // ones. What it needs is the tower: described in `config.json`, and in the weights.
        let inkling = try Self.inklingCheckpoint(hasTowerTensors: true)
        defer { try? FileManager.default.removeItem(at: inkling.directory!) }
        #expect(await ImageSupport.takesImages(inkling, library: everything))
        // An Inkling 2 checkpoint without a tower is a language model: with nothing said of
        // one, with a vision configuration that says too little, or with no tower in its
        // weights (`Inkling2VisionTowerPresenceTests` has every case).
        let textOnly = try ModelFolder(config: #"{"model_type": "inkling2_loop", "text_config": {}}"#)
        #expect(await ImageSupport.takesImages(model("inkling2_loop", in: textOnly), library: everything) == false)
        let vague = try ModelFolder(config: Self.config("inkling2_loop"), files: Self.processor)
        #expect(await ImageSupport.takesImages(model("inkling2_loop", in: vague), library: everything) == false)
        let hollow = try Self.inklingCheckpoint(hasTowerTensors: false)
        defer { try? FileManager.default.removeItem(at: hollow.directory!) }
        #expect(await ImageSupport.takesImages(hollow, library: everything) == false)
        // So is a Qwen4-Exp checkpoint whose config describes no tower, and one whose config
        // does and whose weight files hold none.
        let plain = try ModelFolder(config: #"{"model_type": "qwen4_exp", "text_config": {}}"#)
        try Self.writeWeights(in: plain, tower: true)
        #expect(await ImageSupport.takesImages(model("qwen4_exp", in: plain), library: everything) == false)
        let stripped = try ModelFolder(config: Self.config("qwen4_exp"), files: Self.processor)
        try Self.writeWeights(in: stripped, tower: false)
        #expect(await ImageSupport.takesImages(model("qwen4_exp", in: stripped), library: everything) == false)
        let empty = try ModelFolder(config: Self.config("qwen4_exp"), files: Self.processor)
        #expect(await ImageSupport.takesImages(model("qwen4_exp", in: empty), library: everything) == false)

        #expect(asked.types.withLock { $0 }.isEmpty, "The library is not asked about an architecture it does not have")
        #expect(
            ImageSupport.inAppArchitecturesTakingImages
                == ["inkling2_loop", "qwen4_exp", "qwen4_moe"]
        )
        #expect(ImageSupport.inAppArchitectures == ["inkling2_loop", "qwen4_exp", "qwen4_moe"])
        #expect(ImageSupport.inAppArchitecturesTakingImages.isSubset(of: ImageSupport.inAppArchitectures))
    }

    @Test func aModelWithNoFolderNoTypeOrNoReadableConfigurationDoesNot() async throws {
        let folder = try ModelFolder(config: Self.config("vision_type"), files: Self.processor)
        #expect(await ImageSupport.takesImages(model("vision_type", in: nil), library: library()) == false)
        #expect(await ImageSupport.takesImages(model(nil, in: folder), library: library()) == false)

        let missing = try ModelFolder(config: nil, files: Self.processor)
        #expect(await ImageSupport.takesImages(model("vision_type", in: missing), library: library()) == false)
        let malformed = try ModelFolder(config: "{ not json", files: Self.processor)
        #expect(await ImageSupport.takesImages(model("vision_type", in: malformed), library: library()) == false)
        let list = try ModelFolder(config: "[1, 2]", files: Self.processor)
        #expect(await ImageSupport.takesImages(model("vision_type", in: list), library: library()) == false)
    }

    @Test func aVisionConfigurationIsAnObjectWithSomethingInIt() {
        func has(_ json: String) -> Bool { ImageSupport.hasVisionConfiguration(Data(json.utf8)) }
        #expect(has(#"{"vision_config": {"patch_size": 14}}"#))
        // Trailing commas and comments turn up in real configs.
        #expect(has("{\"vision_config\": {\"patch_size\": 14,}, /* note */ }"))
        #expect(!has(#"{"vision_config": {}}"#))
        #expect(!has(#"{"vision_config": null}"#))
        #expect(!has(#"{"text_config": {"vision_config": {"patch_size": 14}}}"#))
        #expect(!has(""))
    }

    // MARK: The real library

    /// Every model type of the pinned library's vision registry (`VLMTypeRegistry`) that
    /// has a processor of its own, with that processor named in its files: it is shown
    /// images when the processor carries the whole conversation, and through the real
    /// check has a reason when it does not.
    @Test(arguments: LibraryVisionProcessors.entries)
    func theLibrarysVisionModelsTakeImagesWhenTheirProcessorCarriesTheConversation(
        entry: LibraryVisionProcessors.Entry
    ) async throws {
        for type in entry.modelTypes {
            let folder = try folder(type, processorFile: #"{"processor_class": "\#(entry.processor)"}"#)
            let carries = entry.conversation == .whole
            #expect(await MLXSupport.takesImages(model(type, in: folder)) == carries, "\(type)")
            let reason = await MLXSupport.unsupportedReason(for: model(type, in: folder))
            #expect((reason == nil) == carries, "\(type)")
            // Without a vision configuration the same type is a text model, with nothing
            // particular to say of it.
            let text = try ModelFolder(config: Self.config(type, vision: nil), files: Self.processor)
            #expect(await MLXSupport.takesImages(model(type, in: text)) == false)
            #expect(await MLXSupport.unsupportedReason(for: model(type, in: text)) == nil)
        }
    }

    /// The finding as reported: a Pixtral or an Idefics3 model was loaded through the
    /// library's vision factory as though it were a chat model.
    @Test(arguments: [
        ("pixtral", "PixtralProcessor"), ("idefics3", "Idefics3Processor"), ("paligemma", "PaliGemmaProcessor"),
    ])
    func aModelWhoseProcessorDropsTheConversationIsNotLoadedAsAVisionModel(type: String, processor: String) async throws
    {
        let folder = try folder(type, processorFile: #"{"processor_class": "\#(processor)"}"#)
        let model = model(type, in: folder)

        #expect(await MLXSupport.takesImages(model) == false)
        let reason = try #require(await MLXSupport.unsupportedReason(for: model))
        #expect(reason.hasPrefix("Model type \"\(type)\" cannot be used for chat"))
        #expect(reason.contains("only the last message"))
        // The library has no language model of these types, so they cannot be used at all.
        #expect(await MLXSupport.isArchitectureSupported(type) == false)
    }

    @Test func aLanguageModelAndAnUnknownTypeDoNotTakeImages() async throws {
        for type in ["llama", "qwen3", "not-a-real-architecture"] {
            let folder = try ModelFolder(config: Self.config(type), files: Self.processor)
            #expect(await MLXSupport.takesImages(model(type, in: folder)) == false, "\(type)")
        }
    }

    @Test func theAppsOwnArchitecturesTakeImagesThroughTheRealCheck() async throws {
        let qwen = try ModelFolder(config: Self.config(Qwen4ExpConfiguration.modelType), files: Self.processor)
        #expect(await MLXSupport.takesImages(model(Qwen4ExpConfiguration.modelType, in: qwen)) == false)
        try Self.writeWeights(in: qwen, tower: true)
        #expect(await MLXSupport.takesImages(model(Qwen4ExpConfiguration.modelType, in: qwen)))
        let inkling = try Self.inklingCheckpoint(hasTowerTensors: true)
        defer { try? FileManager.default.removeItem(at: inkling.directory!) }
        #expect(await MLXSupport.takesImages(inkling))
    }

    /// A made-up Inkling 2 checkpoint whose `config.json` describes a vision tower, with
    /// or without the tower's tensors in its weight files.
    static func inklingCheckpoint(hasTowerTensors: Bool) throws -> ModelDescriptor {
        typealias Presence = Inkling2VisionTowerPresenceTests
        let checkpoint = Presence.Checkpoint(
            name: "full",
            visionConfig: Presence.full,
            hasTowerTensors: hasTowerTensors,
            describesTower: true
        )
        return Presence.descriptor(try Presence.write(checkpoint))
    }

    @Test func aVisionModelWithNoProcessorFileIsOneOnlyWhenTheLibraryCanMakeOneUp() async throws {
        // Only Qwen3.5 checkpoints get a made-up processor configuration, and only from a
        // configuration the library can read. This one is not one.
        for type in ["qwen2_vl", "gemma3", "qwen3_5"] {
            let folder = try ModelFolder(config: Self.config(type))
            #expect(await MLXSupport.takesImages(model(type, in: folder)) == false, "\(type)")
            #expect(MLXSupport.visionLibrary.reconstructedProcessor(type, Data(Self.config(type).utf8)) == nil)
        }
        #expect(await MLXSupport.visionLibrary.implementsVisionModel("qwen3_5"))
        #expect(await MLXSupport.visionLibrary.implementsVisionModel("llama") == false)
    }
}
