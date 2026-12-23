import AppCore
import Foundation
import Synchronization

/// Owns the models in memory and decides what runs when. See docs/spec/inference.md, "Model
/// lifecycle", and docs/spec/analytics.md for how responses are measured.
///
/// Responses run several at once, up to `responsesAtOnce`, and start in the order `generate`
/// was called. A response's chat model stays in memory beside the others while they all fit
/// the Mac's memory; one that does not fit beside the models still in use waits until they
/// are free. The service loads on first use (after checking the model against the Mac's
/// memory), one model at a time, fits each request to the context window, splits thinking
/// text out of the raw stream, measures every response itself, and unloads after an idle
/// period.
///
/// Images wait in the same line (`generateImage`), and so do videos (`generateVideo`). Each
/// runs alone: it starts once no response is running, and nothing starts beside it. The
/// image model and the video model stay in memory beside the chat models under the same
/// rule: before any model is loaded, the others in memory stay while all of them fit, and
/// give way, the video model first, then the image model, then the chat models, the one
/// used longest ago first, while they do not. See docs/spec/image-generation.md and
/// docs/spec/video-generation.md, "Memory".
///
/// Nothing here logs. Conversation text only ever travels through the event stream.
public actor InferenceService: InferenceServing {
    public nonisolated let engineVersion: String

    private let engine: any Engine
    private let imageEngine: (any ImageEngine)?
    private let videoEngine: (any VideoEngine)?
    private let time: MonotonicTime
    private let physicalMemory: @Sendable () -> Int64
    /// What each conversation's context held after its last response. See `ContextFootprint`.
    private var footprints: [UUID: ContextFootprint] = [:]
    /// Requests not yet started, in call order. Filled synchronously by `generate`, which
    /// is what makes the order first in, first out whatever order the tasks behind it run in.
    private let inbox = Mutex<[Entry]>([])
    /// What has started and not yet ended, by id: responses, or one image or video.
    private var running: [UUID: Running] = [:]
    /// How many responses may run at once.
    private var responsesAtOnce: Int
    /// The chat models in memory, the one used longest ago first.
    private var loaded: [ModelDescriptor] = []
    /// The chat model a response is loading, if one is. Models load one at a time.
    private var loading: ModelRef?
    /// The image model in memory, if one is.
    private var loadedImage: ModelDescriptor?
    /// The video model in memory, if one is.
    private var loadedVideo: ModelDescriptor?
    /// The highest the process's peak memory has been during each running response, by id.
    /// See `beginPeak(of:)`.
    private var peaks: [UUID: Int64] = [:]
    private var wantsUnload = false
    /// True while every model is being freed. Nothing starts meanwhile.
    private var isUnloading = false
    /// Callers of `unloadModel()` waiting for the models to be freed.
    private var unloadWaiters: [CheckedContinuation<Void, Never>] = []
    private var idleInterval: Duration?
    private var idleTimer: Task<Void, Never>?
    /// Bumped whenever the idle timer is restarted or stopped, so a stale timer does nothing.
    private var idleEpoch = 0
    /// The context meter's count, while it runs (`countPromptTokens`). Nothing starts
    /// meanwhile: a request that arrives starts once the count is done.
    private var counting: Task<Int?, Never>?

    private struct Job: Sendable {
        let id: UUID
        let request: GenerationRequest
        let model: ModelDescriptor
        let events: AsyncStream<GenerationEvent>.Continuation
        var wasToldQueued = false
    }

    /// One image waiting to be made, or being made.
    private struct ImageJob: Sendable {
        let id: UUID
        let request: ImageGenerationRequest
        let model: ModelDescriptor
        let progress: @Sendable (ImageGenerationProgress) -> Void
        let result: CheckedContinuation<GeneratedPixels, any Error>
    }

    /// One video waiting to be made, or being made.
    private struct VideoJob: Sendable {
        let id: UUID
        let request: VideoGenerationRequest
        let model: ModelDescriptor
        let progress: @Sendable (VideoGenerationProgress) -> Void
        let result: CheckedContinuation<GeneratedVideo, any Error>
    }

    /// What waits in line: a response, an image or a video.
    private enum Entry: Sendable {
        case response(Job)
        case image(ImageJob)
        case video(VideoJob)

        var id: UUID {
            switch self {
            case .response(let job): job.id
            case .image(let job): job.id
            case .video(let job): job.id
            }
        }

        var response: Job? {
            if case .response(let job) = self { return job }
            return nil
        }

        var image: ImageJob? {
            if case .image(let job) = self { return job }
            return nil
        }

        var video: VideoJob? {
            if case .video(let job) = self { return job }
            return nil
        }
    }

    /// The three kinds of model the service keeps in memory.
    private enum Kind {
        case video
        case image
        case chat
    }

    /// A model in memory, and its kind.
    private enum Resident: Equatable {
        case video(ModelDescriptor)
        case image(ModelDescriptor)
        case chat(ModelDescriptor)

        var model: ModelDescriptor {
            switch self {
            case .video(let model), .image(let model), .chat(let model): model
            }
        }

        var kind: Kind {
            switch self {
            case .video: .video
            case .image: .image
            case .chat: .chat
            }
        }
    }

    /// How a request that can start now starts.
    private enum Admission {
        /// A response that fails before anything is loaded.
        case fails(InferenceError)
        /// A response whose model is in memory.
        case ready
        /// A response whose model is loaded first, once these models are freed.
        case load(freeing: [Resident])
        /// An image or a video, which runs alone.
        case alone
    }

    private struct Running {
        let entry: Entry
        let task: Task<Void, Never>
    }

    /// - Parameters:
    ///   - engine: The engine to drive. `MLXEngine` in the app, `ScriptedEngine` in tests.
    ///   - imageEngine: The engine that makes images. `MLXImageEngine` in the app,
    ///     `ScriptedImageEngine` in tests, and `nil` for a service that makes none.
    ///   - videoEngine: The engine that makes videos. `MLXVideoEngine` in the app,
    ///     `ScriptedVideoEngine` in tests, and `nil` for a service that makes none.
    ///   - responsesAtOnce: How many responses may run at once. The app sets it from
    ///     Settings (`setResponsesAtOnce(_:)`).
    ///   - idleUnloadInterval: How long the models stay loaded after the last response.
    ///     `nil` means never unload.
    ///   - clock: Times every metric and the idle timer. Tests inject a manual clock.
    ///   - physicalMemory: The Mac's physical memory in bytes, for the memory check before
    ///     loading. Tests inject a fixed size.
    public init(
        engine: any Engine,
        imageEngine: (any ImageEngine)? = nil,
        videoEngine: (any VideoEngine)? = nil,
        responsesAtOnce: Int = 1,
        idleUnloadInterval: Duration? = .seconds(900),
        clock: any Clock<Duration> = ContinuousClock(),
        physicalMemory: @escaping @Sendable () -> Int64 = MemoryAssessment.systemPhysicalMemory
    ) {
        self.engine = engine
        self.imageEngine = imageEngine
        self.videoEngine = videoEngine
        self.engineVersion = engine.engineVersion
        self.responsesAtOnce = max(1, responsesAtOnce)
        self.idleInterval = idleUnloadInterval
        self.time = MonotonicTime(clock)
        self.physicalMemory = physicalMemory
    }

    // MARK: - InferenceServing

    public nonisolated func generate(
        _ request: GenerationRequest,
        using model: ModelDescriptor
    ) -> AsyncStream<GenerationEvent> {
        let (stream, events) = AsyncStream<GenerationEvent>.makeStream()
        let job = Job(id: UUID(), request: request, model: model, events: events)
        inbox.withLock { $0.append(.response(job)) }
        events.onTermination = { termination in
            // The consumer went away without waiting for the terminal event.
            if case .cancelled = termination {
                Task { await self.cancel { $0.id == job.id } }
            }
        }
        Task { await self.pump() }
        return stream
    }

    public nonisolated func memoryAssessment(for model: ModelDescriptor) -> MemoryAssessment {
        MemoryAssessment(model: model, physicalMemoryBytes: physicalMemory())
    }

    public func cancelGeneration(conversationID: UUID) {
        cancel { $0.request.conversationID == conversationID }
    }

    public func discardConversation(_ id: UUID) async {
        cancelGeneration(conversationID: id)
        // Let a cancelled response end first, so the engine is done with the cache.
        let ending = running.values.filter { $0.entry.response?.request.conversationID == id }
        for running in ending { await running.task.value }
        footprints[id] = nil
        await engine.discardConversation(id)
    }

    /// Counts only while the engine would otherwise be idle: nothing is running, so no
    /// response, image, video or unload has it, nothing is waiting to start, no other count
    /// is running, and the model asked about is in memory. The count is the engine's, of
    /// the request as the model would be sent it (`shown(to:)`), untrimmed. A request that
    /// arrives while it runs waits for it (`pump()`), so the engine never prepares a prompt
    /// for the meter while it generates.
    public func countPromptTokens(for request: GenerationRequest, using model: ModelDescriptor) async -> Int? {
        guard running.isEmpty, !isUnloading, counting == nil, inbox.withLock({ $0.isEmpty }),
            isLoaded(model.ref), Self.problem(with: model, asked: request) == nil
        else { return nil }
        let engine = engine
        let shown = request.shown(to: model)
        let ref = model.ref
        let count = Task { try? await engine.promptTokenCount(for: shown, using: ref) }
        counting = count
        let tokens = await count.value
        counting = nil
        // A request that arrived meanwhile starts now.
        pump()
        return tokens
    }

    /// Every chat model in memory, the one used longest ago first.
    func loadedModels() -> [ModelRef] {
        loaded.map(\.ref)
    }

    /// Frees every model, the chat models, the image model and the video model, returning
    /// once they are freed. A running response, image or video is not cut short: the models
    /// are freed when everything running has ended, before anything waiting starts, which
    /// then loads what it needs.
    public func unloadModel() async {
        wantsUnload = true
        await withCheckedContinuation { waiter in
            unloadWaiters.append(waiter)
            pump()
        }
    }

    /// Whether an unload has been asked for and not yet carried out.
    var isUnloadPending: Bool { wantsUnload }

    /// How many requests are in line, not yet started.
    var waitingCount: Int { inbox.withLock { $0.count } }

    public func setIdleUnloadInterval(_ interval: Duration?) {
        idleInterval = interval
        if isIdle { restartIdleTimer() }
    }

    public func setResponsesAtOnce(_ count: Int) {
        responsesAtOnce = max(1, count)
        // A higher limit may let responses that wait start now.
        pump()
    }

    // MARK: - What runs when

    /// Starts what can start, in the order it was asked for, and tells the responses left
    /// waiting that they wait. Called whenever that may have changed: a request came in or
    /// was cancelled, something ended, a model finished loading, a count ended, the limit
    /// changed, or an unload was asked for.
    ///
    /// The line is first in, first out: while the first request in it cannot start, nothing
    /// behind it starts either, so a request waiting for memory is not passed over for ever
    /// by requests for a model in memory.
    private func pump() {
        if wantsUnload {
            // An unload waits for what is running, and nothing new starts before it.
            if running.isEmpty, !isUnloading, counting == nil { beginUnload() }
        } else {
            while let (entry, admission) = takeNext() {
                start(entry, admission)
            }
        }
        tellQueued()
        if isIdle {
            if idleTimer == nil { restartIdleTimer() }
        } else {
            stopIdleTimer()
        }
    }

    /// Nothing is running or waiting, and no model is being freed.
    private var isIdle: Bool {
        running.isEmpty && !isUnloading && inbox.withLock { $0.isEmpty }
    }

    /// The first request in line, taken out of it, and how it starts, if it can start now.
    private func takeNext() -> (Entry, Admission)? {
        guard !isUnloading, counting == nil, !isRunningAlone,
            let first = inbox.withLock({ $0.first }),
            let admission = admission(of: first)
        else { return nil }
        // Only `generate` and its kind touch the line off this actor, and they only append.
        inbox.withLock { _ = $0.removeFirst() }
        return (first, admission)
    }

    /// An image or a video is running, and nothing starts beside it.
    private var isRunningAlone: Bool {
        running.values.contains { $0.entry.response == nil }
    }

    private var runningResponses: Int {
        running.values.count { $0.entry.response != nil }
    }

    /// How `entry` starts if it can start now, or nil while it waits: for a free place
    /// among the responses running at once, for the model being loaded, or for room in
    /// memory beside the models in use. An image or a video waits until nothing runs.
    private func admission(of entry: Entry) -> Admission? {
        guard let job = entry.response else {
            return running.isEmpty ? .alone : nil
        }
        guard runningResponses < responsesAtOnce else { return nil }
        if let problem = Self.problem(with: job.model, asked: job.request) { return .fails(problem) }
        if isLoaded(job.model.ref) { return .ready }
        // Checked here, not with the other problems, because it only matters when the
        // model has to be loaded. A refused model leaves whatever is loaded in place.
        let memory = memoryAssessment(for: job.model)
        if memory.fit == .tooLarge, !job.request.allowsOversizedModel {
            return .fails(
                .insufficientMemory(requiredBytes: memory.modelBytes, availableBytes: memory.physicalMemoryBytes)
            )
        }
        guard loading == nil, let freeing = room(for: job.model) else { return nil }
        return .load(freeing: freeing)
    }

    private func start(_ entry: Entry, _ admission: Admission) {
        switch admission {
        case .load(let freeing):
            // From now on the models that give way are not in memory as far as anything
            // that starts is concerned, and this is the one load under way.
            for resident in freeing { forget(resident) }
            loading = entry.response?.model.ref
        case .ready:
            markUsed(entry.response?.model.ref)
        case .fails, .alone:
            break
        }
        let task = Task {
            switch entry {
            case .response(let job): await self.run(job, admission)
            case .image(let job): await self.run(job)
            case .video(let job): await self.run(job)
            }
        }
        running[entry.id] = Running(entry: entry, task: task)
    }

    /// Emits `.queued`, once, to every response still in line: it waits behind a request
    /// that is running. While nothing runs (the line waits for the models to be freed, or
    /// for a count), the first in line waits behind no other request and is not told. An
    /// image or a video that waits is told nothing: its caller hears of it when it begins.
    private func tellQueued() {
        let exceptFirst = running.isEmpty
        let waiting = inbox.withLock { entries in
            var fresh: [Job] = []
            for index in entries.indices.dropFirst(exceptFirst ? 1 : 0) {
                guard var job = entries[index].response, !job.wasToldQueued else { continue }
                fresh.append(job)
                job.wasToldQueued = true
                entries[index] = .response(job)
            }
            return fresh
        }
        for job in waiting { job.events.yield(.queued) }
    }

    /// Cancels every matching request. A waiting one ends at once, without ever starting; a
    /// running one stops within a token and reports what it produced.
    private func cancel(_ matches: @Sendable (Job) -> Bool) {
        let waiting = inbox.withLock { entries in
            let hits = entries.compactMap(\.response).filter(matches)
            entries.removeAll { $0.response.map(matches) == true }
            return hits
        }
        for job in waiting {
            job.events.yield(.finished(Self.unstartedMetrics(for: job.request.shown(to: job.model))))
            job.events.finish()
        }
        for running in running.values {
            if let job = running.entry.response, matches(job) { running.task.cancel() }
        }
        // What waited behind a cancelled request may start now.
        pump()
    }

    // MARK: - Images

    public func generateImage(
        _ request: ImageGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws -> GeneratedPixels {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                let job = ImageJob(id: id, request: request, model: model, progress: progress, result: result)
                inbox.withLock { $0.append(.image(job)) }
                Task { await self.pump() }
            }
        } onCancel: {
            Task { await self.cancelImage(id) }
        }
    }

    /// The caller of an image went away. One that waits ends at once, without starting; one
    /// being made stops at its next step.
    private func cancelImage(_ id: UUID) {
        let waiting = inbox.withLock { entries in
            let hits = entries.compactMap(\.image).filter { $0.id == id }
            entries.removeAll { $0.image?.id == id }
            return hits
        }
        for job in waiting { job.result.resume(throwing: CancellationError()) }
        running[id]?.task.cancel()
        pump()
    }

    /// Makes one image and answers its caller. Runs alone, in its own task, which
    /// `cancelImage` cancels.
    private func run(_ job: ImageJob) async {
        defer {
            running[job.id] = nil
            pump()
        }
        do {
            job.result.resume(returning: try await image(for: job))
        } catch {
            // Whatever a cancelled engine threw, the caller asked for the stop.
            job.result.resume(throwing: Task.isCancelled ? CancellationError() : error)
        }
    }

    private func image(for job: ImageJob) async throws -> GeneratedPixels {
        guard let imageEngine else { throw InferenceError.modelUnavailable(reason: Self.noImageEngineReason) }
        guard job.model.isImageModel, let directory = job.model.directory else {
            throw InferenceError.modelUnavailable(reason: Self.notAnImageModelReason)
        }
        try Task.checkCancellation()
        if loadedImage?.ref != job.model.ref {
            let memory = memoryAssessment(for: job.model)
            guard memory.fit != .tooLarge else {
                throw InferenceError.insufficientMemory(
                    requiredBytes: memory.modelBytes,
                    availableBytes: memory.physicalMemoryBytes
                )
            }
            // The chat models, and a video model, stay in memory beside the image model
            // while they all fit. While they do not, the video model is freed, then the chat
            // models, and the next video or response loads what it needs again.
            await makeRoom(for: job.model, replacing: .image)
            await unloadImageModel()
            job.progress(.loading(0))
            do {
                try await imageEngine.load(directory) { fraction in
                    job.progress(.loading(min(max(fraction, 0), 1)))
                }
            } catch {
                throw Self.loadError(error)
            }
            loadedImage = job.model
        }
        try Task.checkCancellation()
        do {
            return try await imageEngine.generate(job.request, progress: job.progress)
        } catch {
            throw Self.generationError(error)
        }
    }

    static let notAnImageModelReason = "The image model's files are missing or incomplete."

    // MARK: - Videos

    public func generateVideo(
        _ request: VideoGenerationRequest,
        using model: ModelDescriptor,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> GeneratedVideo {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                let job = VideoJob(id: id, request: request, model: model, progress: progress, result: result)
                inbox.withLock { $0.append(.video(job)) }
                Task { await self.pump() }
            }
        } onCancel: {
            Task { await self.cancelVideo(id) }
        }
    }

    /// The caller of a video went away. One that waits ends at once, without starting; one
    /// being made stops at its next step.
    private func cancelVideo(_ id: UUID) {
        let waiting = inbox.withLock { entries in
            let hits = entries.compactMap(\.video).filter { $0.id == id }
            entries.removeAll { $0.video?.id == id }
            return hits
        }
        for job in waiting { job.result.resume(throwing: CancellationError()) }
        running[id]?.task.cancel()
        pump()
    }

    /// Makes one video and answers its caller. Runs alone, in its own task, which
    /// `cancelVideo` cancels.
    private func run(_ job: VideoJob) async {
        defer {
            running[job.id] = nil
            pump()
        }
        do {
            job.result.resume(returning: try await video(for: job))
        } catch {
            // Whatever a cancelled engine threw, the caller asked for the stop.
            job.result.resume(throwing: Task.isCancelled ? CancellationError() : error)
        }
    }

    private func video(for job: VideoJob) async throws -> GeneratedVideo {
        guard let videoEngine else { throw InferenceError.modelUnavailable(reason: Self.noVideoEngineReason) }
        guard job.model.isVideoModel, let directory = job.model.directory, let encoder = job.model.textEncoderDirectory
        else {
            throw InferenceError.modelUnavailable(reason: Self.notAVideoModelReason)
        }
        try Task.checkCancellation()
        if loadedVideo?.ref != job.model.ref || loadedVideo?.textEncoderDirectory != encoder {
            // Its figure is its own weights and its text encoder's. A model that cannot fit
            // this Mac by itself is refused before anything in memory is touched.
            let memory = memoryAssessment(for: job.model)
            guard memory.fit != .tooLarge else {
                throw InferenceError.insufficientMemory(
                    requiredBytes: memory.modelBytes,
                    availableBytes: memory.physicalMemoryBytes
                )
            }
            // The image model and the chat models stay in memory beside the video model
            // while they all fit. While they do not, the image model is freed, then the
            // chat models, and the next image or response loads what it needs again.
            await makeRoom(for: job.model, replacing: .video)
            await unloadVideoModel()
            job.progress(.loading(0))
            do {
                try await videoEngine.load(directory, textEncoder: encoder) { fraction in
                    job.progress(.loading(min(max(fraction, 0), 1)))
                }
            } catch {
                throw Self.loadError(error)
            }
            loadedVideo = job.model
        }
        try Task.checkCancellation()
        do {
            return try await videoEngine.generate(job.request, progress: job.progress)
        } catch {
            throw Self.generationError(error)
        }
    }

    static let notAVideoModelReason = "The video model's files are missing or incomplete."

    // MARK: - Memory

    /// The models in memory, in the order they give way to another: the video model, the
    /// image model, then the chat models, the one used longest ago first.
    private var residents: [Resident] {
        var residents: [Resident] = []
        if let loadedVideo { residents.append(.video(loadedVideo)) }
        if let loadedImage { residents.append(.image(loadedImage)) }
        return residents + loaded.map { .chat($0) }
    }

    private func isLoaded(_ model: ModelRef) -> Bool {
        loaded.contains { $0.ref == model }
    }

    /// Whether a running response uses this model.
    private func isInUse(_ resident: Resident) -> Bool {
        guard case .chat(let model) = resident else { return false }
        return running.values.contains { $0.entry.response?.model.ref == model.ref }
    }

    /// Moves a chat model to the end of the list: it is the one used last.
    private func markUsed(_ model: ModelRef?) {
        if let index = loaded.firstIndex(where: { $0.ref == model }) {
            loaded.append(loaded.remove(at: index))
        }
    }

    /// The models to free, in the order they give way, for the chat model `model` to fit
    /// beside the ones that stay; nil while it cannot, because what is in its way is in use.
    ///
    /// With nothing running everything may give way, and a model that does not fit beside
    /// any other, or at all (the user chose to load it anyway), is loaded in their place, as
    /// one model always was.
    private func room(for model: ModelDescriptor) -> [Resident]? {
        var staying = residents
        var freeing: [Resident] = []
        while !fits([model] + staying.map(\.model)) {
            guard let next = staying.first(where: { !isInUse($0) }) else {
                return running.isEmpty ? freeing : nil
            }
            freeing.append(next)
            staying.removeAll { $0 == next }
        }
        return freeing
    }

    /// Frees the models in memory that do not fit beside `model`, an image or a video model
    /// about to be loaded in the place of the one of `kind`. It runs alone, so no model is in
    /// use. While what would then be in memory does not leave the reserve `MemoryAssessment`
    /// keeps free of weights, the next of the others is freed, in the order they give way
    /// (``residents``): each stays while all of them fit.
    private func makeRoom(for model: ModelDescriptor, replacing kind: Kind) async {
        let others = residents.filter { $0.kind != kind }
        var staying = others
        for other in others {
            if fits([model] + staying.map(\.model)) { return }
            forget(other)
            await release(other)
            staying.removeFirst()
        }
    }

    /// Whether `models` can be in memory at once: together they leave the reserve
    /// `MemoryAssessment` keeps free of weights.
    private func fits(_ models: [ModelDescriptor]) -> Bool {
        let bytes = models.reduce(Int64(0)) { $0 + Self.weightBytes(of: $1) }
        return MemoryAssessment(modelBytes: bytes, physicalMemoryBytes: physicalMemory()).fit != .tooLarge
    }

    private static func weightBytes(of model: ModelDescriptor) -> Int64 {
        model.memoryBytes ?? model.sizeOnDisk
    }

    /// Takes a model off the list of what is in memory, the moment it is chosen to give way.
    private func forget(_ resident: Resident) {
        switch resident {
        case .video: loadedVideo = nil
        case .image: loadedImage = nil
        case .chat(let model): loaded.removeAll { $0.ref == model.ref }
        }
    }

    /// Frees a model that is off the list.
    private func release(_ resident: Resident) async {
        switch resident {
        case .video: await videoEngine?.unload()
        case .image: await imageEngine?.unload()
        case .chat(let model): await engine.unload(model.ref)
        }
    }

    // MARK: - One response

    /// Runs one request to its terminal event. Runs in its own task, which `cancel` cancels.
    private func run(_ job: Job, _ admission: Admission) async {
        let events = job.events
        // The terminal event, the request no longer counting as running, and the end of the
        // stream happen without the actor being given up in between. So whoever asks again
        // on seeing either finds this one gone, and is not told it waits behind it.
        defer {
            running[job.id] = nil
            events.finish()
            pump()
        }

        var loadMs: Double?
        switch admission {
        case .fails(let error):
            events.yield(.failed(error, nil))
            return
        case .load(let freeing):
            let began = time.now()
            do {
                try await load(job.model, freeing: freeing, reportingTo: events)
            } catch {
                events.yield(.failed(Self.loadError(error), nil))
                return
            }
            loadMs = (time.now() - began).inMilliseconds
        case .ready, .alone:
            break
        }
        let budget = ContextBudget(settings: job.request.settings, modelContextLength: job.model.contextLength)
        let startedAt = time.now()
        // From here on the request is what the model is sent: a model that does not take
        // images is not handed the ones in earlier messages. So `request.imageCount`,
        // once the request has been fitted below, is the number of images in the prompt
        // of this response.
        var request = job.request.shown(to: job.model)
        var trimmedAt: UUID?
        if let budget, !Task.isCancelled {
            do {
                let fitted = try await fit(request, for: job.model, within: budget)
                request.messages = fitted.messages
                request.settings.maxTokens = budget.responseLimit(afterPromptTokens: fitted.promptTokens)
                trimmedAt = fitted.firstIncludedMessageID
            } catch {
                // Counting failed, or the latest message alone does not fit.
                events.yield(.failed(Self.generationError(error), nil))
                return
            }
        }
        if Task.isCancelled {
            // Cancelled while loading, or while the prompt was being fitted. The model stays
            // loaded; the response never starts.
            let metrics = Self.unstartedMetrics(for: request, loadMs: loadMs, contextWindow: budget?.window)
            events.yield(.finished(metrics))
            return
        }

        await beginPeak(of: job.id)
        if let trimmedAt { events.yield(.contextTrimmed(firstIncludedMessageID: trimmedAt)) }
        events.yield(.started)
        // Counted from the request as the model is shown it, after any trimming.
        var meter = GenerationMeter(
            startedAt: startedAt,
            loadMs: loadMs,
            contextWindow: budget?.window,
            counts: Self.counts(of: request)
        )
        var splitter = ThinkingSplitter()
        var answer = ""
        var toolCalls: [ToolCall] = []
        var sawRejectedCall = false
        var failure: InferenceError?
        // The prompt is being read until the model produces something.
        var isReading = true
        do {
            for try await event in engine.generate(request, using: job.model.ref) {
                switch event {
                case .promptProgress(let processed, let total):
                    if isReading, let fraction = Self.readFraction(processed: processed, total: total) {
                        events.yield(.reading(fraction))
                    }
                case .chunk(let text, let tokens):
                    isReading = false
                    let progress = meter.recordChunk(tokens: tokens, at: time.now())
                    answer += Self.emit(splitter.consume(text), to: events)
                    if let progress { events.yield(.progress(progress)) }
                case .toolCall(let call):
                    isReading = false
                    toolCalls.append(call)
                    meter.recordToolCall()
                    events.yield(.toolCall(call))
                case .toolCallDraft(let draft):
                    // For display only: the call is counted when it is complete.
                    events.yield(.toolCallDraft(draft))
                case .rejectedToolCall(let rejection):
                    isReading = false
                    sawRejectedCall = true
                    meter.recordRejectedToolCall()
                    events.yield(.rejectedToolCall(rejection))
                case .completed(let summary):
                    meter.recordSummary(summary)
                }
            }
        } catch {
            failure = Self.generationError(error)
        }
        answer += Self.emit(splitter.finish(), to: events)

        // Remember what the context now holds, if the engine said, so the next turn can
        // usually be fitted without counting. A response that did not end normally, or in
        // which a tool call was refused (what is handed back for it is not what the model
        // wrote), leaves no record, and the next turn is counted.
        footprints[request.conversationID] = nil
        if let tokens = meter.engineTokens, failure == nil, !sawRejectedCall, !Task.isCancelled {
            footprints[request.conversationID] = ContextFootprint(
                model: job.model.ref,
                tools: request.tools,
                messages: request.messages,
                reply: answer,
                replyToolCalls: toolCalls,
                promptTokens: tokens.prompt,
                outputTokens: tokens.output
            )
        }

        let peak = await endPeak(of: job.id)
        if Task.isCancelled {
            events.yield(.finished(meter.metrics(stopReason: .cancelled, peakMemoryBytes: peak)))
        } else if let failure {
            events.yield(.failed(failure, meter.metrics(stopReason: .error, peakMemoryBytes: peak)))
        } else {
            let stopReason = meter.engineStopReason ?? .end
            events.yield(.finished(meter.metrics(stopReason: stopReason, peakMemoryBytes: peak)))
        }
    }

    /// Frees what gives way, then loads `model` beside what stays. Models load one at a
    /// time: once this one is in memory, or has failed to load, what waited for it can start.
    private func load(
        _ model: ModelDescriptor,
        freeing: [Resident],
        reportingTo events: AsyncStream<GenerationEvent>.Continuation
    ) async throws {
        defer {
            loading = nil
            pump()
        }
        for resident in freeing { await release(resident) }
        events.yield(.loading(0))
        try await engine.load(model) { fraction in
            events.yield(.loading(min(max(fraction, 0), 1)))
        }
        loaded.append(model)
    }

    /// Starts measuring a response's peak memory.
    ///
    /// The engine keeps one peak, the process's, from its last reset. It is reset as each
    /// response starts, so each measures from its own start; what it had reached is first
    /// kept for every response already running, which therefore loses nothing. A response's
    /// peak is the process's: with others running, it includes theirs.
    private func beginPeak(of id: UUID) async {
        keepPeak(await engine.peakMemoryBytes())
        await engine.resetPeakMemory()
        peaks[id] = 0
    }

    /// The highest the process's memory has been since the response started, or nil when
    /// the engine cannot say.
    private func endPeak(of id: UUID) async -> Int64? {
        let reading = await engine.peakMemoryBytes()
        keepPeak(reading)
        let peak = peaks.removeValue(forKey: id)
        return reading == nil ? nil : peak
    }

    /// Raises every running response's peak to a reading of the engine's.
    private func keepPeak(_ reading: Int64?) {
        guard let reading else { return }
        peaks = peaks.mapValues { max($0, reading) }
    }

    /// Fits a request to the context window: as it is when it fits, without its oldest
    /// turns when it does not. The policy is `ContextTrimmer`'s; the engine only counts.
    private func fit(
        _ request: GenerationRequest,
        for model: ModelDescriptor,
        within budget: ContextBudget
    ) async throws -> ContextTrimmer.Fitted {
        let known = footprints[request.conversationID]?
            .upperBound(for: request.messages, tools: request.tools, model: model.ref)
        if let known, known <= budget.promptLimit {
            return ContextTrimmer.Fitted(messages: request.messages, promptTokens: known, firstIncludedMessageID: nil)
        }
        let engine = engine
        let ref = model.ref
        return try await ContextTrimmer.fit(request.messages, within: budget) { candidate in
            var probe = request
            probe.messages = candidate
            return try await engine.promptTokenCount(for: probe, using: ref)
        }
    }

    /// How much of the prompt an engine's report says has been read, 0...1, or `nil` for a
    /// report about an empty prompt, which says nothing.
    static func readFraction(processed: Int, total: Int) -> Double? {
        guard total > 0 else { return nil }
        return min(max(Double(processed) / Double(total), 0), 1)
    }

    /// Sends the pieces on, and returns the answer text among them.
    private static func emit(
        _ pieces: [ThinkingSplitter.Piece],
        to events: AsyncStream<GenerationEvent>.Continuation
    ) -> String {
        var answer = ""
        for piece in pieces {
            switch piece {
            case .thinking(let text):
                events.yield(.thinking(text))
            case .text(let text):
                events.yield(.text(text))
                answer += text
            }
        }
        return answer
    }

    // MARK: - Counts for the metrics row

    // What a metrics row says about tools and images is how many, and never which: the
    // counts below are taken from the request and from the events, and no name, argument
    // or file goes with them. See docs/spec/analytics.md, "What is measured".

    /// What a request says about its response before anything is generated: how many tools
    /// it offers, how many images it shows the model, and where it was asked for.
    ///
    /// This is the one place the `images` count of a metrics row is taken. It is
    /// `GenerationRequest.imageCount` of the request as the model is sent it: after
    /// `shown(to:)` has taken the images out for a model that does not take them, and
    /// after the request has been fitted to the context window. Every message counts, not
    /// only the newest: an image attached earlier is in the prompt of every later turn.
    private static func counts(of request: GenerationRequest) -> GenerationMeter.RequestCounts {
        GenerationMeter.RequestCounts(
            toolsOffered: request.tools.count,
            images: request.imageCount,
            origin: request.origin
        )
    }

    /// The metrics of a response that was cancelled before it started: nothing was
    /// measured, and what the request says is kept.
    private static func unstartedMetrics(
        for request: GenerationRequest,
        loadMs: Double? = nil,
        contextWindow: Int? = nil
    ) -> GenerationMetrics {
        let known = counts(of: request)
        return GenerationMetrics(
            loadMs: loadMs,
            stopReason: .cancelled,
            contextWindow: contextWindow,
            toolsOffered: known.toolsOffered,
            images: known.images,
            origin: known.origin
        )
    }

    /// Why this model cannot be used for this request, checked before anything is loaded.
    ///
    /// A request with tools is refused for a model whose template cannot describe them:
    /// the template would leave them out without a word, and the model would be asked to
    /// do a job with tools it was never told about.
    ///
    /// A request whose message to be answered carries images is refused for a model that
    /// cannot be shown them, for the same reason: the model would answer a question about
    /// a picture it never saw. Images in earlier messages do not stand in the way; they are
    /// left out of what the model is sent (`GenerationRequest.shown(to:)`).
    private static func problem(with model: ModelDescriptor, asked request: GenerationRequest) -> InferenceError? {
        if let reason = model.availability.unavailableReason { return .modelUnavailable(reason: reason) }
        if model.directory == nil { return .modelFilesMissing(detail: "no snapshot folder") }
        if !model.hasChatTemplate { return .noChatTemplate }
        if !request.tools.isEmpty, !model.supportsTools { return .toolsNotSupported }
        if request.asksAboutImages, !model.supportsImages { return .imagesNotSupported }
        return nil
    }

    private static func loadError(_ error: any Error) -> InferenceError {
        (error as? InferenceError) ?? .loadFailed(detail: error.localizedDescription)
    }

    /// A generation error's own message could quote the conversation, so unless the engine
    /// already chose a safe `InferenceError`, only the error's type is passed on.
    private static func generationError(_ error: any Error) -> InferenceError {
        (error as? InferenceError) ?? .generationFailed(detail: String(reflecting: type(of: error)))
    }

    // MARK: - Unloading

    /// Frees every model, now that nothing is running. Nothing starts until it is done.
    private func beginUnload() {
        wantsUnload = false
        isUnloading = true
        // The chat models first, then the image model, then the video model.
        let freeing = Array(residents.reversed())
        for resident in freeing { forget(resident) }
        Task { await self.unload(freeing) }
    }

    private func unload(_ freeing: [Resident]) async {
        for resident in freeing { await release(resident) }
        isUnloading = false
        for waiter in unloadWaiters { waiter.resume() }
        unloadWaiters = []
        // Requests that arrived during the unload are waiting.
        pump()
    }

    private func unloadImageModel() async {
        guard loadedImage != nil else { return }
        loadedImage = nil
        await imageEngine?.unload()
    }

    private func unloadVideoModel() async {
        guard loadedVideo != nil else { return }
        loadedVideo = nil
        await videoEngine?.unload()
    }

    /// The image model in memory, if one is.
    func loadedImageModel() -> ModelRef? {
        loadedImage?.ref
    }

    /// The video model in memory, if one is.
    func loadedVideoModel() -> ModelRef? {
        loadedVideo?.ref
    }

    private func stopIdleTimer() {
        idleEpoch += 1
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func restartIdleTimer() {
        stopIdleTimer()
        guard let interval = idleInterval, !loaded.isEmpty || loadedImage != nil || loadedVideo != nil else { return }
        let epoch = idleEpoch
        idleTimer = Task { [time] in
            try? await time.sleep(interval)
            await self.idleTimerFired(epoch)
        }
    }

    private func idleTimerFired(_ epoch: Int) {
        guard epoch == idleEpoch else { return }
        idleTimer = nil
        wantsUnload = true
        pump()
    }
}
