import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import Inference

/// The Inkling 2 model against its reference implementation, number for number.
///
/// The fixtures are small random models (eight layers, 64 wide, 32 experts, a 128-token
/// vocabulary of which 120 are real) with the answers the reference implementation gives
/// for them: oMLX's `inkling2`, the only published implementation for MLX. They were made
/// with that code (`docs/spec/inference.md`, "Inkling 2"), and are small enough to run in
/// the default suite, on the GPU, in a few seconds each. The models are configured so that
/// a 48-token prompt exercises every part of the architecture: a loop of four layers run
/// three times, sliding layers with a window of 8 tokens and global layers whose position
/// bias reaches 12, both kinds at the start of a block and inside one, query scaling that
/// starts at position 16, and experts packed in each of the three formats (NVFP4 with a
/// scale per expert in layers 0 to 4, MXFP8 in layer 5, affine 4-bit in layers 6 and 7).
///
/// - `f32`: activations and all other weights as 32-bit floats, which leaves little room
///   for rounding. The experts are packed in this model too: the reference has no other
///   kind.
/// - `quant`: the released conversions' form. 16-bit activations, and the attention
///   projections, the embedding and the output head packed affine 8-bit.
@Suite(.serialized) struct Inkling2ReferenceTests {
    struct Fixture {
        let model: Inkling2Model
        let expected: [String: MLXArray]
        let tokens: [Int32]

        /// The length of the prompt; the tokens after it are fed one at a time.
        let promptLength = 40

        init(_ variant: String) throws {
            ModelTests.locateMetalLibrary()
            let directory = try #require(
                Bundle.module.url(forResource: variant, withExtension: nil, subdirectory: "Fixtures/Inkling2")
            )
            let configData = try Data(contentsOf: directory.appending(path: "config.json"))
            let base = try JSONDecoder.json5().decode(BaseConfiguration.self, from: configData)
            model = Inkling2Model(try Inkling2Configuration(configJSON: configData))
            // The library's own loading, as when the app loads the model.
            try loadWeights(modelDirectory: directory, model: model, perLayerQuantization: base.perLayerQuantization)
            model.train(false)
            expected = try loadArrays(url: directory.appending(path: "expected.safetensors"))
            tokens = try #require(expected["input_ids"]).asArray(Int32.self)
        }

        /// The model's output for every token, fed in calls of the given lengths and then
        /// one token at a time, continuing one cache throughout.
        func logits(prefill: [Int]) throws -> MLXArray {
            let cache = try model.newCache(parameters: nil)
            var outputs: [MLXArray] = []
            var position = 0
            for length in prefill + Array(repeating: 1, count: tokens.count - prefill.reduce(0, +)) {
                let input = MLXArray(Array(tokens[position..<position + length]), [1, length])
                let output = model(input, cache: cache)
                eval(output, cache)
                outputs.append(output[0])
                position += length
            }
            return concatenated(outputs, axis: 0).asType(.float32)
        }

        /// How far `actual` is from the reference's answers of that name: the largest
        /// difference at each position, over the tokens that exist.
        func differences(_ actual: MLXArray, from name: String) throws -> [Float] {
            let reference = try #require(expected[name])
            #expect(actual.shape == reference.shape)
            let real = model.configuration.unpaddedVocabularySize
            return abs(actual[0..., ..<real] - reference[0..., ..<real]).max(axis: -1).asArray(Float.self)
        }
    }

    static let schedules: [(name: String, prefill: [Int])] = [
        ("single", [40]), ("chunked", [16, 16, 8]), ("stepwise", []),
    ]

    /// In 32-bit floats the two implementations agree to a few hundred-thousandths, on
    /// outputs that span about ±5, however the prompt is fed. That is as close as the
    /// reference is to itself: fed the same tokens in one call or one at a time its own
    /// answers differ by up to 1e-5, because the loop's gates round their inputs to 16 bits
    /// whatever the model's precision, and a rounding that falls the other way shows.
    ///
    /// That closeness is what shows the arithmetic is the same. The reference's answers
    /// with one part switched off are in the fixture too, and are much further away: 0.74
    /// without the scaling of queries past position 16, 0.02 without the loop's messages
    /// (kept weak in this model, so that their rounding stays small), 6.2 without the
    /// position bias, 0.97 without the router's bias, 6.9 without the convolutions over a
    /// layer's outputs.
    @Test func matchesTheReferenceExactlyHoweverThePromptIsFed() throws {
        let fixture = try Fixture("f32")
        var single: MLXArray?
        for (name, prefill) in Self.schedules {
            let logits = try fixture.logits(prefill: prefill)
            let differences = try fixture.differences(logits, from: "logits_\(name)")
            #expect(differences.allSatisfy { $0 < 1e-4 }, "\(name): \(differences)")
            single = single ?? logits
        }
        let logits = try #require(single)
        for (part, least) in [
            ("log_scaling", Float(0.5)), ("loop_messages", 0.01), ("relative_bias", 3), ("router_bias", 0.5),
            ("convolutions", 3),
        ] {
            let differences = try fixture.differences(logits, from: "logits_no_\(part)_diagnostic")
            #expect(differences.contains { $0 > least }, "\(part): \(differences)")
        }
    }

    /// Tokens past the real vocabulary can never be produced: their scores are minus
    /// infinity.
    @Test func rulesOutThePaddingOfTheVocabulary() throws {
        let fixture = try Fixture("f32")
        let logits = try fixture.logits(prefill: [fixture.promptLength])
        let padding = logits[0..., fixture.model.configuration.unpaddedVocabularySize...]
        #expect(padding.dim(-1) == 8)
        #expect(padding.max().item(Float.self) == -Float.infinity)
    }

    /// With 16-bit activations the two cannot agree exactly: they round in different
    /// places. The yardstick is the reference against itself, fed the same tokens in one
    /// call, in three, or one at a time: its answers then differ by up to 0.13, on outputs
    /// that span ±5. The port is that close to it: within 0.14 fed in one call (3 positions
    /// of 48 beyond 0.1), 0.08 in three, and 0.03 one at a time. One call is the furthest
    /// because there the reference attends with a kernel of its own, in half precision,
    /// where this uses MLX's; one token at a time, both use MLX's.
    ///
    /// In this model the loop's gates are strong, and the reference's answers without them
    /// are 3.2 away.
    @Test func matchesTheReferenceInTheReleasedFormats() throws {
        let fixture = try Fixture("quant")
        for (name, prefill) in Self.schedules {
            let logits = try fixture.logits(prefill: prefill)
            let differences = try fixture.differences(logits, from: "logits_\(name)")
            #expect(differences.allSatisfy { $0 < (prefill.isEmpty ? 0.1 : 0.3) }, "\(name): \(differences)")
            #expect(differences.count { $0 > 0.1 } <= 4, "\(name): \(differences)")
            let withoutLoop = try fixture.differences(logits, from: "logits_no_loop_messages_diagnostic")
            #expect(withoutLoop.contains { $0 > 1 }, "\(name): \(withoutLoop)")
        }
    }

    /// Attention on its own, against the same sums worked out number by number, with no
    /// MLX. The fixtures cannot stand in for this: their heads are 16 wide, and MLX has
    /// kernels of its own for the widths real models use (the released model's is 128),
    /// which it takes for one query and for many alike. Checked here: several queries
    /// under a mask; the mask built in pieces, as it is past 40,000 tokens of context; and
    /// one query at a time against the keys before it, as when decoding. With and without
    /// a window, at the fixtures' sizes and at the released model's.
    @Test(arguments: [(0, false), (6, false), (0, true), (6, true)])
    func attendsAsWorkedOutByHand(window: Int, atReleasedSizes: Bool) {
        ModelTests.locateMetalLibrary()
        MLXRandom.seed(3)
        let (heads, kvHeads, width) = atReleasedSizes ? (24, 8, 128) : (3, 1, 8)
        let (total, reach) = (37, 6)
        let scale = Foundation.pow(Float(width), -0.5)
        let queries = MLXRandom.normal([1, heads, total, width])
        let keys = MLXRandom.normal([1, kvHeads, total, width])
        let values = MLXRandom.normal([1, kvHeads, total, width])
        // The bias for each distance back is a projection of a vector of the query's.
        let relative = MLXRandom.normal([1, total, heads, 4])
        let projection = MLXRandom.normal([4, reach])
        let bias = matmul(relative, projection)
        let sink = MLXRandom.normal([1, total, heads])

        // By hand: each query's scores for the keys it may see, the bias for how far back
        // each is, the sink's score, a softmax over them all, and the values weighted.
        let (q, k, v) = (queries.asArray(Float.self), keys.asArray(Float.self), values.asArray(Float.self))
        let (b, s) = (bias.asArray(Float.self), sink.asArray(Float.self))
        var expected = [Float](repeating: 0, count: heads * total * width)
        for head in 0..<heads {
            let kvHead = head / (heads / kvHeads)
            for query in 0..<total {
                let earliest = window > 0 ? max(0, query - window + 1) : 0
                var scores: [Float] = (earliest...query).map { key in
                    var score: Float = 0
                    for index in 0..<width {
                        score += q[(head * total + query) * width + index] * k[(kvHead * total + key) * width + index]
                    }
                    let back = query - key
                    return score * scale + (back < reach ? b[(query * heads + head) * reach + back] : 0)
                }
                scores.append(s[query * heads + head])
                let highest = scores.max() ?? 0
                let weights = scores.map { Foundation.exp($0 - highest) }
                let sum = weights.reduce(0, +)
                for (offset, key) in (earliest...query).enumerated() {
                    for index in 0..<width {
                        expected[(head * total + query) * width + index] +=
                            weights[offset] / sum * v[(kvHead * total + key) * width + index]
                    }
                }
            }
        }
        let byHand = MLXArray(expected, [1, heads, total, width])

        func masked(budget: Int) -> MLXArray {
            Inkling2.maskedAttention(
                queries: queries,
                keys: keys,
                values: values,
                bias: bias,
                sink: sink,
                scale: scale,
                window: window,
                maskBudget: budget
            )
        }
        #expect(abs(masked(budget: Inkling2.maskBudget) - byHand).max().item(Float.self) < 1e-5)
        // Sixteen queries at a time, the least a piece may be: three pieces.
        #expect(abs(masked(budget: 1) - byHand).max().item(Float.self) < 1e-5)

        // Each query on its own, against the keys up to it.
        let backward = Inkling2.backward(projection)
        let single = (0..<total).map { position in
            Inkling2.decodeAttention(
                queries: queries[0..., 0..., position...position],
                keys: keys[0..., 0..., ...position],
                values: values[0..., 0..., ...position],
                relative: relative[0, position],
                backwardProjection: backward,
                sink: sink[0, position],
                scale: scale,
                window: window
            )
        }
        #expect(abs(concatenated(single, axis: 2) - byHand).max().item(Float.self) < 1e-5)
        // The sink and the bias both matter: without either the answers are far off.
        #expect(abs(byHand).max().item(Float.self) > 0.1)
    }
}
