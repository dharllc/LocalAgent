import AppCore
import Foundation

/// The list of models on disk: scans the model folders, caches the result, and rescans when
/// a folder changes. See docs/spec/models.md.
///
/// Scanning does file I/O and runs on this actor, never on the main actor. The catalog only
/// reads model folders.
///
/// A scan has two steps: reading the folders, which is synchronous, and asking the engine
/// which architectures it implements and which models it can show images, which is not.
/// While one scan waits for the engine,
/// another may start and even finish. Scans are numbered as they start, and a scan publishes
/// its result only if no later-numbered scan has published first, so the list never goes
/// backwards.
public actor ModelCatalog: ModelCatalogProviding {
    private var folderList: [URL]
    private let scan: @Sendable ([URL]) -> [ModelDescriptor]
    private let isArchitectureSupported: @Sendable (String) async -> Bool
    private let memoryBytes: @Sendable (ModelDescriptor) -> Int64?
    private let takesImages: @Sendable (ModelDescriptor) async -> Bool
    private let unsupportedReason: @Sendable (ModelDescriptor) async -> String?
    private let watcher: any FolderWatching
    /// The most recently published scan. `nil` until the first one.
    private var lastScan: [ModelDescriptor]?
    /// What the engine has said about each `model_type`. Kept across scans: the engine's set
    /// of architectures does not change while the app runs.
    private var architectureSupport: [String: Bool] = [:]
    /// Counts scans as they start. A scan reads the folders when it starts, so a scan with a
    /// higher number has the newer picture of the disk.
    private var startedScans = 0
    /// Scans numbered at or below this are out of date and must not publish: a later scan
    /// has published, or the folders were replaced.
    private var supersededScan = 0
    private var subscribers: [UUID: AsyncStream<[ModelDescriptor]>.Continuation] = [:]
    private var debounce: RescanDebounce
    private var pendingRescan: Task<Void, Never>?
    /// Identifies the newest pending rescan, so one that was overtaken does nothing.
    private var pendingRescanID = 0

    /// - Parameters:
    ///   - folders: The model folders to scan and watch.
    ///   - isArchitectureSupported: Whether the engine implements a `model_type`. Injected
    ///     because this module must not import MLX. Each type is asked about once and the
    ///     answer kept. By default every type is supported.
    ///   - memoryBytes: The memory an available model's weights take, when the engine knows
    ///     it to be less than the model's size on disk (`ModelDescriptor.memoryBytes`).
    ///     Injected for the same reason. By default no model is known to. Asked also about
    ///     every image model, and every video model once the scan has given it its text
    ///     encoder's folder: the tools load them, though they cannot be chosen.
    ///   - takesImages: Whether the engine can show a model images
    ///     (`ModelDescriptor.supportsImages`): its files describe a vision model the engine
    ///     implements. Injected for the same reason, and asked about every model whose files
    ///     are whole, on every scan. By default no model takes images.
    ///   - unsupportedReason: A reason of the engine's own for not running a model whose
    ///     `model_type` it does not implement as a language model and which it is not shown
    ///     images either: a whole sentence, listed with the model in place of the general
    ///     "not supported". Injected for the same reason, and asked only about such a model.
    ///     By default there is none.
    ///   - watcher: Reports changes in the folders.
    ///   - quietPeriod: Rescan once a changed folder has been still for this long.
    ///   - maximumDelay: Rescan at least this often while a folder keeps changing, so a long
    ///     download does not hold the list back.
    public init(
        folders: [URL] = ModelFolders.defaults(),
        isArchitectureSupported: @escaping @Sendable (String) async -> Bool = { _ in true },
        memoryBytes: @escaping @Sendable (ModelDescriptor) -> Int64? = { _ in nil },
        takesImages: @escaping @Sendable (ModelDescriptor) async -> Bool = { _ in false },
        unsupportedReason: @escaping @Sendable (ModelDescriptor) async -> String? = { _ in nil },
        watcher: any FolderWatching = FSEventsFolderWatcher(),
        quietPeriod: Duration = .seconds(1),
        maximumDelay: Duration = .seconds(5)
    ) {
        let scanner = ModelScanner()
        self.init(
            folders: folders,
            isArchitectureSupported: isArchitectureSupported,
            memoryBytes: memoryBytes,
            takesImages: takesImages,
            unsupportedReason: unsupportedReason,
            watcher: watcher,
            quietPeriod: quietPeriod,
            maximumDelay: maximumDelay,
            scan: { scanner.scan(folders: $0) }
        )
    }

    /// For tests: the reading of the folders is replaceable.
    init(
        folders: [URL],
        isArchitectureSupported: @escaping @Sendable (String) async -> Bool,
        memoryBytes: @escaping @Sendable (ModelDescriptor) -> Int64? = { _ in nil },
        takesImages: @escaping @Sendable (ModelDescriptor) async -> Bool = { _ in false },
        unsupportedReason: @escaping @Sendable (ModelDescriptor) async -> String? = { _ in nil },
        watcher: any FolderWatching,
        quietPeriod: Duration,
        maximumDelay: Duration,
        scan: @escaping @Sendable ([URL]) -> [ModelDescriptor]
    ) {
        let folders = ModelFolders.unique(folders)
        self.folderList = folders
        self.isArchitectureSupported = isArchitectureSupported
        self.memoryBytes = memoryBytes
        self.takesImages = takesImages
        self.unsupportedReason = unsupportedReason
        self.watcher = watcher
        self.debounce = RescanDebounce(quietPeriod: quietPeriod, maximumDelay: maximumDelay)
        self.scan = scan
        watcher.watch(folders, onChange: Self.changeHandler(for: self))
    }

    deinit {
        watcher.stop()
        pendingRescan?.cancel()
        for subscriber in subscribers.values {
            subscriber.finish()
        }
    }

    // MARK: - ModelCatalogProviding

    /// The folders being scanned: absolute, standardized, without repeats.
    public func folders() -> [URL] {
        folderList
    }

    public func setFolders(_ folders: [URL]) async {
        folderList = ModelFolders.unique(folders)
        watcher.watch(folderList, onChange: Self.changeHandler(for: self))
        cancelPendingRescan()
        // A scan of the old folders that is still waiting for the engine must not publish.
        supersededScan = startedScans
        await rescan()
    }

    public func models() async -> [ModelDescriptor] {
        if let lastScan { return lastScan }
        return await rescan()
    }

    @discardableResult
    public func refresh() async -> [ModelDescriptor] {
        await rescan()
    }

    /// Emits the current list at once (scanning first if no scan has run), then the new list
    /// each time a scan finds it changed. Any number of subscribers. A subscriber that falls
    /// behind gets the newest list, not every list in between.
    public func updates() async -> AsyncStream<[ModelDescriptor]> {
        if lastScan == nil { await rescan() }
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: [ModelDescriptor].self,
            bufferingPolicy: .bufferingNewest(1)
        )
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        // No suspension from here to the end: the subscriber starts from the published list
        // and receives every list published after it. Nothing is published yet only when the
        // folders were replaced during the first scan; that scan's list then arrives shortly.
        subscribers[id] = continuation
        if let lastScan { continuation.yield(lastScan) }
        return stream
    }

    // MARK: - Internals

    /// How many `updates()` streams are live. For tests.
    var subscriberCount: Int {
        subscribers.count
    }

    /// Called when a watched folder changed. Schedules a debounced rescan.
    func folderDidChange() {
        let delay = debounce.recordChange(at: .now)
        pendingRescanID += 1
        let id = pendingRescanID
        pendingRescan?.cancel()
        pendingRescan = Task { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            await self?.pendingRescanIsDue(id)
        }
    }

    private static func changeHandler(for catalog: ModelCatalog) -> @Sendable () -> Void {
        { [weak catalog] in
            Task { await catalog?.folderDidChange() }
        }
    }

    private func pendingRescanIsDue(_ id: Int) async {
        guard id == pendingRescanID else { return }
        cancelPendingRescan()
        await rescan()
    }

    private func cancelPendingRescan() {
        pendingRescan?.cancel()
        pendingRescan = nil
        pendingRescanID += 1
        debounce.reset()
    }

    /// Scans, and publishes the result unless a newer scan got there first. Returns the
    /// published list: this scan's own result, or the newer one that superseded it.
    @discardableResult
    private func rescan() async -> [ModelDescriptor] {
        startedScans += 1
        let number = startedScans
        var found = scan(folderList)
        // Which models the engine can show images. Asked first, because a vision model
        // counts as supported through the engine's vision models, whatever its language
        // models are.
        for index in found.indices where found[index].availability.isAvailable {
            found[index].supportsImages = await takesImages(found[index])
        }
        for type in ModelScanner.architectures(in: found) where architectureSupport[type] == nil {
            let isSupported = await isArchitectureSupported(type)
            architectureSupport[type] = isSupported
        }
        // A model about to be listed as an unsupported architecture may be one the engine
        // has a reason of its own for not running. That reason is listed instead.
        var reasons: [ModelRef: String] = [:]
        for model in found where ModelScanner.isUnsupported(model, isSupported: { architectureSupport[$0] != false }) {
            reasons[model.ref] = await unsupportedReason(model)
        }
        let models = ModelScanner.applyingArchitectureSupport(to: found, reason: { reasons[$0.ref] }) {
            architectureSupport[$0] != false
        }
        .map { model in
            // An image model is listed as one that cannot be chosen, and is loaded all the
            // same, by the image tool; and so is a video model, by the video tool. The scan
            // has given a video model its text encoder's folder by now, so its figure can count
            // the text encoder's weights with its own.
            guard model.availability.isAvailable || model.isImageModel || model.isVideoModel else { return model }
            var model = model
            if model.isVideoModel {
                model.videoEncoders = model.videoEncoders.map { encoder in
                    var pair = model
                    pair.videoEncoders = [encoder]
                    var measured = encoder
                    measured.pairMemoryBytes = memoryBytes(pair)
                    return measured
                }
                model.memoryBytes = model.videoEncoders.first?.pairMemoryBytes
            } else {
                model.memoryBytes = memoryBytes(model)
            }
            return model
        }

        guard number > supersededScan else {
            // Out of date: hand back the published list, or, when nothing has been published
            // yet (the folders were replaced during the very first scan), what this scan found.
            if let lastScan { return lastScan }
            return models
        }
        supersededScan = number
        if models != lastScan {
            lastScan = models
            for subscriber in subscribers.values {
                subscriber.yield(models)
            }
        }
        return models
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }
}
