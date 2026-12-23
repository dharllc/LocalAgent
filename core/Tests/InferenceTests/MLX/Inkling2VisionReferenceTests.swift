import CoreImage
import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import Inference

/// The image path of Inkling 2 against its reference implementation, number for number.
///
/// The fixtures are small random models with a vision tower (three layers, 32 wide, two
/// heads, patches of 4 pixels merged two by two, a position table of 6 by 6) on the
/// language model of `Inkling2ReferenceTests` with 16 experts, and three small images. They
/// were made with oMLX's `inkling2`, the reference (`make_vision_fixtures.py`;
/// `docs/spec/inference.md`, "Inkling 2"), which also wrote down what it makes of the images
/// at every step: the pixels its processor cuts them into, the tower's features, the
/// embeddings of the prompt with the features in it, and its scores for the prompt however
/// it is fed.
///
/// The prompt is 50 tokens: 7 of text, image A (19 by 13 pixels: 6 tokens, padded on two
/// sides), 9 of text, image B (16 by 24, with transparency: 6 tokens), 6 of text; then 8 of
/// text, and a later turn of image C (5 by 12: 2 tokens) and 6 of text.
///
/// - `vision-f32`: everything in 32-bit floats.
/// - `vision-quant`: the released conversions' form. The language model as in `quant`; the
///   tower in 16-bit floats, as released.
@Suite(.serialized) struct Inkling2VisionReferenceTests {
    struct Fixture {
        let directory: URL
        let model: Inkling2Model
        let settings: Inkling2ImageSettings
        let expected: [String: MLXArray]
        let tokens: [Int32]

        /// The prompt that is fed first: up to the text after image B.
        let promptLength = 34
        /// Where the later turn begins: at image C.
        let laterTurn = 42

        init(_ variant: String) throws {
            ModelTests.locateMetalLibrary()
            directory = try #require(
                Bundle.module.url(forResource: variant, withExtension: nil, subdirectory: "Fixtures/Inkling2")
            )
            let configData = try Data(contentsOf: directory.appending(path: "config.json"))
            let base = try JSONDecoder.json5().decode(BaseConfiguration.self, from: configData)
            model = Inkling2Model(try Inkling2Configuration(configJSON: configData))
            // The library's own loading, as when the app loads the model.
            try loadWeights(modelDirectory: directory, model: model, perLayerQuantization: base.perLayerQuantization)
            model.train(false)
            settings = try Inkling2ImageSettings(
                processorConfigJSON: Data(contentsOf: directory.appending(path: "processor_config.json"))
            )
            expected = try loadArrays(url: directory.appending(path: "expected.safetensors"))
            tokens = try #require(expected["input_ids"]).asArray(Int32.self)
        }

        var realVocabulary: Int { model.configuration.unpaddedVocabularySize }

        /// The fixture images as files: what the port reads them from.
        static func imageURL(_ name: String) -> URL {
            Inkling2ImageFixture.directory.appending(path: "\(name).png")
        }

        /// The images cut into blocks by the port, from the image files: the tower's input.
        func blocks(of names: [String]) throws -> (pixels: MLXArray, grids: [(rows: Int, cols: Int)]) {
            let images = try names.map {
                settings.prepare(try Inkling2ImageReader.raster(contentsOf: Self.imageURL($0)))
            }
            let count = images.reduce(0) { $0 + $1.tokenCount }
            return (
                MLXArray(images.flatMap(\.values), [count, settings.blockHeight, settings.blockWidth, 3]),
                images.map { ($0.rows, $0.cols) }
            )
        }

        /// The prompt's embeddings, the images' features in place: from the image files
        /// through the port's own processor and tower.
        func embeddings() throws -> MLXArray {
            let (pixels, grids) = try blocks(of: ["a", "b", "c"])
            let features = try model.imageFeatures(pixels, grids: grids)
            return model.embeddings(of: MLXArray(tokens, [1, tokens.count]), imageFeatures: features)
        }

        /// The model's output for every token, fed as embeddings in calls of the given
        /// lengths and then one position at a time, continuing one cache throughout.
        func logits(lengths: [Int]) throws -> MLXArray {
            let embeddings = try embeddings()
            let cache = try model.newCache(parameters: nil)
            var outputs: [MLXArray] = []
            var position = 0
            for length in lengths + Array(repeating: 1, count: tokens.count - lengths.reduce(0, +)) {
                let hidden = model.backbone(embeddings: embeddings[0..., position..<(position + length)], cache: cache)
                let output = model.logits(hidden)
                eval(output, cache)
                outputs.append(output[0])
                position += length
            }
            return concatenated(outputs, axis: 0).asType(.float32)
        }

        /// A prepared prompt of some of the tokens, with the images that belong to them.
        func input(_ range: Range<Int>, images names: [String]) throws -> LMInput {
            let text = LMInput.Text(tokens: MLXArray(Array(tokens[range])))
            guard !names.isEmpty else { return LMInput(text: text) }
            let (pixels, grids) = try blocks(of: names)
            return LMInput(text: text, image: .init(pixels: pixels, frames: grids.map { THW(1, $0.rows, $0.cols) }))
        }

        /// The largest difference at each position between `actual` and the reference's
        /// answers of that name, over the tokens that exist.
        func differences(_ actual: MLXArray, from name: String) throws -> [Float] {
            let reference = try #require(expected[name])
            #expect(actual.shape == reference.shape)
            return abs(actual[0..., ..<realVocabulary] - reference[0..., ..<realVocabulary]).max(axis: -1)
                .asArray(Float.self)
        }

        /// The largest difference anywhere between `actual` and the reference's array.
        func difference(_ actual: MLXArray, from name: String) throws -> Float {
            let reference = try #require(expected[name])
            #expect(actual.shape == reference.shape)
            return abs(actual.asType(.float32) - reference).max().item(Float.self)
        }
    }

    /// The measured differences, for the record in docs/spec/inference.md.
    static func note(_ message: String) {
        print("[inkling2-vision] \(message)")
    }

    /// Whether every layer visit's cache holds `count` positions.
    static func holds(_ cache: [KVCache], _ count: Int) -> Bool {
        cache.allSatisfy { ($0 as? CacheList)?[0].offset == count }
    }

    static let schedules: [(name: String, lengths: [Int])] = [
        ("single", [34]), ("chunked", [10, 14, 10]), ("stepwise", []),
    ]

    // MARK: - The tower

    /// The tower's features for the three images, from the image files: in 32-bit floats
    /// within a few millionths of the reference's, on features that span about ±8. The
    /// reference's features with one part changed are in the fixture too, and each is far
    /// from the port's: 1.9 without the rotation, 1.6 with rows and columns swapped in it,
    /// 3.2 with the patches' positions taken row by row instead of block by block, 3.2
    /// without the position table, 1.3 without the class token, 5.4 without the scaling of
    /// the residuals.
    @Test func makesTheReferencesFeaturesOfAnImage() throws {
        let fixture = try Fixture("vision-f32")
        let (pixels, grids) = try fixture.blocks(of: ["a", "b", "c"])
        // The processor first: the same pixels, to the last bit.
        #expect(pixels.asArray(Float.self) == (try #require(fixture.expected["pixel_values"])).asArray(Float.self))
        #expect(grids.map { [$0.rows, $0.cols] } == [[2, 3], [3, 2], [2, 1]])

        let features = try fixture.model.imageFeatures(pixels, grids: grids)
        #expect(features.shape == [14, 64])
        let difference = try fixture.difference(features, from: "image_features")
        Self.note("vision-f32 features: \(difference)")
        #expect(difference < 1e-4)
        for (part, least) in [
            ("no_rotation", Float(1)), ("swapped_rotation_axes", 1), ("raster_order", 2), ("no_position_table", 2),
            ("no_class_token", 0.8), ("no_layer_scale", 3),
        ] {
            #expect(try fixture.difference(features, from: "features_\(part)_diagnostic") > least, "\(part)")
        }

        // Each image goes through the tower on its own: alone it gets the same features.
        let alone = try fixture.model.imageFeatures(pixels[6..<12], grids: [grids[1]])
        #expect(abs(alone - features[6..<12]).max().item(Float.self) < 1e-5)
    }

    /// With the tower in 16-bit floats, as the released conversions keep it, the port's
    /// features are the reference's to the last bit: both round at every step, in the same
    /// places, with the same MLX operations. The test allows 0.05.
    @Test func makesTheReferencesFeaturesInTheReleasedFormat() throws {
        let fixture = try Fixture("vision-quant")
        let (pixels, grids) = try fixture.blocks(of: ["a", "b", "c"])
        let features = try fixture.model.imageFeatures(pixels, grids: grids)
        #expect(features.dtype == .bfloat16)
        let difference = try fixture.difference(features, from: "image_features")
        Self.note("vision-quant features: \(difference)")
        #expect(difference < 0.05)
        #expect(try fixture.difference(features, from: "features_no_rotation_diagnostic") > 1)
    }

    /// Attention as the tower uses it, at the released tower's sizes (16 heads, 64 wide),
    /// against the same sums worked out number by number with no MLX. The fixtures' heads
    /// are 16 wide, and MLX has kernels of its own for the widths real models use.
    @Test(arguments: [(2, 16), (16, 64)])
    func attendsAsWorkedOutByHand(heads: Int, width: Int) {
        ModelTests.locateMetalLibrary()
        MLXRandom.seed(5)
        let length = 41
        let scale = Foundation.pow(Float(width), -0.5)
        let queries = MLXRandom.normal([1, heads, length, width])
        let keys = MLXRandom.normal([1, heads, length, width])
        let values = MLXRandom.normal([1, heads, length, width])
        let attended = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: scale,
            mask: nil
        )

        let (q, k, v) = (queries.asArray(Float.self), keys.asArray(Float.self), values.asArray(Float.self))
        var expected = [Float](repeating: 0, count: heads * length * width)
        for head in 0..<heads {
            for query in 0..<length {
                let scores: [Float] = (0..<length).map { key in
                    var score: Float = 0
                    for index in 0..<width {
                        score += q[(head * length + query) * width + index] * k[(head * length + key) * width + index]
                    }
                    return score * scale
                }
                let highest = scores.max() ?? 0
                let weights = scores.map { Foundation.exp($0 - highest) }
                let sum = weights.reduce(0, +)
                for key in 0..<length {
                    for index in 0..<width {
                        expected[(head * length + query) * width + index] +=
                            weights[key] / sum * v[(head * length + key) * width + index]
                    }
                }
            }
        }
        let byHand = MLXArray(expected, [1, heads, length, width])
        #expect(abs(attended - byHand).max().item(Float.self) < 1e-5)
        #expect(abs(byHand).max().item(Float.self) > 0.1)
    }

    /// The rotation by hand: a pair of channels turned by an angle.
    @Test func turnsPairsOfChannels() {
        ModelTests.locateMetalLibrary()
        let x = MLXArray([Float(1), 0, 0, 2], [1, 1, 4])
        let angle = Float.pi / 2
        let cos = MLXArray([Foundation.cos(angle), Foundation.cos(angle), 1, 1], [1, 1, 4])
        let sin = MLXArray([Foundation.sin(angle), Foundation.sin(angle), 0, 0], [1, 1, 4])
        let turned = Inkling2VisionAttention.rotated(x, cos: cos, sin: sin).asArray(Float.self)
        // (1, 0) a quarter turn on is (0, 1); the second pair is not turned.
        for (actual, wanted) in zip(turned, [Float(0), 1, 0, 2]) {
            #expect(abs(actual - wanted) < 1e-6)
        }
    }

    // MARK: - The prompt

    /// The image features take the place of the image tokens' embeddings, in order, and are
    /// not normalized as the tokens' own embeddings are: the reference's merged sequence.
    @Test func putsTheFeaturesWhereTheImageTokensAre() throws {
        let fixture = try Fixture("vision-f32")
        let embeddings = try fixture.embeddings()
        #expect(embeddings.shape == [1, 50, 64])
        let difference = try fixture.difference(embeddings[0], from: "input_embeddings")
        Self.note("vision-f32 merged sequence: \(difference)")
        #expect(difference < 1e-4)

        // The text positions are the tokens' own embeddings, the image positions are not.
        let plain = fixture.model.backbone.embeddings(of: MLXArray(fixture.tokens, [1, 50]))
        let changed = abs(embeddings - plain).max(axis: -1)[0].asArray(Float.self).map { $0 > 0.01 }
        let imageToken = Int32(fixture.model.configuration.imageTokenID)
        #expect(changed == fixture.tokens.map { $0 == imageToken })
        #expect(fixture.tokens.count { $0 == imageToken } == 14)
    }

    /// In 32-bit floats the scores for the whole prompt agree with the reference's to a few
    /// hundred-thousandths, on outputs that span about ±5, whether the prompt is fed in one
    /// call, in three (two of which end inside an image), or a position at a time. That is
    /// as close as the reference is to itself fed those three ways (0.000012).
    ///
    /// The reference's scores without the images (8.3 away) and with their features
    /// normalized like token embeddings (2.2 away) are in the fixture, and the port is far
    /// from both.
    @Test func matchesTheReferenceExactlyHoweverAPromptWithImagesIsFed() throws {
        let fixture = try Fixture("vision-f32")
        var single: MLXArray?
        for (name, lengths) in Self.schedules {
            let logits = try fixture.logits(lengths: lengths)
            let differences = try fixture.differences(logits, from: "logits_\(name)")
            Self.note("vision-f32 scores, \(name): \(differences.max() ?? 0)")
            #expect(differences.allSatisfy { $0 < 1e-4 }, "\(name): \(differences)")
            single = single ?? logits
        }
        let logits = try #require(single)
        for (part, least) in [("no_images", Float(4)), ("normalized_features", 1)] {
            let differences = try fixture.differences(logits, from: "logits_\(part)_diagnostic")
            #expect(differences.contains { $0 > least }, "\(part): \(differences)")
        }
    }

    /// In the released formats the two round in different places, and so does the
    /// reference against itself: fed in one call, in three, or a position at a time, its
    /// own scores differ by up to 0.19, on outputs that span ±5. The port is that close to
    /// it: within 0.23 fed in one call (one position of 50 beyond 0.15), 0.04 in three, and
    /// 0.06 a position at a time. One call is the furthest because there the reference
    /// attends with a kernel of its own, in half precision. The test allows 0.3, and three
    /// positions beyond 0.15.
    @Test func matchesTheReferenceInTheReleasedFormats() throws {
        let fixture = try Fixture("vision-quant")
        for (name, lengths) in Self.schedules {
            let logits = try fixture.logits(lengths: lengths)
            let differences = try fixture.differences(logits, from: "logits_\(name)")
            Self.note(
                "vision-quant scores, \(name): \(differences.max() ?? 0), "
                    + "\(differences.count { $0 > 0.15 }) positions beyond 0.15"
            )
            #expect(differences.allSatisfy { $0 < 0.3 }, "\(name): \(differences)")
            #expect(differences.count { $0 > 0.15 } <= 3, "\(name): \(differences)")
            let withoutImages = try fixture.differences(logits, from: "logits_no_images_diagnostic")
            #expect(withoutImages.contains { $0 > 4 }, "\(name): \(withoutImages)")
        }
    }

    // MARK: - As the library runs it

    /// A conversation as the library feeds one: the prompt with its two images through
    /// `prepare`, which runs the tower and leaves the scores of the prompt's last
    /// position; then tokens one at a time, as when a reply is generated after the images;
    /// then a later turn that brings a third image onto the same cache. The reference was
    /// fed the same way (each call given the pixels of its own images), and at every
    /// position that was scored the port agrees with it.
    @Test(arguments: [("vision-f32", Float(1e-4)), ("vision-quant", 0.3)])
    func continuesACachedPromptAfterAnImageAndTakesALaterOne(variant: String, tolerance: Float) throws {
        let fixture = try Fixture(variant)
        let model = fixture.model
        let reference = try #require(fixture.expected["logits_turns"])
        let cache = try model.newCache(parameters: nil)
        var largest: Float = 0
        func difference(_ logits: MLXArray, at position: Int) -> Float {
            let real = fixture.realVocabulary
            let difference = abs(logits.reshaped(-1)[..<real].asType(.float32) - reference[position, ..<real]).max()
                .item(Float.self)
            largest = max(largest, difference)
            return difference
        }
        func scores(of result: PrepareResult) throws -> MLXArray {
            guard case .logits(let output) = result else {
                Issue.record("a prompt with images is evaluated to its end")
                throw CancellationError()
            }
            #expect(output.logits.shape == [1, 1, model.configuration.vocabularySize])
            return output.logits
        }

        // The prompt, with images A and B.
        let prompt = try fixture.input(0..<fixture.promptLength, images: ["a", "b"])
        let first = try scores(of: model.prepare(prompt, cache: cache, state: nil, prefill: .init()))
        #expect(difference(first, at: fixture.promptLength - 1) < tolerance)
        #expect(Self.holds(cache, fixture.promptLength))

        // The tokens after it, one at a time: text, onto a cache that holds images.
        for position in fixture.promptLength..<fixture.laterTurn {
            let logits = model(MLXArray([fixture.tokens[position]], [1, 1]), cache: cache)
            eval(logits, cache)
            #expect(difference(logits, at: position) < tolerance, "position \(position)")
        }

        // A later turn with image C: the library hands over the whole conversation, and the
        // model gives back the part the cache does not hold, with that part's image alone.
        let whole = try fixture.input(0..<fixture.tokens.count, images: ["a", "b", "c"])
        let later = try #require(model.splitPreparedInput(whole, droppingFirst: fixture.laterTurn))
        #expect(later.text.tokens.asArray(Int32.self) == Array(fixture.tokens[fixture.laterTurn...]))
        #expect(later.image?.frames?.map { [$0.t, $0.h, $0.w] } == [[1, 2, 1]])
        #expect(later.image?.pixels.shape == [2, 8, 8, 3])
        let last = try scores(of: model.prepare(later, cache: cache, state: nil, prefill: .init()))
        #expect(difference(last, at: fixture.tokens.count - 1) < tolerance)
        #expect(Self.holds(cache, fixture.tokens.count))
        Self.note("\(variant) scores, as turns: \(largest)")
    }

    /// `prepare` takes a prompt with images in chunks, whatever their size and wherever
    /// they end, or in one piece when it is told not to chunk: the scores it leaves are the
    /// reference's each time, and the progress it reports ends at the whole prompt.
    @Test func preparesAPromptWithImagesInChunksOfAnySize() throws {
        let fixture = try Fixture("vision-f32")
        let prompt = try fixture.input(0..<fixture.promptLength, images: ["a", "b"])
        let reference = try #require(fixture.expected["logits_single"])
        let real = fixture.realVocabulary
        let variations: [(PrefillParameters, [Int])] = [
            // 33 positions in chunks of at most 8, evened out, and the last by itself.
            (.init(stepSize: 8), [7, 14, 21, 28, 33, 34]),
            (.init(stepSize: 8, chunking: .remainder), [8, 16, 24, 32, 33, 34]),
            (.init(stepSize: 512), [33, 34]),
            (.init(chunking: .unchunked), [34]),
        ]
        for (parameters, expectedProgress) in variations {
            let progress = ProgressLog()
            var prefill = parameters
            prefill.progress = { processed, total in progress.note(processed, of: total) }
            let cache = try fixture.model.newCache(parameters: nil)
            guard
                case .logits(let output) = try fixture.model.prepare(prompt, cache: cache, state: nil, prefill: prefill)
            else {
                Issue.record("a prompt with images is evaluated to its end")
                continue
            }
            let difference = abs(output.logits.reshaped(-1)[..<real] - reference[fixture.promptLength - 1, ..<real])
                .max().item(Float.self)
            #expect(difference < 1e-4, "\(expectedProgress)")
            #expect(progress.steps == expectedProgress)
            #expect(Self.holds(cache, fixture.promptLength))
        }
    }

    /// What `prepare` refuses: images for a model with no tower, and images that are not
    /// the ones the prompt marks.
    @Test func refusesImagesItCannotPlace() throws {
        let fixture = try Fixture("vision-f32")
        let cache = try fixture.model.newCache(parameters: nil)
        // Two images' worth of pixels for a prompt that marks one image's worth.
        let mismatched = LMInput(
            text: .init(tokens: MLXArray(Array(fixture.tokens[0..<15]))),
            image: try fixture.input(0..<34, images: ["a", "b"]).image
        )
        #expect(throws: Inkling2ImageError.placeholderMismatch(images: 2, placeholders: 6)) {
            try fixture.model.prepare(mismatched, cache: cache, state: nil, prefill: .init())
        }
        // Pixels that do not add up to their own grids.
        let (pixels, _) = try fixture.blocks(of: ["a"])
        let miscounted = LMInput(
            text: .init(tokens: MLXArray(Array(fixture.tokens[0..<15]))),
            image: .init(pixels: pixels, frames: [THW(1, 1, 1)])
        )
        #expect(throws: Inkling2ImageError.placeholderMismatch(images: 1, placeholders: 6)) {
            try fixture.model.prepare(miscounted, cache: cache, state: nil, prefill: .init())
        }

        // The text-only fixture has no tower.
        let textOnly = try Inkling2ReferenceTests.Fixture("f32")
        #expect(textOnly.model.visionTower == nil)
        #expect(throws: Inkling2ImageError.noVisionTower) {
            try textOnly.model.prepare(
                try fixture.input(0..<34, images: ["a", "b"]),
                cache: try textOnly.model.newCache(parameters: nil),
                state: nil,
                prefill: .init()
            )
        }
    }

    /// A prepared prompt is only divided where it can be: not inside an image, and not when
    /// it carries anything this model did not prepare.
    @Test func dividesAPreparedPromptOnlyBetweenImages() throws {
        let fixture = try Fixture("vision-f32")
        let model = fixture.model
        let whole = try fixture.input(0..<50, images: ["a", "b", "c"])

        // After image A, before B: B and C remain.
        let afterFirst = try #require(model.splitPreparedInput(whole, droppingFirst: 15))
        #expect(afterFirst.text.tokens.shape == [35])
        #expect(afterFirst.image?.frames?.map { [$0.h, $0.w] } == [[3, 2], [2, 1]])
        #expect(afterFirst.image?.pixels.shape == [8, 8, 8, 3])
        // After every image: text alone.
        let afterAll = try #require(model.splitPreparedInput(whole, droppingFirst: 45))
        #expect(afterAll.image == nil && afterAll.text.tokens.shape == [5])
        // Before any: all three.
        #expect(model.splitPreparedInput(whole, droppingFirst: 3)?.image?.frames?.count == 3)

        // Inside image A, and at either end.
        #expect(model.splitPreparedInput(whole, droppingFirst: 9) == nil)
        #expect(model.splitPreparedInput(whole, droppingFirst: 0) == nil)
        #expect(model.splitPreparedInput(whole, droppingFirst: 50) == nil)
        // A prompt of text, one with a mask, one in a batch, and one whose pixels are not
        // its grids'.
        let text = whole.text
        #expect(model.splitPreparedInput(LMInput(text: text), droppingFirst: 15) == nil)
        let masked = LMInput.Text(tokens: text.tokens, mask: MLXArray.ones([50]))
        #expect(model.splitPreparedInput(LMInput(text: masked, image: whole.image), droppingFirst: 15) == nil)
        let batched = LMInput.Text(tokens: text.tokens.reshaped(1, 50))
        #expect(model.splitPreparedInput(LMInput(text: batched, image: whole.image), droppingFirst: 15) == nil)
        let image = try #require(whole.image)
        let short = LMInput.ProcessedImage(pixels: image.pixels[2...], frames: image.frames)
        #expect(model.splitPreparedInput(LMInput(text: text, image: short), droppingFirst: 15) == nil)
        let framed = LMInput.ProcessedImage(pixels: image.pixels, frames: [THW(2, 7, 1)])
        #expect(model.splitPreparedInput(LMInput(text: text, image: framed), droppingFirst: 15) == nil)
        #expect(
            model.splitPreparedInput(LMInput(text: text, image: .init(pixels: image.pixels)), droppingFirst: 15) == nil
        )
    }

    /// A prompt of text alone goes the library's way, unchanged: one that fits a chunk is
    /// left whole for the token iterator, and a longer one is evaluated in chunks up to its
    /// last token. With the text-only fixture, whose answers the reference gave.
    @Test func preparesAPromptOfTextAsBefore() throws {
        let fixture = try Inkling2ReferenceTests.Fixture("f32")
        let model = fixture.model
        let prompt = LMInput(tokens: MLXArray(Array(fixture.tokens[0..<fixture.promptLength])))
        let reference = try #require(fixture.expected["logits_single"])
        let real = model.configuration.unpaddedVocabularySize

        // Short enough for one chunk: nothing is evaluated.
        let cache = try model.newCache(parameters: nil)
        guard case .tokens(let whole) = try model.prepare(prompt, cache: cache, state: nil, prefill: .init()) else {
            Issue.record("a short prompt of text is left to the token iterator")
            return
        }
        #expect(whole.tokens.asArray(Int32.self) == Array(fixture.tokens[0..<fixture.promptLength]))
        #expect(Self.holds(cache, 0))

        // In chunks of at most 16: 39 tokens in three even chunks, and the last left over.
        for (parameters, remaining) in [
            (PrefillParameters(stepSize: 16), 1), (PrefillParameters(stepSize: 16, chunking: .remainder), 8),
        ] {
            let cache = try model.newCache(parameters: nil)
            guard case .tokens(let rest) = try model.prepare(prompt, cache: cache, state: nil, prefill: parameters)
            else {
                Issue.record("a prompt of text is left to the token iterator")
                continue
            }
            #expect(rest.tokens.size == remaining)
            #expect(Self.holds(cache, fixture.promptLength - remaining))
            let logits = model(rest.tokens.reshaped(1, -1), cache: cache)
            let difference = abs(logits[0, -1, ..<real] - reference[fixture.promptLength - 1, ..<real]).max()
                .item(Float.self)
            #expect(difference < 1e-4)
        }
    }
}

/// The steps of progress a prefill reported.
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var reported: [Int] = []

    func note(_ processed: Int, of total: Int) {
        lock.withLock { reported.append(processed) }
    }

    var steps: [Int] { lock.withLock { reported } }
}
