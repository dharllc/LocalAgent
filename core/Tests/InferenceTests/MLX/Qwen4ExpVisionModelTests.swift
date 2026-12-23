import AppCore
import CoreImage
import Foundation
import MLX
import MLXLMCommon
import MLXNN
import Testing

@testable import Inference

/// The released Qwen3.8-Flash-Next and Qwen4-35B-A3B shown images through the app's
/// engine and compared with the reference's own scores.
///
/// Off by default, like `Qwen4ExpModelTests`. Run one at a time. For Qwen4-35B-A3B use
/// `LOCALAGENT_QWEN4_MOE_TESTS` in the engine and score commands below. The separate
/// prompt and tower fixtures are specific to Flash-Next. Set `LOCALAGENT_QWEN4_EXP_MODEL`
/// to the local Flash-Next repository for those tests.
///
/// - `LOCALAGENT_QWEN4_EXP_TESTS=1 swift test -c release -Xswiftc -enable-testing --filter Qwen4ExpVisionPromptTests`
///   loads the tokenizer only, and compares the prompts the app renders with the
///   reference's, token for token.
/// - `LOCALAGENT_QWEN4_EXP_TESTS=1 ... --filter Qwen4ExpVisionEngineTests` holds a
///   conversation with images through the engine and the service.
/// - `LOCALAGENT_QWEN4_EXP_TESTS=scores ... --filter Qwen4ExpVisionScoresTests` loads the
///   model outside the engine and sets its scores beside the reference's. It has a value
///   of its own so that no one setting loads the model twice.
///
/// What the reference gave is in `Fixtures/Qwen4Exp/released`, written by
/// `make_released_reference.py` there.
enum Qwen4ExpVisionModelFixture {
    static let setting =
        Qwen4ExpModelFixture.moe == nil ? ProcessInfo.processInfo.environment["LOCALAGENT_QWEN4_EXP_TESTS"] : nil
    static let scoreFile = Qwen4ExpModelFixture.moe == nil ? "expected.safetensors" : "moe.safetensors"
    static let question =
        "What two shapes are in this picture, and what colour is each? Answer in one short sentence."

    static func released(_ name: String) -> URL? {
        let folder = Bundle.module.url(forResource: "released", withExtension: nil, subdirectory: "Fixtures/Qwen4Exp")
        guard let url = folder?.appending(path: name),
            FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        else { return nil }
        return url
    }

    /// A test image as the app keeps one: an attachment holding the file's bytes.
    static func attachment(_ name: String) throws -> Attachment {
        let data = try Data(contentsOf: try #require(released(name)))
        return Attachment(kind: .image, fileName: name, data: data, mediaType: "image/png", byteCount: data.count)
    }

    /// The model's descriptor as the catalog gives it once the architecture is declared
    /// to take images.
    static var model: ModelDescriptor? {
        var model = Qwen4ExpModelFixture.model
        model?.supportsImages = true
        return model
    }
}

/// The prompts the app renders for requests with images, against the reference's: the
/// released chat template and tokenizer, and the model's image processor. No weights are
/// loaded.
@Suite(
    .enabled(
        if: Qwen4ExpVisionModelFixture.setting != nil && Qwen4ExpModelFixture.model != nil
            && Qwen4ExpVisionModelFixture.released("tokens.safetensors") != nil
    ),
    .serialized
)
struct Qwen4ExpVisionPromptTests {
    typealias Fixture = Qwen4ExpVisionModelFixture

    static func processor() async throws -> Qwen4ExpInputProcessor {
        ModelTests.locateMetalLibrary()
        let directory = try #require(Qwen4ExpModelFixture.model?.directory)
        let config = try Qwen4ExpConfiguration(configJSON: Data(contentsOf: directory.appending(path: "config.json")))
        let vision = try #require(config.vision)
        let settings = try Qwen4ExpImageSettings(
            preprocessorJSON: try Data(contentsOf: directory.appending(path: "preprocessor_config.json"))
        )
        #expect(settings.matches(vision))
        #expect(settings.minPixels == 65536 && settings.maxPixels == 16_777_216)
        let tokenizer = try await LocalTokenizerLoader().load(from: directory)
        #expect(tokenizer.convertTokenToId(Qwen4ExpInputProcessor.imageTokenText) == vision.imageToken)
        var processor = Qwen4ExpInputProcessor(tokenizer: tokenizer)
        processor.images = (vision, settings)
        return processor
    }

    static func image(_ name: String) throws -> UserInput.Image {
        let data = try Data(contentsOf: try #require(Fixture.released(name)))
        return .ciImage(try #require(CIImage(data: data)))
    }

    /// The check the catalog makes says the released model takes images: its config
    /// describes a tower and its weight files hold one.
    @Test func theCatalogsCheckSaysTheReleasedModelTakesImages() async throws {
        let model = try #require(Qwen4ExpModelFixture.model)
        #expect(await MLXSupport.takesImages(model))
        #expect(Qwen4ExpCheckpoint.hasVisionTower(in: try #require(model.directory)))
        // What loading reads into memory, the tower included: 88.3 GB of core + vision
        // weights, plus the optional MTP draft head and n-gram table when they fit within
        // `MemoryFit.fits` on this Mac.
        let directory = try #require(model.directory)
        let loaded = try #require(MLXSupport.memoryBytes(of: model))
        ModelTests.note("loaded weights: \(loaded) bytes")
        if model.ref.repoID.hasSuffix("-oQ5e-mtp") {
            let baseline = try #require(Qwen4ExpCheckpoint.bytesInMemory(of: model, physicalMemoryBytes: 1))
            #expect(baseline == 88_337_039_074)
            let mtp = try #require(CheckpointFiles.bytes(in: directory, where: Qwen4ExpCheckpoint.isMTP))
            let ngram = try #require(CheckpointFiles.bytes(in: directory, where: Qwen4ExpCheckpoint.isNGramTable))
            var expected = baseline
            if Qwen4ExpCheckpoint.keepsMTPInMemory(loadedBytes: expected, mtpBytes: mtp) {
                expected += mtp
            }
            if Qwen4ExpCheckpoint.keepsNGramTableInMemory(loadedBytes: expected, ngramBytes: ngram) {
                expected += ngram
            }
            #expect(loaded == expected)
        }
    }

    @Test func rendersThePromptsTheReferenceRenders() async throws {
        let processor = try await Self.processor()
        let reference = try loadArrays(url: try #require(Fixture.released("tokens.safetensors")))
        let (shapes, sign) = (try Self.image("shapes.png"), try Self.image("sign.png"))
        let requests: [(String, [MLXLMCommon.Chat.Message])] = [
            ("tokens_prompt", [.user(Fixture.question, images: [shapes])]),
            ("tokens_two_images", [.user("What do these two pictures have in common?", images: [shapes, sign])]),
            ("tokens_image_alone", [.user("", images: [sign])]),
            (
                "tokens_conversation",
                [
                    .system("Be brief."),
                    .user(Fixture.question, images: [shapes]),
                    .assistant("A red circle and a blue square."),
                    .user("Which of the two is on the left?"),
                    .assistant("The circle."),
                    .user("What number is written in this picture?", images: [sign]),
                ]
            ),
        ]
        for (name, chat) in requests {
            let prepared = try processor.prepare(input: UserInput(chat: chat))
            let tokens = prepared.text.tokens.asArray(Int32.self)
            let theirs = try #require(reference[name]).asArray(Int32.self)
            ModelTests.note(
                "\(name): \(tokens.count) tokens, the reference's \(theirs.count), same: \(tokens == theirs)"
            )
            #expect(tokens == theirs, "\(name)")
        }

        // The pixels of the prompt's image, as the reference's processor hands them over:
        // 450 by 330 resized to 448 by 320, 560 patches. Compared by each patch's sum.
        guard let expectedURL = Fixture.released("expected.safetensors") else { return }
        let expected = try loadArrays(url: expectedURL)
        let prepared = try processor.prepare(input: UserInput(chat: requests[0].1))
        let image = try #require(prepared.image)
        #expect(image.frames?.map { [$0.t, $0.h, $0.w] } == [[1, 20, 28]])
        let sums = image.pixels.sum(axis: -1)
        let difference = abs(sums - (try #require(expected["pixel_row_sums"]))).max().item(Float.self)
        ModelTests.note("pixels: the largest difference in a patch's sum is \(difference)")
        #expect(difference < 1e-2)
    }
}

/// The released vision tower alone, against the reference's. It loads the tower's weights
/// and nothing else of the model: under 1 GB.
@Suite(
    .enabled(
        if: Qwen4ExpVisionModelFixture.setting != nil && Qwen4ExpModelFixture.model != nil
            && Qwen4ExpVisionModelFixture.released("tower.safetensors") != nil
            && Qwen4ExpVisionModelFixture.released("expected.safetensors") != nil
    ),
    .serialized
)
struct Qwen4ExpVisionTowerTests {
    typealias Fixture = Qwen4ExpVisionModelFixture

    /// In 32-bit floats, where rounding leaves little room, the tower's output for the
    /// test picture is the reference's. As released, in 16 bits, the two round in
    /// different places over 27 layers, and so does the reference against itself: its own
    /// output moves by 0.04 (of ±0.33) between the GPU and the CPU, and as much between 16
    /// and 32 bits. The port is held to that spread.
    @Test func theReleasedTowerMatchesTheReference() throws {
        ModelTests.locateMetalLibrary()
        let directory = try #require(Qwen4ExpModelFixture.model?.directory)
        let config = try Qwen4ExpConfiguration(configJSON: Data(contentsOf: directory.appending(path: "config.json")))
        let vision = try #require(config.vision)
        let settings = try Qwen4ExpImageSettings(
            preprocessorJSON: try Data(contentsOf: directory.appending(path: "preprocessor_config.json"))
        )
        let tower = Qwen4ExpVisionTower(vision)
        var weights: [String: MLXArray] = [:]
        for file in Qwen4ExpCheckpoint.weightFiles(in: directory) {
            let header = try SafetensorsHeader(contentsOf: file)
            guard header.tensors.keys.contains(where: Qwen4ExpCheckpoint.isVisionTower) else { continue }
            for (key, value) in try loadArrays(url: file, stream: .cpu) where key.hasPrefix("vision_tower.") {
                weights[String(key.dropFirst("vision_tower.".count))] = value
            }
        }
        try tower.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        eval(tower)
        #expect(tower.dtype == .bfloat16)

        let pictureURL = try #require(Fixture.released("shapes.png"))
        let picture = try #require(CIImage(data: try Data(contentsOf: pictureURL)))
        let prepared = try Qwen4ExpImageProcessing.prepare(
            Qwen4ExpPixels(droppingTransparencyOf: try Inkling2ImageReader.raster(of: picture)),
            settings: settings
        )
        let pixels = MLXArray(prepared.values, [prepared.patchRows * prepared.patchColumns, vision.patchValues])
        let grids: [Qwen4ExpVisionTower.Grid] = [(prepared.patchRows, prepared.patchColumns)]
        let expected = try loadArrays(url: try #require(Fixture.released("expected.safetensors")))
        let extras = try loadArrays(url: try #require(Fixture.released("tower.safetensors")))

        // As released.
        let released = tower(pixels, grids: grids).asType(.float32)
        let theirs = try #require(expected["image_features"]).asType(.float32)
        let difference = abs(released - theirs).max().item(Float.self)
        let rounding = try #require(extras["image_features_rounding"]).asArray(Float.self)
        ModelTests.note(
            "released tower, 16-bit: largest difference \(difference) on features that span "
                + "±\(abs(theirs).max().item(Float.self)); the reference's own move by \(rounding[0]) on the CPU "
                + "and \(rounding[1]) in 32 bits"
        )
        #expect(difference <= (rounding.max() ?? 0))

        // Widened to 32 bits: every eighth image token.
        tower.update(parameters: tower.parameters().mapValues { $0.asType(.float32) })
        eval(tower)
        let wide = tower(pixels, grids: grids)
        let theirWide = try #require(extras["image_features_f32"])
        let rows = MLXArray(stride(from: 0, to: wide.dim(0), by: 8).map { Int32($0) })
        let wideDifference = abs(wide[rows] - theirWide).max().item(Float.self)
        ModelTests.note("released tower, 32-bit: largest difference \(wideDifference)")
        #expect(wideDifference < 1e-4)
    }
}

/// The released model with an image, against the reference's scores for the same prompt
/// and for the tokens it generated after it (decision 0006, point 5).
@Suite(
    .enabled(
        if: (Qwen4ExpModelFixture.moe ?? Qwen4ExpVisionModelFixture.setting) == "scores"
            && Qwen4ExpModelFixture.model != nil
            && Qwen4ExpVisionModelFixture.released(Qwen4ExpVisionModelFixture.scoreFile) != nil
    ),
    .serialized
)
struct Qwen4ExpVisionScoresTests {
    typealias Fixture = Qwen4ExpVisionModelFixture

    struct Distance: Sendable {
        var differences: [Float] = []
        var sameTop: [Bool] = []

        var median: Float { differences.sorted()[differences.count / 2] }
        var largest: Float { differences.max() ?? 0 }
        /// The same over the last `count` positions: the tokens generated after the prompt.
        func tail(_ count: Int) -> Distance {
            Distance(differences: Array(differences.suffix(count)), sameTop: Array(sameTop.suffix(count)))
        }
        var summary: String {
            String(
                format: "median %.3f, largest %.3f, same highest token at %d of %d",
                median,
                largest,
                sameTop.count { $0 },
                sameTop.count
            )
        }
    }

    struct Comparison: Sendable {
        var tokensMatch = false
        var positionsMatch = false
        var promptLength = 0
        var featureDifference: Float = 0
        var featureSpan: Float = 0
        var whole = Distance()
        var prepared = Distance()
        var flatPositions = Distance()
        var spatialErrors: (correct: Float, flat: Float)?
        var flatErrors: (correct: Float, flat: Float)?
        var noFeatures = Distance()
        /// The reference against itself, by the way it was fed: the largest difference
        /// over the same token ids at each position, and whether its highest token held.
        var spreads: [String: Distance] = [:]
        var seconds = 0.0
    }

    /// The port is held to being as close to the reference as the reference is to itself
    /// when it is fed another way or takes its general paths: the yardstick is the widest
    /// of those spreads, with half as much again allowed for what they do not include (the
    /// app's MLX is 0.32.2 and the reference's 0.32.4, and the reference's n-gram rows
    /// come through its own reader). The allowance is fixed here, not fitted to a result.
    static let allowance: Float = 1.5

    @Test func matchesTheReferenceOnTheReleasedWeights() async throws {
        ModelTests.locateMetalLibrary()
        let directory = try #require(Qwen4ExpModelFixture.model?.directory)
        let expectedURL = try #require(Fixture.released(Fixture.scoreFile))
        let imageData = try Data(contentsOf: try #require(Fixture.released("shapes.png")))
        let dump = ProcessInfo.processInfo.environment["LOCALAGENT_QWEN4_EXP_SCORES"].map(URL.init(fileURLWithPath:))

        let started = Date()
        let container = try await Qwen4ExpLoader.loadContainer(from: directory, using: LocalTokenizerLoader())
        ModelTests.note("loaded in \(Int(Date().timeIntervalSince(started))) s")
        // As the engine does for a response: without it a model of this size crawls.
        let wired = GPU.maxRecommendedWorkingSetBytes().map {
            WiredMemoryTicket(size: $0, policy: WiredFixedPolicy(limit: $0))
        }
        _ = await wired?.start()

        let found = try await container.perform { context -> Comparison in
            let began = Date()
            let expected = try loadArrays(url: expectedURL)
            func array(_ name: String) throws -> MLXArray { try #require(expected[name]) }
            let model = try #require(context.model as? Qwen4ExpModel)
            let tower = try #require(model.visionTower)
            var found = Comparison()

            // The request, through the model's own processor.
            let picture = try #require(CIImage(data: imageData))
            let input = UserInput(chat: [.user(Fixture.question, images: [.ciImage(picture)])])
            let prepared = try await context.processor.prepare(input: input)
            let tokens = prepared.text.tokens.asArray(Int32.self)
            let generated = try array("generated_ids").asArray(Int32.self)
            found.tokensMatch = tokens == (try array("input_ids").asArray(Int32.self))
            found.promptLength = tokens.count
            let image = try #require(prepared.image)
            let ids = MLXArray(tokens, [1, tokens.count])

            // The tower, as released, and the positions.
            let features = tower(image.pixels, grids: (image.frames ?? []).map { ($0.h, $0.w) })
            let theirFeatures = try array("image_features").asType(.float32)
            found.featureDifference = abs(features.asType(.float32) - theirFeatures).max().item(Float.self)
            found.featureSpan = abs(theirFeatures).max().item(Float.self)
            let first = try model.imageInputs(tokens: ids, image: image, cache: try model.newCache(parameters: nil))
            let theirPositions = try array("position_ids").asArray(Int32.self)
            let theirOffset = try array("rope_delta").asArray(Int32.self)
            found.positionsMatch =
                first.positions.asArray(Int32.self) == theirPositions && [Int32(first.offset)] == theirOffset

            // The reference's scores at the token ids that were kept.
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
                let top = argMax(scores, axis: -1).asArray(Int32.self)
                return Distance(differences: differences, sameTop: zip(top, theirTop[first...]).map { $0 == $1 })
            }
            /// The scores of the prompt's positions, fed as given, and of the tokens the
            /// reference generated after it, fed one at a time.
            func scores(first: (_ cache: [KVCache]) throws -> MLXArray) throws -> MLXArray {
                let cache = try model.newCache(parameters: nil)
                var rows = [try first(cache).asType(.float32)]
                eval(rows[0], cache)
                for token in generated {
                    let logits = model(MLXArray([token], [1, 1]), cache: cache)
                    eval(logits, cache)
                    rows.append(logits[0].asType(.float32))
                }
                return concatenated(rows, axis: 0)
            }

            // The prompt in one call, as the reference's server feeds it: every position.
            let whole = try scores { cache in
                let inputs = try model.imageInputs(tokens: ids, image: image, cache: cache)
                let logits = model.languageModel(
                    ids,
                    embeddings: inputs.embeddings,
                    positions: inputs.positions,
                    cache: cache
                )
                eval(logits, cache)
                model.remember(inputs, in: cache)
                return logits[0]
            }
            found.whole = distance(whole, from: 0)
            if let dump {
                try save(arrays: ["port, the prompt in one call": whole], url: dump)
            }

            // As the library feeds it: `prepare`, in chunks, which leaves the scores of the
            // prompt's last position.
            let fed = try scores { cache in
                let result = try model.prepare(
                    prepared,
                    cache: cache,
                    state: nil,
                    prefill: PrefillParameters(stepSize: 64)
                )
                guard case .logits(let last) = result else { throw CancellationError() }
                return last.logits[0]
            }
            found.prepared = distance(fed, from: tokens.count - 1)

            // What the comparison is sensitive to: the same prompt with every token's
            // position its index, and with the image tokens' own embeddings in place of
            // the tower's output.
            let flat = try scores { cache in
                let inputs = try model.imageInputs(tokens: ids, image: image, cache: cache)
                return model.languageModel(ids, embeddings: inputs.embeddings, positions: nil, cache: cache)[0]
            }
            found.flatPositions = distance(flat, from: 0)
            if Qwen4ExpModelFixture.moe != nil {
                // On Qwen4 the first 32 generated tokens can agree even with the wrong
                // coordinates. Run the same negative control on the reference, then
                // compare the scores where the positions differ, in the image itself.
                let imageToken = try #require(model.configuration.vision?.imageToken)
                let rows = MLXArray(tokens.indices.filter { tokens[$0] == Int32(imageToken) }.map(Int32.init))
                let spatialReference = try array("scores_sample").take(rows, axis: 0)
                let flatReference = try array("scores_flat_sample").take(rows, axis: 0)
                func errors(_ scores: MLXArray) -> (Float, Float) {
                    let sample = scores.take(rows, axis: 0).take(sampleIDs, axis: 1)
                    return (
                        abs(sample - spatialReference).mean().item(Float.self),
                        abs(sample - flatReference).mean().item(Float.self)
                    )
                }
                found.spatialErrors = errors(whole)
                found.flatErrors = errors(flat)
            }
            let blind = try scores { cache in
                let inputs = try model.imageInputs(tokens: ids, image: image, cache: cache)
                let logits = model.languageModel(ids, embeddings: nil, positions: inputs.positions, cache: cache)
                eval(logits, cache)
                model.remember(inputs, in: cache)
                return logits[0]
            }
            found.noFeatures = distance(blind, from: 0)

            for (key, value) in expected where key.hasPrefix("spread_") && key.hasSuffix("_ids") {
                let name = String(key.dropFirst("spread_".count).dropLast("_ids".count))
                let same = try array("spread_\(name)_same").asArray(Int32.self).map { $0 == 1 }
                found.spreads[name] = Distance(differences: value.asArray(Float.self), sameTop: same)
            }
            found.seconds = Date().timeIntervalSince(began)
            return found
        }
        _ = await wired?.end()

        ModelTests.note("prompt of \(found.promptLength) tokens; compared in \(Int(found.seconds)) s")
        ModelTests.note(
            "tower: largest difference \(found.featureDifference) on features that span ±\(found.featureSpan)"
        )
        ModelTests.note("port, the prompt in one call: \(found.whole.summary)")
        ModelTests.note("port, through prepare in chunks of 64: \(found.prepared.summary)")
        for (name, spread) in found.spreads.sorted(by: { $0.key < $1.key }) {
            ModelTests.note("reference against itself, \(name): \(spread.summary)")
        }
        let generated = 32
        ModelTests.note("over the \(generated) generated tokens: port \(found.whole.tail(generated).summary)")
        for (name, spread) in found.spreads.sorted(by: { $0.key < $1.key }) {
            ModelTests.note("over the generated tokens: reference, \(name): \(spread.tail(generated).summary)")
        }
        ModelTests.note(
            "positions as indices: \(found.flatPositions.summary); generated \(found.flatPositions.tail(generated).summary)"
        )
        ModelTests.note(
            "no tower output: \(found.noFeatures.summary); generated \(found.noFeatures.tail(generated).summary)"
        )

        #expect(found.tokensMatch)
        #expect(found.positionsMatch)
        let widest = try #require(found.spreads.values.map(\.largest).max())
        let widestMedian = try #require(found.spreads.values.map(\.median).max())
        let fewestSame = try #require(found.spreads.values.map { $0.sameTop.count { $0 } }.min())
        #expect(found.whole.largest <= widest * Self.allowance)
        #expect(found.whole.median <= widestMedian * Self.allowance)
        #expect(found.whole.sameTop.count { $0 } >= fewestSame - 2)
        // The tail the library's own entry point leaves: the last prompt position and the
        // generated tokens.
        #expect(found.prepared.largest <= widest * Self.allowance)
        // Where the scores mean most, over the tokens generated after the prompt, the
        // same yardstick again.
        let widestGenerated = try #require(found.spreads.values.map { $0.tail(generated).largest }.max())
        #expect(found.whole.tail(generated).largest <= widestGenerated * Self.allowance)
        // Each run must be closer to its matching reference over the image tokens.
        // Flash-Next's original fixture distinguishes positions by the generated tail.
        if Qwen4ExpModelFixture.moe != nil {
            let spatial = try #require(found.spatialErrors)
            let flat = try #require(found.flatErrors)
            ModelTests.note(
                "image score mean absolute errors, spatial and flat references: \(spatial), control \(flat)"
            )
            #expect(spatial.correct < spatial.flat)
            #expect(flat.flat < flat.correct)
        } else {
            #expect(found.flatPositions.tail(generated).largest > widestGenerated * Self.allowance)
        }
        #expect(found.noFeatures.tail(generated).largest > widestGenerated * Self.allowance)
        #expect(found.noFeatures.median > widestMedian * Self.allowance)
    }
}

/// The released model shown images through the app's own engine and service (decision
/// 0006, point 4): a picture with unmistakable content and a checkable question, a
/// follow-up that continues from the prompt cache, and an image in a later turn.
@Suite(
    .enabled(
        if: Qwen4ExpModelFixture.isEnabled && Qwen4ExpModelFixture.model != nil
            && Qwen4ExpVisionModelFixture.released("shapes.png") != nil
    ),
    .serialized
)
struct Qwen4ExpVisionEngineTests {
    typealias Fixture = Qwen4ExpVisionModelFixture

    struct Reply {
        var text = ""
        var thinking = ""
        var metrics = GenerationMetrics()
    }

    func ask(_ messages: [ChatMessage], conversation: UUID, maxTokens: Int = 600) async throws -> Reply {
        let model = try #require(Fixture.model)
        let request = GenerationRequest(
            conversationID: conversation,
            messages: messages,
            settings: GenerationSettings(temperature: 0, maxTokens: maxTokens, seed: 1)
        )
        var reply = Reply()
        var finished = false
        for await event in Qwen4ExpModelFixture.service.generate(request, using: model) {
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
        ModelTests.note(
            "\(reply.metrics.promptTokens) prompt tokens (\(reply.metrics.promptTokensCached) cached) at "
                + "\(Int(reply.metrics.promptTPS ?? 0)) tok/s, ttft \(Int(reply.metrics.ttftMs ?? 0)) ms, "
                + "\(reply.metrics.outputTokens) output tokens at "
                + String(format: "%.1f", reply.metrics.generationTPS ?? 0) + " tok/s, "
                + "load \(Int(reply.metrics.loadMs ?? 0)) ms, "
                + "MLX peak \((reply.metrics.peakMemoryBytes ?? 0) >> 20) MiB"
        )
        return reply
    }

    @Test func holdsAConversationAboutImages() async throws {
        let conversation = UUID()
        let question = ChatMessage(
            role: .user,
            content: Fixture.question,
            attachments: [try Fixture.attachment("shapes.png")]
        )
        let first = try await ask([question], conversation: conversation)
        let answer = first.text.lowercased()
        #expect(answer.contains("circle") && answer.contains("square"))
        #expect(answer.contains("red") && answer.contains("blue"))
        #expect(first.metrics.stopReason == .end)
        // Both prompts contain the same 140 image tokens. Their turn boundaries differ.
        let count = Qwen4ExpModelFixture.moe == nil ? 214 : 184
        #expect(first.metrics.promptTokens == count)

        // A follow-up in words: the image is not processed again.
        let followUp = ChatMessage(role: .user, content: "Which of the two shapes is on the left? One word.")
        let second = try await ask(
            [question, ChatMessage(role: .assistant, content: first.text), followUp],
            conversation: conversation
        )
        #expect(second.text.lowercased().contains("circle"))
        #expect(second.metrics.promptTokensCached >= count)

        // A second image in a later turn: the cache continues, and the new image is seen.
        let later = ChatMessage(
            role: .user,
            content: "What number is written in this new picture? Reply with the number only.",
            attachments: [try Fixture.attachment("sign.png")]
        )
        let third = try await ask(
            [
                question, ChatMessage(role: .assistant, content: first.text), followUp,
                ChatMessage(role: .assistant, content: second.text), later,
            ],
            conversation: conversation
        )
        #expect(third.text.contains("7391"))
        #expect(third.metrics.promptTokensCached >= second.metrics.promptTokens)

        // The first picture is still in the conversation.
        let fourth = try await ask(
            [
                question, ChatMessage(role: .assistant, content: first.text), followUp,
                ChatMessage(role: .assistant, content: second.text), later,
                ChatMessage(role: .assistant, content: third.text),
                ChatMessage(role: .user, content: "And what colour was the square in the first picture? One word."),
            ],
            conversation: conversation
        )
        #expect(fourth.text.lowercased().contains("blue"))
        #expect(fourth.metrics.promptTokensCached >= third.metrics.promptTokens)
    }

    /// A chat that starts text-only (running through the MTP speculative path) still keeps
    /// its earlier turn when an image arrives on a later turn.
    @Test func continuesATextChatWhenAnImageArrives() async throws {
        let conversation = UUID()
        let firstTurn = ChatMessage(
            role: .user,
            content: "Remember the secret codeword: MANGO. Reply with OK only."
        )
        let first = try await ask([firstTurn], conversation: conversation, maxTokens: 300)
        #expect(first.text.lowercased().contains("ok"))

        let secondTurn = ChatMessage(
            role: .user,
            content: "What number is written in this picture, and what was the secret codeword from my first message?",
            attachments: [try Fixture.attachment("sign.png")]
        )
        let secondMessages = [firstTurn, ChatMessage(role: .assistant, content: first.text), secondTurn]
        let model = try #require(Fixture.model)
        let counted = try await Qwen4ExpModelFixture.engine.promptTokenCount(
            for: GenerationRequest(
                conversationID: conversation,
                messages: secondMessages,
                settings: GenerationSettings(temperature: 0, maxTokens: 600, seed: 1)
            ),
            using: model.ref
        )
        let second = try await ask(
            secondMessages,
            conversation: conversation,
            maxTokens: 600
        )
        #expect(second.text.contains("7391"))
        #expect(second.text.lowercased().contains("mango"))
        #expect(second.metrics.promptTokens == counted)
    }
}
