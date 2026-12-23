import AppCore
import CoreImage
import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import Inference

/// A released Inkling 2 Mini shown images: against the reference's own scores, and in
/// conversation.
///
/// Off by default, like `Inkling2ModelTests`, because it loads 17 GB. Run one test at a
/// time with
/// `LOCALAGENT_INKLING2_TESTS=1 swift test -c release -Xswiftc -enable-testing --filter Inkling2VisionModelTests`.
/// It is skipped when the model is not in the Hugging Face cache.
///
/// The conversations go through the app's own engine (`InferenceService` and `MLXEngine`),
/// the images attached to messages as the app attaches them. The comparison with the
/// reference needs the model itself, so it loads one with the engine's loader
/// (`Inkling2Loader`), after the engine has let go of its own: only one copy is ever in
/// memory.
@Suite(.enabled(if: Inkling2ModelFixture.isEnabled && Inkling2ModelFixture.model != nil), .serialized)
struct Inkling2VisionModelTests {
    /// The question `make_released_reference.py` asked the reference.
    static let question =
        "What colour is the circle, and what colour is the square? Answer in one short sentence."

    /// The model the reference's scores were taken from.
    static let referenceRepository = "mlx-community/Inkling-2-Mini-oQ4e-mtp"

    static func released(_ name: String) throws -> URL {
        let folder = try #require(
            Bundle.module.url(forResource: "released", withExtension: nil, subdirectory: "Fixtures/Inkling2")
        )
        return folder.appending(path: name)
    }

    static func load() async throws -> ModelContainer {
        ModelTests.locateMetalLibrary()
        // The engine may hold the model already, from this suite or the other. One copy at
        // a time: the service is told, so that it loads again when it is next asked.
        await Inkling2ModelFixture.service.unloadModel()
        let directory = try #require(Inkling2ModelFixture.model?.directory)
        let started = Date()
        let container = try await Inkling2Loader.loadContainer(from: directory, using: LocalTokenizerLoader())
        ModelTests.note(
            "loaded in \(Int(Date().timeIntervalSince(started) * 1000)) ms, "
                + "MLX memory \(MLX.Memory.activeMemory >> 20) MiB"
        )
        return container
    }

    // MARK: - Against the reference

    /// How far a set of scores is from the reference's, position by position.
    struct Distance: Sendable {
        /// The largest difference at each position, over the token ids that were kept.
        var differences: [Float] = []
        /// Whether the highest token is the reference's.
        var sameTop: [Bool] = []

        func at(_ positions: Range<Int>) -> Distance {
            Distance(differences: Array(differences[positions]), sameTop: Array(sameTop[positions]))
        }

        var median: Float {
            let sorted = differences.sorted()
            return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        }
        var largest: Float { differences.max() ?? 0 }
        var agreeing: Int { sameTop.count { $0 } }

        var description: String {
            "median \(median), largest \(largest), same top token \(agreeing) of \(sameTop.count)"
        }
    }

    /// What the comparison found, as plain numbers.
    struct Comparison: Sendable {
        var tokensMatch = false
        var imageTokens = 0
        var promptLength = 0
        /// The tower's features against the reference's: as released, and with the tower's
        /// weights in 32 bits on both sides.
        var featureDifference: Float = 0
        var wideFeatureDifference: Float = 0
        var featureSpan: Float = 0
        /// How far the reference's own features move on the CPU, and in 32 bits.
        var featureRounding: [Float] = []
        /// The language model alone: given the reference's features, the prompt in one call.
        var languageModel = Distance()
        /// The port end to end, the prompt in one call.
        var whole = Distance()
        /// The port end to end, fed as the library feeds it. Only the positions that are
        /// sampled from have scores.
        var prepared = Distance()
        /// How far the reference is from itself for each other way of running it.
        var spread: [String: Distance] = [:]
    }

    /// The released model's scores for a prompt with an image and for tokens generated
    /// after it, beside the reference's on the same input (decision 0006, point 5).
    ///
    /// The reference (oMLX, `make_released_reference.py`) was shown `shapes.png` and asked a
    /// question, through its server's own image path, and its scores were saved at 512 token
    /// ids drawn once and at its 64 highest tokens of each position, for the prompt's 100
    /// positions and 48 generated after it. The reference was then run six other ways (the
    /// prompt in two calls, a position at a time, everything in one call, with its general
    /// paths in place of its own Metal kernels, both at once, and with its tower in 32
    /// bits), and how far each is from the first was saved too. That spread is the
    /// yardstick.
    ///
    /// Here the port is given the same request through the model's processor, and must
    /// arrive at the same tokens, at the reference's features of the image, and at scores
    /// about as close to the reference's as the reference's are to its own. "About": where
    /// a token is sampled the port has been a little further from the reference at the
    /// median than the reference from itself (0.50 to 0.55 against 0.44 to 0.52), as it was
    /// for text. The two run on different builds of MLX (0.32.2 here, 0.32.4 there), whose
    /// packed expert products differ in the last place of 16 bits for this conversion
    /// (docs/spec/inference.md), which the reference's ways of running itself do not
    /// include. So the port is allowed one and a half times the reference's widest spread,
    /// in the median and in the largest difference, and no allowance at all in which token
    /// comes out on top where a token is sampled.
    @Test func matchesTheReferenceOnTheReleasedWeights() async throws {
        guard Inkling2ModelFixture.model?.ref.repoID == Self.referenceRepository else {
            ModelTests.note("the reference's scores are of \(Self.referenceRepository); skipped for another model")
            return
        }
        let expectedURL = try Self.released("expected.safetensors")
        let image = try Self.released("shapes.png")
        let dump = ProcessInfo.processInfo.environment["LOCALAGENT_INKLING2_SCORES"].map(URL.init(fileURLWithPath:))
        let container = try await Self.load()

        let found = try await container.perform { context -> Comparison in
            let expected = try loadArrays(url: expectedURL)
            let model = try #require(context.model as? Inkling2Model)
            let tower = try #require(model.visionTower)
            var found = Comparison()
            func array(_ name: String) throws -> MLXArray { try #require(expected[name]) }

            // The request, through the model's own processor.
            let input = UserInput(chat: [.user(Self.question, images: [.url(image)])])
            let prepared = try await context.processor.prepare(input: input)
            let tokens = prepared.text.tokens.asArray(Int32.self)
            let generated = try array("generated_ids").asArray(Int32.self)
            found.tokensMatch = tokens == (try array("input_ids").asArray(Int32.self))
            found.imageTokens = tokens.count { $0 == Int32(model.configuration.imageTokenID) }
            found.promptLength = tokens.count
            let processed = try #require(prepared.image)
            let grids = (processed.frames ?? []).map { (rows: $0.h, cols: $0.w) }

            // The tower, as released.
            let features = try model.imageFeatures(processed.pixels, grids: grids)
            let theirFeatures = try array("image_features")
            found.featureDifference = abs(features.asType(.float32) - theirFeatures.asType(.float32)).max()
                .item(Float.self)
            found.featureSpan = abs(theirFeatures.asType(.float32)).max().item(Float.self)
            found.featureRounding = try array("image_features_rounding").asArray(Float.self)

            // The reference's scores at the token ids that were kept.
            let real = model.configuration.unpaddedVocabularySize
            let sampleIDs = try array("sample_ids")
            let topIDs = try array("top_ids")
            let positions = topIDs.dim(0)
            let kept = concatenated(
                [broadcast(sampleIDs.reshaped(1, -1), to: [positions, sampleIDs.size]), topIDs],
                axis: 1
            )
            let theirs = concatenated([try array("scores_sample"), try array("scores_top")], axis: 1)
            let theirTop = topIDs[0..., 0].asArray(Int32.self)
            func distance(_ scores: MLXArray, from first: Int) -> Distance {
                let rows = scores.dim(0)
                let ours = takeAlong(scores, kept[first..<(first + rows)], axis: 1)
                let differences = abs(ours - theirs[first..<(first + rows)]).max(axis: -1).asArray(Float.self)
                let top = argMax(scores[0..., ..<real], axis: -1).asArray(Int32.self)
                return Distance(differences: differences, sameTop: zip(top, theirTop[first...]).map { $0 == $1 })
            }
            /// The scores of the prompt's positions, fed as given, and of the tokens the
            /// reference generated after it, fed one at a time.
            func scores(first: (_ cache: [KVCache]) throws -> MLXArray) throws -> MLXArray {
                let cache = try model.newCache(parameters: nil)
                var rows = [try first(cache)]
                eval(rows[0], cache)
                for token in generated {
                    let logits = model(MLXArray([token], [1, 1]), cache: cache)
                    eval(logits, cache)
                    rows.append(logits[0])
                }
                return concatenated(rows, axis: 0).asType(.float32)
            }
            let ids = MLXArray(tokens, [1, tokens.count])

            // The language model alone: the reference's own features, the prompt in one
            // call, as the reference's server feeds it.
            let given = model.embeddings(of: ids, imageFeatures: theirFeatures)
            found.languageModel = distance(
                try scores { model.logits(model.backbone(embeddings: given, cache: $0))[0] },
                from: 0
            )

            // End to end: the port's features.
            let embeddings = model.embeddings(of: ids, imageFeatures: features)
            let whole = try scores { model.logits(model.backbone(embeddings: embeddings, cache: $0))[0] }
            found.whole = distance(whole, from: 0)
            if let dump {
                try save(arrays: ["whole": whole[0..., ..<real]], url: dump)
            }

            // End to end as the library feeds it: `prepare`, which leaves the scores of the
            // prompt's last position.
            let fed = try scores { cache in
                guard case .logits(let last) = try model.prepare(prepared, cache: cache, state: nil, prefill: .init())
                else { throw CancellationError() }
                return last.logits[0]
            }
            found.prepared = distance(fed, from: tokens.count - 1)

            for (name, value) in expected where name.hasPrefix("spread_") && name.hasSuffix("_ids") {
                let way = String(name.dropFirst("spread_".count).dropLast("_ids".count))
                found.spread[way] = Distance(
                    differences: value.asArray(Float.self),
                    sameTop: try array("spread_\(way)_same").asArray(Int32.self).map { $0 == 1 }
                )
            }

            // Last, because it changes the model: the tower with its weights in 32 bits,
            // beside the reference's run the same way. Rounding leaves little room there.
            tower.update(parameters: tower.parameters().mapValues { $0.asType(.float32) })
            let wide = try model.imageFeatures(processed.pixels, grids: grids)
            found.wideFeatureDifference = abs(wide - (try array("image_features_f32"))).max().item(Float.self)
            return found
        }

        // The same request, to the token: the chat template's marking of the image, and one
        // placeholder for each of the image's 63 blocks.
        #expect(found.tokensMatch)
        #expect(found.imageTokens == 63)

        // The tower. In 32 bits the port's features are the reference's. As released, in 16
        // bits, they are as far from the reference's as rounding moves the reference's own.
        ModelTests.note(
            "tower features of ±\(found.featureSpan): in 32 bits \(found.wideFeatureDifference) from the "
                + "reference's; as released \(found.featureDifference), where the reference's own move by "
                + "\(found.featureRounding) on the CPU and in 32 bits"
        )
        #expect(found.wideFeatureDifference < 0.001)
        #expect(found.featureDifference <= (found.featureRounding.max() ?? 0))

        // The scores. The positions that matter are the ones a token is sampled from: the
        // prompt's last and those generated. Scores at an image token's position are never
        // used, and the reference's own vary most there.
        let sampled = (found.promptLength - 1)..<found.whole.differences.count
        ModelTests.note("language model alone, all positions: \(found.languageModel.description)")
        ModelTests.note("language model alone, sampled positions: \(found.languageModel.at(sampled).description)")
        ModelTests.note("end to end, all positions: \(found.whole.description)")
        ModelTests.note("end to end, sampled positions: \(found.whole.at(sampled).description)")
        ModelTests.note("end to end as the library feeds it, sampled positions: \(found.prepared.description)")
        for (way, spread) in found.spread.sorted(by: { $0.key < $1.key }) {
            ModelTests.note("reference \(way), all positions: \(spread.description)")
            ModelTests.note("reference \(way), sampled positions: \(spread.at(sampled).description)")
        }

        // The bar: about as close to the reference as the reference is to itself.
        /// Whether `ours` is inside the widest of the reference's own ways, with the
        /// allowance for the two builds of MLX.
        func isWithin(_ ours: Distance, _ ways: [Distance]) -> Bool {
            ours.median <= 1.5 * (ways.map(\.median).max() ?? 0)
                && ours.largest <= 1.5 * (ways.map(\.largest).max() ?? 0)
                && ours.agreeing >= (ways.map(\.agreeing).min() ?? 0)
        }
        // The language model alone is held to the ways that leave the tower as it is.
        let sameTower = found.spread.filter { $0.key != "tower_f32" }.map(\.value)
        #expect(isWithin(found.languageModel, sameTower))
        #expect(isWithin(found.languageModel.at(sampled), sameTower.map { $0.at(sampled) }))
        // End to end the port's tower rounds its own way, as the reference's does in 32 bits.
        let all = Array(found.spread.values)
        #expect(isWithin(found.whole, all))
        #expect(isWithin(found.whole.at(sampled), all.map { $0.at(sampled) }))
        #expect(isWithin(found.prepared, all.map { $0.at(sampled) }))
    }

    /// Requests with images come to the reference's tokens: the released chat template's
    /// marking of an image, rendered by the app's template engine, and the placeholders
    /// repeated. Two images on one message (63 and 50 tokens), and an image with no text,
    /// whose empty text the template still writes. This needs the model's tokenizer and
    /// none of its weights.
    @Test func rendersRequestsWithImagesToTheReferencesTokens() async throws {
        ModelTests.locateMetalLibrary()
        let directory = try #require(Inkling2ModelFixture.model?.directory)
        let settings = try Inkling2ImageSettings(
            processorConfigJSON: try? Data(contentsOf: directory.appending(path: "processor_config.json"))
        )
        let configuration = try Inkling2Configuration(
            configJSON: Data(contentsOf: directory.appending(path: "config.json"))
        )
        let tokenizer = try await LocalTokenizerLoader().load(from: directory)
        #expect(tokenizer.convertTokenToId(settings.imageToken) == configuration.imageTokenID)
        let processor = Inkling2InputProcessor(
            text: StandInUserInputProcessor(),
            tokenizer: tokenizer,
            settings: settings,
            imageTokenID: configuration.imageTokenID
        )
        let (shapes, sign) = (try Self.released("shapes.png"), try Self.released("sign.png"))
        let requests: [(String, [MLXLMCommon.Chat.Message])] = [
            ("input_ids", [.user(Self.question, images: [.url(shapes)])]),
            (
                "tokens_two_images",
                [.user("Which of these two images has writing in it?", images: [.url(shapes), .url(sign)])]
            ),
            ("tokens_image_alone", [.user("", images: [.url(sign)])]),
        ]
        let expected = try loadArrays(url: try Self.released("expected.safetensors"))
        for (name, chat) in requests {
            let prepared = try await processor.prepare(input: UserInput(chat: chat))
            let reference = try #require(expected[name]).asArray(Int32.self)
            #expect(prepared.text.tokens.asArray(Int32.self) == reference, "\(name)")
            let placeholders = reference.count { $0 == Int32(configuration.imageTokenID) }
            #expect(prepared.image?.pixels.dim(0) == placeholders, "\(name)")
            ModelTests.note("\(name): \(reference.count) tokens, \(placeholders) of them an image's")
        }
    }

    // MARK: - In conversation, through the engine

    struct Reply: Sendable {
        var thinking = ""
        var text = ""
        var metrics = GenerationMetrics()
    }

    /// The model as the catalog describes it: whether it takes images is the real check's
    /// answer (`MLXSupport.takesImages`), not this test's.
    static func describedModel() async throws -> ModelDescriptor {
        var model = try #require(Inkling2ModelFixture.model)
        model.supportsImages = await MLXSupport.takesImages(model)
        model.memoryBytes = MLXSupport.memoryBytes(of: model)
        return model
    }

    /// An image as the app keeps one: its bytes, on a message, with an identity.
    static func attachment(_ name: String) throws -> Attachment {
        let data = try Data(contentsOf: try released(name))
        return Attachment(kind: .image, fileName: name, data: data, mediaType: "image/png", byteCount: data.count)
    }

    static func request(_ messages: [ChatMessage], conversation: UUID) -> GenerationRequest {
        GenerationRequest(
            conversationID: conversation,
            messages: messages,
            settings: GenerationSettings(temperature: 0, maxTokens: 600, seed: 1)
        )
    }

    /// One response through `InferenceService` and `MLXEngine`, as the app asks for one.
    static func ask(
        _ messages: [ChatMessage],
        conversation: UUID,
        model: ModelDescriptor,
        label: String
    ) async throws -> Reply {
        var reply = Reply()
        var finished = false
        for await event in Inkling2ModelFixture.service.generate(
            request(messages, conversation: conversation),
            using: model
        ) {
            switch event {
            case .text(let part): reply.text += part
            case .thinking(let part): reply.thinking += part
            case .finished(let metrics):
                reply.metrics = metrics
                finished = true
            case .failed(let error, _):
                Issue.record("the response failed: \(error)")
            default: break
            }
        }
        #expect(finished)
        #expect(!reply.text.contains("<|") && !reply.thinking.contains("<|"))
        let metrics = reply.metrics
        ModelTests.note(
            "\(label): \(metrics.promptTokens) prompt tokens (\(metrics.promptTokensCached) from the cache) in "
                + "\(Int(metrics.promptMs ?? 0)) ms, first token after \(Int(metrics.ttftMs ?? 0)) ms, "
                + "\(metrics.outputTokens) generated in \(Int(metrics.generationMs)) ms at "
                + String(format: "%.1f", metrics.generationTPS ?? 0)
                + " tok/s, MLX peak \((metrics.peakMemoryBytes ?? 0) >> 20) MiB"
        )
        ModelTests.note("\(label) thinking: \(reply.thinking.prefix(300).debugDescription)")
        ModelTests.note("\(label) answer: \(reply.text.prefix(300).debugDescription)")
        return reply
    }

    /// A conversation about images through the app's own engine, the images attached to
    /// messages as the app attaches them: a question about one, a follow-up that needs it
    /// again, a second image in a later turn, and a question back about the first. Each
    /// answer can only be right if the model saw the image; every turn after the first
    /// continues the prompt cache, the one that brings a new image too.
    @Test func answersQuestionsAboutImagesAcrossTurns() async throws {
        let model = try await Self.describedModel()
        // The released checkpoints have a tower, and the catalog's check says so. The memory
        // the catalog reports for the model counts the tower: every tensor of the weight
        // files (16.2 GB for the oQ4e conversion, 0.64 GB of it the tower).
        #expect(model.supportsImages)
        let memory = try #require(model.memoryBytes)
        ModelTests.note("memory the catalog reports: \(memory) bytes")
        if model.ref.repoID == Self.referenceRepository {
            #expect(memory == 16_211_566_592)
        }
        // On a Mac of 128 GiB it fits; on one of 16 GiB it does not, by the tower's margin
        // among others.
        #expect(MemoryAssessment(model: model, physicalMemoryBytes: 128 << 30).fit == .fits)
        #expect(MemoryAssessment(model: model, physicalMemoryBytes: 16 << 30).fit == .tooLarge)
        let conversation = UUID()
        let (shapes, sign) = (try Self.attachment("shapes.png"), try Self.attachment("sign.png"))

        // A red circle on the left, a blue square on the right: 330 by 250 pixels, 63 tokens.
        var history = [ChatMessage(role: .user, content: Self.question, attachments: [shapes])]
        let first = try await Self.ask(
            history,
            conversation: conversation,
            model: model,
            label: "an image and a question"
        )
        #expect(first.metrics.promptTokens == 100 && first.metrics.promptTokensCached == 0)
        // The engine's count of the same prompt, as the service makes it to fit the context
        // window, has the image's tokens in it.
        let counted = try await Inkling2ModelFixture.engine.promptTokenCount(
            for: Self.request(history, conversation: UUID()),
            using: model.ref
        )
        #expect(counted == 100)
        #expect(first.text.localizedCaseInsensitiveContains("red"))
        #expect(first.text.localizedCaseInsensitiveContains("blue"))

        // A follow-up of text. Everything before it, the image included, is in the cache.
        history += [
            ChatMessage(role: .assistant, content: first.text),
            ChatMessage(
                role: .user,
                content: "Which of the two shapes is on the left? Answer with the shape's name only."
            ),
        ]
        let second = try await Self.ask(history, conversation: conversation, model: model, label: "a follow-up")
        #expect(second.text.localizedCaseInsensitiveContains("circle"))
        #expect(!second.text.localizedCaseInsensitiveContains("square"))
        #expect(second.metrics.promptTokensCached >= first.metrics.promptTokens + first.metrics.outputTokens - 2)

        // A second image: a sign that reads HARBOUR 4172, 400 by 200 pixels, 50 tokens. Only
        // it and its question are processed.
        history += [
            ChatMessage(role: .assistant, content: second.text),
            ChatMessage(
                role: .user,
                content: "What number is written on this sign? Reply with the number only.",
                attachments: [sign]
            ),
        ]
        let third = try await Self.ask(
            history,
            conversation: conversation,
            model: model,
            label: "an image in a later turn"
        )
        #expect(third.text.contains("4172"))
        #expect(third.metrics.promptTokensCached >= second.metrics.promptTokens + second.metrics.outputTokens - 2)
        let processed = third.metrics.promptTokens - third.metrics.promptTokensCached
        #expect(processed >= 50 && processed < 90)

        // And the first image is still there to be asked about.
        history += [
            ChatMessage(role: .assistant, content: third.text),
            ChatMessage(role: .user, content: "Going back to the first image: what colour was the square? One word."),
        ]
        let fourth = try await Self.ask(
            history,
            conversation: conversation,
            model: model,
            label: "back to the first image"
        )
        #expect(fourth.text.localizedCaseInsensitiveContains("blue"))
        #expect(fourth.metrics.promptTokensCached >= third.metrics.promptTokens + third.metrics.outputTokens - 2)

        // Two images on one message, in a conversation of its own.
        let both = try await Self.ask(
            [
                ChatMessage(
                    role: .user,
                    content: "Which of these two images has writing in it, the first or the second? One word.",
                    attachments: [shapes, sign]
                )
            ],
            conversation: UUID(),
            model: model,
            label: "two images on one message"
        )
        #expect(both.text.localizedCaseInsensitiveContains("second"))
        #expect(both.metrics.promptTokens > 63 + 50)
    }

    /// Larger images: one of 825 tokens, and one the size of a phone's photograph, which the
    /// model's processor reduces to 2,048 pixels on its longer side and which takes 2,028.
    /// (The app reduces an image to that size itself when it is attached; this is the
    /// engine given the photograph as it is.) For the record of what an image costs
    /// (docs/spec/inference.md).
    @Test(arguments: [(1320, 1000, 825), (4032, 3024, 2028)])
    func takesALargeImage(width: Int, height: Int, tokens: Int) async throws {
        let model = try await Self.describedModel()
        let small = try #require(CIImage(contentsOf: try Self.released("shapes.png")))
        let scale = CGAffineTransform(
            scaleX: CGFloat(width) / small.extent.width,
            y: CGFloat(height) / small.extent.height
        )
        let large = small.transformed(by: scale)
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let data = try #require(CIContext().pngRepresentation(of: large, format: .RGBA8, colorSpace: space))

        let started = Date()
        let settings = Inkling2ImageSettings()
        let blocks = settings.prepare(try Inkling2ImageReader.raster(of: try #require(CIImage(data: data))))
        ModelTests.note(
            "\(width) x \(height): read and cut into \(blocks.rows) x \(blocks.cols) blocks in "
                + "\(Int(Date().timeIntervalSince(started) * 1000)) ms"
        )
        #expect(blocks.tokenCount == tokens)
        #expect(settings.tokenCount(width: width, height: height) == tokens)

        let picture = Attachment(
            kind: .image,
            fileName: "large.png",
            data: data,
            mediaType: "image/png",
            byteCount: data.count
        )
        let reply = try await Self.ask(
            [ChatMessage(role: .user, content: Self.question, attachments: [picture])],
            conversation: UUID(),
            model: model,
            label: "\(width) x \(height), \(tokens) image tokens"
        )
        #expect(reply.metrics.promptTokens == tokens + 37)
        #expect(reply.text.localizedCaseInsensitiveContains("red"))
        #expect(reply.text.localizedCaseInsensitiveContains("blue"))
    }
}
