import AppCore
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM

/// The MLX engine: `mlx-swift-lm` behind the `Engine` protocol.
///
/// This is an adapter and holds as little logic as it can. What a request means for the
/// prompt cache is decided by `PromptHistory`, settings are translated by `SamplingPlan`,
/// and token accounting is done by `TurnLedger`; all three are tested without a model. This
/// file is exercised by the opt-in model tests (`make test-model`).
///
/// **No network.** A model is loaded from `ModelDescriptor.directory` with
/// `LLMModelFactory.loadContainer(from:using:)`, the library's local-directory entry point,
/// which takes no downloader. The tokenizer comes from `LocalTokenizerLoader`, which reads
/// files in that folder. No Hub client or downloader is ever created.
///
/// **Prompt cache.** Each conversation gets a `ChatSession`, which owns the conversation's
/// key-value cache and its own copy of the transcript. On every turn the session renders
/// the whole transcript, compares it token by token with what the cache holds, and
/// processes only the difference. The engine's part is to hand a session only the new
/// messages when a request continues the conversation, and to start a fresh session when
/// it does not.
///
/// **Tools.** The session is given the request's tools, renders them and the tool calls in
/// the history through the model's chat template, and parses the calls the model makes
/// (`ToolCallProcessor` in the library; nothing here reads a call's text). A step of a
/// tool loop continues the same session: the new messages are the tool results, and the
/// session processes them on top of what its cache holds. The engine runs no tool: the
/// session's own dispatch is not used, so that every call goes through the app's
/// permission gate. Types are converted by `MLXToolBridge`.
///
/// **Attachments.** The files attached to a user message reach a model as part of that
/// message's text. `PromptHistory.normalize` writes each user turn from
/// `ChatMessage.promptText`, so the turns handed to the session below, and through it to
/// the model's chat template and to the message generators of the architectures the app
/// implements itself, already hold them. Nothing in this file reads an attachment.
///
/// **Images.** A model that takes images (`ModelDescriptor.supportsImages`, decided by
/// `ImageSupport`) is loaded through the library's vision factory, `VLMModelFactory`, which
/// builds the model with its vision tower and the image processor its files name. Every
/// other model loads exactly as before. An image reaches the library on the chat message
/// it belongs to (`MLXToolBridge.message`), decoded in memory from the bytes the app
/// stored; the model's processor sizes it, writes its placeholder tokens into the prompt
/// and hands the model its pixels. The session keeps its transcript with the images, and
/// renders all of them again on every turn. Whether its key-value cache then continues or
/// is rebuilt is the library's own decision (`PromptCacheReusePolicy`); the engine's part
/// is the same as for text: continue the session when the request extends what it holds,
/// images included, and start a new one when it does not. This path has not been run
/// against real weights: see docs/spec/inference.md, "Images".
///
/// **Inkling 2.** One architecture writes its replies in a markup the library does not
/// know: its thinking, its answer and its tool calls each come wrapped in special tokens,
/// and the library passes them through as text. For such a model the engine reads the
/// stream with `Inkling2ResponseTranslator`, which hands on what any other model would
/// have produced. The other direction, showing the model its earlier replies, is the
/// model's own message generator (`Inkling2MessageGenerator`).
///
/// **Several models, several responses.** The engine holds every model it is asked to load
/// until it is asked to free it, and answers requests for any of them at once. Each
/// response runs in a `ChatSession` of its own; the library takes a model only for the
/// reading of a prompt, and its sessions can generate in parallel as long as no two share a
/// key-value cache (`ChatSession`, in `mlx-swift-lm`). MLX evaluates one thing at a time
/// (its `evalLock`), so parallel responses take turns on the GPU, token by token. The
/// service decides how many run at once; see docs/spec/inference.md, "Model lifecycle".
public actor MLXEngine: Engine {
    public nonisolated let engineVersion = MLXSupport.engineVersion

    /// A model in memory and what the engine learned of it when it was loaded.
    private struct LoadedModel {
        let container: ModelContainer
        let contextLength: Int?
        /// The thinking tag this model's chat template opens in the prompt, if it does.
        let primedOpenTag: String?
        /// Whether the model writes its replies in Inkling 2's markup.
        let writesInklingMarkup: Bool
        /// Whether this is a Qwen4-Exp model with a loaded MTP draft head.
        let hasQwen4MTP: Bool
    }

    /// A conversation's session and the turns its prompt cache represents.
    private struct Conversation {
        /// The model whose cache this is. A request for another model starts afresh.
        let model: ModelRef
        let session: ChatSession
        /// Optional Qwen4-Exp MTP session when speculative decoding is active for this chat.
        var mtpSession: Qwen4ExpMTPSession?
        /// The turns as the app hands them back: replies without their thinking.
        var held: [PromptTurn]
        /// The same turns as the session holds them: replies as the model produced them.
        var transcript: [PromptTurn]
    }

    /// A response in flight, and the model it uses.
    private struct ActiveRun {
        let model: ModelRef
        let continuation: AsyncThrowingStream<EngineEvent, Error>.Continuation
    }

    private var models: [ModelRef: LoadedModel] = [:]
    private var conversations: [UUID: Conversation] = [:]
    private var activeRuns: [UUID: ActiveRun] = [:]
    /// Callers of `unload(_:)` waiting for the responses of their model to let go of it.
    private var idleWaiters: [(model: ModelRef, waiter: CheckedContinuation<Void, Never>)] = []

    public init() {}

    // MARK: - Engine

    public func load(_ model: ModelDescriptor, progress: @escaping @Sendable (Double) -> Void) async throws {
        if models[model.ref] != nil { await unload(model.ref) }
        guard let directory = model.directory else {
            throw InferenceError.modelFilesMissing(detail: "no snapshot folder")
        }
        // The library reports no progress for a local load. How much of the model is in
        // memory is read several times a second instead (`LoadGauge`).
        let watcher = Self.watchLoad(of: model, progress: progress)
        do {
            let container = try await Self.loadContainer(from: directory, takingImages: model.supportsImages)
            let hasQwen4MTP = await container.perform { context in
                (context.model as? Qwen4ExpModel)?.mtpHead != nil
            }
            models[model.ref] = LoadedModel(
                container: container,
                contextLength: model.contextLength,
                primedOpenTag: await Self.primedThinkingTag(of: container),
                writesInklingMarkup: Inkling2Loader.applies(to: directory),
                hasQwen4MTP: hasQwen4MTP
            )
        } catch {
            // No reading is reported after the load has failed.
            watcher?.cancel()
            await watcher?.value
            throw Self.loadError(error)
        }
        // The last report is the engine's own, after the watcher's last.
        watcher?.cancel()
        await watcher?.value
        progress(1)
    }

    /// Reports how far the load of `model` has got until it is cancelled. `nil` when the
    /// model's size is not known, so there is nothing to measure against.
    private static func watchLoad(
        of model: ModelDescriptor,
        progress: @escaping @Sendable (Double) -> Void
    ) -> Task<Void, Never>? {
        guard let start = LoadGauge(for: model, activeBytes: Int64(MLX.Memory.activeMemory)) else { return nil }
        return Task.detached(priority: .utility) {
            var gauge = start
            while !Task.isCancelled {
                if let fraction = gauge.advance(toActiveBytes: Int64(MLX.Memory.activeMemory)) {
                    progress(fraction)
                }
                try? await Task.sleep(for: LoadGauge.interval)
            }
        }
    }

    public func unload(_ model: ModelRef) async {
        // End any response in flight with this model and wait for it to let go of its
        // session. The service frees only models no response is using, so this is a guard.
        let using = activeRuns.values.filter { $0.model == model }
        for run in using { run.continuation.finish(throwing: CancellationError()) }
        if !using.isEmpty {
            await withCheckedContinuation { idleWaiters.append((model, $0)) }
        }
        conversations = conversations.filter { $0.value.model != model }
        models[model] = nil
        // Freed weights go back to MLX's buffer pool, not to the system, until it is cleared.
        MLX.Memory.clearCache()
    }

    public nonisolated func generate(
        _ request: GenerationRequest,
        using model: ModelRef
    ) -> AsyncThrowingStream<EngineEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<EngineEvent, Error>.makeStream()
        let task = Task { await self.respond(to: request, using: model, continuation: continuation) }
        // Cancelling the task ends the loop over the session's stream, which stops the
        // library's token loop within one token.
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// Renders the prompt the way the conversation's session will, with the library's own
    /// input processor, and counts its tokens. Nothing is evaluated, and the session and its
    /// prompt cache are not touched.
    ///
    /// For a vision model the processor also prepares every image of the conversation
    /// (scaling and normalizing it; the vision tower is not run) and writes into the prompt
    /// as many placeholder tokens as the image will take, so the count includes the images.
    public func promptTokenCount(for request: GenerationRequest, using model: ModelRef) async throws -> Int {
        guard let container = models[model]?.container else {
            throw InferenceError.generationFailed(detail: "no model is loaded")
        }
        let (system, turns) = PromptHistory.normalize(request.messages)
        let previous = conversations[request.conversationID].flatMap { $0.model == model ? $0 : nil }
        let rendered = PromptHistory.renderedTurns(
            held: previous?.held ?? [],
            transcript: previous?.transcript ?? [],
            incoming: turns
        )
        let leading = system.map { [PromptTurn(role: .system, content: $0)] } ?? []
        do {
            let input = UserInput(
                chat: try (leading + rendered).map(MLXToolBridge.message),
                processing: MLXToolBridge.imageProcessing,
                tools: Self.tools(of: request)
            )
            return try await container.prepare(input: input).text.tokens.size
        } catch {
            throw Self.generationError(error)
        }
    }

    public func discardConversation(_ id: UUID) {
        conversations[id] = nil
    }

    public func peakMemoryBytes() -> Int64? {
        Int64(MLX.Memory.peakMemory)
    }

    public func resetPeakMemory() {
        MLX.GPU.resetPeakMemory()
    }

    // MARK: - One response

    private func respond(
        to request: GenerationRequest,
        using model: ModelRef,
        continuation: AsyncThrowingStream<EngineEvent, Error>.Continuation
    ) async {
        guard let loaded = models[model] else {
            continuation.finish(throwing: InferenceError.generationFailed(detail: "no model is loaded"))
            return
        }
        let (system, turns) = PromptHistory.normalize(request.messages)
        guard !turns.isEmpty else {
            continuation.finish(throwing: InferenceError.generationFailed(detail: "the request has no messages"))
            return
        }
        let runID = UUID()
        activeRuns[runID] = ActiveRun(model: model, continuation: continuation)
        defer { finishRun(runID) }

        // Take the conversation's session out while it is in use. It goes back only if the
        // response ends in a state the next request can continue from. A session made with
        // another model is of no use to this one.
        let previous = conversations.removeValue(forKey: request.conversationID).flatMap {
            $0.model == model ? $0 : nil
        }
        var session = ChatSession(loaded.container, processing: MLXToolBridge.imageProcessing)
        var mtpSession: Qwen4ExpMTPSession?
        var held: [PromptTurn] = []
        var transcript: [PromptTurn] = []
        var pending = turns
        if let previous, case .extend(let new) = PromptHistory.plan(held: previous.held, incoming: turns) {
            session = previous.session
            mtpSession = previous.mtpSession
            held = previous.held
            transcript = previous.transcript
            pending = new
        }

        let plan = SamplingPlan(settings: request.settings, modelContextLength: loaded.contextLength)
        let allTurns = transcript + pending
        let hasImages = allTurns.contains { !$0.images.isEmpty }
        if loaded.hasQwen4MTP, !hasImages, Qwen4ExpMTPTokenIterator.configuredDraftCount() > 0 {
            await respondWithQwen4MTP(
                request: request,
                model: model,
                loaded: loaded,
                system: system,
                session: session,
                mtpSession: mtpSession,
                held: held,
                transcript: transcript,
                pending: pending,
                plan: plan,
                continuation: continuation
            )
            return
        }
        // If earlier turns ran through `mtpSession`, `session` has not seen them yet. Seed a
        // fresh `ChatSession` with the saved `transcript` (which retains reasoning blocks so
        // it matches `promptTokenCount`) and feed only `pending`.
        if mtpSession != nil {
            do {
                session = ChatSession(
                    loaded.container,
                    history: try transcript.map(MLXToolBridge.message),
                    processing: MLXToolBridge.imageProcessing
                )
            } catch {
                continuation.finish(throwing: Self.generationError(error))
                return
            }
        }
        let tally = SampledTokenTally()
        session.instructions = system
        // The session renders the tools into the prompt through the model's chat template,
        // and checks every call the model makes against them. With no tools it is given
        // none, and its template renders a plain chat. Inkling 2's calls the app reads
        // itself, and its tools go to the template round the library's reading of the
        // reply, which would hold each call back until it was complete (`Inkling2ToolRoute`).
        if loaded.writesInklingMarkup {
            session.tools = nil
            session.additionalContext = Inkling2ToolRoute.context(carrying: Self.tools(of: request))
        } else {
            session.tools = Self.tools(of: request)
        }
        session.generateParameters = GenerateParameters(
            maxTokens: plan.maxTokens,
            maxKVSize: plan.maxKVSize,
            temperature: plan.temperature,
            topP: plan.topP,
            topK: plan.topK,
            repetitionPenalty: plan.repetitionPenalty,
            seed: plan.seed
        )
        // How far the prompt has been read, chunk by chunk. The library reports a chunk as
        // it hands it to the GPU; the gauge turns that into what has been read. The session
        // outlives this response, so the hook goes with it.
        let reading = PromptReadingGauge()
        session.generateParameters.prefill.progress = { processed, total in
            if let read = reading.read(processed: processed, total: total) {
                continuation.yield(.promptProgress(processed: read, total: total))
            }
        }
        defer { session.generateParameters.prefill.progress = nil }
        // Tokens are credited from the generation thread as they are sampled, one text-free
        // chunk each, so that a response is timed and counted the same whether it is text
        // or a tool call, whose text the library holds back until the call is complete.
        session.components = GenerationComponents(logitProcessorFactory: {
            SampledTokenCounter(tally: tally) { continuation.yield(.chunk(text: "", tokens: 1)) }
        })

        // Keep the model's memory wired while it is being used. See `wiredLimit`.
        let wired = Self.wiredLimit
        _ = await wired?.start()

        var ledger = TurnLedger(primedOpenTag: loaded.primedOpenTag)
        // Inkling 2's calls are read by the app, which can see a call while it is written:
        // the chat shows it from the moment the model starts it (docs/spec/agent-tools.md,
        // "Display"). The library holds the calls it parses back until they are complete.
        var translator =
            loaded.writesInklingMarkup
            ? Inkling2ResponseTranslator(
                declaredTools: request.tools.isEmpty ? nil : Set(request.tools.map(\.name)),
                reportsDrafts: true
            )
            : nil
        /// Reports what the translator made of the model's markup.
        func report(_ events: [Inkling2ResponseTranslator.Event]) {
            for event in events {
                switch event {
                case .text(let text): continuation.yield(ledger.chunk(text))
                case .toolCall(let call): continuation.yield(ledger.toolCall(call))
                case .toolCallDraft(let draft): continuation.yield(.toolCallDraft(draft))
                case .rejectedToolCall(let rejection): continuation.yield(ledger.rejectedToolCall(rejection))
                }
            }
        }
        do {
            for try await item in session.streamDetails(to: try pending.map(MLXToolBridge.message)) {
                switch item {
                case .chunk(let text):
                    if translator != nil {
                        report(translator?.consume(text) ?? [])
                    } else {
                        continuation.yield(ledger.chunk(text))
                    }
                case .toolCall(let call):
                    continuation.yield(ledger.toolCall(MLXToolBridge.appCall(call)))
                case .rejectedToolCall(let rejection):
                    continuation.yield(ledger.rejectedToolCall(MLXToolBridge.rejection(rejection)))
                case .info(let info):
                    report(translator?.finish() ?? [])
                    let cancelled = info.stopReason == .cancelled
                    let rest = ledger.complete(
                        generatedTokens: info.generationTokenCount,
                        creditedTokens: tally.credited,
                        cancelled: cancelled
                    )
                    if let rest { continuation.yield(rest) }
                    let summary = EngineSummary(
                        processedPromptTokens: info.promptTokenCount,
                        cachedPromptTokens: info.cachedPromptTokenCount,
                        generatedTokens: info.generationTokenCount,
                        promptSeconds: info.promptTime,
                        generationSeconds: info.generateTime,
                        hitTokenLimit: info.stopReason == .length,
                        cancelled: cancelled
                    )
                    continuation.yield(.completed(summary))
                }
            }
            if !Task.isCancelled, let turn = ledger.recordedTurn {
                conversations[request.conversationID] = Conversation(
                    model: model,
                    session: session,
                    mtpSession: nil,
                    held: held + pending + [turn],
                    transcript: transcript + pending + [ledger.sessionTurn]
                )
            }
            _ = await wired?.end()
            continuation.finish()
        } catch {
            _ = await wired?.end()
            continuation.finish(throwing: Self.generationError(error))
        }
    }

    /// Immutable model handles copied out of `ModelContainer.perform` so prefill and
    /// speculative generation run outside the container's exclusive lock, mirroring
    /// `ChatSession` and keeping concurrent chats and prompt counts unblocked.
    private struct Qwen4MTPHandles: @unchecked Sendable {
        let model: Qwen4ExpModel
        let mtpHead: Qwen4ExpMTPHead
        let processor: any UserInputProcessor
        let tokenizer: any Tokenizer
        let configuration: ModelConfiguration
    }

    private struct Qwen4MTPOutcome: Sendable {
        let recordedTurn: PromptTurn?
        let sessionTurn: PromptTurn
        let mtpSession: Qwen4ExpMTPSession
    }

    /// Runs a text turn through `Qwen4ExpMTPTokenIterator` + `MLXLMCommon.generateTask`
    /// while preserving full multi-turn prompt caching, tool-call parsing, thinking tags,
    /// progress reporting, and exact token accounting.
    private func respondWithQwen4MTP(
        request: GenerationRequest,
        model: ModelRef,
        loaded: LoadedModel,
        system: String?,
        session: ChatSession,
        mtpSession existingMTPSession: Qwen4ExpMTPSession?,
        held: [PromptTurn],
        transcript: [PromptTurn],
        pending: [PromptTurn],
        plan: SamplingPlan,
        continuation: AsyncThrowingStream<EngineEvent, Error>.Continuation
    ) async {
        let tally = SampledTokenTally()
        let leading = system.map { [PromptTurn(role: .system, content: $0)] } ?? []
        let fullTurns = leading + transcript + pending
        let tools = Self.tools(of: request)

        var generateParameters = GenerateParameters(
            maxTokens: plan.maxTokens,
            maxKVSize: plan.maxKVSize,
            temperature: plan.temperature,
            topP: plan.topP,
            topK: plan.topK,
            repetitionPenalty: plan.repetitionPenalty,
            seed: plan.seed
        )
        let reading = PromptReadingGauge()
        generateParameters.prefill.progress = { processed, total in
            if let read = reading.read(processed: processed, total: total) {
                continuation.yield(.promptProgress(processed: read, total: total))
            }
        }

        let wired = Self.wiredLimit
        _ = await wired?.start()

        do {
            let params = generateParameters
            let primedOpenTag = loaded.primedOpenTag
            let draftCount = Qwen4ExpMTPTokenIterator.configuredDraftCount()

            // Read the immutable model/processor/tokenizer handles in a brief `perform` and
            // immediately release `ModelContainer`'s lock before preparing, prefilling, or
            // generating, matching `ChatSession`'s concurrency contract (decision 0017).
            let handles: Qwen4MTPHandles = try await loaded.container.perform { context in
                guard let qwenModel = context.model as? Qwen4ExpModel,
                    let mtpHead = qwenModel.mtpHead
                else {
                    throw InferenceError.generationFailed(detail: "MTP head unavailable")
                }
                return Qwen4MTPHandles(
                    model: qwenModel,
                    mtpHead: mtpHead,
                    processor: context.processor,
                    tokenizer: context.tokenizer,
                    configuration: context.configuration
                )
            }

            let outcome = try await Self.runQwen4MTP(
                handles: handles,
                fullTurns: fullTurns,
                tools: tools,
                existingMTPSession: existingMTPSession,
                params: params,
                draftCount: draftCount,
                primedOpenTag: primedOpenTag,
                tally: tally,
                continuation: continuation
            )

            if !Task.isCancelled, let turn = outcome.recordedTurn {
                conversations[request.conversationID] = Conversation(
                    model: model,
                    session: session,
                    mtpSession: outcome.mtpSession,
                    held: held + pending + [turn],
                    transcript: transcript + pending + [outcome.sessionTurn]
                )
            }
            _ = await wired?.end()
            continuation.finish()
        } catch {
            _ = await wired?.end()
            continuation.finish(throwing: Self.generationError(error))
        }
    }

    /// Executes Qwen4 MTP prompt preparation, prefill, and token streaming off both
    /// `ModelContainer`'s lock and `MLXEngine`'s actor executor so concurrent chats and
    /// prompt-token counts on the same model run without waiting.
    private nonisolated static func runQwen4MTP(
        handles: Qwen4MTPHandles,
        fullTurns: [PromptTurn],
        tools: [[String: any Sendable]]?,
        existingMTPSession: Qwen4ExpMTPSession?,
        params: GenerateParameters,
        draftCount: Int,
        primedOpenTag: String?,
        tally: SampledTokenTally,
        continuation: AsyncThrowingStream<EngineEvent, Error>.Continuation
    ) async throws -> Qwen4MTPOutcome {
        let chatMessages = try fullTurns.map(MLXToolBridge.message)
        let userInput = UserInput(
            chat: chatMessages,
            processing: MLXToolBridge.imageProcessing,
            tools: tools
        )
        let prepared = try await handles.processor.prepare(input: userInput)
        let promptTokens = prepared.text.tokens.asArray(Int32.self).map(Int.init)
        let mtpSession = try existingMTPSession ?? Qwen4ExpMTPSession(model: handles.model, mtpHead: handles.mtpHead)
        let iterator = try Qwen4ExpMTPTokenIterator(
            promptTokens: promptTokens,
            model: handles.model,
            mtpHead: handles.mtpHead,
            session: mtpSession,
            parameters: params,
            draftCount: draftCount
        ) {
            if tally.noteSample() {
                continuation.yield(.chunk(text: "", tokens: 1))
            }
        }
        let cachedCount = iterator.cachedPromptTokenCount
        let processedCount = iterator.processedPromptTokenCount
        let (stream, genTask) = MLXLMCommon.generateTask(
            promptTokenCount: processedCount,
            modelConfiguration: handles.configuration,
            tokenizer: handles.tokenizer,
            iterator: iterator,
            tools: tools,
            toolCallPolicy: params.toolCallPolicy
        )
        var ledger = TurnLedger(primedOpenTag: primedOpenTag)
        for await item in stream {
            if Task.isCancelled {
                genTask.cancel()
                break
            }
            switch item {
            case .chunk(let text):
                continuation.yield(ledger.chunk(text))
            case .toolCall(let call):
                continuation.yield(ledger.toolCall(MLXToolBridge.appCall(call)))
            case .rejectedToolCall(let rejection):
                continuation.yield(ledger.rejectedToolCall(MLXToolBridge.rejection(rejection)))
            case .info(let info):
                let cancelled = info.stopReason == .cancelled
                let rest = ledger.complete(
                    generatedTokens: info.generationTokenCount,
                    creditedTokens: tally.credited,
                    cancelled: cancelled
                )
                if let rest { continuation.yield(rest) }
                let summary = EngineSummary(
                    processedPromptTokens: processedCount,
                    cachedPromptTokens: cachedCount,
                    generatedTokens: info.generationTokenCount,
                    promptSeconds: info.promptTime,
                    generationSeconds: info.generateTime,
                    hitTokenLimit: info.stopReason == .length,
                    cancelled: cancelled
                )
                continuation.yield(.completed(summary))
            }
        }
        if Task.isCancelled {
            genTask.cancel()
        }
        await genTask.value
        iterator.finalizeSession()
        return Qwen4MTPOutcome(
            recordedTurn: ledger.recordedTurn,
            sessionTurn: ledger.sessionTurn,
            mtpSession: mtpSession
        )
    }

    private func finishRun(_ id: UUID) {
        activeRuns[id] = nil
        let busy = Set(activeRuns.values.map(\.model))
        let free = idleWaiters.filter { !busy.contains($0.model) }
        idleWaiters.removeAll { !busy.contains($0.model) }
        for entry in free { entry.waiter.resume() }
    }

    // MARK: - Glue

    /// Raises MLX's limit on wired memory for the length of a response, to the most the
    /// system recommends a process keep on the GPU.
    ///
    /// Each response holds a ticket of its own. Tickets of one policy are coordinated by the
    /// library's `WiredMemoryManager`, which keeps the limit raised while any of them is
    /// held, so responses running at once share it and the last to end lowers it.
    ///
    /// The GPU can only use memory that is wired, held in place in RAM. By default MLX
    /// keeps none wired, and the system wires what each step touches and lets go of it
    /// again. For a model of a few gigabytes that costs nothing that can be measured. For
    /// one that fills most of the Mac's memory it is ruinous: measured with the 84 GiB
    /// Qwen3.8-Flash-Next on a 128 GiB Mac, 0.6 tokens a second without the limit and 20
    /// with it. The limit is an upper bound on what MLX keeps wired, not a reservation, so
    /// a small model wires only what it uses. `mlx-lm` does the same around every
    /// generation. The limit goes back down when no response is running, so that an idle
    /// model's memory can be compressed or swapped like any other.
    ///
    /// `nil` when the system reports no recommendation.
    private static var wiredLimit: WiredMemoryTicket? {
        GPU.maxRecommendedWorkingSetBytes().map { WiredMemoryTicket(size: $0, policy: WiredFixedPolicy(limit: $0)) }
    }

    /// Loads a model from a local folder with the library's own factory, falling back to
    /// `YarnLlamaFallback` for the one kind of config the library wrongly refuses. The
    /// architectures the app implements itself have loaders of their own: Qwen4-Exp one
    /// that reads the weights itself, Inkling 2 a factory that knows its model type and a
    /// processor that lets images in.
    ///
    /// A model that takes images, and is not one of the app's own architectures, is loaded
    /// by the library's vision factory instead of its language-model factory: the same
    /// local-directory entry point and the same tokenizer loader, with the model's vision
    /// tower and its image processor. Nothing else about loading changes, and a model that
    /// does not take images never comes this way.
    private static func loadContainer(from directory: URL, takingImages: Bool) async throws -> ModelContainer {
        let tokenizerLoader = LocalTokenizerLoader()
        if Qwen4ExpLoader.applies(to: directory) {
            return try await Qwen4ExpLoader.loadContainer(from: directory, using: tokenizerLoader)
        }
        if Inkling2Loader.applies(to: directory) {
            return try await Inkling2Loader.loadContainer(from: directory, using: tokenizerLoader)
        }
        if takingImages {
            return try await VLMModelFactory.shared.loadContainer(from: directory, using: tokenizerLoader)
        }
        do {
            return try await LLMModelFactory.shared.loadContainer(from: directory, using: tokenizerLoader)
        } catch ModelFactoryError.configurationDecodingError where YarnLlamaFallback.applies(to: directory) {
            return try await YarnLlamaFallback.factory.loadContainer(from: directory, using: tokenizerLoader)
        }
    }

    /// Whether the model's chat template leaves the prompt inside an open thinking block,
    /// and with which tag. Such a model starts its output mid-thought and emits only the
    /// closing tag. Asked of a one-message probe conversation, using the library's own check.
    private static func primedThinkingTag(of container: ModelContainer) async -> String? {
        let tail: String? = try? await container.perform { context in
            let probe: [[String: any Sendable]] = [["role": "user", "content": "Hi"]]
            let tokens = try context.tokenizer.applyChatTemplate(messages: probe)
            return context.tokenizer.decode(tokenIds: Array(tokens.suffix(32)))
        }
        guard let tail else { return nil }
        return ThinkingTag.known.first { tag in
            ReasoningEventEmitter.promptEndsInsideReasoning(
                renderedPromptTail: tail,
                config: ReasoningConfig(startDelimiter: tag.open, endDelimiter: tag.close, promptStrategy: .none)
            )
        }?.open
    }

    /// The request's tools as the library takes them, or `nil` when it has none. `nil` and
    /// an empty list are not the same to the library: an empty list refuses every call.
    private static func tools(of request: GenerationRequest) -> [MLXLMCommon.ToolSpec]? {
        request.tools.isEmpty ? nil : request.tools.map(\.templateSchema)
    }

    private static func loadError(_ error: any Error) -> InferenceError {
        switch error {
        case let error as InferenceError:
            error
        case ModelFactoryError.unsupportedModelType(let modelType):
            .unsupportedArchitecture(modelType: modelType)
        case ModelFactoryError.unsupportedProcessorType(let processorType):
            .loadFailed(detail: "its image processor, \(processorType), is not one the MLX engine implements")
        case ModelFactoryError.configurationFileError(let file, _, _):
            .modelFilesMissing(detail: file)
        case NGramTableError.malformed(let detail), Qwen4ExpConfigurationError.invalid(let detail),
            Inkling2ConfigurationError.invalid(let detail):
            .loadFailed(detail: detail)
        default:
            .loadFailed(detail: error.localizedDescription)
        }
    }

    /// The session's own errors have fixed messages that are safe to show. Anything else
    /// (a chat template failure, say) is passed on as it is, and the service reports only
    /// its type, because its message could quote the conversation.
    ///
    /// A vision model's processor refuses what it cannot take. Several of the library's
    /// models take one image in a whole prompt, which for a chat is one image in the whole
    /// conversation; that has an explanation of its own. Its other refusals are reported
    /// as an image that could not be processed, without the library's detail.
    private static func generationError(_ error: any Error) -> any Error {
        switch error {
        case let error as ChatSessionError:
            InferenceError.generationFailed(detail: error.localizedDescription)
        case VLMError.singleImageAllowed:
            InferenceError.singleImageOnly
        case let error as Inkling2ImageError:
            // The app's own image errors say nothing of the conversation.
            InferenceError.generationFailed(detail: error.localizedDescription)
        case let error as Qwen4ExpImageError:
            InferenceError.generationFailed(detail: error.localizedDescription)
        case is VLMError:
            InferenceError.generationFailed(detail: "an image could not be processed")
        default:
            error
        }
    }
}
