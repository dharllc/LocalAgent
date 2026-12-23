import AgentTools
import AppCore
import AppKit
import Foundation
import Inference
import Observation
import Persistence

/// What a chat is doing right now.
enum ChatPhase: Equatable {
    case idle
    /// A message was sent; the inference service has not reported anything yet.
    case preparing
    /// Another chat is generating. Shown as "Waiting for model".
    case waitingForModel
    /// The model is being loaded for this chat. Progress is 0...1.
    case loadingModel(Double)
    /// A tool turn is waiting for these MCP servers to start, before the model is asked.
    case startingServers([String])
    /// A response has begun and has nothing to show yet: the model is reading the prompt.
    /// Progress is 0...1 once the engine has reported part of it.
    case reading(Double?)
    case generating
    /// A tool turn is between two responses: the tools the model called are being run, or
    /// one of them is waiting for the user's permission.
    case runningTools
}

/// How a tool turn ended, when it ended before the model gave its answer. Shown after the
/// last message with a way to carry on. See docs/spec/agent-tools.md, "The loop".
enum ToolTurnNotice: Equatable {
    /// The model was still calling tools after this many steps.
    case stepLimit(Int)
    /// The loop gave up after this many tool calls in a row that were not valid.
    case malformedCalls(Int)
    /// The user pressed Stop while tools were being run.
    case stopped
    /// The conversation ends with a tool result and nothing more is known: a chat that was
    /// reopened, or one whose turn was cut short by quitting.
    case unfinished

    var message: String {
        switch self {
        case .stepLimit(let steps):
            "The model has taken \(steps) \(steps == 1 ? "step" : "steps") and is still working."
        case .malformedCalls(let calls):
            "Stopped after \(calls) tool calls in a row that could not be carried out as written."
        case .stopped:
            "Stopped."
        case .unfinished:
            "This turn did not finish."
        }
    }

    /// What the button that carries on is called.
    var actionTitle: String {
        if case .malformedCalls = self { "Try Again" } else { "Continue" }
    }
}

/// The row shown after the last message.
enum TranscriptFooter: Equatable {
    case none
    case preparing
    case waitingForModel
    case loadingModel(Double)
    /// The turn is waiting for MCP servers to start: their names.
    case startingServers([String])
    /// The model is reading the prompt. Progress is 0...1 once known.
    case reading(Double?)
    /// A failure before any text arrived. Shown inline with Retry.
    case error(String)
    /// The last message is the user's and nothing is being generated for it.
    case unanswered
    /// A tool turn ended before the model answered. Shown with Continue.
    case turn(ToolTurnNotice)
}

/// What the window shows instead of a transcript.
enum ChatEmptyState: Equatable {
    case noModels(ModelEmptyState)
    case freshChat
}

/// One conversation: the transcript, the composer, and the generation loop. It is shown in
/// one window at a time. A persisted chat whose turn is running, or that has messages
/// queued, lives on when its window moves to another chat, and can be shown again in any
/// window (`AppSession`).
///
/// The view model talks to a `ChatStore` and does not know which kind it has. A persisted
/// chat's store writes to the database; an anonymous chat's store is memory only. What
/// either kind hands to `MetricsRecorder` is a `GenerationRecord` for a response and a
/// `ToolRunRecord` for a tool call, neither of which can carry text.
///
/// Nothing here writes conversation content anywhere except through the store, and nothing
/// is logged. The composer draft, the edit draft and the messages queued behind a running
/// turn are plain properties: never saved, in either privacy mode. The same goes for the
/// files attached to a message that has not been sent, in the composer or in the queue:
/// they are held in memory until they leave with the message.
@MainActor
@Observable
final class ChatViewModel {
    static let saveFailure = "This chat could not be saved. It will be lost when the window closes."
    static let loadFailure = "This chat could not be loaded."
    static let metricsFailure = "Speed metrics for the last response could not be saved."
    static let toolMetricsFailure = "The timing of the last tool call could not be saved."
    static let modelSettingsFailure = "Your saved settings for this model could not be read, so they are not in use."
    static let noModelNotice = "Choose a model before sending."
    static let completionOnlyNotice =
        "This model has no chat template (completion only), so it may not reply sensibly in a chat."
    static let untitled = "New Chat"
    static let noModelTitle = "Select Model"
    static let emptyResponse = "The model returned no text."
    static let anonymousExplanation = "Closing this window discards the conversation. Local usage metrics remain."
    static let anonymousToolNote = "What it changes in the folder is real and stays."
    static let noFolderNotice = "Choose a working folder before sending."
    static let noFolderOrServerNotice = "Choose a working folder, or switch on an MCP server, before sending."
    static let anonymousServerNote = "What it sends to an MCP server's tools goes to that program."
    static let folderProblemAdvice = " Choose a folder to carry on."
    static let noToolSupportNotice = InferenceError.toolsNotSupported.userMessage
    static let noImageSupportNotice = InferenceError.imagesNotSupported.userMessage
    static let pickerToolNotice = "Cannot be used in this chat: its chat template has no tool support."
    static let permissionNotice = "The model is waiting for your decision above."
    static let deletionNotice = "Chats are being deleted. You can send when that is done."
    /// What the footer's line, and its bar, call the model reading the prompt.
    static let readingLabel = "Reading the prompt"
    static let rerunTitle = "Run this turn again?"
    static let rerunMessage =
        "The model starts over from your last message. What its tools already did is not undone: files it "
        + "changed stay changed, and it may change them or run commands again."
    static let editNotice = "What the tools already did in this turn is not undone."
    static let plainRegenerateHelp = "Regenerate"
    static let toolRegenerateHelp =
        "Run this turn again from your message. What the tools already did is not undone."
    static let titleLimit = 60

    // MARK: Dependencies

    @ObservationIgnored private let store: any ChatStore
    /// What the chat depends on. Read by the context meter's half of this class too
    /// (ContextMeter.swift).
    @ObservationIgnored let environment: AppEnvironment
    @ObservationIgnored private let ticker: any FrameTicker
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let formatter = StatsFormatter(locale: .autoupdatingCurrent)
    /// The model picker of the window the chat is showing in.
    private(set) var picker: ModelPickerViewModel
    /// The save of a generated image or video that is in progress, or was last. For tests.
    @ObservationIgnored private(set) var exportTask: Task<Void, Never>?
    /// The last write of whether a generated image is hidden. Each waits for the one before,
    /// so the store ends with the last choice. For tests.
    @ObservationIgnored private(set) var imageVisibilityTask: Task<Void, Never>?
    let privacyMode: PrivacyMode
    /// Told when the chat starts or stops working, and when a permission prompt comes or
    /// goes: what the sidebar's marks follow. Set by the app session for persisted chats;
    /// an anonymous chat has no one to tell.
    @ObservationIgnored var onActivityChange: (@MainActor (ChatViewModel) -> Void)?
    /// The chat's tools: its tool loop, the folder's permission setting, the request waiting
    /// for an answer, the files changed. Empty for a plain chat.
    let tools: ToolSessionViewModel
    /// The session type a new chat was opened for ("New Agent Chat…"), applied once
    /// the chat has loaded.
    @ObservationIgnored private let startingAs: SessionType?
    /// Where this chat's responses are asked for, which goes into each one's metrics row.
    @ObservationIgnored private(set) var origin: GenerationOrigin

    // MARK: Observable state

    private(set) var chat: Chat
    /// The transcript. Mutated only when a message is added or removed; streaming updates go
    /// to the last element's own properties.
    private(set) var messages: [MessageViewModel] = []
    private(set) var isLoaded = false
    private(set) var phase: ChatPhase = .idle {
        didSet {
            // Only starting and stopping is news; what a turn is doing in between is not.
            if (oldValue == .idle) != (phase == .idle) { onActivityChange?(self) }
        }
    }
    /// A failure that left no partial text behind. Shown inline with Retry.
    private(set) var generationError: String?
    /// A store or recorder failure. Shown as a dismissible banner; the chat carries on in memory.
    private(set) var storageError: String?
    /// Set when the user tried to send with no model selected.
    private(set) var needsModel = false
    /// Bumped whenever the transcript should scroll to its end.
    private(set) var scrollToBottomToken = 0
    /// The response that has begun and has nothing to show yet. It stays out of the
    /// transcript until it has, and the footer says what is happening meanwhile, so the
    /// line after the user's message is never empty. Set and cleared once per response,
    /// so the transcript is not redrawn as the response streams.
    private(set) var unshownResponseID: UUID?
    private(set) var isClosed = false
    /// Set by the app session while every saved chat is being deleted: nothing is sent, so
    /// nothing is saved, until the deletion is over. A message saved in between would be
    /// deleted with the rest, and its reply would then put the chat back without it.
    private(set) var isHeldForDeletion = false
    /// What the user saved for the selected model, as last read from the settings store.
    private(set) var modelSettings = ModelSettings()
    /// Whether the generation settings popover is showing.
    var isSettingsPresented = false
    /// Set while the user is being asked whether to load a model that is a tight fit for
    /// this Mac's memory, or too large for it. Nothing is sent until they answer.
    private(set) var pendingLoad: PendingLoad?
    /// How the last tool turn ended, when it ended before the model answered.
    private(set) var turnNotice: ToolTurnNotice?
    /// Whether the folder chooser for the working folder is showing.
    var isChoosingFolder = false
    /// Whether the user is being asked to confirm running a tool turn again.
    var isConfirmingRerun = false

    /// The composer's text. In memory only.
    var draft = ""
    /// Messages sent while the chat was busy, in the order they will go out. In memory
    /// only: like the draft, they are text the user has not sent yet.
    private(set) var queuedMessages: [QueuedMessage] = []
    /// The message being edited, if any, and the edited text. In memory only.
    private(set) var editingMessageID: UUID?
    var editDraft = ""
    /// The files attached to the message in the composer. In memory only, like the draft.
    let attachments: AttachmentTray
    /// The attachments of the message being edited: its own to begin with, then whatever
    /// is removed from or added to them. In memory only.
    let editAttachments: AttachmentTray
    /// The small pictures on the chips of image attachments. In memory only.
    @ObservationIgnored let thumbnails = ImageThumbnails()
    /// Whether the file chooser of the attach button is showing.
    var isChoosingAttachments = false
    /// Whether files are being dragged over the window. Set by the view.
    var isDropTargeted = false
    /// What the context meter under the composer remembers between looks. In memory only.
    /// The meter itself is `contextMeter`, in ContextMeter.swift.
    let meterMemory = ContextMeterMemory()

    // MARK: Run state

    @ObservationIgnored private var buffer = StreamBuffer()
    @ObservationIgnored private var scrollState = TranscriptScrollState()
    @ObservationIgnored private var streaming: MessageViewModel?
    @ObservationIgnored private var runFinished = false
    /// The response of the tool turn in progress that failed part-way and was kept, with
    /// its error on it.
    @ObservationIgnored private var interruptedResponse: MessageViewModel?
    /// Set by Stop and by closing, until the next turn begins.
    @ObservationIgnored private var cancelRequested = false
    /// Where the turn in progress was asked for: `origin` as it was at the moment the user
    /// asked (sent, regenerated, retried, continued), which is what its responses are
    /// recorded with, even if a scheduled chat opens in a window before generation.
    @ObservationIgnored private var turnOrigin = GenerationOrigin.window
    /// The original source of a message held for memory confirmation.
    @ObservationIgnored private var heldOrigin: GenerationOrigin?
    /// Set by `close()`: nothing more is asked for the chat after it.
    @ObservationIgnored private(set) var isClosing = false
    /// A save of the chat's settings is queued and has not started.
    @ObservationIgnored private var isSettingsSaveWaiting = false
    @ObservationIgnored private(set) var loadTask: Task<Void, Never>?
    @ObservationIgnored private(set) var generationTask: Task<Void, Never>?
    @ObservationIgnored private(set) var stopTask: Task<Void, Never>?
    @ObservationIgnored private(set) var saveTask: Task<Void, Never>?
    @ObservationIgnored private(set) var settingsTask: Task<Void, Never>?
    @ObservationIgnored private(set) var closeTask: Task<Void, Never>?
    @ObservationIgnored private(set) var grantTask: Task<Void, Never>?
    @ObservationIgnored private(set) var dropTask: Task<Void, Never>?

    /// - Parameters:
    ///   - chatID: The chat's id when it is known up front (persisted chats). The store's own
    ///     chat replaces this placeholder once loaded.
    ///   - startingAs: The session type to start a new chat as. Ignored for a chat that
    ///     already has messages.
    ///   - origin: Where the chat's responses are asked for. Scheduled runs start as `.scheduledTask`.
    init(
        store: any ChatStore,
        chatID: UUID = UUID(),
        environment: AppEnvironment,
        picker: ModelPickerViewModel,
        pasteboard: NSPasteboard,
        startingAs: SessionType? = nil,
        origin: GenerationOrigin = .window
    ) {
        self.store = store
        self.environment = environment
        self.picker = picker
        self.pasteboard = pasteboard
        self.startingAs = startingAs
        self.origin = origin
        ticker = environment.makeFrameTicker()
        privacyMode = store.privacyMode
        tools = ToolSessionViewModel(environment: environment, privacyMode: store.privacyMode)
        attachments = AttachmentTray(limits: environment.attachmentLimits)
        editAttachments = AttachmentTray(limits: environment.attachmentLimits)
        chat = Chat(id: chatID)
        tools.onPendingRequestChange = { [weak self] in
            guard let self else { return }
            onActivityChange?(self)
        }
    }

    /// The chat is now shown in another window: that window's picker is the one it uses.
    /// A chat that kept working after its window moved on can be opened in any window.
    func move(to picker: ModelPickerViewModel) {
        guard picker !== self.picker else { return }
        self.picker = picker
    }

    // MARK: Derived state

    var isAnonymous: Bool { privacyMode == .anonymous }

    var isBusy: Bool { phase != .idle }

    /// Whether the way the last turn ended is known only to this object: a failure that
    /// left no message behind, why an agent's turn stopped short (the step limit, too many
    /// malformed calls, Stop), or that something could not be saved, which may be the
    /// whole reply. None of it is in the store, so closing the chat loses it, and the chat
    /// read back from its store shows only that the turn did not finish, or no reply at all.
    var holdsTurnOutcome: Bool { generationError != nil || turnNotice != nil || storageError != nil }

    /// Whether a tool call is waiting for the user's decision: a file change, a command,
    /// or a call to an MCP server's tool.
    var needsPermission: Bool { tools.pendingRequest != nil }

    /// A message can be sent with text, with attachments, or with both. Not while a file
    /// is still being read: it would be left behind. And not with an image while the
    /// selected model does not take images: the message stays in the composer.
    var canSend: Bool {
        let hasContent = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        return canInteract && sessionNotice == nil && hasContent && !attachments.isReading
            && !cannotShow(attachments.items)
    }

    /// Whether the composer's text would join the queue instead of being sent at once:
    /// a turn is running, or messages are already waiting and this one goes behind them.
    var queuesNextMessage: Bool { isBusy || !queuedMessages.isEmpty }

    /// Whether what is in the composer can be added to the queue: text, attachments, or
    /// both, under the rules of ``canSend`` for files still being read and for images.
    var canQueue: Bool {
        let hasContent = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        return acceptsQueuedMessages && hasContent && !attachments.isReading && !cannotShow(attachments.items)
    }

    /// Whether a message sent now is taken into the queue.
    private var acceptsQueuedMessages: Bool { isLoaded && !isClosing && queuesNextMessage }

    /// What the empty composer says: that a message typed now waits its turn.
    var composerPrompt: String { queuesNextMessage ? "Queue a message" : "Message" }

    /// The line above the queued messages: how many there are, and whether they are waiting
    /// for the user.
    var queueTitle: String {
        let count = queuedMessages.count == 1 ? "1 message queued" : "\(queuedMessages.count) messages queued"
        return isQueuePaused ? count + ", paused" : count
    }

    /// Whether messages are waiting while nothing is running: the turn before them did not
    /// end with an answer (it was stopped, failed, or ran into a limit), or the next one
    /// cannot be sent as things are. The queue goes on when the user says so.
    var isQueuePaused: Bool { !queuedMessages.isEmpty && !isBusy }

    var displayTitle: String { chat.title.isEmpty ? Self.untitled : chat.title }

    /// The model this chat will use. A chat that has not chosen one starts with the last
    /// model used, if it is still available.
    var selectedModel: ModelDescriptor? {
        picker.availableModel(matching: chat.modelRef ?? environment.preferences.lastModel)
    }

    /// The model picker button's label.
    var modelButtonTitle: String {
        selectedModel.map { environment.preferences.modelName($0.ref, compact: true) } ?? Self.noModelTitle
    }

    /// Load progress for the model picker's button, while this chat's model is loading.
    var loadingProgress: Double? {
        if case .loadingModel(let progress) = phase { return progress }
        return nil
    }

    var footer: TranscriptFooter {
        switch phase {
        case .preparing: return .preparing
        case .waitingForModel: return .waitingForModel
        case .loadingModel(let progress): return .loadingModel(progress)
        case .startingServers(let names): return .startingServers(names)
        case .reading(let progress): return .reading(progress)
        case .generating: return .none
        // While the user is looking at a permission prompt nothing is working.
        case .runningTools: return tools.pendingRequest == nil ? .preparing : .none
        case .idle:
            if let generationError { return .error(generationError) }
            guard let last = messages.last else { return .none }
            if last.role == .user { return .unanswered }
            // A turn that ends with a tool result, or with calls that were never answered,
            // stopped before the model gave its answer. A response that failed says so
            // itself, with Retry.
            let isUnfinished =
                last.role == .tool ? lastResponse?.status != .interrupted : !last.toolCalls.isEmpty
            return isUnfinished ? .turn(turnNotice ?? .unfinished) : .none
        }
    }

    /// The messages that have a row of their own. A `.tool` message has none: its result is
    /// shown in the row of the call it answers. Nor does a response with nothing to show
    /// yet (`unshownResponseID`).
    var transcriptMessages: [MessageViewModel] {
        let unshown = unshownResponseID
        return messages.filter { $0.role != .tool && $0.id != unshown }
    }

    /// What the footer says while the model reads the prompt, with how much of it has been
    /// read once that is known: "Reading the prompt… 45%".
    static func readingText(_ progress: Double?) -> String {
        let text = readingLabel + "…"
        guard let progress else { return text }
        return "\(text) \(progress.formatted(.percent.precision(.fractionLength(0))))"
    }

    var emptyState: ChatEmptyState? {
        guard isLoaded, messages.isEmpty, phase == .idle else { return nil }
        if let noModels = picker.emptyState { return .noModels(noModels) }
        return .freshChat
    }

    /// A line above the composer: a permission prompt waiting further up, why a file was
    /// not attached, what a tool chat still needs, a missing model, or a warning about the
    /// chosen one.
    /// Whether the line above the composer is a file the composer refused, which its ✕
    /// puts away (`attachments.dismissNotice()`). No other line can be dismissed.
    var canDismissComposerNotice: Bool {
        guard let refusal = attachments.notice else { return false }
        return composerNotice == refusal
    }

    var composerNotice: String? {
        if isHeldForDeletion { return Self.deletionNotice }
        if tools.pendingRequest != nil { return Self.permissionNotice }
        if let refusal = attachments.notice ?? editAttachments.notice { return refusal }
        if let sessionNotice { return sessionNotice }
        if let imageNotice { return imageNotice }
        guard let model = selectedModel else { return needsModel ? Self.noModelNotice : nil }
        guard model.hasChatTemplate else { return Self.completionOnlyNotice }
        // A model that strains this Mac's memory says so, until the user has agreed to load
        // it. While the question itself is on screen there is no need to say it twice.
        let isAnswered = pendingLoad != nil || environment.memoryConsent.contains(model.ref)
        return isAnswered ? nil : picker.memoryWarning(for: model)?.summary
    }

    /// The question to ask before loading, while one is waiting for an answer.
    var memoryPrompt: MemoryWarning? { pendingLoad?.warning }

    /// The message the "earlier messages are no longer in the model's context" marker is
    /// shown above, once the conversation has outgrown the context window.
    var contextMarkerMessageID: UUID? {
        ContextMarker.row(for: chat.contextStartMessageID, in: messages.map(\.id))
    }

    /// The compact stats line under a finished response, honoring the preference.
    func statsLine(for message: MessageViewModel) -> String? {
        guard message.role == .assistant, !message.isStreaming else { return nil }
        return formatter.compactLine(
            metrics: message.metrics,
            status: message.status,
            showStats: environment.preferences.showStatsLine
        )
    }

    /// The summary of a tool turn, shown under the turn's last response once the turn is
    /// over: steps, tool calls, time generating, time in tools (`TurnSummary`). `nil` for
    /// any other message, for a turn in which no tool was called, while the turn is still
    /// running, and when the stats line is switched off.
    ///
    /// A turn that was stopped, or that reached the step limit, has its summary too, for
    /// what it did until then; carried on with Continue it is one longer turn, and the
    /// line moves to its new last response. A saved chat that is reopened shows the same
    /// line: it is worked out from the messages, and nothing is stored for it.
    func turnSummary(for message: MessageViewModel) -> String? {
        guard environment.preferences.showStatsLine, isToolChat, message.role == .assistant, !message.isStreaming,
            let index = messages.firstIndex(where: { $0 === message })
        else { return nil }
        let start = (messages[..<index].lastIndex { $0.role == .user } ?? -1) + 1
        let end = messages[index...].firstIndex { $0.role == .user } ?? messages.count
        // Only under the turn's last response, and not before the turn is over.
        let isLastResponse = !messages[(index + 1)..<end].contains { $0.role == .assistant }
        guard isLastResponse, end < messages.count || phase == .idle else { return nil }
        return TurnSummary(turn: messages[start..<end].map(\.snapshot))?.line(locale: formatter.locale)
    }

    /// The full row behind the stats line.
    func statsDetail(for message: MessageViewModel) -> [StatsRow] {
        message.metrics.map(formatter.detailRows) ?? []
    }

    /// Shown in place of the text when a finished response has none. A response that only
    /// called tools has its tool rows to show.
    func placeholder(for message: MessageViewModel) -> String? {
        let isEmpty = !message.isStreaming && !message.hasOutput && message.toolCalls.isEmpty
        return message.role == .assistant && isEmpty ? Self.emptyResponse : nil
    }

    /// Whether a response's thinking is open: the user's choice for that response, or else
    /// what Settings > General > Display thinking says (`MessageViewModel.showsThinking`).
    func showsThinking(_ message: MessageViewModel) -> Bool {
        message.showsThinking(displayThinking: environment.preferences.displayThinking)
    }

    /// Whether HTML in a response is shown as the document it describes unless the user
    /// switches a block to its code: Settings > General > Render HTML.
    var rendersHTML: Bool { environment.preferences.renderHTML }

    /// The user opened or closed a response's thinking. It stays that way.
    func setShowsThinking(_ shows: Bool, for message: MessageViewModel) {
        message.thinkingDisclosure = shows
    }

    /// The live number beside a streaming response.
    func liveSpeed(for message: MessageViewModel) -> String? {
        message.isStreaming ? formatter.speed(message.liveTokensPerSecond) : nil
    }

    /// Regenerate is offered on the last response only. It is never offered while a turn
    /// is running, which includes while a permission prompt is waiting.
    func canRegenerate(_ message: MessageViewModel) -> Bool {
        canInteract && message.role == .assistant && message.id == transcriptMessages.last?.id
    }

    /// Copy is offered when there is text to copy. A response that only called tools has none.
    func canCopy(_ message: MessageViewModel) -> Bool {
        !message.content.isEmpty
    }

    /// What the regenerate button says it does.
    var regenerateHelp: String {
        isToolChat ? Self.toolRegenerateHelp : Self.plainRegenerateHelp
    }

    /// Said under the editor of the last message when resending it replaces a turn that ran tools.
    var editNotice: String? {
        isToolChat && messages[turnStart...].contains { $0.role == .tool } ? Self.editNotice : nil
    }

    /// Edit-and-resend is offered on the last user message only.
    func canEdit(_ message: MessageViewModel) -> Bool {
        canInteract && message.id == lastUserMessage?.id
    }

    func isEditing(_ message: MessageViewModel) -> Bool {
        editingMessageID == message.id
    }

    private var canInteract: Bool {
        isLoaded && !isClosing && !isHeldForDeletion && phase == .idle && pendingLoad == nil
    }

    private var lastUserMessage: MessageViewModel? { messages.last { $0.role == .user } }

    private var lastResponse: MessageViewModel? { messages.last { $0.role == .assistant } }

    /// Where the last turn's responses begin: right after the last user message.
    private var turnStart: Int { (messages.lastIndex { $0.role == .user } ?? -1) + 1 }

    // MARK: Session type and working folder

    // A chat's type and its working folder are chosen before its first message and are
    // fixed from then on (docs/spec/agent-tools.md, "Session types"). They are part of the
    // chat, so they are saved through its store with the first message: in the database for
    // a persisted chat, in memory for an anonymous one.
    //
    // The folder chosen in a saved chat is also kept in preferences as the default, and a
    // new agent chat starts with it until another is chosen. An anonymous chat starts with
    // the default too, but a folder chosen in one is written nowhere. There is no list of
    // recent folders and no bookmark.

    var isToolChat: Bool { chat.sessionType.usesTools }

    /// Whether the session type can still be chosen: only before the first message.
    var canConfigureSession: Bool { canInteract && messages.isEmpty }

    /// Whether a working folder can be chosen: before the first message, and afterwards
    /// only when the chat cannot run without one (the folder it was saved with is gone, or
    /// it has no folder and none of its servers is left).
    var canChooseFolder: Bool { isToolChat && canInteract && (messages.isEmpty || needsFolder) }

    /// Whether the chat cannot run until a working folder is chosen. An agent chat needs
    /// a working folder, at least one MCP server switched on, the image tool or the video
    /// tool: with a server, an image model or a video model and no folder it runs on those
    /// tools alone.
    private var needsFolder: Bool {
        guard isToolChat, tools.workingFolder == nil else { return false }
        return tools.folderProblem != nil || (usableServerIDs.isEmpty && imageModel == nil && videoModel == nil)
    }

    /// Puts a generated image on the pasteboard. The user's own action.
    func copyImage(_ image: Attachment) {
        environment.imageExporter.copy(image)
    }

    /// Saves a generated image to a file the user chooses. The user's own action, and the
    /// only way an image leaves the chat's store. Where the save panel was is not left in
    /// preferences, as with every other chooser.
    func saveImage(_ image: Attachment) {
        let (exporter, preferences) = (environment.imageExporter, environment.preferences)
        exportTask = Task {
            await exporter.save(image, suggestedName: Self.savedImageName)
            preferences.forgetOpenPanelFolder()
        }
    }

    /// The name a saved image is suggested under. It says nothing of the prompt.
    static let savedImageName = "Generated image.png"

    /// Hides a generated image, or shows it again (docs/spec/image-generation.md, "Hiding an
    /// image"). Hidden, the call's row shows a gray box where the picture was. The choice is
    /// kept with the image, in the tool message that holds it: in the database for a
    /// persisted chat, in memory for an anonymous one. Copy Image and Save Image… still work.
    func setImage(_ image: Attachment, hidden: Bool) {
        setMade(image, hidden: hidden)
    }

    /// Hides every picture of a call, or shows them again: what the eye on the row's header
    /// does. A call makes one picture.
    func setImages(of call: ToolCallViewModel, hidden: Bool) {
        for image in call.images { setImage(image, hidden: hidden) }
    }

    /// Hides a generated video, or shows it again, exactly as an image is hidden
    /// (docs/spec/video-generation.md, "Hiding a video"): a gray box of its size stands in
    /// its place, and Save Video… still works.
    func setVideo(_ video: Attachment, hidden: Bool) {
        setMade(video, hidden: hidden)
    }

    /// Hides what a call made, its picture or its video, or shows it again: what the eye on
    /// the row's header does.
    func setMedia(of call: ToolCallViewModel, hidden: Bool) {
        for made in call.madeMedia { setMade(made, hidden: hidden) }
    }

    /// The one place a generated picture or video is hidden or shown: in the row, and in
    /// the tool message that holds it, which is saved again. Each save waits for the one
    /// before, so the store ends with the last choice.
    private func setMade(_ made: Attachment, hidden: Bool) {
        guard let message = messages.first(where: { $0.holdsImage(made.id) }),
            message.setImage(made.id, hidden: hidden)
        else { return }
        for row in messages {
            for call in row.toolCalls { call.setImage(made.id, hidden: hidden) }
        }
        let (snapshot, previous) = (message.storedSnapshot, imageVisibilityTask)
        imageVisibilityTask = Task {
            await previous?.value
            await persist { try await self.store.update(snapshot) }
        }
    }

    /// Saves a generated video to a file the user chooses, as an MP4. The user's own action,
    /// and the only way a video leaves the chat's store. Where the save panel was is not left
    /// in preferences, as with every other chooser.
    func saveVideo(_ video: Attachment) {
        let (exporter, preferences) = (environment.videoExporter, environment.preferences)
        exportTask = Task {
            await exporter.save(video, suggestedName: Self.savedVideoName)
            preferences.forgetOpenPanelFolder()
        }
    }

    /// The name a saved video is suggested under. It says nothing of the prompt.
    static let savedVideoName = "Generated video.mp4"

    /// The video model a turn of this chat may make videos with, which is what gives an
    /// agent chat the `generate_video` tool: the enabled default with its text encoder
    /// (`Preferences.preferredVideoModel(in:)`), unless the user turned the tool off in
    /// Settings > Agent, or this copy of the app makes no videos. Read at the start of each
    /// turn, as the image model is.
    var videoModel: ModelDescriptor? {
        guard isToolChat, environment.makesVideos, environment.preferences.isVideoToolEnabled else { return nil }
        return picker.videoModel()
    }

    /// The image model a turn of this chat may make images with, which is what gives an
    /// agent chat the `generate_image` tool: the one chosen in Settings > Models, or the first
    /// enabled (`Preferences.preferredImageModel(in:)`), unless the user turned the
    /// tool off in Settings > Agent, or this copy of the app makes no images. Read at the start of each
    /// turn, so a model that was downloaded, or a change in Settings, applies from the next one.
    var imageModel: ModelDescriptor? {
        guard isToolChat, environment.makesImages, environment.preferences.isImageToolEnabled else { return nil }
        return picker.imageModel
    }

    /// The working folder's name, for the message box.
    var workingFolderName: String? {
        chat.workingDirectory.map { URL(filePath: $0).lastPathComponent }
    }

    /// The working folder's path with the home folder shortened to `~`.
    var workingFolderDisplayPath: String? {
        chat.workingDirectory.map { ModelPickerViewModel.abbreviate($0, home: NSHomeDirectory()) }
    }

    /// The folder button's tooltip: the type in full, and the whole path.
    var sessionHelp: String {
        guard let folder = chat.workingDirectory else { return chat.sessionType.label }
        return "\(chat.sessionType.label) in \(folder)"
    }

    /// What an agent chat still needs before it can run: a working folder that exists or
    /// an MCP server that is switched on, and a model that can use tools. `nil` for a plain
    /// chat and for an agent chat that is ready.
    var sessionNotice: String? {
        guard isToolChat else { return nil }
        if let problem = tools.folderProblem { return problem + Self.folderProblemAdvice }
        if needsFolder {
            // A server is only named as the other way on when there is one to switch on.
            return environment.servers.enabledServers.isEmpty ? Self.noFolderNotice : Self.noFolderOrServerNotice
        }
        if let model = selectedModel, !model.supportsTools { return Self.noToolSupportNotice }
        return nil
    }

    /// Why the message being written cannot be sent to the selected model: it has an image,
    /// and the model does not take images. `nil` when nothing of the kind is in the way.
    /// The image is not refused when it is attached, because another model may be chosen
    /// for it; it stays where it is until the model changes or it is taken off.
    var imageNotice: String? {
        let pending = attachments.items + (editingMessageID == nil ? [] : editAttachments.items)
        return cannotShow(pending) ? Self.noImageSupportNotice : nil
    }

    /// Whether `files` hold an image that the selected model cannot be shown.
    private func cannotShow(_ files: [Attachment]) -> Bool {
        guard let model = selectedModel, !model.supportsImages else { return false }
        return files.contains { $0.kind == .image }
    }

    /// Whether the model this chat would use next is shown `attachment`. Everything but an
    /// image always is. An image is shown to a model that takes images, and is left out of
    /// what any other model is sent (`ChatMessage.shown(toModelTakingImages:)`); the
    /// transcript says so on the image's chip. With no model selected nothing is claimed.
    func isShownToModel(_ attachment: Attachment) -> Bool {
        attachment.kind != .image || selectedModel?.supportsImages != false
    }

    /// The chip of an attachment of a sent message, which says when an image is not shown
    /// to the selected model.
    func chip(for attachment: Attachment) -> AttachmentChip {
        AttachmentChip(attachment, isShownToModel: isShownToModel(attachment))
    }

    /// Whether the line above the composer offers to choose the working folder: when that
    /// is what the chat is waiting for.
    var offersFolderChoice: Bool { canChooseFolder && needsFolder }

    /// What a chat that has not started says about itself: what the session type does, and
    /// for a zero retention chat which usage metrics remain.
    var startExplanation: String {
        guard isAnonymous else { return chat.sessionType.explanation }
        guard isToolChat else { return Self.anonymousExplanation }
        let base = Self.anonymousExplanation + " " + chat.sessionType.explanation + " " + Self.anonymousToolNote
        // A server is another program: the app writes nothing, but cannot answer for it.
        return usableServerIDs.isEmpty ? base : base + " " + Self.anonymousServerNote
    }

    // MARK: MCP servers

    // Which servers a chat uses is part of the chat, like its folder: saved through its
    // store for a persisted chat, in memory for an anonymous one. Unlike the folder it can
    // be changed at any time; the change applies from the next turn (docs/spec/mcp.md, "In
    // a chat").

    /// One server in the chat's Tools menu.
    struct ServerChoice: Identifiable, Hashable {
        var id: UUID
        var name: String
        var isOn: Bool
        /// False for a server the chat had switched on that has since been removed, or
        /// switched off in Settings. It is skipped, and can only be taken off the chat.
        var isAvailable: Bool
        /// The server's tools and what they cost, once the server has run; or why the
        /// server cannot be used.
        var detail: String?
        /// Whether the server works, as its mark in Settings says. `nil` for a server
        /// that is no longer there.
        var state: ServerMark.State?
    }

    /// The servers switched on in this chat. Until the choice is made (by the user, or by
    /// the first message) a tool chat has every enabled server on. Only a chat that has not
    /// sent its first message can be without a choice: one that is opened with messages
    /// and none saved is given the choice of no servers (`withServerChoice`).
    var activeServers: [ChatServer] {
        guard isToolChat else { return [] }
        return chat.servers ?? environment.servers.enabledServers.map { ChatServer(id: $0.id, name: $0.name) }
    }

    /// The servers the next turn will use: the active ones that are still configured and
    /// enabled, in the order Settings lists them.
    var usableServerIDs: [UUID] {
        let active = Set(activeServers.map(\.id))
        return environment.servers.enabledServers.map(\.id).filter(active.contains)
    }

    /// The servers in the chat's Tools menu: every enabled one, and after them the ones this
    /// chat had on that can no longer be used.
    var serverChoices: [ServerChoice] {
        guard isToolChat else { return [] }
        let directory = environment.servers
        let active = activeServers
        let enabled = directory.enabledServers
        var choices = enabled.map { server in
            ServerChoice(
                id: server.id,
                name: server.name,
                isOn: active.contains { $0.id == server.id },
                isAvailable: true,
                detail: directory.toolSummary(of: server.id) ?? directory.mark(of: server.id)?.word,
                state: directory.mark(of: server.id)?.state
            )
        }
        for server in active where !enabled.contains(where: { $0.id == server.id }) {
            let configured = directory.server(server.id)
            choices.append(
                ServerChoice(
                    id: server.id,
                    name: configured?.name ?? server.name,
                    isOn: true,
                    isAvailable: false,
                    detail: configured == nil ? "Removed in Settings" : "Switched off in Settings"
                )
            )
        }
        return choices
    }

    /// Whether a server switched on in this chat does not work. The Tools button then
    /// carries a red mark.
    var hasFailedServer: Bool {
        serverChoices.contains { $0.isOn && $0.isAvailable && $0.state == .failed }
    }

    /// What the Tools button's tooltip says of the chat's servers.
    var serversLabel: String {
        let count = usableServerIDs.count
        return count == 0 ? "No Servers" : "\(count) \(count == 1 ? "Server" : "Servers")"
    }

    /// Switches a server on or off in this chat. Allowed at any time, also while a turn is
    /// running: the turn in progress keeps its tools, and the next one has the new set, so
    /// the model processes the conversation again then.
    func setServer(_ id: UUID, isOn: Bool) {
        guard isToolChat else { return }
        var servers = activeServers
        servers.removeAll { $0.id == id }
        if isOn, let server = environment.servers.server(id) {
            servers.append(ChatServer(id: server.id, name: server.name))
        }
        updateChatSettings { $0.servers = servers }
    }

    /// "Ask Again for Every Tool": takes back "always allow" for the tools of this chat's
    /// servers. In an anonymous chat that is the chat's own grants, which are nowhere else;
    /// in a persisted chat it is the saved ones, for every chat.
    func askAgainForServerTools() {
        guard isToolChat else { return }
        let servers = activeServers.map(\.id)
        let directory = environment.servers
        let session = tools.loop?.session
        let isAnonymous = isAnonymous
        grantTask = Task {
            if isAnonymous {
                await session?.forgetServerToolGrants()
            } else {
                for id in servers { try? await directory.permissions.removePermissions(ofServer: id) }
                await directory.reloadPermissions()
            }
        }
    }

    /// The servers of this chat that cannot be used right now, with the reason: one that
    /// could not be started, whose process ended, or that is running and did not give the
    /// last turn its tool list. Shown above the composer.
    var serverProblems: [ServerProblem] {
        let directory = environment.servers
        let usable = Set(usableServerIDs)
        return directory.enabledServers.filter { usable.contains($0.id) }.compactMap { server in
            let status = directory.status(of: server.id)
            if case .failed(let reason) = status {
                return ServerProblem(serverID: server.id, serverName: server.name, reason: reason)
            }
            // What the last turn found stands until the server is seen running again. For
            // a server that was running when it did not give its list, running puts
            // nothing right: that stands until the next turn, which asks again.
            guard let found = tools.problem(with: server.id) else { return nil }
            return status.isRunning && !found.isRunning ? nil : found
        }
    }

    /// Asks for Settings > MCP Servers, on this server's entry if one is given. The view
    /// that calls this opens the Settings window.
    func showServerSettings(for serverID: UUID? = nil) {
        environment.servers.requestSettings(for: serverID)
    }

    /// Asks for Settings to open on one section: Generation for the chat settings'
    /// Defaults…, Models for Model Folders…. The view that calls this opens the window.
    func showSettings(_ tab: SettingsTab) {
        environment.settingsTabs.request(tab)
    }

    // MARK: Skills

    // Skills are not chosen per chat: every skill that is switched on in Settings > Skills
    // is offered in every agent chat that has a working folder, from its next turn
    // (docs/spec/skills.md, "In a chat"). What a chat shows is which those are, and which
    // of them it has used.

    /// One skill in the chat's Tools menu.
    struct SkillRow: Identifiable, Hashable {
        var name: String
        var description: String
        /// Whether the model has read this skill's instructions in this chat.
        var wasUsed: Bool
        var id: String { name }
    }

    static let skillsNeedFolder = "Skills are offered in a chat that has a working folder."

    /// Whether the chat shows anything of skills: only in a copy of the app that has them.
    var showsSkills: Bool { isToolChat && environment.skills.isAvailable }

    /// The skills the next turn offers the model: the ones switched on, in an agent chat
    /// with a working folder. Empty in any other chat.
    var skillRows: [SkillRow] {
        let used = Set(usedSkillNames)
        return offeredSkills.map { skill in
            SkillRow(name: skill.name, description: skill.description, wasUsed: used.contains(skill.name))
        }
    }

    /// The skills that are on, for a chat that is offered skills at all.
    private var offeredSkills: [SkillEntry] {
        guard isToolChat, tools.workingFolder != nil else { return [] }
        return environment.skills.offered(environment.preferences.skillChoice)
    }

    /// The skills whose instructions the model has read in this chat, in the order it first
    /// read them. Worked out from the tool calls in the conversation, so a saved chat that
    /// is opened again says the same.
    var usedSkillNames: [String] {
        var names: [String] = []
        for message in messages {
            for call in message.toolCalls {
                if let name = call.skillUsed, !names.contains(name) { names.append(name) }
            }
        }
        return names
    }

    /// What the Tools button's tooltip says of the chat's skills. It does not look at the
    /// conversation, so it is not worked out again as a long chat's rows change.
    var skillsLabel: String {
        let count = offeredSkills.count
        return count == 0 ? "No Skills" : "\(count) \(count == 1 ? "Skill" : "Skills")"
    }

    /// Why the chat is offered no skills, when the reason is that it has no folder.
    var skillsNotice: String? {
        isToolChat && tools.workingFolder == nil ? Self.skillsNeedFolder : nil
    }

    /// Asks for Settings > Skills, on this skill if one is given. The view that calls this
    /// opens the Settings window.
    func showSkillSettings(for name: String? = nil) {
        environment.skills.requestSettings(for: name)
    }

    /// The prompt to show in a tool call's row: the one waiting for an answer, if it is
    /// about that call.
    func permissionPrompt(for call: ToolCallViewModel) -> PermissionPromptContent? {
        call.state == .awaitingPermission && tools.pendingRequest?.callID == call.call.id ? tools.pendingPrompt : nil
    }

    /// Shows the working folder in the Finder. The user's own action.
    func revealWorkingFolder() {
        guard let folder = tools.workingFolder else { return }
        environment.fileRevealer.reveal(URL(filePath: folder))
    }

    /// Said in the picker beside a model that cannot run this chat.
    func pickerNotice(for entry: ModelPickerEntry) -> String? {
        isToolChat && !entry.descriptor.supportsTools ? Self.pickerToolNotice : nil
    }

    /// Choose what the model can do in this chat. Only before the first message.
    func setSessionType(_ type: SessionType) {
        guard canConfigureSession, type != chat.sessionType else { return }
        configureSession(type, folder: chat.workingDirectory ?? environment.preferences.existingDefaultWorkingFolder)
        if !isAnonymous { environment.preferences.defaultSessionType = type }
    }

    /// Ask the user for the working folder.
    func chooseWorkingFolder() {
        guard canChooseFolder else { return }
        isChoosingFolder = true
    }

    /// The folder chooser finished. A cancelled or failed choice changes nothing. Either
    /// way, where the chooser was is not left in preferences.
    func workingFolderChosen(_ result: Result<URL, any Error>) {
        environment.preferences.forgetOpenPanelFolder()
        if case .success(let url) = result {
            setWorkingFolder(url)
        }
    }

    /// Gives the chat the folder the user chose. In a saved chat a folder that can be used
    /// also becomes the default for new agent chats; an anonymous chat's choice stays with
    /// the chat, in memory.
    func setWorkingFolder(_ url: URL) {
        guard canChooseFolder else { return }
        configureSession(chat.sessionType, folder: url.path(percentEncoded: false))
        if !isAnonymous, let chosen = tools.workingFolder {
            environment.preferences.defaultWorkingFolder = chosen
        }
    }

    /// Makes the chat's tool session for a type and a folder, and notes both on the chat.
    /// The folder is kept as the session names it: absolute, with symbolic links resolved.
    private func configureSession(_ type: SessionType, folder: String?) {
        tools.close()
        var workingFolder: String?
        if type.usesTools {
            workingFolder = tools.open(folder: folder, as: type) ?? folder
        }
        updateChatSettings { chat in
            chat.sessionType = type
            chat.workingDirectory = workingFolder
            // A plain chat has no tools, so it has no servers either.
            if !type.usesTools { chat.servers = nil }
        }
    }

    /// Show or hide the inspector. A plain chat has nothing to inspect.
    func toggleInspector() {
        guard isToolChat else { return }
        tools.isInspectorPresented.toggle()
    }

    // MARK: Loading

    /// Begin loading the chat. Does nothing the second time.
    func start() {
        guard loadTask == nil else { return }
        loadTask = Task { await load() }
    }

    func load() async {
        do {
            let chat = try await store.chat()
            let stored = try await store.messages()
            self.chat = Self.withServerChoice(chat, hasMessages: !stored.isEmpty)
            messages = Self.transcript(from: stored)
            // The configured servers decide what a tool chat may use, and what a new one
            // starts with.
            await environment.servers.loaded()
            if chat.sessionType.usesTools {
                // A folder that is gone leaves the chat readable, with a way to choose again.
                tools.open(folder: chat.workingDirectory, as: chat.sessionType)
            }
        } catch {
            storageError = Self.loadFailure
        }
        isLoaded = true
        applyStartingSessionType()
    }

    private func applyStartingSessionType() {
        guard canConfigureSession, storageError == nil, origin == .window else { return }
        if let startingAs {
            setSessionType(startingAs)
            // The default folder, if there is one, is already in place; otherwise ask. A
            // chat with a server switched on could do without, and the chooser can be
            // cancelled; "New Agent Chat…" still offers the folder first.
            if tools.workingFolder == nil { chooseWorkingFolder() }
        } else if chat.sessionType == .chat, environment.preferences.defaultSessionType == .agent {
            // Inherit the mode without opening a folder chooser or writing a preference.
            configureSession(.agent, folder: environment.preferences.existingDefaultWorkingFolder)
        }
    }

    /// A stored chat as it is opened, as far as its servers go. Taking every enabled server
    /// is for a chat that has not sent its first message, and that message then fixes the
    /// choice. A tool chat that is already under way and has no choice saved (it was saved
    /// before servers existed, or the app quit between saving its first message and saving
    /// the choice) therefore has none on: a server the user never chose for this chat is
    /// not offered to the model, and one added later does not join the chat by itself. The
    /// chat's menu lists the servers, switched off, and switches them on.
    static func withServerChoice(_ chat: Chat, hasMessages: Bool) -> Chat {
        guard chat.sessionType.usesTools, hasMessages, chat.servers == nil else { return chat }
        var chat = chat
        chat.servers = []
        return chat
    }

    /// The stored messages as rows, with each tool result put on the row of its call. A
    /// call the store has no result for (the app quit while it ran) is shown as unanswered.
    static func transcript(from stored: [ChatMessage]) -> [MessageViewModel] {
        var response: MessageViewModel?
        return stored.map { message in
            let row = MessageViewModel(message)
            if message.role == .assistant { response = row }
            if let result = message.toolResult {
                response?.toolCall(awaiting: result.callID)?.finish(with: result)
            }
            return row
        }
    }

    // MARK: Model selection

    /// Choose the model for this chat. Allowed at any time; a model switched mid-chat
    /// reprocesses the conversation on the next turn.
    func selectModel(_ model: ModelDescriptor) {
        guard model.availability.isAvailable, environment.preferences.isModelEnabled(model.ref), !isClosing else {
            return
        }
        cancelMemoryPrompt()
        meterMemory.modelChanged(from: chat.modelRef, to: model.ref, messages.lazy.map(\.id))
        chat.modelRef = model.ref
        environment.preferences.lastModel = model.ref
        needsModel = false
        picker.dismiss()
        let chat = chat
        saveTask = Task { await persist { try await self.store.updateChat(chat) } }
        refreshModelSettingsSoon()
    }

    /// Return in the picker's search field picks the first match.
    func selectFirstMatch() {
        guard let first = picker.availableEntries.first else { return }
        selectModel(first.descriptor)
    }

    /// The id belongs to the actual row shown on the phone. A model may reuse a call
    /// id, including on the very next step. Permanent grants are Mac-only.
    func answerRemote(row: UUID, decision: PermissionDecision) -> Bool {
        guard !isAnonymous, !isClosing, decision != .alwaysAllow,
            let call = lastResponse?.toolCalls.first(where: { $0.id == row }),
            permissionPrompt(for: call) != nil
        else { return false }
        answerPermission(decision)
        return true
    }

    static let remoteUnavailable = "This chat changed or is busy. Check the latest messages and try again."

    /// A phone sends text directly, without consuming the Mac's draft, attachments or
    /// queue. Only the Mac's own folder choice can be used for a new agent.
    func sendRemote(
        _ text: String,
        after: UUID?,
        model: ModelRef?,
        type: SessionType,
        expectedFolder: String?
    ) -> String? {
        guard !isAnonymous, canInteract, !queuesNextMessage, storageError == nil, editingMessageID == nil,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return Self.remoteUnavailable }
        if let after {
            guard transcriptMessages.last?.id == after else { return Self.remoteUnavailable }
        } else {
            guard messages.isEmpty, let model else { return Self.remoteUnavailable }
            let folder = environment.preferences.existingDefaultWorkingFolder
            if type.usesTools, folder != expectedFolder {
                return folder == nil ? Self.noFolderNotice : Self.remoteUnavailable
            }
            chat.modelRef = model
            configureSession(type, folder: folder)
        }
        guard let selectedModel else { return "Choose an available model on the Mac." }
        if let warning = memoryQuestion(for: selectedModel) { return warning.summary + " Confirm on the Mac first." }
        if let sessionNotice { return sessionNotice }
        // A failed scheduled turn can leave the chat in the background until a phone
        // replies. The follow-up belongs to the user even if no Mac window opened it.
        if origin == .scheduledTask { resumeAsUserChat() }
        return send(text) ? nil : Self.remoteUnavailable
    }

    // MARK: A scheduled task's run

    static let scheduledRefusal = "The run could not be started."
    static let scheduledNoModel = "The task's model is not installed, or is switched off in Settings > Models."
    static let scheduledNoDefaultModel =
        "There is no model to use. The task uses the model a new chat starts with, and there is none: "
        + "use a model in a chat, or choose one for the task."

    /// Starts the chat by itself, as a scheduled task's run: the task's instructions are
    /// its first message, sent to the task's model, in the task's folder if it has one.
    ///
    /// Nothing here is the user's choice of the moment, so nothing is remembered as one:
    /// not the model as the last one used, not the folder or the mode as the default for
    /// new chats.
    ///
    /// With a folder the run is an agent chat there, under that folder's permission
    /// setting like any other: a call that modifies asks, and waits in the chat for an
    /// answer, unless the folder is set to "always allow" (docs/spec/agent-tools.md,
    /// "Permissions"). Scheduling a task grants nothing.
    ///
    /// A model that is a tight fit for this Mac's memory is loaded without the question a
    /// window would ask: the user chose it for the task. One that is too large is not.
    ///
    /// - Returns: `nil` when the run has started, or why it could not.
    func startScheduled(_ run: ScheduledChat) -> String? {
        guard canInteract, messages.isEmpty, storageError == nil else { return storageError ?? Self.scheduledRefusal }
        chat.title = Self.title(from: run.title)
        chat.modelRef = run.model
        configureSession(run.folder == nil ? .chat : .agent, folder: run.folder)
        guard let model = selectedModel else {
            return run.model == nil ? Self.scheduledNoDefaultModel : Self.scheduledNoModel
        }
        if let notice = sessionNotice { return notice }
        if let warning = memoryQuestion(for: model) {
            guard warning.fit == .tight else { return warning.summary }
            environment.memoryConsent.grant(model.ref)
        }
        return send(run.instructions) ? nil : Self.scheduledRefusal
    }

    /// How a scheduled task's run ended, read from the chat once its turn is over.
    ///
    /// A chat that is closing was cut off: the app is quitting, or the chat is being deleted.
    var scheduledOutcome: (outcome: ScheduledRun.Outcome, message: String?) {
        if isClosing { return (.interrupted, nil) }
        if let error = generationError ?? storageError { return (.failed, error) }
        if let notice = turnNotice { return (.stopped, notice.message) }
        return cancelRequested ? (.stopped, ToolTurnNotice.stopped.message) : (.completed, nil)
    }

    // MARK: Generation settings

    // Settings resolve through five layers (docs/spec/inference.md): the app defaults, the
    // user's defaults, the model's own, what the user saved for the model, and this chat's.
    // The chat's layer and its system prompt are saved through the chat's store and nowhere
    // else, so an anonymous chat's stay in memory. Each request is built from the layers as
    // they are when it is sent, so a change made mid-chat applies from the next message.

    /// Every settings layer for this chat with the selected model.
    var settingsLayers: GenerationSettingsLayers {
        GenerationSettingsLayers(
            userDefaults: environment.preferences.defaultGenerationSettings,
            modelDefaults: selectedModel?.generationDefaults ?? .init(),
            perModel: modelSettings.generation,
            perChat: chat.settings
        )
    }

    /// Every system prompt layer for this chat with the selected model.
    var systemPromptLayers: SystemPromptLayers {
        SystemPromptLayers(
            userDefault: environment.preferences.defaultSystemPrompt,
            perModel: modelSettings.systemPromptOverride,
            perChat: chat.systemPromptOverride
        )
    }

    /// The settings popover's controls: this chat's layer, on top of the others.
    var settingsEditor: GenerationSettingsEditor {
        get {
            GenerationSettingsEditor(
                layers: settingsLayers,
                editing: .perChat,
                contextMaximum: selectedModel?.contextLength
            )
        }
        set { updateChatSettings { $0.settings = newValue.overrides } }
    }

    /// The settings popover's system prompt field: this chat's own prompt.
    var systemPromptEditor: SystemPromptEditor {
        get { SystemPromptEditor(layers: systemPromptLayers, editing: .perChat) }
        set { updateChatSettings { $0.systemPromptOverride = newValue.override } }
    }

    /// Whether this chat changes any setting or has its own say on the system prompt. The
    /// toolbar button shows it.
    var hasChatSettings: Bool {
        settingsEditor.hasOverrides || systemPromptEditor.isOverridden
    }

    /// Open the settings popover, with the model's saved settings read again.
    func presentSettings() {
        isSettingsPresented = true
        refreshModelSettingsSoon()
    }

    /// Go back to inheriting everything in this chat.
    func resetChatSettings() {
        updateChatSettings { chat in
            chat.settings = GenerationSettingsOverrides()
            chat.systemPromptOverride = SystemPromptOverride()
        }
    }

    /// Reads what the user saved for the selected model, for the popover to show. Settings
    /// writes it, possibly while this chat is open, so it is read again when the popover
    /// opens and when the model changes.
    func refreshModelSettings() async {
        modelSettings = await savedSettings(for: selectedModel)
    }

    /// Refreshes run one after another, each for the model selected when it runs, so the
    /// last one always leaves the selected model's settings in place.
    private func refreshModelSettingsSoon() {
        let previous = settingsTask
        settingsTask = Task {
            await previous?.value
            await refreshModelSettings()
        }
    }

    /// What the user saved for `model`, read from the settings store now. A failed read
    /// counts as nothing saved, and says so in the banner.
    private func savedSettings(for model: ModelDescriptor?) async -> ModelSettings {
        guard let key = model?.ref.settingsKey else { return ModelSettings() }
        do {
            return try await environment.modelSettings.settings(forKey: key) ?? ModelSettings()
        } catch {
            storageError = Self.modelSettingsFailure
            return ModelSettings()
        }
    }

    /// The system prompt and the settings for a request to `model`: every layer as it is
    /// now, with the model's saved settings read again first, because Settings may have
    /// changed them since the popover last looked.
    private func requestSettings(
        for model: ModelDescriptor
    ) async -> (systemPrompt: String, settings: GenerationSettings) {
        let saved = await savedSettings(for: model)
        var prompts = systemPromptLayers
        prompts.perModel = saved.systemPromptOverride
        var layers = settingsLayers
        layers.modelDefaults = model.generationDefaults
        layers.perModel = saved.generation
        return (prompts.resolved().text, layers.resolved().limitingContextWindow(to: model.contextLength))
    }

    /// Changes the chat's own settings and saves them through its store. A save waits for
    /// the one before it and writes the chat as it is by then, so the last change sticks;
    /// changes made while one is already waiting ride along with it, so dragging a slider
    /// or typing a prompt does not queue a save per step.
    private func updateChatSettings(_ change: (inout Chat) -> Void) {
        guard !isClosing else { return }
        var updated = chat
        change(&updated)
        guard updated != chat else { return }
        chat = updated
        guard !isSettingsSaveWaiting else { return }
        isSettingsSaveWaiting = true
        let previous = saveTask
        saveTask = Task {
            await previous?.value
            isSettingsSaveWaiting = false
            let chat = self.chat
            await persist { try await self.store.updateChat(chat) }
        }
    }

    // MARK: Sending

    /// Send the composer's text and the files attached to it.
    func send() {
        guard !attachments.isReading else { return }
        if send(draft, attachments: attachments.items) {
            draft = ""
            attachments.replace()
        }
    }

    /// Send `text`, with `attachments`, as the next user message. A message with neither
    /// is ignored. While a turn is running, or with messages already waiting, the message
    /// joins the queue instead, its attachments with it (``queuedMessages``). Returns
    /// whether the message was accepted.
    @discardableResult
    func send(_ text: String, attachments: [Attachment] = []) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasContent = !text.isEmpty || !attachments.isEmpty
        if acceptsQueuedMessages, hasContent {
            // An image the selected model cannot be shown stays in the composer, as it
            // does when nothing is running.
            guard !cannotShow(attachments) else { return false }
            queuedMessages.append(QueuedMessage(text: text, attachments: attachments, origin: origin))
            // Sending is also how a queue that had stopped is set going again.
            resumeQueue()
            return true
        }
        revalidateWorkingFolder()
        guard canInteract, hasContent, let model = requireModel(), sessionNotice == nil, !cannotShow(attachments)
        else { return false }
        // Held back by the memory warning, the message counts as accepted: it is sent if the
        // user agrees to load the model, and goes back to the composer if they cancel.
        guard
            mayLoad(
                model,
                then: { [weak self] in self?.send(text, attachments: attachments) },
                otherwise: { [weak self] in self?.restore(text, attachments) }
            )
        else { return true }
        begin { await self.submit(text, attachments: attachments, using: model) }
        return true
    }

    // MARK: The queue

    // A message sent while a turn is running waits in the queue. When a turn ends with the
    // model's answer the first queued message is sent, and so on until the queue is empty;
    // the chat stays busy throughout. A turn that ends any other way leaves the queue
    // where it is, paused, until the user resumes it. See docs/spec/ui.md, "Queued messages".

    /// Takes a message out of the queue without sending it. With the last one goes a
    /// memory question that Resume was waiting on: there is nothing left for it to be about.
    func removeQueued(_ id: UUID) {
        queuedMessages.removeAll { $0.id == id }
        if queuedMessages.isEmpty, pendingLoad?.isForQueue == true { pendingLoad = nil }
    }

    /// Moves a queued message to another place in the queue: what dragging its row does.
    /// An index past either end is the end.
    func moveQueued(_ id: UUID, to index: Int) {
        guard let current = queuedMessages.firstIndex(where: { $0.id == id }) else { return }
        let message = queuedMessages.remove(at: current)
        queuedMessages.insert(message, at: min(max(index, 0), queuedMessages.count))
    }

    /// Sends the first queued message, after which the rest follow as each turn is
    /// answered. Does nothing while a turn is running, with nothing queued, or while the
    /// chat cannot send (no model, an agent chat with neither a folder nor a server).
    func resumeQueue() {
        guard canInteract, !queuedMessages.isEmpty else { return }
        revalidateWorkingFolder()
        guard let next = queuedMessages.first, let model = requireModel(), sessionNotice == nil else { return }
        // The memory warning is asked first, as for any message. Agreeing sets the queue going.
        guard mayLoad(model, then: { [weak self] in self?.resumeQueue() }, forQueue: true) else { return }
        queuedMessages.removeFirst()
        begin { await self.submit(next.text, attachments: next.attachments, using: model) }
    }

    /// The next queued message and the model to send it to, taken out of the queue, when
    /// the turn that just ended was answered and the next can go out without asking the
    /// user anything. `nil` leaves the queue as it is.
    private func takeNextQueued() async -> (message: QueuedMessage, model: ModelDescriptor)? {
        guard !isClosing, !cancelRequested, generationError == nil, turnNotice == nil, !queuedMessages.isEmpty,
            let last = messages.last, last.role == .assistant, last.status == .complete, last.toolCalls.isEmpty
        else { return nil }
        // The chat may have been working unattended for a while. What it relies on is
        // looked at again before a message leaves the queue: the model, in the catalog as
        // it is now (the picker of a window that has closed no longer follows it), and what
        // an agent works with: its working folder, on disk, or, for one without a folder, a
        // server that is still configured and switched on (`sessionNotice`).
        await picker.reloadModels()
        revalidateWorkingFolder()
        // `requireModel` notes a model that has gone, so the composer says at once what
        // the queue is waiting for, without the user having to press Resume to find out.
        guard !isClosing, !cancelRequested, sessionNotice == nil,
            let next = queuedMessages.first, let model = requireModel(), memoryQuestion(for: model) == nil
        else { return nil }
        queuedMessages.removeFirst()
        return (next, model)
    }

    /// An agent's working folder can be moved or deleted while its chat is open, or have
    /// a link to another place put where it was. The chat's tool session was made for the
    /// folder as it was, and "always allow" was given for that folder. If it is no longer
    /// in place the session is closed, the line above the composer says so and offers the
    /// chooser, and nothing is sent until a folder is chosen. The folder chosen then has
    /// its own permission setting: a grant never moves to wherever a path now leads.
    private func revalidateWorkingFolder() {
        tools.checkFolderInPlace()
    }

    // MARK: Memory warning before loading

    /// The user agreed to load the model: remember that for this run of the app, and carry
    /// on with what the warning interrupted.
    func confirmMemoryPrompt() {
        guard let pending = pendingLoad else { return }
        pendingLoad = nil
        guard environment.preferences.isModelEnabled(pending.warning.model) else {
            pending.abandon()
            return
        }
        environment.memoryConsent.grant(pending.warning.model)
        pending.proceed()
    }

    /// The user declined, or chose another model: nothing is loaded and nothing is sent.
    func cancelMemoryPrompt() {
        guard let pending = pendingLoad else { return }
        pendingLoad = nil
        pending.abandon()
    }

    /// Whether `model` may be loaded without asking: it fits in memory, or the user has
    /// already agreed to load it during this run of the app. Otherwise the warning is
    /// shown, and `proceed` or `abandon` runs once the user has answered.
    private func mayLoad(
        _ model: ModelDescriptor,
        then proceed: @escaping @MainActor () -> Void,
        otherwise abandon: @escaping @MainActor () -> Void = {},
        forQueue: Bool = false
    ) -> Bool {
        guard let warning = memoryQuestion(for: model) else { return true }
        // What is held back was asked here and now, wherever it is let go.
        let asked = origin
        let resume: @MainActor () -> Void = { [weak self] in
            self?.heldOrigin = asked
            proceed()
            self?.heldOrigin = nil
        }
        pendingLoad = PendingLoad(warning: warning, proceed: resume, abandon: abandon, isForQueue: forQueue)
        return false
    }

    /// What the user must be asked before `model` is loaded, if anything: it is a tight
    /// fit for this Mac's memory or too large for it, and they have not agreed yet.
    private func memoryQuestion(for model: ModelDescriptor) -> MemoryWarning? {
        environment.memoryConsent.contains(model.ref) ? nil : picker.memoryWarning(for: model)
    }

    /// Puts a message that was not sent back in the composer, unless something new is
    /// there. A file that is still being read is something new: putting the old files
    /// back would stop the read, and the file would be gone without a word.
    private func restore(_ text: String, _ files: [Attachment]) {
        if draft.isEmpty {
            draft = text
        }
        if attachments.isEmpty, !attachments.isReading {
            attachments.replace(with: files)
        }
    }

    /// Stop the response in progress, whether it is running, loading or waiting for the
    /// model. In an agent chat this stops the whole turn: a running command is killed, and a
    /// call waiting for permission is not carried out. Messages queued behind the turn
    /// stay queued, paused.
    func stop() {
        guard isBusy, !isClosing else { return }
        cancelRequested = true
        tools.loop?.stop()
        let id = chat.id
        stopTask = Task { await environment.inference.cancelGeneration(conversationID: id) }
    }

    /// The app is quitting, now: there is no time left to wait for anything. A command the
    /// chat is running is killed with everything it started, and a call waiting for
    /// permission is not carried out. What an agent's turn had produced was saved as it
    /// arrived. A reply that was still arriving is saved by `shutdown()`, which the app
    /// runs first when it is asked to quit (`AppSession.workBeforeQuitting()`); this is
    /// what is left to do if that did not finish in time.
    func stopForTermination() {
        cancelRequested = true
        tools.loop?.stop()
    }

    /// Throw away the last response and generate another. Also answers a user message that
    /// was left without a response.
    ///
    /// In a tool chat this runs the whole turn again from the last user message: every
    /// response and tool result since then is removed from the conversation. What the tools
    /// did is not undone, so when the turn ran tools the user is asked first.
    func regenerate() {
        guard canInteract, let last = messages.last else { return }
        if isToolChat, last.role != .user, messages[turnStart...].contains(where: { $0.role == .tool }) {
            isConfirmingRerun = true
            return
        }
        rerunTurn()
    }

    /// The user confirmed running a tool turn again.
    func confirmRerun() {
        isConfirmingRerun = false
        rerunTurn()
    }

    func cancelRerun() {
        isConfirmingRerun = false
    }

    private func rerunTurn() {
        guard let last = messages.last, let model = modelForTurn(then: { [weak self] in self?.rerunTurn() }) else {
            return
        }
        runTurn(removingFrom: last.role == .user ? nil : turnStart, using: model)
    }

    /// Try again after an error. A partial response from the failed attempt is replaced.
    ///
    /// In a tool chat only the response that failed is replaced: the steps before it, and
    /// what their tools did, stay, and the turn carries on from there.
    func retry() {
        guard isToolChat else {
            regenerate()
            return
        }
        guard let model = modelForTurn(then: { [weak self] in self?.retry() }) else { return }
        let failed = messages.indices.last { $0 >= turnStart && messages[$0].role == .assistant }
        runTurn(removingFrom: failed.flatMap { messages[$0].status == .interrupted ? $0 : nil }, using: model)
    }

    /// Carry on with a tool turn that ended before the model answered: at the step limit,
    /// after Stop, or in a chat that was reopened. The conversation is sent as it is, with
    /// no new message.
    func continueTurn() {
        guard isToolChat, let model = modelForTurn(then: { [weak self] in self?.continueTurn() }) else { return }
        runTurn(removingFrom: nil, using: model)
    }

    /// The model to run a turn with, when nothing is in the way: the chat is idle, a model
    /// is selected, a tool chat has what it needs, and the model may be loaded. `retry`
    /// runs if the user agrees to load a model that strains this Mac's memory.
    private func modelForTurn(then retry: @escaping @MainActor () -> Void) -> ModelDescriptor? {
        guard canInteract, let model = requireModel(), sessionNotice == nil else { return nil }
        return mayLoad(model, then: retry) ? model : nil
    }

    /// Removes the messages from `start` on, if any, and generates.
    private func runTurn(removingFrom start: Int?, using model: ModelDescriptor) {
        begin {
            if let start {
                let first = self.messages[start].id
                self.messages.removeSubrange(start...)
                await self.persist { try await self.store.removeMessages(startingAt: first) }
            }
            await self.generate(using: model)
        }
    }

    /// Replace the last user message, and everything after it, with `newText`.
    ///
    /// - Parameter attachments: The files the new message has. Left out, it keeps the ones
    ///   the message it replaces had.
    func editAndResend(_ newText: String, attachments: [Attachment]? = nil) {
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            canInteract,
            let index = messages.lastIndex(where: { $0.role == .user }),
            let model = requireModel(), sessionNotice == nil
        else { return }
        let files = attachments ?? messages[index].attachments
        guard !text.isEmpty || !files.isEmpty, !cannotShow(files) else { return }
        guard mayLoad(model, then: { [weak self] in self?.editAndResend(text, attachments: files) }) else { return }
        let targetID = messages[index].id
        cancelEdit()
        begin {
            self.messages.removeSubrange(index...)
            await self.persist { try await self.store.removeMessages(startingAt: targetID) }
            await self.submit(text, attachments: files, using: model)
        }
    }

    // MARK: Editing the last user message

    func beginEdit() {
        guard canInteract, let target = lastUserMessage else { return }
        editingMessageID = target.id
        editDraft = target.content
        editAttachments.replace(with: target.attachments)
    }

    /// Whether the edited message can be sent: it has text or a file, no file is still
    /// being read, and it has no image the selected model cannot be shown.
    var canCommitEdit: Bool {
        let hasContent = !editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !editAttachments.isEmpty
        return canInteract && hasContent && !editAttachments.isReading && !cannotShow(editAttachments.items)
    }

    func commitEdit() {
        guard !editAttachments.isReading else { return }
        editAndResend(editDraft, attachments: editAttachments.items)
    }

    func cancelEdit() {
        editingMessageID = nil
        editDraft = ""
        editAttachments.replace()
    }

    // MARK: Attachments

    // A file is read once, when it is attached, and what is kept is that snapshot: its name
    // and its text, or for an image the copy that was made of it, without the file's
    // metadata (docs/spec/attachments.md). Where the file was is kept nowhere, by this
    // class or anything it calls: not on the message, not in preferences, not in a list of
    // recent files. Until the message is sent the attachments are held by a tray, in
    // memory, in both privacy modes. Afterwards they are part of the message and go where
    // it goes: the database for a persisted chat, the in-memory store for an anonymous one.

    /// Files can be attached whenever the chat is open in a window, also while a response
    /// is streaming.
    var canAttach: Bool { isLoaded && !isClosing && origin == .window }

    /// Where a file that is attached now goes: to the message being edited, if one is, and
    /// otherwise to the composer. While the question about memory is showing, the message
    /// it holds back has been sent as far as its files go, also when that message is an
    /// edit whose editor is still open: a file attached then would be thrown away with the
    /// editor, so it goes to the composer, for the next message.
    var attachmentEditorID: UUID? { pendingLoad == nil ? editingMessageID : nil }

    private var activeTray: AttachmentTray { attachmentEditorID == nil ? attachments : editAttachments }

    /// The attach button: ask the user for files.
    func chooseAttachments() {
        guard canAttach else { return }
        isChoosingAttachments = true
    }

    /// The file chooser finished. A cancelled or failed choice changes nothing. Either way,
    /// where the chooser was is not left in preferences.
    func attachmentsChosen(_ result: Result<[URL], any Error>) {
        environment.preferences.forgetOpenPanelFolder()
        if case .success(let urls) = result {
            attach(urls)
        }
    }

    /// Attach the files at `urls`: chosen in the file chooser, dropped on the window, or
    /// pasted. Each is read now. One that cannot be attached says why in the line above
    /// the composer and adds nothing.
    func attach(_ urls: [URL]) {
        guard canAttach else { return }
        activeTray.add(urls)
    }

    /// Files were dropped on the window. The drag is over, whatever was dropped.
    ///
    /// Which files they are is only known a moment later: a drop is asked for each file's
    /// address and answers on its own time. The files belong to what was being written
    /// when they were dropped, and that message must not leave without them, so the tray
    /// is chosen now and is reading from now (`AttachmentTray.addDropped`): Send is off
    /// until the files have arrived and been read.
    func attachDropped(_ providers: [NSItemProvider]) {
        isDropTargeted = false
        guard canAttach else { return }
        let tray = activeTray
        let before = tray.readTask
        tray.addDropped(providers)
        // The read of what was dropped, for whoever waits for it. A drop with no file in
        // it started none.
        if tray.readTask != before { dropTask = tray.readTask }
    }

    /// Paste was chosen. If files were copied in the Finder they are attached, and the
    /// answer is `true`. So is a picture that is on the pasteboard as data, with no text
    /// beside it (a screenshot): it becomes an image attachment with a generic name.
    /// Anything else on the pasteboard is left for the text field.
    func pasteFiles() -> Bool {
        guard canAttach else { return false }
        let urls = AttachmentTray.fileURLs(on: pasteboard)
        if !urls.isEmpty {
            attach(urls)
            return true
        }
        guard let image = AttachmentTray.imageData(on: pasteboard) else { return false }
        activeTray.addPastedImage(image)
        return true
    }

    // MARK: Other intents

    /// Copy a message's text. For a response this is the answer only; thinking is left out.
    func copy(_ message: MessageViewModel) {
        pasteboard.clearContents()
        pasteboard.setString(message.content, forType: .string)
    }

    func dismissStorageError() {
        storageError = nil
    }

    /// A window or phone has taken over a scheduled chat. A running turn retains its origin.
    func resumeAsUserChat() {
        origin = .window
    }

    /// The app session started, or finished, deleting every saved chat.
    func holdForDeletion(_ isHeld: Bool) {
        guard isHeldForDeletion != isHeld else { return }
        isHeldForDeletion = isHeld
        // A replacement window can load before Delete Everything forgets the default folder.
        if !isHeld { applyStartingSessionType() }
    }

    /// The transcript scrolled, grew, or was resized. Keeps it pinned to the bottom while a
    /// response streams, unless the user has scrolled up.
    func transcriptGeometryChanged(_ metrics: ScrollMetrics) {
        if scrollState.update(metrics) {
            scrollToBottomToken += 1
        }
    }

    // MARK: Closing

    /// The chat is no longer needed: its window is going away or has moved on, its turn
    /// ended with no window showing it, it is being deleted, or the app is quitting.
    ///
    /// The turn is told to stop before this returns: nothing more is sent, and a tool turn
    /// is stopped whole (a running command is killed and a waiting permission prompt is
    /// withdrawn), so nothing runs after the window is gone. The rest takes time and
    /// happens in `closeTask`: the response is cancelled and finishes saving (a persisted
    /// chat keeps the partial text; both modes keep the metrics row), the engine's prompt
    /// cache for this chat is cleared, and an anonymous chat drops the conversation from
    /// memory. Does nothing the second time.
    func close() {
        guard closeTask == nil else { return }
        isClosing = true
        cancelRequested = true
        // A message held back by the memory warning is dropped with the window, and so is
        // whatever was still queued.
        pendingLoad = nil
        queuedMessages = []
        tools.loop?.stop()
        closeTask = Task { await finishClosing() }
    }

    /// Closes the chat and waits until it has closed: after this nothing more is written
    /// for it. Every caller waits for the same closing, also one that `close()` or another
    /// caller started earlier.
    func shutdown() async {
        close()
        await closeTask?.value
    }

    private func finishClosing() async {
        await loadTask?.value
        await environment.inference.cancelGeneration(conversationID: chat.id)
        await generationTask?.value
        await environment.inference.discardConversation(chat.id)
        ticker.cancel()
        tools.close()
        // A file still being read is let go of: a long PDF stops at its next page.
        attachments.cancelReading()
        editAttachments.cancelReading()
        thumbnails.removeAll()
        if isAnonymous {
            await forgetConversation()
        }
        isClosed = true
    }

    private func forgetConversation() async {
        if let first = messages.first {
            try? await store.removeMessages(startingAt: first.id)
        }
        chat = Chat(id: chat.id)
        try? await store.updateChat(chat)
        messages = []
        draft = ""
        attachments.replace()
        cancelEdit()
        generationError = nil
        storageError = nil
        turnNotice = nil
    }

    // MARK: Generation

    private func requireModel() -> ModelDescriptor? {
        let model = selectedModel
        needsModel = model == nil
        return model
    }

    /// Marks the chat busy right away, so a second send cannot slip in, then runs `operation`.
    /// This is the moment the user asked, so it is also where the turn's origin is settled.
    private func begin(_ operation: @escaping @MainActor () async -> Void) {
        phase = .preparing
        generationError = nil
        turnNotice = nil
        cancelRequested = false
        turnOrigin = heldOrigin ?? origin
        generationTask = Task {
            await operation()
            // Queued messages follow one after another. The chat stays busy in between,
            // so nothing else can be sent, and a chat left in the background carries on.
            while let next = await takeNextQueued() {
                phase = .preparing
                // A queued message was asked when it was queued, and where it was then.
                turnOrigin = next.message.origin
                await submit(next.message.text, attachments: next.message.attachments, using: next.model)
            }
            phase = .idle
        }
    }

    private func submit(_ text: String, attachments: [Attachment], using model: ModelDescriptor) async {
        let isFirstMessage = messages.isEmpty
        let message = ChatMessage(role: .user, content: text, createdAt: environment.now(), attachments: attachments)
        messages.append(MessageViewModel(message))
        scrollState.pin()
        scrollToBottomToken += 1

        var updated = chat
        updated.updatedAt = message.createdAt
        updated.modelRef = model.ref
        if privacyMode == .persisted, updated.title.isEmpty {
            // A message that is only files is titled with their names.
            updated.title = Self.title(from: text.isEmpty ? attachments.map(\.fileName).joined(separator: ", ") : text)
        }
        if isFirstMessage, isToolChat, updated.servers == nil {
            // The first message fixes the chat's servers at the ones it started with. From
            // here on a server added in Settings is off in this chat until it is switched on.
            updated.servers = activeServers
        }
        // A store saves nothing before its first message, so the metadata is written again
        // right after it.
        let saveMetadata = isFirstMessage || updated.title != chat.title || updated.modelRef != chat.modelRef
        chat = updated
        // A scheduled run's model was chosen for the task, some time ago: it is not what
        // the user's next chat should start with.
        if turnOrigin != .scheduledTask { environment.preferences.lastModel = model.ref }

        await persist {
            try await self.store.append(message)
            if saveMetadata {
                // The chat as it is now: a setting changed while the message was being
                // saved must not be written over.
                try await self.store.updateChat(self.chat)
            }
        }
        await generate(using: model)
    }

    private func generate(using model: ModelDescriptor) async {
        let (systemPrompt, settings) = await requestSettings(for: model)
        var history = await contextHistory()
        if tools.loop != nil {
            // A tool chat's turn uses the chat's servers as they are now, so a change made
            // since the last turn applies to this one. Handing them to the session waits
            // for the session, which is why it is done here, before the check below.
            await tools.beginTurn(servers: usableServerIDs, skills: environment.preferences.skillChoice)
        }
        // Stopped, or the window closed, before the request went out: do not send it.
        // Nothing waits between this check and the request (a tool turn's included: the
        // loop takes the turn at once), so a stop from here on finds it. A stop that came
        // before this check would not: the loop stops the turns it has, and this one it
        // would not have had yet.
        guard !cancelRequested else {
            // A tool turn that never began is a stopped turn all the same, with Continue.
            if isToolChat { turnNotice = .stopped }
            return
        }
        if !systemPrompt.isEmpty {
            // The chat's id doubles as the system message's id, so it is stable across turns.
            let system = ChatMessage(id: chat.id, role: .system, content: systemPrompt, createdAt: chat.createdAt)
            history.insert(system, at: 0)
        }
        let request = GenerationRequest(
            conversationID: chat.id,
            messages: history,
            settings: settings,
            allowsOversizedModel: environment.memoryConsent.contains(model.ref),
            origin: turnOrigin
        )

        buffer = StreamBuffer()
        streaming = nil
        runFinished = false
        interruptedResponse = nil
        if let loop = tools.loop {
            // A tool chat: the loop asks the model, runs the tools it calls and asks again.
            // The step limit and the tools left on are read now, so a change in
            // Settings > Agent applies from this turn. The chat's servers were handed over
            // before the stop check above.
            tools.turnStarted()
            let stepLimit = environment.preferences.stepLimit(for: chat.sessionType)
            let enabledTools = environment.preferences.enabledTools
            let turn = loop.run(
                request,
                using: model,
                stepLimit: stepLimit,
                tools: enabledTools,
                imageModel: imageModel,
                videoModel: videoModel
            )
            for await event in turn {
                await handle(event, model: model)
            }
            return
        }
        for await event in environment.inference.generate(request, using: model) {
            await handle(event, model: model)
        }
        if !runFinished {
            // The service promises a terminal event. If the stream just stops, treat it as a failure.
            await fail(.generationFailed(detail: "the response ended early"), metrics: nil, model: model)
        }
    }

    // MARK: A tool turn

    // The tool loop hands over every message of the turn finished and in order
    // (`ToolLoopEvent`). Each is appended to the store as it arrives, so quitting in the
    // middle of a run loses nothing that was already produced. Each response is one
    // `generations` row, recorded exactly as a plain chat's is.

    private func handle(_ event: ToolLoopEvent, model: ModelDescriptor) async {
        switch event {
        case .startingServers(let names):
            phase = .startingServers(names)
        case .serversUnavailable(let problems):
            tools.serversUnavailable(problems)
        case .queued:
            phase = .waitingForModel
        case .loading(let progress):
            phase = .loadingModel(min(max(progress, 0), 1))
        case .contextTrimmed(let firstIncludedMessageID):
            await markContextStart(firstIncludedMessageID)
        case .responseStarted(_, let messageID):
            beginResponse(id: messageID, by: model)
        case .reading(let fraction):
            noteReading(fraction)
        case .thinking(let chunk):
            buffer.appendThinking(chunk)
            scheduleFlush()
        case .text(let chunk):
            buffer.appendText(chunk)
            scheduleFlush()
        case .progress(let progress):
            noteSpeed(progress)
        case .toolCallDraft(let call, let index, let isComplete):
            // The call's row is shown from the moment the model starts it, and fills in
            // as the model writes it, with the text it streams beside.
            buffer.noteCall(call, at: index, isComplete: isComplete)
            scheduleFlush()
        case .responseFinished(let message, let metrics):
            await finishStep(message, metrics: metrics, model: model)
        case .toolStarted(let call):
            lastResponse?.toolCall(awaiting: call.id)?.markRunning()
        case .permissionRequested(let request):
            lastResponse?.toolCall(awaiting: request.callID)?.markAwaitingPermission()
            tools.permissionRequested(request)
            // The prompt must not be missed: bring it into view wherever the transcript was.
            scrollState.pin()
            scrollToBottomToken += 1
        case .toolProgress(let callID, let progress):
            lastResponse?.toolCall(awaiting: callID)?.note(progress)
        case .toolVideoProgress(let callID, let progress):
            lastResponse?.toolCall(awaiting: callID)?.note(video: progress)
        case .toolFinished(let message, let run):
            await finishTool(message, run: run)
        case .ended(let ending):
            endTurn(ending)
        }
    }

    /// A response of the turn is over: it becomes a message, is measured and is saved.
    private func finishStep(_ finished: ChatMessage?, metrics: GenerationMetrics?, model: ModelDescriptor) async {
        // The row `responseStarted` made. What has not reached the screen yet is in the
        // finished message, so the buffer is dropped, not flushed.
        let row = streaming
        streaming = nil
        ticker.cancel()
        buffer = StreamBuffer()
        showResponse()
        phase = .runningTools
        if let finished {
            row?.complete(as: finished)
        } else if row != nil {
            // Stopped, or failed, before the model produced anything: leave no empty response.
            messages.removeLast()
        }

        var generationID: UUID?
        if let metrics {
            generationID = await record(metrics, model: model)
        }
        if let finished, let row {
            row.generationID = generationID
            if finished.status == .interrupted { interruptedResponse = row }
            await save(row)
        }
    }

    /// A tool call has its result. The tool message joins the conversation; what the user
    /// sees is the call's row.
    ///
    /// The call is also recorded for analytics, as one `tool_runs` row: what kind of tool,
    /// how it ended and how long it ran (`ToolRun`). That is all the row has, in either
    /// privacy mode; the tool's arguments and output go to the chat's store and nowhere else.
    private func finishTool(_ message: ChatMessage, run: ToolRun) async {
        let row = MessageViewModel(message)
        if let result = message.toolResult {
            lastResponse?.toolCall(awaiting: result.callID)?.finish(with: result)
            tools.callFinished(result.callID)
        }
        messages.append(row)
        await save(row)
        await record(run)
        // The call may have changed a file, or "always allow" may have been given with it.
        await tools.refresh()
    }

    private func endTurn(_ ending: ToolLoopEnding) {
        tools.turnEnded()
        lastResponse?.toolCalls.forEach { $0.abandon() }
        switch ending {
        case .answered:
            break
        case .stepLimitReached(let steps):
            turnNotice = .stepLimit(steps)
        case .malformedCallLimitReached(let calls):
            turnNotice = .malformedCalls(calls)
        case .stopped:
            turnNotice = .stopped
        case .failed(let error):
            // A response that failed part-way carries the error itself. One that left
            // nothing behind (the model could not be loaded, say) is shown on its own.
            if interruptedResponse == nil {
                generationError = explanation(of: error)
            }
        }
    }

    /// The user's decision on the permission request that is waiting.
    func answerPermission(_ decision: PermissionDecision) {
        guard let request = tools.pendingRequest else { return }
        if decision != .deny {
            lastResponse?.toolCall(awaiting: request.callID)?.markRunning()
        }
        tools.answer(decision)
    }

    private func handle(_ event: GenerationEvent, model: ModelDescriptor) async {
        guard !runFinished else { return }
        switch event {
        case .queued:
            phase = .waitingForModel
        case .loading(let progress):
            phase = .loadingModel(min(max(progress, 0), 1))
        case .contextTrimmed(let firstIncludedMessageID):
            await markContextStart(firstIncludedMessageID)
        case .started:
            beginResponse(by: model)
        case .reading(let fraction):
            noteReading(fraction)
        case .thinking(let chunk):
            beginResponse(by: model)
            buffer.appendThinking(chunk)
            scheduleFlush()
        case .text(let chunk):
            beginResponse(by: model)
            buffer.appendText(chunk)
            scheduleFlush()
        case .progress(let progress):
            noteSpeed(progress)
        case .toolCall, .toolCallDraft, .rejectedToolCall:
            // A plain chat offers the model no tools, so there is nothing to run a call
            // with. If a model writes one anyway it is neither run nor shown; the response
            // carries on. Tool sessions are driven by `AgentTools.ToolLoop`, not from here.
            break
        case .finished(let metrics):
            await finish(metrics, model: model)
        case .failed(let error, let metrics):
            await fail(error, metrics: metrics, model: model)
        }
        if cancelRequested, !runFinished {
            // Stop was pressed, or the window closed, while this response was getting under
            // way: make sure the service has heard the cancellation.
            await environment.inference.cancelGeneration(conversationID: chat.id)
        }
    }

    /// The messages the model is still shown: all of them, or, once the conversation has
    /// been trimmed to fit the context window, the marked message and everything after it.
    /// The earlier ones stay in the transcript and the store.
    private func contextHistory() async -> [ChatMessage] {
        let all = messages.map(\.snapshot)
        let start = ContextMarker.resolve(chat.contextStartMessageID, in: all)
        if start != chat.contextStartMessageID {
            // The marked message was edited away. The marker moves with the context.
            await markContextStart(start)
        }
        return ContextMarker.history(from: start, in: all)
    }

    /// Records where the model's view of the conversation now begins. A persisted chat
    /// saves it, so the marker is still there after a relaunch; an anonymous chat's store
    /// keeps it in memory.
    private func markContextStart(_ messageID: UUID?) async {
        meterMemory.conversationTrimmed(messages.lazy.map(\.id))
        chat.contextStartMessageID = messageID
        let chat = chat
        await persist { try await self.store.updateChat(chat) }
    }

    /// - Parameters:
    ///   - id: The id the finished message will have, when the tool loop has already
    ///     chosen it.
    ///   - model: The model that is answering: the one the turn began with, which need
    ///     not be the one selected now. The context meter is told, because the counts the
    ///     response ends with are that model's and exact for no other.
    private func beginResponse(id: UUID = UUID(), by model: ModelDescriptor) {
        guard streaming == nil else { return }
        let message = MessageViewModel(
            ChatMessage(id: id, role: .assistant, content: "", createdAt: environment.now()),
            isStreaming: true
        )
        streaming = message
        messages.append(message)
        unshownResponseID = message.id
        meterMemory.responseBegan(message.id, by: model.ref)
        phase = .reading(nil)
    }

    /// How much of the prompt the model has read. A bar starts only once part of it has
    /// been read: a short prompt is read in one go, and a bar full at once would only flash.
    private func noteReading(_ fraction: Double) {
        guard case .reading(let shown) = phase, shown != nil || fraction < 1 else { return }
        phase = .reading(fraction)
    }

    /// The live speed, and how many tokens the response has so far, for the context meter.
    /// Once there is a speed to show, the response has something to show.
    private func noteSpeed(_ progress: GenerationProgress) {
        streaming?.liveTokensPerSecond = progress.tokensPerSecond
        streaming?.liveOutputTokens = progress.outputTokens
        if progress.tokensPerSecond != nil { showResponse() }
    }

    /// The response in progress has something to show, or has ended: it takes its place in
    /// the transcript, and the footer's line about reading the prompt goes.
    private func showResponse() {
        if unshownResponseID != nil { unshownResponseID = nil }
        if case .reading = phase { phase = .generating }
    }

    /// Streamed chunks only reach observable state here, at most once per display frame.
    private func scheduleFlush() {
        ticker.schedule { [weak self] in self?.flush() }
    }

    private func flush() {
        guard let pending = buffer.drain(), let streaming else { return }
        if !pending.text.isEmpty {
            streaming.content += pending.text
        }
        if !pending.thinking.isEmpty {
            streaming.thinking += pending.thinking
        }
        for (index, written) in pending.orderedCalls {
            streaming.showCall(written.call, at: index, isComplete: written.isComplete)
        }
        // A response that so far is only a call being written has something to show too.
        if streaming.hasOutput || !streaming.toolCalls.isEmpty { showResponse() }
    }

    /// Applies whatever is still buffered and takes the response out of its streaming state.
    private func endResponse() -> MessageViewModel? {
        runFinished = true
        ticker.cancel()
        flush()
        showResponse()
        streaming?.isStreaming = false
        streaming?.liveTokensPerSecond = nil
        streaming?.liveOutputTokens = nil
        defer { streaming = nil }
        return streaming
    }

    private func finish(_ metrics: GenerationMetrics, model: ModelDescriptor) async {
        // No response row means the generation never started (it was cancelled while queued
        // or loading): there is nothing to record and nothing to show.
        guard let message = endResponse() else { return }
        let status = Self.status(for: metrics.stopReason)
        // Stopped before the model produced anything: leave no empty response behind.
        let isDiscarded = status == .cancelled && !message.hasOutput
        if isDiscarded {
            messages.removeLast()
        } else {
            message.status = status
            message.metrics = metrics
        }

        let generationID = await record(metrics, model: model)
        if !isDiscarded {
            message.generationID = generationID
            await save(message)
        }
    }

    private func fail(_ error: InferenceError, metrics: GenerationMetrics?, model: ModelDescriptor) async {
        let message = endResponse()
        let partial = message.flatMap { $0.hasOutput ? $0 : nil }
        if let partial {
            partial.status = .interrupted
            partial.errorDescription = error.userMessage
            partial.metrics = metrics
        } else {
            // Nothing was produced: show the error on its own, with no empty response.
            if message != nil {
                messages.removeLast()
            }
            generationError = explanation(of: error)
        }

        var generationID: UUID?
        if let metrics {
            generationID = await record(metrics, model: model)
        }
        if let partial {
            partial.generationID = generationID
            await save(partial)
        }
    }

    /// What to say about a failure that left no response behind. A message that does not fit
    /// the context window says so in terms of what the user sent: when files are attached,
    /// they are what took the room, and removing one is the way out.
    private func explanation(of error: InferenceError) -> String {
        guard case .promptTooLong(let promptTokens, let limit) = error,
            lastUserMessage?.attachments.isEmpty == false
        else { return error.userMessage }
        return Self.attachmentsTooLong(promptTokens: promptTokens, limit: limit)
    }

    static func attachmentsTooLong(promptTokens: Int, limit: Int) -> String {
        "This message and its attachments are too long for the model's context window: together they take "
            + "\(promptTokens) tokens and there is room for \(limit). Edit the message to remove an attachment, "
            + "or choose a model with a larger context window."
    }

    /// Writes the metrics row. Returns its id, or `nil` if it could not be written.
    private func record(_ metrics: GenerationMetrics, model: ModelDescriptor) async -> UUID? {
        let record = GenerationRecord(
            id: UUID(),
            createdAt: environment.now(),
            modelRef: model.ref.analyticsKey,
            engineVersion: environment.inference.engineVersion,
            quantization: model.quantizationLabel,
            anonymous: isAnonymous,
            metrics: metrics,
            appVersion: environment.appVersion
        )
        do {
            try await environment.metricsRecorder.record(record)
        } catch {
            storageError = Self.metricsFailure
            return nil
        }
        await picker.reloadSpeeds()
        return record.id
    }

    /// Writes a tool call's row. A failure says so in the banner, like a response's.
    private func record(_ run: ToolRun) async {
        let record = ToolRunRecord(
            id: UUID(),
            createdAt: environment.now(),
            run: run,
            anonymous: isAnonymous,
            appVersion: environment.appVersion
        )
        do {
            try await environment.metricsRecorder.record(record)
        } catch {
            storageError = Self.toolMetricsFailure
        }
    }

    private func save(_ message: MessageViewModel) async {
        chat.updatedAt = environment.now()
        let snapshot = message.storedSnapshot
        await persist { try await self.store.append(snapshot) }
    }

    /// Runs a store operation. A failure becomes the banner; it is never logged, because a
    /// store error could quote what it was asked to write.
    private func persist(_ operation: @MainActor () async throws -> Void) async {
        do {
            try await operation()
        } catch {
            storageError = Self.saveFailure
        }
    }

    // MARK: Pure helpers

    static func status(for reason: StopReason) -> MessageStatus {
        switch reason {
        case .end, .maxTokens: .complete
        case .cancelled: .cancelled
        case .error: .interrupted
        }
    }

    /// A chat title from its first message: the first line, whitespace collapsed, truncated.
    static func title(from text: String) -> String {
        let firstLine =
            text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline).first ?? ""
        let collapsed = firstLine.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > titleLimit else { return collapsed }
        return collapsed.prefix(titleLimit).trimmingCharacters(in: .whitespaces) + "…"
    }
}
