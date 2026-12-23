import CoreImage
import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import Inference

/// A Qwen4-Exp model shown images, against its reference implementation, number for
/// number.
///
/// The fixtures are the small random language models of `Qwen4ExpReferenceTests` with a
/// vision tower added, two small images, and what the reference (oMLX's `qwen4_exp`, which
/// runs mlx-vlm's Qwen3-VL processor and tower) makes of them at every step: the pixels
/// its processor hands the tower, the tower's output, the sequence with that output merged
/// in, the tokens' positions, the n-gram rows, and the model's outputs. They are made by
/// `make_vision_fixtures.py` in the fixtures folder.
///
/// The prompt is 40 tokens: 3 of text, image A (6 tokens), 5 of text, image B (12 tokens,
/// resized by the processor), 10 of text; then 6 of text fed one at a time. Attention goes
/// sparse after 12 tokens, so blocks that start inside an image are scored and chosen.
///
/// - `vision-f32`: everything in 32-bit floats, which leaves no room for rounding.
/// - `vision-quant`: the released model's form. The language model quantized, the n-gram
///   table read from disk, and the tower in 16-bit floats, with heads 72 wide as in the
///   released model, which is what decides the attention kernel MLX runs.
@Suite(.serialized) struct Qwen4ExpVisionReferenceTests {
    struct Fixture {
        let directory: URL
        let model: Qwen4ExpModel
        let expected: [String: MLXArray]
        /// What the reference's processor makes of the images.
        let processed: [String: MLXArray]
        let tokens: [Int32]
        let settings: Qwen4ExpImageSettings

        /// The length of the prompt; the tokens after it are fed one at a time.
        let promptLength = 40

        static func folder(_ name: String) throws -> URL {
            try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/Qwen4Exp"))
        }

        init(_ variant: String) throws {
            ModelTests.locateMetalLibrary()
            directory = try Self.folder(variant)
            let configData = try Data(contentsOf: directory.appending(path: "config.json"))
            let base = try JSONDecoder.json5().decode(BaseConfiguration.self, from: configData)
            model = try Qwen4ExpModel(try Qwen4ExpConfiguration(configJSON: configData), directory: directory)
            try Qwen4ExpLoader.loadWeightsNow(into: model, from: directory, quantization: base.perLayerQuantization)
            model.train(false)
            expected = try loadArrays(url: directory.appending(path: "expected.safetensors"))
            processed = try loadArrays(url: try Self.folder("images").appending(path: "expected.safetensors"))
            tokens = try #require(expected["input_ids"]).asArray(Int32.self)
            settings = try Qwen4ExpImageSettings(
                preprocessorJSON: try Data(contentsOf: directory.appending(path: "preprocessor_config.json"))
            )
        }

        var vision: Qwen4ExpVisionConfiguration { model.configuration.vision! }

        /// An image of the fixtures, read and prepared by the app's own processing.
        func prepared(_ name: String) throws -> Qwen4ExpImageProcessing.Prepared {
            let url = try Self.folder("images").appending(path: "\(name).png")
            let image = try #require(CIImage(contentsOf: url))
            let pixels = Qwen4ExpPixels(droppingTransparencyOf: try Inkling2ImageReader.raster(of: image))
            return try Qwen4ExpImageProcessing.prepare(pixels, settings: settings)
        }

        /// Images as the model's processor hands them to the model.
        func processedImage(_ names: [String]) throws -> LMInput.ProcessedImage {
            let images = try names.map(prepared)
            let patches = images.reduce(0) { $0 + $1.patchRows * $1.patchColumns }
            return LMInput.ProcessedImage(
                pixels: MLXArray(images.flatMap(\.values), [patches, vision.patchValues]),
                frames: images.map { THW(1, $0.patchRows, $0.patchColumns) }
            )
        }

        func prompt() -> MLXArray {
            MLXArray(Array(tokens[..<promptLength]), [1, promptLength])
        }

        /// The model's output for every token: the prompt, with both images, fed in calls
        /// of the given lengths as the reference's server prefills it, and then one token
        /// at a time, continuing one cache throughout.
        func logits(prefill: [Int]) throws -> MLXArray {
            let cache = try model.newCache(parameters: nil)
            let inputs = try model.imageInputs(tokens: prompt(), image: try processedImage(["a", "b"]), cache: cache)
            var outputs: [MLXArray] = []
            var position = 0
            for length in prefill {
                let range = position..<position + length
                let output = model.languageModel(
                    prompt()[0..., range],
                    embeddings: inputs.embeddings[0..., range, 0...],
                    positions: inputs.positions[0..., range],
                    cache: cache
                )
                eval(output, cache)
                outputs.append(output[0])
                position += length
            }
            #expect(position == promptLength)
            model.remember(inputs, in: cache)
            outputs += try decode(cache: cache)
            return concatenated(outputs, axis: 0).asType(.float32)
        }

        /// The outputs for the tokens after the prompt, fed one at a time as text.
        func decode(cache: [KVCache]) throws -> [MLXArray] {
            try (promptLength..<tokens.count).map { index in
                let output = model(MLXArray([tokens[index]], [1, 1]), cache: cache)
                eval(output, cache)
                return output[0]
            }
        }

        /// How far `actual` is from the reference's answers of that name: the largest
        /// difference at each position.
        func differences(_ actual: MLXArray, from name: String) throws -> [Float] {
            let reference = try #require(expected[name])
            #expect(actual.shape == reference.shape)
            return abs(actual.asType(.float32) - reference).max(axis: -1).asArray(Float.self)
        }
    }

    static func summary(_ differences: [Float]) -> String {
        String(
            format: "largest %.6f, mean %.6f",
            differences.max() ?? 0,
            differences.reduce(0, +) / Float(max(differences.count, 1))
        )
    }

    // MARK: - The tower

    /// The tower's output for the reference's own pixels, in 32-bit floats: the same to a
    /// few millionths, on values that span about ±3. So is the step before the layers,
    /// where each patch has its interpolated position added.
    @Test func theTowerMatchesTheReference() throws {
        let fixture = try Fixture("vision-f32")
        let tower = try #require(fixture.model.visionTower)
        let pixels = concatenated([
            try #require(fixture.processed["a.pixel_values"]), try #require(fixture.processed["b.pixel_values"]),
        ])
        let grids: [Qwen4ExpVisionTower.Grid] = [(4, 6), (8, 6)]

        let embedded = try fixture.differences(tower.embedded(pixels, grids: grids), from: "vision_embedded")
        #expect(embedded.allSatisfy { $0 < 1e-5 }, "\(Self.summary(embedded))")
        let features = try fixture.differences(tower(pixels, grids: grids), from: "vision_features")
        #expect(features.allSatisfy { $0 < 1e-4 }, "\(Self.summary(features))")
        ModelTests.note("vision-f32 tower: embedded \(Self.summary(embedded)); features \(Self.summary(features))")
    }

    /// In 16-bit floats, as released, with heads 72 wide. The same operations in the same
    /// types give nearly the same numbers.
    @Test func theTowerMatchesTheReferenceInSixteenBits() throws {
        let fixture = try Fixture("vision-quant")
        let tower = try #require(fixture.model.visionTower)
        #expect(tower.dtype == .bfloat16)
        let pixels = concatenated([
            try #require(fixture.processed["a.pixel_values"]), try #require(fixture.processed["b.pixel_values"]),
        ])
        let output = tower(pixels, grids: [(4, 6), (8, 6)])
        #expect(output.dtype == .bfloat16)
        let features = try fixture.differences(output, from: "vision_features")
        ModelTests.note("vision-quant tower: features \(Self.summary(features))")
        #expect(features.allSatisfy { $0 < 0.05 }, "\(Self.summary(features))")
    }

    // MARK: - The sequence

    /// What the language model is handed for a prompt with images: the tower's output in
    /// the image tokens' places, from the app's own reading and preparing of the image
    /// files, and every token's position on its three planes.
    @Test(arguments: ["vision-f32", "vision-quant"])
    func mergesTheImagesIntoTheSequenceAsTheReferenceDoes(variant: String) throws {
        let fixture = try Fixture(variant)
        let inputs = try fixture.model.imageInputs(
            tokens: fixture.prompt(),
            image: try fixture.processedImage(["a", "b"]),
            cache: try fixture.model.newCache(parameters: nil)
        )
        let embeddings = try fixture.differences(inputs.embeddings[0], from: "inputs_embeds")
        ModelTests.note("\(variant) merged sequence: \(Self.summary(embeddings))")
        #expect(embeddings.allSatisfy { $0 < (variant == "vision-f32" ? 1e-4 : 0.05) }, "\(embeddings)")
        #expect(
            inputs.positions.asArray(Int32.self) == (try #require(fixture.expected["position_ids"])).asArray(Int32.self)
        )
        #expect([Int32(inputs.offset)] == (try #require(fixture.expected["rope_delta"])).asArray(Int32.self))
    }

    /// The n-gram layer hashes image tokens like any others: the rows it looks up around
    /// and inside the images are the reference's.
    @Test func looksUpTheReferencesTableRowsAroundImages() throws {
        let fixture = try Fixture("vision-f32")
        let layer = try #require(fixture.model.languageModel.backbone.layers.compactMap(\.ple).first)
        let hasher = layer.embedding.hasher
        let history = Array(repeating: hasher.eosToken, count: hasher.contextLength) + fixture.tokens.map(Int.init)
        let rows = hasher.rows(history: history, count: fixture.tokens.count)
        #expect(rows == (try #require(fixture.expected["ngram_indices"])).asArray(Int64.self).map(Int.init))
    }

    // MARK: - The model's outputs

    /// In 32-bit floats the two implementations agree to a few millionths at every
    /// position, on outputs that span about ±6.5, however the prompt is cut: whole, where
    /// a conversation's turns would be, inside both images, and a token at a time.
    @Test func matchesTheReferenceExactlyHoweverThePromptIsFed() throws {
        let fixture = try Fixture("vision-f32")
        let single = try fixture.logits(prefill: [fixture.promptLength])
        for (name, prefill) in [
            ("single", [fixture.promptLength]), ("chunked", [16, 16, 8]), ("chunked_inside_images", [8, 14, 18]),
            ("stepwise", Array(repeating: 1, count: fixture.promptLength)),
        ] {
            let differences = try fixture.differences(try fixture.logits(prefill: prefill), from: "logits_\(name)")
            ModelTests.note("vision-f32 \(name): \(Self.summary(differences))")
            #expect(differences.allSatisfy { $0 < 1e-4 }, "\(name): \(differences)")
        }

        // What was matched includes the positions' three planes and the tower's output:
        // the reference's own answers without either are far from these.
        #expect(try fixture.differences(single, from: "logits_flat_positions_diagnostic").contains { $0 > 0.5 })
        #expect(try fixture.differences(single, from: "logits_no_features_diagnostic").contains { $0 > 3 })
    }

    /// In the released model's formats the two round in different places, and so does the
    /// reference against itself: fed the same prompt whole, in three calls or a token at a
    /// time, its own outputs differ by up to 0.48 at a position and by 0.04 to 0.07 on
    /// average. The port is held to the same: nearly every position within 0.15 of the
    /// reference, none far off.
    @Test func matchesTheReferenceInTheReleasedFormats() throws {
        let fixture = try Fixture("vision-quant")
        for (name, prefill) in [
            ("single", [fixture.promptLength]), ("chunked", [16, 16, 8]), ("chunked_inside_images", [8, 14, 18]),
            ("stepwise", Array(repeating: 1, count: fixture.promptLength)),
        ] {
            let differences = try fixture.differences(try fixture.logits(prefill: prefill), from: "logits_\(name)")
            ModelTests.note(
                "vision-quant \(name): \(Self.summary(differences)), \(differences.count { $0 > 0.15 }) beyond 0.15"
            )
            #expect(differences.count { $0 > 0.15 } <= 3, "\(name): \(differences)")
            #expect(differences.allSatisfy { $0 < 1 }, "\(name): \(differences)")
        }
    }
}
