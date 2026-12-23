import AppCore
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN

// MARK: - O(1) speculative verify rollback

/// Captures lightweight references to intermediate cache states during a speculative verify
/// forward pass (`L = K + 1` tokens) so rejected draft tokens can be unwound cleanly (O(1)
/// trim for KV, sparse indexer, and PLE caches; lazy DeltaNet state replay only on rejection).
final class Qwen4ExpVerifyRollback {
    private struct DeltaNetSnapshot {
        var convInput: MLXArray
        var convKernel: Int
        var initialSSMState: MLXArray?
        var q: MLXArray
        var k: MLXArray
        var v: MLXArray
        var a: MLXArray
        var b: MLXArray
        var aLog: MLXArray
        var dtBias: MLXArray
        var useKernel: Bool
    }

    private struct PLEConvSnapshot {
        var convInput: MLXArray
        var convStateLength: Int
    }

    private struct PLENgramSnapshot {
        var combinedTokens: MLXArray
        var contextLength: Int
    }

    private struct FullAttentionSnapshot {
        var pastBefore: Int
        var blockSize: Int
        var pendingKeys: MLXArray
        var savedWaitingLen: Int
        var pendingPositions: MLXArray?
    }

    private var deltaNet: [Int: DeltaNetSnapshot] = [:]
    private var pleConv: [Int: PLEConvSnapshot] = [:]
    private var pleNgram: [Int: PLENgramSnapshot] = [:]
    private var fullAttn: [Int: FullAttentionSnapshot] = [:]
    /// Tracks how many tokens of the recorded forward pass are currently still in `cache`
    /// so repeated `rollback` calls (e.g. round rollback + early-stop finalize) only trim
    /// the additional delta from `KVCacheSimple`.
    private var currentKept: Int?

    func recordDeltaNet(
        layerIndex: Int,
        convInput: MLXArray,
        convKernel: Int,
        initialSSMState: MLXArray?,
        q: MLXArray,
        k: MLXArray,
        v: MLXArray,
        a: MLXArray,
        b: MLXArray,
        aLog: MLXArray,
        dtBias: MLXArray,
        useKernel: Bool
    ) {
        deltaNet[layerIndex] = DeltaNetSnapshot(
            convInput: convInput,
            convKernel: convKernel,
            initialSSMState: initialSSMState,
            q: q,
            k: k,
            v: v,
            a: a,
            b: b,
            aLog: aLog,
            dtBias: dtBias,
            useKernel: useKernel
        )
    }

    func recordPLEConv(layerIndex: Int, convInput: MLXArray, convStateLength: Int) {
        pleConv[layerIndex] = PLEConvSnapshot(convInput: convInput, convStateLength: convStateLength)
    }

    func recordPLENgram(layerIndex: Int, combinedTokens: MLXArray, contextLength: Int) {
        pleNgram[layerIndex] = PLENgramSnapshot(combinedTokens: combinedTokens, contextLength: contextLength)
    }

    func recordFullAttention(
        layerIndex: Int,
        pastBefore: Int,
        blockSize: Int,
        pendingKeys: MLXArray,
        savedWaitingLen: Int,
        pendingPositions: MLXArray?
    ) {
        fullAttn[layerIndex] = FullAttentionSnapshot(
            pastBefore: pastBefore,
            blockSize: blockSize,
            pendingKeys: pendingKeys,
            savedWaitingLen: savedWaitingLen,
            pendingPositions: pendingPositions
        )
    }

    /// Rewinds `cache` so it holds exactly the first `keep` of the `total` tokens processed
    /// in the recorded forward pass (`0 <= keep <= total`). Safe to call more than once with
    /// progressively smaller `keep` values.
    func rollback(cache: [KVCache], keep: Int, total: Int) {
        let previousKept = currentKept ?? total
        let deltaTrim = previousKept - keep
        guard deltaTrim > 0 else { return }
        currentKept = keep

        for (layer, snap) in deltaNet {
            guard layer < cache.count, let arr = cache[layer] as? ArraysCache else { continue }
            arr[0] = snap.convInput[0..., keep..<(keep + snap.convKernel - 1), 0...]
            if keep == 0 {
                arr[1] = snap.initialSSMState
            } else {
                let (_, rewoundState) = gatedDeltaUpdate(
                    q: snap.q[0..., ..<keep, 0..., 0...],
                    k: snap.k[0..., ..<keep, 0..., 0...],
                    v: snap.v[0..., ..<keep, 0..., 0...],
                    a: snap.a[0..., ..<keep, 0...],
                    b: snap.b[0..., ..<keep, 0...],
                    aLog: snap.aLog,
                    dtBias: snap.dtBias,
                    state: snap.initialSSMState,
                    mask: nil,
                    useKernel: snap.useKernel
                )
                arr[1] = rewoundState
            }
        }

        for (layer, snap) in pleConv {
            guard layer < cache.count, let arr = cache[layer] as? ArraysCache else { continue }
            arr[2] = snap.convInput[0..., keep..<(keep + snap.convStateLength), 0...]
        }

        for (layer, snap) in pleNgram {
            guard layer < cache.count, let arr = cache[layer] as? ArraysCache else { continue }
            arr[3] = snap.combinedTokens[0..., keep..<(keep + snap.contextLength)]
        }

        for (layer, snap) in fullAttn {
            guard layer < cache.count, let list = cache[layer] as? CacheList else { continue }
            _ = list[0].trim(deltaTrim)
            guard let idxCache = list[1] as? ArraysCache else { continue }
            let newTotalPending = snap.savedWaitingLen + keep
            let keptNewBlocks = newTotalPending / snap.blockSize
            let remStart = keptNewBlocks * snap.blockSize
            if remStart < newTotalPending {
                idxCache[1] = snap.pendingKeys[0..., remStart..<newTotalPending, 0...]
                idxCache[2] = snap.pendingPositions.map { $0[0..., remStart..<newTotalPending] }
            } else {
                idxCache[1] = nil
                idxCache[2] = nil
            }
        }
    }
}

// MARK: - Qwen4-Exp MTP Draft Head

/// Multi-token prediction (MTP) draft head for Qwen4-Exp / Qwen4-35B-A3B checkpoints.
///
/// Takes the main backbone's pre-mixer residual streams `[B, L, S * H]` at position `t` and
/// the next token's embedding `[B, L, H]` at position `t + 1`, fuses them through
/// `pre_fc_norm_hidden` / `fc_hidden` and `pre_fc_norm_embedding` / `fc_embedding`, runs a
/// single full-attention sparse-indexed MoE decoder layer, and mixes its streams down with
/// `hyper_connection_mixer` for the main model's `lm_head`.
final class Qwen4ExpMTPHead: Module {
    let streamCount: Int
    let hiddenSize: Int

    @ModuleInfo(key: "pre_fc_norm_embedding") var preFCNormEmbedding: Qwen4ExpRMSNorm
    @ModuleInfo(key: "pre_fc_norm_hidden") var preFCNormHidden: Qwen4ExpRMSNorm
    @ModuleInfo(key: "fc_embedding") var fcEmbedding: Linear
    @ModuleInfo(key: "fc_hidden") var fcHidden: Linear
    @ModuleInfo(key: "layers") var layers: [Qwen4ExpDecoderLayer]
    @ModuleInfo(key: "hyper_connection_mixer") var outputMixer: Qwen4ExpGatedResidual

    init(_ config: Qwen4ExpConfiguration) {
        streamCount = config.streamCount
        hiddenSize = config.hiddenSize
        let width = config.streamCount * config.hiddenSize

        var layerConfig = config
        layerConfig.layerCount = 1
        layerConfig.isLinearLayer = [false]
        layerConfig.pleLayerIDs = []

        _preFCNormEmbedding.wrappedValue = Qwen4ExpRMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        _preFCNormHidden.wrappedValue = Qwen4ExpRMSNorm(
            dimensions: width,
            groupSize: config.hiddenSize,
            eps: config.rmsNormEps
        )
        _fcEmbedding.wrappedValue = Linear(config.hiddenSize, config.hiddenSize, bias: false)
        _fcHidden.wrappedValue = Linear(config.hiddenSize, config.hiddenSize, bias: false)
        _layers.wrappedValue = [Qwen4ExpDecoderLayer(layerConfig, index: 0, ple: nil)]
        _outputMixer.wrappedValue = Qwen4ExpGatedResidual(layerConfig, writesBack: false)
        super.init()
    }

    func prepare() {
        preFCNormEmbedding.prepare()
        preFCNormHidden.prepare()
        for layer in layers {
            layer.prepare()
        }
        outputMixer.prepare()
    }

    func newCache() -> [KVCache] {
        layers.map { _ in CacheList(KVCacheSimple(), ArraysCache(size: 4)) }
    }

    /// Runs the MTP head over `length` `(streams, tokens)` pairs and returns both the
    /// output logits `[B, L, V]` (computed with the main model's `lm_head`) and the MTP
    /// layer's post-block residual streams `[B, L, S * H]` for multi-step chained drafting.
    func step(
        tokens: MLXArray,
        streams: MLXArray,
        embedTokens: Embedding,
        lmHead: Linear?,
        cache: [KVCache],
        rollback: Qwen4ExpVerifyRollback? = nil,
        computeLogits: Bool = true,
        lastLogitOnly: Bool = false
    ) -> (logits: MLXArray?, streams: MLXArray) {
        let batch = tokens.dim(0)
        let length = tokens.dim(1)
        let embeds = embedTokens(tokens)
        let normedEmb = preFCNormEmbedding(embeds)
        let normedHid = preFCNormHidden(streams)
        let embProj = fcEmbedding(normedEmb).expandedDimensions(axis: -2)
        let hidProj = fcHidden(normedHid.reshaped(batch, length, streamCount, hiddenSize))
        var hidden = (hidProj + embProj).reshaped(batch, length, streamCount * hiddenSize)
        for (index, layer) in layers.enumerated() {
            hidden = layer(
                hidden,
                tokens: tokens,
                positions: nil,
                cache: cache[index],
                rollback: rollback,
                layerIndex: index
            )
        }
        guard computeLogits else {
            return (nil, hidden)
        }
        let targetHidden = lastLogitOnly ? hidden[0..., (-1)..., 0...] : hidden
        let mixed = outputMixer(targetHidden).input
        let logits = lmHead.map { $0(mixed) } ?? embedTokens.asLinear(mixed)
        return (logits, hidden)
    }
}

/// Top-level wrapper giving `Qwen4ExpMTPHead` the `"mtp"` parameter prefix so checkpoint
/// keys and per-layer quantization entries match directly without touching `Qwen4ExpModel`'s
/// parameter tree.
final class Qwen4ExpMTPContainer: Module {
    @ModuleInfo(key: "mtp") var mtp: Qwen4ExpMTPHead

    init(_ config: Qwen4ExpConfiguration) {
        _mtp.wrappedValue = Qwen4ExpMTPHead(config)
        super.init()
    }

    static func sanitized(_ weights: [String: MLXArray], recentered: Bool) -> [String: MLXArray] {
        let offsetNorms = [
            ".hc_norm.weight", ".q_norm.weight", ".k_norm.weight", ".q_layernorm.weight",
            ".k_layernorm.weight", ".pre_fc_norm_embedding.weight", ".pre_fc_norm_hidden.weight",
        ]
        var result: [String: MLXArray] = [:]
        for (rawKey, value) in weights where Qwen4ExpCheckpoint.isMTP(rawKey) {
            var key = rawKey
            if key.hasPrefix("model.mtp.") {
                key = "mtp." + key.dropFirst("model.mtp.".count)
            } else if key.hasPrefix("language_model.mtp.") {
                key = "mtp." + key.dropFirst("language_model.mtp.".count)
            }
            if recentered, offsetNorms.contains(where: key.hasSuffix) {
                result[key] = value.asType(.float32) - 1
            } else {
                result[key] = value
            }
        }
        return result
    }
}

// MARK: - Multi-turn MTP session & speculative iterator

/// Speculative decoding telemetry for a single turn.
struct Qwen4ExpMTPStats: Sendable {
    var rounds: Int = 0
    var proposed: Int = 0
    var accepted: Int = 0

    var acceptanceRate: Double {
        proposed > 0 ? Double(accepted) / Double(proposed) : 0
    }
}

/// Holds the reusable main + MTP caches across turns of a single text conversation.
final class Qwen4ExpMTPSession: @unchecked Sendable {
    var cachedTokens: [Int] = []
    var mainCache: [KVCache]
    var mtpCache: [KVCache]
    /// Backbone 4-stream vector for `cachedTokens.last` (`[1, 1, S * H]`), used to feed the
    /// shifted `(carryStream, nextToken)` pair into `mtpCache` when a follow-up turn extends
    /// the cached prompt.
    var carryStream: MLXArray?

    init(model: Qwen4ExpModel, mtpHead: Qwen4ExpMTPHead) throws {
        self.mainCache = try model.newCache(parameters: nil)
        self.mtpCache = mtpHead.newCache()
    }

    func reset(model: Qwen4ExpModel, mtpHead: Qwen4ExpMTPHead) throws {
        cachedTokens.removeAll()
        mainCache = try model.newCache(parameters: nil)
        mtpCache = mtpHead.newCache()
        carryStream = nil
    }
}

/// MTP speculative token iterator for `Qwen4ExpModel`.
///
/// Works directly with `MLXLMCommon.generateTask` so detokenization, stop strings, tool-call
/// parsing, and completion metrics run identically to `ChatSession`.
///
/// - **Chunked prefill**: prefills both the main model and the 1-layer MTP cache in
///   512-token chunks, carrying only a single stream vector across chunks (no OOM at 32k).
/// - **Exact verifier-matched speculation**: greedy (`temperature == 0`) verifies every draft
///   against the main model's own argmax (matching single-token greedy decoding token-for-token
///   in `float32`; with 16-bit quantized weights, `M = K + 1` GEMM vs `M = 1` GEMV rounding can
///   occasionally flip near-tied tokens just as chunked vs stepwise prefill does). Stochastic
///   (`temperature > 0`) builds the exact `MLXLMCommon.TopPSampler` distribution
///   (`top_p → min_p → top_k`, then temperature) and applies Leviathan et al. rejection
///   sampling (`u * q(d) <= p(d)`) with residual resampling `normalize(max(0, p - q))` using a
///   per-iterator `MLXRandom.RandomState`.
/// - **Lazy exact rollback**: rejected drafts trim KV, sparse indexer, and PLE caches in O(1)
///   and replay DeltaNet's recurrence only for the kept prefix when a draft is rejected.
final class Qwen4ExpMTPTokenIterator: TokenIteratorProtocol, @unchecked Sendable {
    static let defaultDraftCount = 1

    static func configuredDraftCount() -> Int {
        if let raw = ProcessInfo.processInfo.environment["LOCALAGENT_QWEN4_MTP_DRAFTS"],
            let parsed = Int(raw), parsed >= 0
        {
            return Swift.min(parsed, 7)
        }
        return defaultDraftCount
    }

    let model: Qwen4ExpModel
    let mtpHead: Qwen4ExpMTPHead
    let session: Qwen4ExpMTPSession
    let draftCount: Int
    let parameters: GenerateParameters
    let maxTokens: Int?
    let onToken: (@Sendable () -> Void)?

    private(set) var tokenCount: Int = 0
    private(set) var promptPrefillTime: TimeInterval = 0
    private(set) var cachedPromptTokenCount: Int = 0
    private(set) var processedPromptTokenCount: Int = 0
    private(set) var stats = Qwen4ExpMTPStats()

    private let isGreedy: Bool
    private let randomState: MLXRandom.RandomState
    private var processor: LogitProcessor?
    private var pendingTokens: [Int] = []
    private var pendingIndex: Int = 0

    /// The token produced by the verifier at the end of the previous round (or prefill) that
    /// has already been emitted to the caller and awaits verification / cache commit as
    /// position 0 of the next round.
    private var bonusToken: Int = 0
    /// Backbone 4-stream vector (`[1, 1, S * H]`) of the token immediately before `bonusToken`.
    private var bonusMainStream: MLXArray?
    /// Pre-drafted first candidate seeded at the end of the previous round's batched MTP
    /// commit. In the greedy no-processor path, `tokenArray` is evaluated asynchronously via
    /// `asyncEval` so the GPU runs the MTP commit while the CPU yields/detokenizes tokens.
    private var seededDraft: (token: Int?, tokenArray: MLXArray?, probs: MLXArray?, mtpStreams: MLXArray)?

    /// Rollback info for the most recently committed verify round so early stops (EOS / stop
    /// string landing before the end of `pendingTokens`) leave `session` as an exact prefix.
    private var lastRoundRollback: Qwen4ExpVerifyRollback?
    private var lastRoundMTPRollback: Qwen4ExpVerifyRollback?
    private var lastRoundStreams: MLXArray?
    private var lastRoundKeep: Int = 0
    private var lastRoundTotal: Int = 0
    private var lastRoundCommittedDrafts: Int = 0
    private var lastRoundTokensInPending: Int = 0

    init(
        promptTokens: [Int],
        model: Qwen4ExpModel,
        mtpHead: Qwen4ExpMTPHead,
        session: Qwen4ExpMTPSession,
        parameters: GenerateParameters,
        draftCount: Int = Qwen4ExpMTPTokenIterator.configuredDraftCount(),
        onToken: (@Sendable () -> Void)? = nil
    ) throws {
        self.model = model
        self.mtpHead = mtpHead
        self.session = session
        self.draftCount = Swift.max(1, Swift.min(draftCount, 7))
        self.parameters = parameters
        self.maxTokens = parameters.maxTokens
        self.onToken = onToken
        self.isGreedy = parameters.temperature == 0
        self.randomState = parameters.seed.map { MLXRandom.RandomState(seed: $0) } ?? MLXRandom.RandomState()
        self.processor = parameters.processor()

        let prefillStart = Date.timeIntervalSinceReferenceDate
        try prefill(promptTokens: promptTokens)
        self.promptPrefillTime = Date.timeIntervalSinceReferenceDate - prefillStart
    }

    // MARK: - Chunked Prefill (Main + 1-Layer MTP)

    private func prefill(promptTokens: [Int]) throws {
        guard !promptTokens.isEmpty else {
            throw InferenceError.generationFailed(detail: "empty prompt")
        }

        // Reuse session caches whenever the new prompt strictly extends `session.cachedTokens`.
        let reuseCount: Int
        if !session.cachedTokens.isEmpty,
            promptTokens.count > session.cachedTokens.count,
            zip(session.cachedTokens, promptTokens).allSatisfy(==),
            session.carryStream != nil
        {
            reuseCount = session.cachedTokens.count
        } else {
            try session.reset(model: model, mtpHead: mtpHead)
            reuseCount = 0
        }

        cachedPromptTokenCount = reuseCount
        let delta = Array(promptTokens[reuseCount...])
        processedPromptTokenCount = delta.count

        let fullArray = MLXArray(promptTokens.map { Int32($0) })
        processor?.prompt(fullArray)

        let stepSize = Swift.max(1, parameters.prefill.stepSize ?? 512)
        var offset = 0
        var lastLogits: MLXArray?

        while offset < delta.count {
            try Task.checkCancellation()
            let end = Swift.min(offset + stepSize, delta.count)
            let isLastChunk = end == delta.count
            let chunkSlice = Array(delta[offset..<end])
            let chunkTokens = MLXArray(chunkSlice.map { Int32($0) }, [1, chunkSlice.count])

            let chunkStreams: MLXArray
            if isLastChunk {
                let (logits, streams) = model.languageModel.forwardWithStreams(
                    chunkTokens,
                    cache: session.mainCache,
                    lastLogitOnly: true
                )
                lastLogits = logits
                chunkStreams = streams
            } else {
                chunkStreams = model.languageModel.backbone.forwardStreamsOnly(
                    chunkTokens,
                    cache: session.mainCache
                )
            }

            // Advance the 1-layer MTP cache in lockstep using only a 1-token carry vector
            // across chunks.
            if let carry = session.carryStream {
                let mtpStreamsIn: MLXArray
                if chunkSlice.count > 1 {
                    mtpStreamsIn = concatenated(
                        [carry, chunkStreams[0..., ..<(chunkSlice.count - 1), 0...]],
                        axis: 1
                    )
                } else {
                    mtpStreamsIn = carry
                }
                _ = mtpHead.step(
                    tokens: chunkTokens,
                    streams: mtpStreamsIn,
                    embedTokens: model.languageModel.backbone.embedTokens,
                    lmHead: model.languageModel.head,
                    cache: session.mtpCache,
                    computeLogits: false
                )
            } else if chunkSlice.count > 1 {
                let mtpTokensIn = chunkTokens[0..., 1...]
                let mtpStreamsIn = chunkStreams[0..., ..<(chunkSlice.count - 1), 0...]
                _ = mtpHead.step(
                    tokens: mtpTokensIn,
                    streams: mtpStreamsIn,
                    embedTokens: model.languageModel.backbone.embedTokens,
                    lmHead: model.languageModel.head,
                    cache: session.mtpCache,
                    computeLogits: false
                )
            }

            session.carryStream = chunkStreams[0..., (-1)..., 0...]
            session.cachedTokens.append(contentsOf: chunkSlice)
            if isLastChunk {
                eval(lastLogits!, session.carryStream!, session.mainCache, session.mtpCache)
            } else {
                asyncEval(session.carryStream!, session.mainCache, session.mtpCache)
            }
            offset = end
            parameters.prefill.progress?(offset, delta.count)
        }

        // Sample the first generated token from the prompt's final logits.
        guard let logits = lastLogits else { return }
        let firstToken = sampleSingle(logits: logits[0, 0])
        bonusToken = firstToken
        bonusMainStream = session.carryStream
        seededDraft = nil

        pendingTokens = [firstToken]
        pendingIndex = 0
        lastRoundTokensInPending = 1
        lastRoundCommittedDrafts = 0
    }

    // MARK: - TokenIteratorProtocol

    func next() -> Int? {
        if let maxTokens, tokenCount >= maxTokens {
            return nil
        }
        if pendingIndex >= pendingTokens.count {
            if !speculateRound() {
                return nil
            }
        }
        let token = pendingTokens[pendingIndex]
        pendingIndex += 1
        tokenCount += 1
        onToken?()
        return token
    }

    func discardGeneratedToken() {
        if tokenCount > 0 {
            tokenCount -= 1
        }
    }

    /// Reconciles `session` caches after generation stops so that any unconsumed committed
    /// draft tokens (e.g., when EOS/stop string occurred mid-round) are rewound cleanly.
    func finalizeSession() {
        let remaining = pendingTokens.count - pendingIndex
        // The last element of `pendingTokens` is `finalToken` (not yet committed to `mainCache`);
        // any earlier unconsumed elements ARE committed draft tokens that must be unwound.
        let unconsumedCommitted = Swift.max(0, remaining - 1)
        if unconsumedCommitted > 0,
            let mainRB = lastRoundRollback,
            let roundStreams = lastRoundStreams
        {
            let newKeep = Swift.max(1, lastRoundKeep - unconsumedCommitted)
            mainRB.rollback(cache: session.mainCache, keep: newKeep, total: lastRoundTotal)
            session.cachedTokens.removeLast(unconsumedCommitted)
            session.carryStream = roundStreams[0..., (newKeep - 1)..<newKeep, 0...]
            if let mtpRB = lastRoundMTPRollback {
                let totalMTP = lastRoundCommittedDrafts + 1
                let keepMTP = Swift.max(0, lastRoundCommittedDrafts - unconsumedCommitted)
                mtpRB.rollback(cache: session.mtpCache, keep: keepMTP, total: totalMTP)
            }
            eval(session.mainCache, session.mtpCache)
        } else if let mtpRB = lastRoundMTPRollback {
            // Rewind the 1-step seeded draft pair so `mtpCache` matches `cachedTokens.count - 1`.
            let totalMTP = lastRoundCommittedDrafts + 1
            mtpRB.rollback(cache: session.mtpCache, keep: lastRoundCommittedDrafts, total: totalMTP)
            eval(session.mtpCache)
        }
        lastRoundRollback = nil
        lastRoundMTPRollback = nil
        lastRoundStreams = nil
    }

    // MARK: - Speculative Round (Draft K -> Verify K+1 -> Rollback + Batched MTP Commit)

    private func speculateRound() -> Bool {
        guard let bonusMainStream else { return false }
        let k = draftCount

        // 1. Draft `k` candidate tokens using the 1-layer MTP head.
        var draftTokens: [Int] = []
        var draftProbs: [MLXArray?] = []
        draftTokens.reserveCapacity(k)
        draftProbs.reserveCapacity(k)

        var currentMTPStreams: MLXArray
        if let seed = seededDraft {
            let tok = seed.token ?? seed.tokenArray!.item(Int.self)
            draftTokens.append(tok)
            draftProbs.append(seed.probs)
            currentMTPStreams = seed.mtpStreams
            seededDraft = nil
        } else {
            // First round after prefill: commit exact `(bonusMainStream, bonusToken)` into
            // `mtpCache` and sample `d_1`.
            let tokArr = MLXArray([Int32(bonusToken)], [1, 1])
            let (logitsOpt, streamsOut) = mtpHead.step(
                tokens: tokArr,
                streams: bonusMainStream,
                embedTokens: model.languageModel.backbone.embedTokens,
                lmHead: model.languageModel.head,
                cache: session.mtpCache,
                computeLogits: true
            )
            let (d1, p1) = sampleDraft(logits: logitsOpt![0, 0])
            draftTokens.append(d1)
            draftProbs.append(p1)
            currentMTPStreams = streamsOut
        }

        // Tentative chained drafts `d_2 ... d_k`: capture rollback so we can cleanly unwind
        // all `k - 1` approximate MTP entries after verification.
        var tentativeRollbacks: [Qwen4ExpVerifyRollback] = []
        if k > 1 {
            tentativeRollbacks.reserveCapacity(k - 1)
            for _ in 1..<k {
                let rb = Qwen4ExpVerifyRollback()
                let prevDraft = draftTokens[draftTokens.count - 1]
                let tokArr = MLXArray([Int32(prevDraft)], [1, 1])
                let (logitsOpt, streamsOut) = mtpHead.step(
                    tokens: tokArr,
                    streams: currentMTPStreams,
                    embedTokens: model.languageModel.backbone.embedTokens,
                    lmHead: model.languageModel.head,
                    cache: session.mtpCache,
                    rollback: rb,
                    computeLogits: true
                )
                tentativeRollbacks.append(rb)
                let (dj, pj) = sampleDraft(logits: logitsOpt![0, 0])
                draftTokens.append(dj)
                draftProbs.append(pj)
                currentMTPStreams = streamsOut
            }
        }

        // 2. Verify `[bonusToken, d_1, ..., d_k]` (`L = k + 1`) in ONE main-model forward pass.
        let verifyIds = [bonusToken] + draftTokens
        let verifyLen = verifyIds.count
        let verifyInput = MLXArray(verifyIds.map { Int32($0) }, [1, verifyLen])
        let mainRollback = Qwen4ExpVerifyRollback()
        let (verifyLogits, verifyStreams) = model.languageModel.forwardWithStreams(
            verifyInput,
            cache: session.mainCache,
            rollback: mainRollback
        )

        // 3. Accept/reject drafted tokens losslessly.
        let (accepted, finalToken) = verifyDrafts(
            verifyLogits: verifyLogits,
            draftTokens: draftTokens,
            draftProbs: draftProbs
        )
        stats.rounds += 1
        stats.proposed += k
        stats.accepted += accepted

        // 4. Rollback main cache to keep `keep = accepted + 1` tokens (`bonusToken` + accepted
        //    drafts) and update `session.cachedTokens` / `carryStream`.
        let keep = accepted + 1
        mainRollback.rollback(cache: session.mainCache, keep: keep, total: verifyLen)
        session.cachedTokens.append(bonusToken)
        if accepted > 0 {
            session.cachedTokens.append(contentsOf: draftTokens.prefix(accepted))
        }
        let nextBonusStream = verifyStreams[0..., accepted..<(accepted + 1), 0...]
        session.carryStream = nextBonusStream

        // 5. Rewind tentative MTP entries (`k - 1` steps in reverse order) and in ONE batched
        //    MTP call commit all `accepted` exact pairs plus `(nextBonusStream, finalToken)`
        //    to seed next round's `d_1`!
        for rb in tentativeRollbacks.reversed() {
            rb.rollback(cache: session.mtpCache, keep: 0, total: 1)
        }

        let commitTokens = Array(draftTokens.prefix(accepted)) + [finalToken]
        let commitTokArr = MLXArray(commitTokens.map { Int32($0) }, [1, commitTokens.count])
        let commitStreams = verifyStreams[0..., 0..<(accepted + 1), 0...]
        let mtpCommitRB = Qwen4ExpVerifyRollback()
        let (nextLogitsOpt, nextMTPStreams) = mtpHead.step(
            tokens: commitTokArr,
            streams: commitStreams,
            embedTokens: model.languageModel.backbone.embedTokens,
            lmHead: model.languageModel.head,
            cache: session.mtpCache,
            rollback: mtpCommitRB,
            computeLogits: true,
            lastLogitOnly: true
        )
        let lastMTPLogits = nextLogitsOpt!
        let lastMTPStream = nextMTPStreams[0..., (-1)..., 0...]
        if isGreedy, processor == nil {
            let nextD1Arr = argMax(lastMTPLogits[0, 0], axis: -1)
            asyncEval(nextD1Arr, lastMTPStream, session.mainCache, session.mtpCache)
            seededDraft = (token: nil, tokenArray: nextD1Arr, probs: nil, mtpStreams: lastMTPStream)
        } else {
            let (nextD1, nextP1) = sampleDraft(logits: lastMTPLogits[0, 0])
            seededDraft = (token: nextD1, tokenArray: nil, probs: nextP1, mtpStreams: lastMTPStream)
        }
        bonusToken = finalToken
        self.bonusMainStream = nextBonusStream

        lastRoundRollback = mainRollback
        lastRoundMTPRollback = mtpCommitRB
        lastRoundStreams = verifyStreams
        lastRoundKeep = keep
        lastRoundTotal = verifyLen
        lastRoundCommittedDrafts = accepted

        pendingTokens = Array(draftTokens.prefix(accepted)) + [finalToken]
        pendingIndex = 0
        lastRoundTokensInPending = pendingTokens.count
        return true
    }

    // MARK: - Lossless Sampling & Verification

    private func processedLogits(_ raw: MLXArray) -> MLXArray {
        guard let processor else { return raw }
        return processor.process(logits: raw.expandedDimensions(axis: 0)).squeezed(axis: 0)
    }

    private func sampleSingle(logits raw: MLXArray) -> Int {
        let logits = processedLogits(raw)
        let token: Int
        if isGreedy {
            token = argMax(logits, axis: -1).item(Int.self)
        } else {
            let probs = filteredProbabilities(logits: logits)
            token = categoricalFromProbs(probs)
        }
        processor?.didSample(token: MLXArray(Int32(token)))
        return token
    }

    private func sampleDraft(logits raw: MLXArray) -> (token: Int, probs: MLXArray?) {
        if isGreedy {
            // Greedy drafts do not mutate `processor` (only accepted/emitted tokens do).
            let logits = processedLogits(raw)
            let token = argMax(logits, axis: -1).item(Int.self)
            return (token, nil)
        }
        let logits = processedLogits(raw)
        let probs = filteredProbabilities(logits: logits)
        let token = categoricalFromProbs(probs)
        return (token, probs)
    }

    private func verifyDrafts(
        verifyLogits: MLXArray,
        draftTokens: [Int],
        draftProbs: [MLXArray?]
    ) -> (accepted: Int, finalToken: Int) {
        let k = draftTokens.count

        if isGreedy, processor == nil {
            // Fast vectorized greedy verify: single argMax + single D2H transfer of K+1 ints.
            let preds = argMax(verifyLogits[0], axis: -1).asType(.int32).asArray(Int32.self)
            var accepted = 0
            while accepted < k, Int(preds[accepted]) == draftTokens[accepted] {
                accepted += 1
            }
            return (accepted, Int(preds[accepted]))
        }

        if isGreedy {
            var accepted = 0
            for j in 0..<k {
                let pred = argMax(processedLogits(verifyLogits[0, j]), axis: -1).item(Int.self)
                if pred == draftTokens[j] {
                    processor?.didSample(token: MLXArray(Int32(pred)))
                    accepted += 1
                } else {
                    processor?.didSample(token: MLXArray(Int32(pred)))
                    return (accepted, pred)
                }
            }
            let bonus = argMax(processedLogits(verifyLogits[0, k]), axis: -1).item(Int.self)
            processor?.didSample(token: MLXArray(Int32(bonus)))
            return (accepted, bonus)
        }

        // Exact stochastic speculative rejection sampling (Leviathan et al. 2023).
        var accepted = 0
        for j in 0..<k {
            let p = filteredProbabilities(logits: processedLogits(verifyLogits[0, j]))
            let q = draftProbs[j]!
            let d = draftTokens[j]
            let pd = p[d].item(Float.self)
            let qd = q[d].item(Float.self)
            let u = withRandomState(randomState) {
                MLXRandom.uniform(Float(0)..<Float(1)).item(Float.self)
            }
            if u * qd <= pd {
                processor?.didSample(token: MLXArray(Int32(d)))
                accepted += 1
            } else {
                let residual = maximum(p - q, MLXArray(Float(0)))
                let sum = residual.sum().item(Float.self)
                let resampled = sum > 0 ? categoricalFromProbs(residual / sum) : categoricalFromProbs(p)
                processor?.didSample(token: MLXArray(Int32(resampled)))
                return (accepted, resampled)
            }
        }
        let bonusProbs = filteredProbabilities(logits: processedLogits(verifyLogits[0, k]))
        let bonus = categoricalFromProbs(bonusProbs)
        processor?.didSample(token: MLXArray(Int32(bonus)))
        return (accepted, bonus)
    }

    private func filteredProbabilities(logits: MLXArray) -> MLXArray {
        Self.filteredProbabilities(logits: logits, parameters: parameters)
    }

    /// Computes the exact target sampling distribution matching `MLXLMCommon.TopPSampler` /
    /// `CategoricalSampler`: untempered `logSoftmax`, then `top_p → min_p → top_k` masking
    /// with `-inf` in original token order, then temperature scaling last.
    static func filteredProbabilities(logits: MLXArray, parameters: GenerateParameters) -> MLXArray {
        let logits2D = logits.asType(.float32).expandedDimensions(axis: 0)
        let usesTopP = parameters.topP > 0 && parameters.topP < 1
        let usesMinP = parameters.minP > 0
        let usesTopK = parameters.topK > 0 && parameters.topK < logits2D.dim(-1)
        let invTemp = MLXArray(1 / parameters.temperature)

        guard usesTopP || usesMinP || usesTopK else {
            return softmax(logits2D * invTemp, axis: -1).squeezed(axis: 0)
        }

        let negInf = MLXArray(-Float.infinity)
        var logprobs = logSoftmax(logits2D, axis: -1)

        if usesTopP {
            let sortedIndices = argSort(logprobs, axis: -1)
            let sortedLogprobs = takeAlong(logprobs, sortedIndices, axis: -1)
            let sortedProbs = exp(sortedLogprobs)
            let cumulativeProbs = cumsum(sortedProbs, axis: -1)
            let filtered = MLX.where(cumulativeProbs .> MLXArray(1 - parameters.topP), sortedLogprobs, negInf)
            logprobs = putAlong(logprobs, sortedIndices, values: filtered, axis: -1)
        }

        if usesMinP {
            let maxLogprob = logprobs.max(axis: -1, keepDims: true)
            let threshold = maxLogprob + log(MLXArray(parameters.minP))
            logprobs = MLX.where(logprobs .>= threshold, logprobs, negInf)
        }

        if usesTopK {
            let maskIndices = argPartition(-logprobs, kth: parameters.topK - 1, axis: -1)[0..., parameters.topK...]
            logprobs = putAlong(logprobs, maskIndices, values: negInf, axis: -1)
        }

        return softmax(logprobs * invTemp, axis: -1).squeezed(axis: 0)
    }

    private func categoricalFromProbs(_ probs: MLXArray) -> Int {
        let logProbs = log(maximum(probs, MLXArray(Float(1e-30))))
        return withRandomState(randomState) {
            MLXRandom.categorical(logProbs).item(Int.self)
        }
    }
}
