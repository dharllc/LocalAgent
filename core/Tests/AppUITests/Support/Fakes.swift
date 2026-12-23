import AppCore
import Foundation
import Inference
import ModelCatalog
import Persistence
import Synchronization
import Testing

@testable import AppUI

/// An ordered record of what the fakes were asked to do, shared by all of them, so tests can
/// assert on the order of calls across dependencies.
final class EventLog: Sendable {
    private let entries = Mutex<[String]>([])

    func add(_ entry: String) {
        entries.withLock { $0.append(entry) }
    }

    var all: [String] { entries.withLock { $0 } }

    func index(of entry: String) -> Int? { all.firstIndex(of: entry) }
}

/// What fakes throw. Its description carries text a store error might quote, so tests can
/// check that the UI never repeats a raw error.
struct FakeFailure: Error, CustomStringConvertible {
    static let secret = "SECRET-ERROR-DETAIL"
    var description: String { Self.secret }
}

// MARK: - Inference

/// A scripted `InferenceServing`. Each `generate` call consumes the next script queued with
/// `enqueueRun()`; the test then feeds events through that script.
final class ScriptedInference: InferenceServing {
    struct Call: Sendable {
        var request: GenerationRequest
        var model: ModelDescriptor
    }

    private struct State {
        var runs: [StreamScript<GenerationEvent>] = []
        var calls: [Call] = []
        var cancelled: [UUID] = []
        var discarded: [UUID] = []
        var idleIntervals: [Duration?] = []
        var responseLimits: [Int] = []
        var unloads = 0
        /// The size of the Mac the tests pretend to run on. Large, so the fixture models fit.
        var physicalMemory: Int64 = 128 << 30
        var countRequests: [Call] = []
        var promptCounter: (@Sendable (GenerationRequest, ModelDescriptor) -> Int?)?
    }

    let engineVersion = "fake-engine 1.2.3"
    private let state = Mutex(State())
    private let log: EventLog

    init(log: EventLog) {
        self.log = log
    }

    /// Queue the script for the next `generate` call.
    func enqueueRun() -> StreamScript<GenerationEvent> {
        let run = StreamScript<GenerationEvent>()
        state.withLock { $0.runs.append(run) }
        return run
    }

    var calls: [Call] { state.withLock { $0.calls } }
    /// What the context meter asked to have counted, in order.
    var countRequests: [Call] { state.withLock { $0.countRequests } }

    /// Answers `countPromptTokens` from now on. Until a test sets one, the answer is `nil`,
    /// as from a service whose model is not in memory.
    func setPromptCounter(_ counter: (@Sendable (GenerationRequest, ModelDescriptor) -> Int?)?) {
        state.withLock { $0.promptCounter = counter }
    }
    var cancelled: [UUID] { state.withLock { $0.cancelled } }
    var discarded: [UUID] { state.withLock { $0.discarded } }
    var idleIntervals: [Duration?] { state.withLock { $0.idleIntervals } }
    var responseLimits: [Int] { state.withLock { $0.responseLimits } }
    var unloads: Int { state.withLock { $0.unloads } }

    /// Pretend the Mac has this much memory, in GiB.
    func setPhysicalMemory(gibibytes: Int64) {
        state.withLock { $0.physicalMemory = gibibytes << 30 }
    }

    /// The real rule, applied to the pretend Mac.
    func memoryAssessment(for model: ModelDescriptor) -> MemoryAssessment {
        MemoryAssessment(model: model, physicalMemoryBytes: state.withLock { $0.physicalMemory })
    }

    func generate(_ request: GenerationRequest, using model: ModelDescriptor) -> AsyncStream<GenerationEvent> {
        log.add("inference.generate")
        let run = state.withLock { state -> StreamScript<GenerationEvent>? in
            state.calls.append(Call(request: request, model: model))
            return state.runs.isEmpty ? nil : state.runs.removeFirst()
        }
        // With nothing scripted the stream just ends, which the contract says never happens.
        return run?.stream() ?? AsyncStream { $0.finish() }
    }

    func countPromptTokens(for request: GenerationRequest, using model: ModelDescriptor) async -> Int? {
        log.add("inference.count")
        let counter = state.withLock { state in
            state.countRequests.append(Call(request: request, model: model))
            return state.promptCounter
        }
        return counter?(request, model)
    }

    func cancelGeneration(conversationID: UUID) async {
        log.add("inference.cancel")
        state.withLock { $0.cancelled.append(conversationID) }
    }

    func discardConversation(_ id: UUID) async {
        log.add("inference.discard")
        state.withLock { $0.discarded.append(id) }
    }

    func unloadModel() async {
        state.withLock { $0.unloads += 1 }
    }

    func setIdleUnloadInterval(_ interval: Duration?) async {
        state.withLock { $0.idleIntervals.append(interval) }
    }

    func setResponsesAtOnce(_ count: Int) async {
        state.withLock { $0.responseLimits.append(count) }
    }
}

extension StreamScript where Element == GenerationEvent {
    /// Feed several events, waiting for each to be processed.
    func emit(_ events: GenerationEvent..., sourceLocation: SourceLocation = #_sourceLocation) async {
        for event in events {
            await send(event, sourceLocation: sourceLocation)
        }
    }

    /// Feed the terminal event and end the stream.
    func end(_ event: GenerationEvent, sourceLocation: SourceLocation = #_sourceLocation) async {
        await send(event, sourceLocation: sourceLocation)
        finish()
    }
}

// MARK: - Catalog

final class FakeCatalog: ModelCatalogProviding {
    private struct State {
        var folders: [URL]
        var models: [ModelDescriptor]
        var setFolderCalls: [[URL]] = []
        var refreshes = 0
        var updatesGate: Gate?
        var subscribers: [StreamScript<[ModelDescriptor]>] = []
        var isFinished = false
    }

    private let state: Mutex<State>

    init(models: [ModelDescriptor], folders: [URL]) {
        state = Mutex(State(folders: folders, models: models))
    }

    var setFolderCalls: [[URL]] { state.withLock { $0.setFolderCalls } }
    var refreshes: Int { state.withLock { $0.refreshes } }
    var subscriberCount: Int { state.withLock { $0.subscribers.count } }

    func holdUpdates() -> Gate {
        let gate = Gate()
        state.withLock { $0.updatesGate = gate }
        return gate
    }

    /// Change what is on disk without telling anyone; `refresh()` finds it.
    func setModels(_ models: [ModelDescriptor]) {
        state.withLock { $0.models = models }
    }

    /// Change what is on disk and notify every subscriber, waiting until each has processed it.
    func publish(_ models: [ModelDescriptor]) async {
        let subscribers = state.withLock { state in
            state.models = models
            return state.subscribers
        }
        for subscriber in subscribers {
            await subscriber.send(models)
        }
    }

    /// End every `updates()` stream: those there are, and any asked for later. A view model
    /// that has not got as far as subscribing when the test is done still ends, instead of
    /// following a catalog nobody will ever finish again.
    func finishUpdates() {
        let subscribers = state.withLock { state in
            state.isFinished = true
            return state.subscribers
        }
        subscribers.forEach { $0.finish() }
    }

    func folders() async -> [URL] { state.withLock { $0.folders } }

    func setFolders(_ folders: [URL]) async {
        state.withLock { state in
            state.folders = folders
            state.setFolderCalls.append(folders)
        }
    }

    func models() async -> [ModelDescriptor] { state.withLock { $0.models } }

    func refresh() async -> [ModelDescriptor] {
        state.withLock { state in
            state.refreshes += 1
            return state.models
        }
    }

    func updates() async -> AsyncStream<[ModelDescriptor]> {
        await state.withLock { $0.updatesGate }?.pass()
        let script = StreamScript<[ModelDescriptor]>()
        let (current, isFinished) = state.withLock { state in
            state.subscribers.append(script)
            return (state.models, state.isFinished)
        }
        // The real catalog emits the current list on subscription.
        script.push(current)
        if isFinished { script.finish() }
        return script.stream()
    }
}

// MARK: - Stores

final class FakeChatStore: ChatStore {
    enum Operation: String, Sendable {
        case chat, updateChat, messages, append, update, removeMessages
    }

    private struct State {
        var chat: Chat
        var messages: [ChatMessage]
        var failing: Set<Operation> = []
        var calls: [Operation] = []
    }

    let privacyMode: PrivacyMode
    private let state: Mutex<State>
    private let log: EventLog

    init(mode: PrivacyMode, chat: Chat = Chat(), messages: [ChatMessage] = [], log: EventLog = EventLog()) {
        privacyMode = mode
        state = Mutex(State(chat: chat, messages: messages))
        self.log = log
    }

    var storedChat: Chat { state.withLock { $0.chat } }
    var storedMessages: [ChatMessage] { state.withLock { $0.messages } }
    var calls: [Operation] { state.withLock { $0.calls } }

    func fail(_ operations: Operation...) {
        state.withLock { $0.failing = Set(operations) }
    }

    private func perform<T: Sendable>(_ operation: Operation, _ body: (inout State) -> T) throws -> T {
        log.add("store.\(operation.rawValue)")
        return try state.withLock { state in
            state.calls.append(operation)
            if state.failing.contains(operation) { throw FakeFailure() }
            return body(&state)
        }
    }

    func chat() async throws -> Chat {
        try perform(.chat) { $0.chat }
    }

    func updateChat(_ chat: Chat) async throws {
        try perform(.updateChat) { $0.chat = chat }
    }

    func messages() async throws -> [ChatMessage] {
        try perform(.messages) { $0.messages }
    }

    func append(_ message: ChatMessage) async throws {
        try perform(.append) { $0.messages.append(message) }
    }

    func update(_ message: ChatMessage) async throws {
        try perform(.update) { state in
            if let index = state.messages.firstIndex(where: { $0.id == message.id }) {
                state.messages[index] = message
            }
        }
    }

    func removeMessages(startingAt messageID: UUID) async throws {
        try perform(.removeMessages) { state in
            if let index = state.messages.firstIndex(where: { $0.id == messageID }) {
                state.messages.removeSubrange(index...)
            }
        }
    }
}

final class FakeLibrary: ChatLibrary {
    private struct State {
        var summaries: [ChatSummary] = []
        var stores: [UUID: FakeChatStore] = [:]
        var storeRequests: [UUID] = []
        var queries: [String] = []
        var deleted: [UUID] = []
        var failSummaries = false
        var failDelete = false
        var gates: [String: Gate] = [:]
        var subscribers: [StreamScript<Void>] = []
        var isFinished = false
    }

    private let state = Mutex(State())
    private let log: EventLog

    init(log: EventLog) {
        self.log = log
    }

    var storeRequests: [UUID] { state.withLock { $0.storeRequests } }
    var queries: [String] { state.withLock { $0.queries } }
    var deleted: [UUID] { state.withLock { $0.deleted } }
    var subscriberCount: Int { state.withLock { $0.subscribers.count } }

    func setSummaries(_ summaries: [ChatSummary]) {
        state.withLock { $0.summaries = summaries }
    }

    func setFailing(summaries: Bool = false, delete: Bool = false) {
        state.withLock { state in
            state.failSummaries = summaries
            state.failDelete = delete
        }
    }

    /// Provide the store a chat id resolves to. Without this a fresh empty one is made.
    func setStore(_ store: FakeChatStore, for id: UUID) {
        state.withLock { $0.stores[id] = store }
    }

    func existingStore(for id: UUID) -> FakeChatStore? {
        state.withLock { $0.stores[id] }
    }

    /// Make `summaries(matching: query)` wait at the returned gate.
    func hold(query: String) -> Gate {
        let gate = Gate()
        state.withLock { $0.gates[query] = gate }
        return gate
    }

    /// Notify every `changes()` subscriber and wait until each has reacted.
    func emitChange() async {
        for subscriber in state.withLock({ $0.subscribers }) {
            await subscriber.send(())
        }
    }

    /// Ends every `changes()` stream: those there are, and any asked for later.
    func finishChanges() {
        let subscribers = state.withLock { state in
            state.isFinished = true
            return state.subscribers
        }
        subscribers.forEach { $0.finish() }
    }

    func summaries(matching query: String) async throws -> [ChatSummary] {
        log.add("library.summaries")
        let gate = state.withLock { state in
            state.queries.append(query)
            return state.gates[query]
        }
        await gate?.pass()
        return try state.withLock { state in
            if state.failSummaries { throw FakeFailure() }
            guard !query.isEmpty else { return state.summaries }
            return state.summaries.filter { $0.title.localizedCaseInsensitiveContains(query) }
        }
    }

    func store(forChatID id: UUID) -> any ChatStore {
        log.add("library.store")
        return state.withLock { state in
            state.storeRequests.append(id)
            if let store = state.stores[id] { return store }
            let store = FakeChatStore(mode: .persisted, chat: Chat(id: id), log: log)
            state.stores[id] = store
            return store
        }
    }

    func deleteChat(_ id: UUID) async throws {
        log.add("library.deleteChat")
        try state.withLock { state in
            if state.failDelete { throw FakeFailure() }
            state.deleted.append(id)
            state.summaries.removeAll { $0.id == id }
        }
    }

    func changes() -> AsyncStream<Void> {
        let script = StreamScript<Void>()
        let isFinished = state.withLock { state in
            state.subscribers.append(script)
            return state.isFinished
        }
        if isFinished { script.finish() }
        return script.stream()
    }
}

// MARK: - Metrics and deletion

final class FakeRecorder: MetricsRecorder {
    private struct State {
        var records: [GenerationRecord] = []
        var toolRuns: [ToolRunRecord] = []
        var isFailing = false
        var isFailingToolRuns = false
    }

    private let state = Mutex(State())
    private let log: EventLog

    init(log: EventLog) {
        self.log = log
    }

    var records: [GenerationRecord] { state.withLock { $0.records } }
    /// The tool calls' rows, in the order they were recorded.
    var toolRuns: [ToolRunRecord] { state.withLock { $0.toolRuns } }

    func setFailing(_ isFailing: Bool) {
        state.withLock { $0.isFailing = isFailing }
    }

    /// Make recording a tool call's row fail, and nothing else.
    func setFailingToolRuns(_ isFailing: Bool) {
        state.withLock { $0.isFailingToolRuns = isFailing }
    }

    /// Tool calls are recorded without a line in the shared event log, so tests that pin
    /// the order of a chat's storage calls read as they did before calls were recorded.
    func record(_ run: ToolRunRecord) async throws {
        try state.withLock { state in
            if state.isFailing || state.isFailingToolRuns { throw FakeFailure() }
            state.toolRuns.append(run)
        }
    }

    func record(_ record: GenerationRecord) async throws {
        log.add("recorder.record")
        try state.withLock { state in
            if state.isFailing { throw FakeFailure() }
            state.records.append(record)
        }
    }
}

final class FakeReader: MetricsReader {
    private struct State {
        var speeds: [String: Double] = [:]
        var records: [GenerationRecord] = []
        var toolRuns: [ToolRunRecord] = []
        var isFailing = false
        var isFailingToolRuns = false
        var reads = 0
        var recordReads = 0
        var subscribers: [AsyncStream<Void>.Continuation] = []
        var isFinished = false
    }

    private let state = Mutex(State())

    var reads: Int { state.withLock { $0.reads } }
    /// How many times `allRecords` was called.
    var recordReads: Int { state.withLock { $0.recordReads } }
    var subscriberCount: Int { state.withLock { $0.subscribers.count } }

    func setRecords(_ records: [GenerationRecord]) {
        state.withLock { $0.records = records }
    }

    func setToolRuns(_ runs: [ToolRunRecord]) {
        state.withLock { $0.toolRuns = runs }
    }

    /// Make reading the tool calls' rows fail, and nothing else.
    func setFailingToolRuns(_ isFailing: Bool) {
        state.withLock { $0.isFailingToolRuns = isFailing }
    }

    func allToolRuns() async throws -> [ToolRunRecord] {
        try state.withLock { state in
            if state.isFailing || state.isFailingToolRuns { throw FakeFailure() }
            return state.toolRuns
        }
    }

    /// Signals every `changes()` subscriber, as the database does after a write.
    func signalChange() {
        for subscriber in state.withLock({ $0.subscribers }) {
            subscriber.yield()
        }
    }

    /// Ends every `changes()` stream, those there are and any asked for later, so a view
    /// model's `run()` returns.
    func finishChanges() {
        let subscribers = state.withLock { state in
            state.isFinished = true
            return state.subscribers
        }
        for subscriber in subscribers {
            subscriber.finish()
        }
    }

    func setSpeeds(_ speeds: [String: Double]) {
        state.withLock { $0.speeds = speeds }
    }

    func setFailing(_ isFailing: Bool) {
        state.withLock { $0.isFailing = isFailing }
    }

    func medianGenerationSpeeds() async throws -> [String: Double] {
        try state.withLock { state in
            state.reads += 1
            if state.isFailing { throw FakeFailure() }
            return state.speeds
        }
    }

    func allRecords() async throws -> [GenerationRecord] {
        try state.withLock { state in
            state.recordReads += 1
            if state.isFailing { throw FakeFailure() }
            return state.records
        }
    }

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let isFinished = state.withLock { state in
            state.subscribers.append(continuation)
            return state.isFinished
        }
        if isFinished { continuation.finish() }
        return stream
    }
}

final class FakeEraser: DataEraser {
    private let state = Mutex<(calls: [String], isFailing: Bool)>(([], false))
    private let log: EventLog

    init(log: EventLog) {
        self.log = log
    }

    var calls: [String] { state.withLock { $0.calls } }

    func setFailing(_ isFailing: Bool) {
        state.withLock { $0.isFailing = isFailing }
    }

    private func perform(_ call: String) throws {
        log.add("eraser.\(call)")
        try state.withLock { state in
            if state.isFailing { throw FakeFailure() }
            state.calls.append(call)
        }
    }

    func deleteAllChats() async throws { try perform("deleteAllChats") }
    func deleteAllAnalytics() async throws { try perform("deleteAllAnalytics") }
    func deleteEverything() async throws { try perform("deleteEverything") }
}

// MARK: - Ticker

/// A frame ticker the test advances by hand.
@MainActor
final class ManualTicker: FrameTicker {
    private var pending: (@MainActor () -> Void)?
    private(set) var scheduleCalls = 0
    private(set) var cancelCalls = 0

    var hasPending: Bool { pending != nil }

    func schedule(_ action: @escaping @MainActor () -> Void) {
        scheduleCalls += 1
        guard pending == nil else { return }
        pending = action
    }

    func cancel() {
        cancelCalls += 1
        pending = nil
    }

    /// One display frame passes.
    func tick() {
        let action = pending
        pending = nil
        action?()
    }
}
