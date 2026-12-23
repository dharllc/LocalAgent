import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import Inference

/// The Qwen4-Exp model against its reference implementation, number for number.
///
/// The fixtures are small random models (four layers, 64 wide, a 100-token vocabulary)
/// with the answers the reference implementation gives for them: oMLX's `qwen4_exp`,
/// which is the only published implementation of the architecture. They were made with
/// that code (`docs/spec/inference.md`, "Qwen4-Exp"), and are small enough to run in the
/// default suite, on the GPU, in well under a second each. The models are configured so
/// that every part of the architecture is exercised by a 40-token prompt: both kinds of
/// layer, an n-gram embedding layer with end-of-document tokens inside the prompt, and
/// sparse attention switching on after 12 tokens.
///
/// - `dense-f32`: weights as 32-bit floats and the n-gram table plain, which leaves no
///   room for rounding: the answers agree to a few millionths.
/// - `quant`: 16-bit weights quantized the way MLX conversions are, the n-gram table
///   included, so the table's rows are decoded from packed bits read off the disk. This is
///   the released model's form.
@Suite(.serialized) struct Qwen4ExpReferenceTests {
    struct Fixture {
        let model: Qwen4ExpModel
        let expected: [String: MLXArray]
        let tokens: [Int32]

        /// The length of the prompt; the tokens after it are fed one at a time.
        let promptLength = 40

        /// - Parameter indexerBudget: Replaces the config's `indexer_budget`: how many
        ///   earlier tokens a query attends to before its attention goes sparse.
        /// - Parameter keepNGramInMemory: When `true`, loads the n-gram table into GPU
        ///   memory and hashes/gathers via Metal kernels instead of reading from disk.
        init(_ variant: String, indexerBudget: Int? = nil, keepNGramInMemory: Bool = false) throws {
            ModelTests.locateMetalLibrary()
            let directory = try #require(
                Bundle.module.url(forResource: variant, withExtension: nil, subdirectory: "Fixtures/Qwen4Exp")
            )
            let configData = try Data(contentsOf: directory.appending(path: "config.json"))
            let base = try JSONDecoder.json5().decode(BaseConfiguration.self, from: configData)
            var configuration = try Qwen4ExpConfiguration(configJSON: configData)
            if let indexerBudget { configuration.indexerBudget = indexerBudget }
            model = try Qwen4ExpModel(configuration, directory: directory)
            try Qwen4ExpLoader.loadWeightsNow(
                into: model,
                from: directory,
                quantization: base.perLayerQuantization,
                keepNGramInMemory: keepNGramInMemory
            )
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
        /// difference at each position.
        func differences(_ actual: MLXArray, from name: String) throws -> [Float] {
            let reference = try #require(expected[name])
            #expect(actual.shape == reference.shape)
            return abs(actual - reference).max(axis: -1).asArray(Float.self)
        }
    }

    /// In 32-bit floats the two implementations agree to a few millionths, on outputs
    /// that span about ±7. That is what shows the arithmetic is the same: a wrong formula
    /// anywhere moves the outputs by 0.5 or more, and the reference's own answers with
    /// sparse attention switched off differ from its real ones by 0.8.
    @Test func matchesTheReferenceExactlyHoweverThePromptIsFed() throws {
        let fixture = try Fixture("dense-f32")
        let single = try fixture.logits(prefill: [fixture.promptLength])
        #expect(try fixture.differences(single, from: "logits_single").allSatisfy { $0 < 1e-4 })
        let chunked = try fixture.logits(prefill: [16, 16, 8])
        #expect(try fixture.differences(chunked, from: "logits_chunked").allSatisfy { $0 < 1e-4 })
        let stepwise = try fixture.logits(prefill: [])
        #expect(try fixture.differences(stepwise, from: "logits_stepwise").allSatisfy { $0 < 1e-4 })

        // Sparse attention is part of what was matched.
        #expect(try fixture.differences(single, from: "logits_dense_attention_diagnostic").contains { $0 > 0.5 })
    }

    /// Below the indexer's budget nothing is left out, and a layer attends to everything
    /// before each token: the case of every conversation shorter than 2,048 tokens with
    /// the released model. The reference's answers for it are its diagnostic run with the
    /// budget raised out of reach.
    @Test func matchesTheReferenceWhileAttentionIsDense() throws {
        let fixture = try Fixture("dense-f32", indexerBudget: 4096)
        let single = try fixture.logits(prefill: [fixture.promptLength])
        #expect(try fixture.differences(single, from: "logits_dense_attention_diagnostic").allSatisfy { $0 < 1e-4 })
        // A later call attends to what the cache holds and, causally, to its own tokens.
        let chunked = try fixture.logits(prefill: [16, 16, 8])
        #expect(try fixture.differences(chunked, from: "logits_dense_attention_diagnostic").allSatisfy { $0 < 1e-4 })
        let stepwise = try fixture.logits(prefill: [])
        #expect(try fixture.differences(stepwise, from: "logits_dense_attention_diagnostic").allSatisfy { $0 < 1e-4 })
    }

    /// With quantized 16-bit weights the two cannot agree exactly: they round in different
    /// places. The yardstick is the reference against itself, fed the same tokens in one
    /// call, in three, or one at a time: its answers then differ by up to 0.1 at most
    /// positions, and by more at the odd position where two experts score so nearly the
    /// same that rounding decides which one a token is sent to. So nearly every position
    /// must be within 0.15, and none far off.
    @Test func matchesTheReferenceWithQuantizedWeightsAndTheTableOnDisk() throws {
        let fixture = try Fixture("quant")
        for (name, prefill) in [("single", [fixture.promptLength]), ("chunked", [16, 16, 8]), ("stepwise", [])] {
            let differences = try fixture.differences(try fixture.logits(prefill: prefill), from: "logits_\(name)")
            #expect(differences.count { $0 > 0.15 } <= 2, "\(name): \(differences)")
            #expect(differences.allSatisfy { $0 < 1 }, "\(name): \(differences)")
        }
    }

    /// The table rows the n-gram layer looks up, which the logits alone would not pin
    /// down: a wrong row changes the output only slightly.
    @Test func looksUpTheReferencesTableRows() throws {
        let fixture = try Fixture("dense-f32")
        let layer = try #require(fixture.model.languageModel.backbone.layers.compactMap(\.ple).first)
        let hasher = layer.embedding.hasher
        let history = Array(repeating: hasher.eosToken, count: hasher.contextLength) + fixture.tokens.map(Int.init)

        let rows = hasher.rows(history: history, count: fixture.tokens.count)

        let prompt = try #require(fixture.expected["ngram_indices"]).asArray(Int64.self)
        let decode = try #require(fixture.expected["ngram_indices_decode"]).asArray(Int64.self)
        #expect(rows == (prompt + decode).map(Int.init))
    }

    @Test func failedTableUploadKeepsDiskLookupsAvailable() throws {
        let fixture = try Fixture("quant")
        let layer = try #require(fixture.model.languageModel.backbone.layers.compactMap(\.ple).first)
        let table = layer.embedding.table
        let expected = table([0, 1]).asArray(Float.self)

        table.loadIntoMemory { _ in throw NGramTableError.chunkMappingFailed }
        #expect(!table.isResidentInMemory)
        #expect(table([0, 1]).asArray(Float.self) == expected)

        table.loadIntoMemory()
        #expect(table.isResidentInMemory)
    }

    /// With the n-gram table loaded into GPU memory and hashed/gathered in Metal kernels,
    /// outputs match the reference identically across both plain 32-bit and quantized weights.
    @Test func matchesTheReferenceWithNGramTableInMemory() throws {
        let dense = try Fixture("dense-f32", keepNGramInMemory: true)
        for (name, prefill) in [("single", [dense.promptLength]), ("chunked", [16, 16, 8]), ("stepwise", [])] {
            let diffs = try dense.differences(try dense.logits(prefill: prefill), from: "logits_\(name)")
            #expect(diffs.allSatisfy { $0 < 1e-4 }, "dense \(name): max \(diffs.max() ?? 0)")
        }

        let quant = try Fixture("quant", keepNGramInMemory: true)
        for (name, prefill) in [("single", [quant.promptLength]), ("chunked", [16, 16, 8]), ("stepwise", [])] {
            let diffs = try quant.differences(try quant.logits(prefill: prefill), from: "logits_\(name)")
            #expect(diffs.count { $0 > 0.15 } <= 2, "quant \(name): \(diffs)")
            #expect(diffs.allSatisfy { $0 < 1 }, "quant \(name): \(diffs)")
        }
    }

    /// Rewinding a 4-token speculative verify pass to `keep = 1, 2, 3, 4` tokens reproduces
    /// exact sequential decoding across DeltaNet, PLE n-gram, full-attention KV, and sparse
    /// indexer caches (even after sparse attention activates past token 12).
    @Test func rollbackMatchesSequentialDecodingExactly() throws {
        let fixture = try Fixture("dense-f32", keepNGramInMemory: true)
        let prefixLen = 20
        let verifyLen = 4
        let followLen = 6
        let prefix = MLXArray(Array(fixture.tokens[..<prefixLen]), [1, prefixLen])
        let verify = MLXArray(Array(fixture.tokens[prefixLen..<(prefixLen + verifyLen)]), [1, verifyLen])

        for keep in 1...verifyLen {
            // Path A: verify `verifyLen` tokens at once, then rollback to `keep`, then decode `followLen` tokens.
            let cacheA = try fixture.model.newCache(parameters: nil)
            let preA = fixture.model.languageModel(prefix, cache: cacheA)
            eval(preA, cacheA)

            let rb = Qwen4ExpVerifyRollback()
            let (verLogits, _) = fixture.model.languageModel.forwardWithStreams(verify, cache: cacheA, rollback: rb)
            eval(verLogits, cacheA)
            rb.rollback(cache: cacheA, keep: keep, total: verifyLen)
            eval(cacheA)

            var outA: [MLXArray] = []
            for step in 0..<followLen {
                let tok = MLXArray([fixture.tokens[prefixLen + keep + step]], [1, 1])
                let out = fixture.model.languageModel(tok, cache: cacheA)
                eval(out, cacheA)
                outA.append(out[0, 0])
            }

            // Path B: feed only `keep` tokens sequentially, then decode the exact same `followLen` tokens.
            // Also checks every verify position's `.multiBlocks` logits against sequential decoding.
            let cacheB = try fixture.model.newCache(parameters: nil)
            let preB = fixture.model.languageModel(prefix, cache: cacheB)
            eval(preB, cacheB)
            for step in 0..<(keep + followLen) {
                let tok = MLXArray([fixture.tokens[prefixLen + step]], [1, 1])
                let out = fixture.model.languageModel(tok, cache: cacheB)
                eval(out, cacheB)
                if step < keep {
                    let vDiff = abs(verLogits[0, step] - out[0, 0]).max().item(Float.self)
                    #expect(vDiff < 1e-4, "multiBlocks verify keep=\(keep) pos=\(step) diff=\(vDiff)")
                } else {
                    let diff = abs(outA[step - keep] - out[0, 0]).max().item(Float.self)
                    #expect(diff < 1e-4, "keep=\(keep) step=\(step - keep) diff=\(diff)")
                }
            }
        }
    }

    /// `Qwen4ExpMTPTokenIterator` matches greedy sequential decoding token-for-token in
    /// `float32` across draft counts and multi-turn cache reuse, keeps per-iterator RNG
    /// isolated across overlapping iterators, and stays within quantized rounding tolerance
    /// on 16-bit weights.
    @Test func mtpSpeculativeDecodingMatchesGreedyAndReproducesSeededSampling() throws {
        let fixture = try Fixture("dense-f32", keepNGramInMemory: true)
        let mtpHead = withRandomState(MLXRandom.RandomState(seed: 123)) {
            Qwen4ExpMTPHead(fixture.model.configuration)
        }
        eval(mtpHead)
        mtpHead.prepare()

        let prompt = Array(fixture.tokens[..<20]).map(Int.init)
        let generateCount = 12

        // Plain sequential greedy reference.
        let refCache = try fixture.model.newCache(parameters: nil)
        var refLogits = fixture.model.languageModel(
            MLXArray(prompt.map(Int32.init), [1, prompt.count]),
            cache: refCache
        )
        eval(refLogits, refCache)
        var expectedGreedy: [Int] = []
        for _ in 0..<generateCount {
            let next = argMax(refLogits[0, -1], axis: -1).item(Int.self)
            expectedGreedy.append(next)
            refLogits = fixture.model.languageModel(MLXArray([Int32(next)], [1, 1]), cache: refCache)
            eval(refLogits, refCache)
        }

        // Greedy MTP invariance across draftCount = 1 and 2, plus prefill progress reporting.
        for draftCount in [1, 2] {
            let progress = Qwen4ExpVisionSessionTests.ProgressLog()
            var params = GenerateParameters(maxTokens: generateCount, temperature: 0, seed: 1)
            params.prefill.stepSize = 8
            params.prefill.progress = { processed, total in progress.add(processed, total) }
            let session = try Qwen4ExpMTPSession(model: fixture.model, mtpHead: mtpHead)
            let iterator = try Qwen4ExpMTPTokenIterator(
                promptTokens: prompt,
                model: fixture.model,
                mtpHead: mtpHead,
                session: session,
                parameters: params,
                draftCount: draftCount
            )
            var produced: [Int] = []
            while let token = iterator.next() {
                produced.append(token)
            }
            iterator.finalizeSession()
            #expect(produced == expectedGreedy, "draftCount=\(draftCount)")
            #expect(progress.last == [prompt.count, prompt.count])
        }

        // Multi-turn cache reuse after an early stop matches a cold run on the extended prompt.
        let session = try Qwen4ExpMTPSession(model: fixture.model, mtpHead: mtpHead)
        let turn1 = try Qwen4ExpMTPTokenIterator(
            promptTokens: prompt,
            model: fixture.model,
            mtpHead: mtpHead,
            session: session,
            parameters: GenerateParameters(maxTokens: 5, temperature: 0, seed: 1),
            draftCount: 2
        )
        var turn1Tokens: [Int] = []
        while let token = turn1.next() { turn1Tokens.append(token) }
        turn1.finalizeSession()
        let cachedAfterTurn1 = session.cachedTokens.count
        #expect(
            cachedAfterTurn1 == prompt.count + turn1Tokens.count - 1
                || cachedAfterTurn1 == prompt.count + turn1Tokens.count
        )

        let extendedPrompt = prompt + turn1Tokens + [7, 13, 21]
        let turn2Progress = Qwen4ExpVisionSessionTests.ProgressLog()
        var turn2Params = GenerateParameters(maxTokens: 8, temperature: 0, seed: 1)
        turn2Params.prefill.progress = { processed, total in turn2Progress.add(processed, total) }
        let turn2Warm = try Qwen4ExpMTPTokenIterator(
            promptTokens: extendedPrompt,
            model: fixture.model,
            mtpHead: mtpHead,
            session: session,
            parameters: turn2Params,
            draftCount: 1
        )
        #expect(turn2Warm.cachedPromptTokenCount == cachedAfterTurn1)
        #expect(turn2Progress.last == [turn2Warm.processedPromptTokenCount, turn2Warm.processedPromptTokenCount])
        var warmOut: [Int] = []
        while let token = turn2Warm.next() { warmOut.append(token) }
        turn2Warm.finalizeSession()

        let coldSession = try Qwen4ExpMTPSession(model: fixture.model, mtpHead: mtpHead)
        let turn2Cold = try Qwen4ExpMTPTokenIterator(
            promptTokens: extendedPrompt,
            model: fixture.model,
            mtpHead: mtpHead,
            session: coldSession,
            parameters: GenerateParameters(maxTokens: 8, temperature: 0, seed: 1),
            draftCount: 1
        )
        var coldOut: [Int] = []
        while let token = turn2Cold.next() { coldOut.append(token) }
        #expect(warmOut == coldOut)

        // Seeded stochastic rejection sampling reproduces identically even when another
        // seeded iterator overlaps on every step (proving per-iterator RandomState isolation).
        func makeStochasticIterator(seed: UInt64) throws -> Qwen4ExpMTPTokenIterator {
            let s = try Qwen4ExpMTPSession(model: fixture.model, mtpHead: mtpHead)
            return try Qwen4ExpMTPTokenIterator(
                promptTokens: prompt,
                model: fixture.model,
                mtpHead: mtpHead,
                session: s,
                parameters: GenerateParameters(maxTokens: 10, temperature: 0.8, topP: 0.9, topK: 20, seed: seed),
                draftCount: 1
            )
        }
        let isolated = try makeStochasticIterator(seed: 42)
        var runA: [Int] = []
        while let token = isolated.next() { runA.append(token) }
        isolated.finalizeSession()

        let overlapped = try makeStochasticIterator(seed: 42)
        let interferer = try makeStochasticIterator(seed: 14)
        var runB: [Int] = []
        while let token = overlapped.next() {
            runB.append(token)
            _ = interferer.next()
        }
        overlapped.finalizeSession()
        interferer.finalizeSession()
        #expect(runA.count == 10)
        #expect(runA == runB)
        #expect(runA.allSatisfy { $0 >= 0 && $0 < fixture.model.configuration.vocabularySize })

        // Quantized fixture: MTP verify + rollback runs cleanly across sparse attention and
        // stays close to single-token logits (within the quantized rounding envelope).
        let quant = try Fixture("quant", keepNGramInMemory: true)
        let quantHead = withRandomState(MLXRandom.RandomState(seed: 123)) {
            Qwen4ExpMTPHead(quant.model.configuration)
        }
        eval(quantHead)
        quantHead.prepare()
        let qSession = try Qwen4ExpMTPSession(model: quant.model, mtpHead: quantHead)
        let qIter = try Qwen4ExpMTPTokenIterator(
            promptTokens: prompt,
            model: quant.model,
            mtpHead: quantHead,
            session: qSession,
            parameters: GenerateParameters(maxTokens: 8, temperature: 0, seed: 1),
            draftCount: 1
        )
        var qOut: [Int] = []
        while let token = qIter.next() { qOut.append(token) }
        qIter.finalizeSession()
        #expect(qOut.count == 8)
        #expect(qOut.allSatisfy { $0 >= 0 && $0 < quant.model.configuration.vocabularySize })
        // Check that post-rollback continuation from `qSession.mainCache` matches a cold
        // single-token pass of the same prefix within quantized rounding.
        let qNextToken = MLXArray([Int32(qOut.last!)], [1, 1])
        let warmNextLogits = quant.model.languageModel(qNextToken, cache: qSession.mainCache).asType(.float32)
        let coldQuantCache = try quant.model.newCache(parameters: nil)
        let coldPrefix = qSession.cachedTokens + [qOut.last!]
        let coldNextLogits = quant.model.languageModel(
            MLXArray(coldPrefix.map(Int32.init), [1, coldPrefix.count]),
            cache: coldQuantCache
        )[0..., (-1)..., 0...].asType(.float32)
        let quantDiff = abs(warmNextLogits - coldNextLogits).max().item(Float.self)
        #expect(quantDiff < 0.25, "quantized post-MTP diff \(quantDiff)")
    }

    /// `Qwen4ExpMTPTokenIterator.filteredProbabilities` matches `MLXLMCommon.TopPSampler`:
    /// untempered `top_p → min_p → top_k` (including exact tie handling) with temperature
    /// applied last.
    @Test func mtpFilteredProbabilitiesMatchTopPSamplerOrder() {
        // 1. top_p before top_k: [0.60, 0.25, 0.15] with topP=0.7, topK=2, temp=1 retains 2 tokens.
        let logits1 = log(MLXArray([Float(0.60), 0.25, 0.15]))
        let probs1 = Qwen4ExpMTPTokenIterator.filteredProbabilities(
            logits: logits1,
            parameters: GenerateParameters(temperature: 1.0, topP: 0.7, topK: 2)
        ).asArray(Float.self)
        #expect(abs(probs1[0] - (0.60 / 0.85)) < 1e-5)
        #expect(abs(probs1[1] - (0.25 / 0.85)) < 1e-5)
        #expect(probs1[2] == 0)

        // 2. Untempered top_p before temperature: [2, 1, 0] has untempered softmax [0.665, 0.245, 0.090],
        //    so topP=0.95 keeps all 3 tokens before temperature=0.7 sharpens them (applying temperature
        //    first would give [0.771, 0.185, 0.044] and drop token 2).
        let probs2 = Qwen4ExpMTPTokenIterator.filteredProbabilities(
            logits: MLXArray([Float(2.0), 1.0, 0.0]),
            parameters: GenerateParameters(temperature: 0.7, topP: 0.95)
        ).asArray(Float.self)
        #expect(probs2[2] > 0.03)
        #expect(abs(probs2.reduce(0, +) - 1) < 1e-5)

        // 3. Exact top_k with ties: 4 tied tokens with topK=2 keeps exactly 2 tokens.
        let probs3 = Qwen4ExpMTPTokenIterator.filteredProbabilities(
            logits: MLXArray([Float(1.0), 1.0, 1.0, 1.0]),
            parameters: GenerateParameters(temperature: 1.0, topP: 1.0, topK: 2)
        ).asArray(Float.self)
        #expect(probs3.count { $0 > 0 } == 2)
        #expect(abs(probs3.reduce(0, +) - 1) < 1e-5)

        // 4. min_p filtering on untempered probabilities: [0.80, 0.15, 0.05] with minP=0.1 drops 0.05.
        let probs4 = Qwen4ExpMTPTokenIterator.filteredProbabilities(
            logits: log(MLXArray([Float(0.80), 0.15, 0.05])),
            parameters: GenerateParameters(temperature: 1.0, topP: 1.0, minP: 0.1)
        ).asArray(Float.self)
        #expect(probs4[0] > 0 && probs4[1] > 0 && probs4[2] == 0)
    }
}
