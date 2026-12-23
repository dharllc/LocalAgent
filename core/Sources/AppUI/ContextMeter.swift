import AppCore
import Foundation
import Inference
import Observation

/// How much of the model's context window a chat is using: the meter under the composer.
/// See docs/spec/ui.md, "Context meter".
///
/// **The model counts, wherever that costs nothing.** The size of the context after a
/// response is exact: that response's prompt tokens plus its output tokens, both reported by
/// the engine with the response's metrics. A response being written is counted by the
/// engine as it goes (`MessageViewModel.liveOutputTokens`). What has been added since (what
/// is typed and attached in the composer, a message the model has not answered, a tool's
/// result) is counted once typing pauses, when the chat's model is in memory and nothing
/// else is using it: the chat has the model count the prompt the next message would be sent
/// with (`ChatViewModel.countContext()`) and keeps that count, with what it was of, in
/// `ContextMeterMemory`. Whatever no count covers is estimated at one token for every four
/// bytes of UTF-8, the rule an attachment's chip uses, and the total is then shown as an
/// estimate.
///
/// Reading the meter costs nothing: it runs no tokenizer and asks the engine nothing.
/// Nothing about it is stored, in either privacy mode. It is computed from what the chat
/// already holds in memory.
struct ContextMeter: Hashable, Sendable {
    /// One message still in the model's context, as the meter reads it.
    struct Entry: Hashable, Sendable {
        var id: UUID
        /// The engine's own counts, when this is a response it reported them for.
        var counted: Counted?
        /// Roughly how many tokens the message adds to a prompt. Used when `counted` cannot be.
        var estimatedTokens: Int
        /// How many images the message carries. They are in no estimate.
        var images: Int
        /// Whether this is the response being written.
        var isStreaming: Bool
        /// For the response being written: how many tokens the engine has generated for it
        /// so far, when it has said. Counted, and used instead of `estimatedTokens`.
        var generatedTokens: Int?

        init(
            id: UUID,
            counted: Counted?,
            estimatedTokens: Int,
            images: Int = 0,
            isStreaming: Bool = false,
            generatedTokens: Int? = nil
        ) {
            self.id = id
            self.counted = counted
            self.estimatedTokens = estimatedTokens
            self.images = images
            self.isStreaming = isStreaming
            self.generatedTokens = generatedTokens
        }

        /// - Parameters:
        ///   - isStreaming: Whether the message is a response that is still arriving, in
        ///     which case its thinking is in the context too.
        ///   - generatedTokens: For such a response, the engine's count of it so far.
        init(_ message: ChatMessage, isStreaming: Bool = false, generatedTokens: Int? = nil) {
            self.init(
                id: message.id,
                counted: Counted(message),
                estimatedTokens: ContextMeter.estimatedTokens(of: message, isStreaming: isStreaming),
                images: message.promptImages.count,
                isStreaming: isStreaming,
                generatedTokens: generatedTokens
            )
        }
    }

    /// The model's count of a prompt still to be answered, made by the model selected now
    /// and holding for what the chat holds now (`ContextMeterMemory`).
    struct Prompt: Hashable, Sendable {
        var tokens: Int
        /// Whether what is typed and attached in the composer is in it: it is in the prompt
        /// the next message would be sent with, and not in the prompt of a response under
        /// way, which was sent without it.
        var includesComposer: Bool
    }

    /// The response being written, as far as it has got.
    struct Response: Hashable, Sendable {
        var tokens: Int
        /// Whether `tokens` is the engine's count, or an estimate from the text so far.
        var isCounted: Bool
    }

    /// What the engine counted for one response: the whole prompt it answered, and the
    /// response. Together they are the size of the context when that response ended.
    struct Counted: Hashable, Sendable {
        var promptTokens: Int
        /// Of `promptTokens`, how many were taken from the prompt cache.
        var promptTokensCached: Int
        var outputTokens: Int

        var tokens: Int { promptTokens + outputTokens }

        init(promptTokens: Int, promptTokensCached: Int, outputTokens: Int) {
            self.promptTokens = promptTokens
            self.promptTokensCached = promptTokensCached
            self.outputTokens = outputTokens
        }

        /// `nil` for anything but a response whose prompt the engine counted. A response
        /// that was stopped, or that failed, has no prompt count and cannot be measured from.
        init?(_ message: ChatMessage) {
            self.init(role: message.role, metrics: message.metrics)
        }

        init?(role: MessageRole, metrics: GenerationMetrics?) {
            guard role == .assistant, let metrics, metrics.promptTokens > 0 else { return nil }
            self.init(
                promptTokens: metrics.promptTokens,
                promptTokensCached: metrics.promptTokensCached,
                outputTokens: metrics.outputTokens
            )
        }
    }

    /// Which responses' counts still say what the context holds. Ids, and for a response
    /// the model that answered it.
    ///
    /// A count stops being exact in two ways. When the conversation is trimmed to fit the
    /// window, every count made before then includes messages that are no longer sent, so
    /// those are not used at all. When another model is selected, the counts made so far
    /// are another tokenizer's: they still give the size roughly, and are shown as an
    /// estimate.
    ///
    /// A response is put down to the model that answered it when it begins, because the
    /// selected model can change before it ends, or before it has begun: while it waits
    /// for the model, or between the steps of a tool turn. Its count is then another
    /// tokenizer's from the start.
    ///
    /// A chat that was just opened has nothing here, so its stored responses are taken to
    /// be counted by the chat's model after its last trim. That is wrong only for a chat
    /// that was closed between a trim, or a change of model, and the next response.
    struct Basis: Hashable, Sendable {
        private(set) var countedBeforeTrim: Set<UUID> = []
        private(set) var countedBy: [UUID: ModelRef] = [:]

        /// The conversation was trimmed while it held these messages.
        mutating func trimmed(_ ids: some Sequence<UUID>) {
            countedBeforeTrim.formUnion(ids)
        }

        /// A response by `model` has begun. Its counts will be that model's, whatever is
        /// selected by the time it ends: a turn keeps the model it began with, also when
        /// its response was still waiting for the model, or is a later step of a tool
        /// turn, when another model was selected.
        mutating func responseBegan(_ id: UUID, by model: ModelRef) {
            countedBy[id] = model
        }

        /// Another model was selected while the conversation held these messages. The ones
        /// not already put down to a model were counted by `old`.
        mutating func modelChanged(from old: ModelRef?, to new: ModelRef, _ ids: some Sequence<UUID>) {
            guard let old, old != new else { return }
            for id in ids where countedBy[id] == nil {
                countedBy[id] = old
            }
        }

        /// Whether the count of this response still describes what is sent to the model.
        func isCurrent(_ id: UUID) -> Bool {
            !countedBeforeTrim.contains(id)
        }

        /// Whether this response was counted by `model`.
        func wasCounted(_ id: UUID, by model: ModelRef) -> Bool {
            countedBy[id].map { $0 == model } ?? true
        }
    }

    /// How close the conversation is to the window.
    enum Level: Hashable, Sendable {
        case normal
        /// From `warningShare` of the window.
        case warning
        /// From `criticalShare` of the window.
        case critical
    }

    /// The meter turns to its warning colour at three quarters of the window. That is the
    /// earliest a conversation can be trimmed: the room kept for the response is never more
    /// than a quarter of the window (docs/spec/inference.md, "Context overflow").
    static let warningShare = 0.75
    /// And to its strongest colour at nine tenths.
    static let criticalShare = 0.9
    /// The estimate: one token for every this many bytes of UTF-8, rounded up.
    static let bytesPerToken = 4
    /// How long what the next prompt would hold must stay the same before the model is
    /// asked to count it: a pause in typing, not every key.
    static let countDelay = Duration.milliseconds(300)

    static let countedNote =
        "The last prompt and response were counted by the model. The prompt's count includes the system prompt "
        + "and any tool definitions."
    static let otherModelNote =
        "The last prompt and response were counted by the model that answered. The model selected now counts "
        + "differently, so the total is an estimate until it has counted."
    static let uncountedNote = "Nothing here has been counted by the model yet, so the total is an estimate."
    static let nextPromptNote =
        "The model counted the prompt the next message would be sent with: the system prompt, any tool definitions, "
        + "the conversation and what is in the composer."
    static let shorterNote =
        "That is less than the last prompt and response together: the model's chat template leaves part of "
        + "earlier answers out, such as what the model thought before them."
    static let answeringNote = "The model counted this prompt before it was sent."
    static let responseNote = "The response is counted as it is written."
    static let toolsNote = "Tool definitions are not in the estimate. They are counted with the next response."
    static let estimateNote = "Estimates take one token for every four bytes of text."
    static let countingNote =
        "When typing pauses, the model counts the next prompt, if it is in memory and nothing else is using it."
    static let imagesNote =
        "Images are not in the estimate. What an image takes depends on the model, which counts it with the rest."
    static let limitNote =
        "When a conversation outgrows the window, its oldest messages are left out of what the model is sent."

    /// The context window in effect, or `nil` when neither the model nor the settings
    /// state one. There is then nothing to measure against, and only the count is shown.
    let window: Int?
    /// The last response whose counts still hold, if any.
    let counted: Counted?
    /// Whether `counted` was counted by the model that is selected now.
    let isCountedBySelectedModel: Bool
    /// The model's count of the prompt still to be answered, when one holds for what the
    /// chat holds now. With it, the messages, and while no response is being written the
    /// composer, are in no estimate, and `counted` is not what is used.
    let prompt: Prompt?
    /// The response being written, if one is.
    let response: Response?
    /// Estimated tokens of what is in the conversation and in no count: the messages after
    /// `counted`, or, with no such response, every message the model is still sent and the
    /// system prompt. Not the response being written, and nothing when `prompt` holds.
    let conversationEstimate: Int
    /// Estimated tokens of what is typed and attached in the composer, when no count has it.
    let composerEstimate: Int
    /// Whether the chat offers tools whose definitions no count has had yet.
    let omitsToolDefinitions: Bool
    /// How many images the selected model will be shown that no count has had yet: the ones
    /// attached in the composer, and the ones on messages after `counted`. What they take
    /// is in no estimate, so with any the total is short by an unknown amount. Always 0 for
    /// a model that does not take images, which is not sent them.
    let uncountedImages: Int
    /// Whether the chat would have the model count the next prompt once typing pauses: no
    /// response is under way, and the tools of the next turn are known. For what the
    /// breakdown says only.
    let canCount: Bool

    /// - Parameters:
    ///   - entries: The transcript, newest message first. It is read only as far back as
    ///     the last response that can be measured from, or the start of the context.
    ///   - contextStart: The first message still sent to the model, once the conversation
    ///     has been trimmed. Nothing before it is counted.
    ///   - basis: Which responses' counts still hold.
    ///   - systemPrompt: The system prompt in effect. Estimated only until it is counted.
    ///   - draft: What is typed in the composer.
    ///   - pendingAttachmentTokens: The estimates of the files attached in the composer
    ///     (`Attachment.approximateTokenCount`), added up.
    ///   - pendingImages: How many of those files are images.
    ///   - offersTools: Whether the chat is a tool chat.
    ///   - prompt: The model's count of the prompt still to be answered, when one holds.
    ///   - canCount: Whether the next prompt would be counted once typing pauses.
    ///   - model: The selected model.
    ///   - settings: The settings in effect, for the context window.
    init(
        newestFirst entries: some Sequence<Entry>,
        contextStart: UUID? = nil,
        basis: Basis = Basis(),
        systemPrompt: String = "",
        draft: String = "",
        pendingAttachmentTokens: Int = 0,
        pendingImages: Int = 0,
        offersTools: Bool = false,
        prompt: Prompt? = nil,
        canCount: Bool = false,
        model: ModelDescriptor,
        settings: GenerationSettings
    ) {
        var counted: Counted?
        var countedID: UUID?
        var estimate = 0
        var images = 0
        var response: Response?
        for entry in entries {
            if let known = entry.counted, basis.isCurrent(entry.id) {
                counted = known
                countedID = entry.id
                break
            }
            if entry.isStreaming {
                let generated = entry.generatedTokens
                response = Response(tokens: generated ?? entry.estimatedTokens, isCounted: generated != nil)
            } else {
                estimate += entry.estimatedTokens
                images += entry.images
            }
            if entry.id == contextStart { break }
        }
        if counted == nil {
            estimate += Self.estimatedTokens(forBytes: systemPrompt.utf8.count)
        }
        window = ContextWindow.inEffect(settings: settings, modelContextLength: model.contextLength)
        self.counted = counted
        isCountedBySelectedModel = countedID.map { basis.wasCounted($0, by: model.ref) } ?? true
        self.prompt = prompt
        self.response = response
        let typed = draft.allSatisfy(\.isWhitespace) ? 0 : draft.utf8.count
        let composer = Self.estimatedTokens(forBytes: typed) + pendingAttachmentTokens
        // A count of the prompt has every message in it, and the composer too while no
        // response is being written.
        let composerCounted = prompt?.includesComposer == true
        conversationEstimate = prompt == nil ? estimate : 0
        composerEstimate = composerCounted ? 0 : composer
        let uncounted = (prompt == nil ? images : 0) + (composerCounted ? 0 : pendingImages)
        omitsToolDefinitions = offersTools && counted == nil && prompt == nil
        uncountedImages = model.supportsImages ? uncounted : 0
        self.canCount = canCount
    }

    // MARK: Estimating

    /// One token for every four bytes, rounded up: the rule of `Attachment.approximateTokenCount`.
    static func estimatedTokens(forBytes bytes: Int) -> Int {
        (bytes + bytesPerToken - 1) / bytesPerToken
    }

    /// Roughly what a message adds to a prompt: its text, each attached file as its chip
    /// estimates it, a tool result's text, and the tool calls it made by their names and
    /// arguments. An image adds nothing here: what it costs is only known once a model has
    /// counted it. Thinking counts only while the response is streaming; afterwards a
    /// conversation rebuilt from the app's history carries the answers alone.
    static func estimatedTokens(of message: ChatMessage, isStreaming: Bool = false) -> Int {
        var bytes = (message.toolResult?.content ?? message.content).utf8.count
        if isStreaming {
            bytes += message.thinking.utf8.count
        }
        for call in message.toolCalls {
            bytes += call.name.utf8.count + JSONValue.object(call.arguments).jsonString().utf8.count
        }
        return message.attachments.reduce(estimatedTokens(forBytes: bytes)) { $0 + $1.approximateTokenCount }
    }

    // MARK: What is shown

    /// Tokens in use: what was counted, and what is estimated on top of it.
    var used: Int {
        (prompt?.tokens ?? counted?.tokens ?? 0) + (response?.tokens ?? 0) + conversationEstimate + composerEstimate
    }

    /// Whether the response being written is shown as an estimate from its text: the engine
    /// has not said how many tokens it has written yet, and there is text.
    private var isResponseEstimated: Bool {
        guard let response else { return false }
        return !response.isCounted && response.tokens > 0
    }

    /// Whether `used` is anything but counts made by the selected model.
    var isEstimate: Bool {
        if conversationEstimate + composerEstimate > 0 || uncountedImages > 0 || isResponseEstimated { return true }
        return prompt == nil && !isCountedBySelectedModel
    }

    /// How full the bar is, from 0 to 1. `nil` when there is no window to fill.
    var fraction: Double? {
        window.map { min(1, Double(used) / Double($0)) }
    }

    var level: Level {
        guard let window else { return .normal }
        let share = Double(used) / Double(window)
        if share >= Self.criticalShare { return .critical }
        return share >= Self.warningShare ? .warning : .normal
    }

    /// `12,340 of 262,144`, or `about 14,100 of 262,144` when any part is estimated. With
    /// no window, `12,340 tokens`.
    func label(locale: Locale) -> String {
        let formatter = StatsFormatter(locale: locale)
        guard let window else { return approximately(formatter.tokens(used)) }
        return approximately("\(formatter.integer(used)) of \(formatter.integer(window))")
    }

    /// What is known of the breakdown, for the popover: the model's count of the prompt
    /// still to be answered, or else the last prompt, how much of it came from the prompt
    /// cache and the last response; then what is estimated, the response being written,
    /// and the window.
    func rows(locale: Locale) -> [StatsRow] {
        let formatter = StatsFormatter(locale: locale)
        var rows: [StatsRow] = []
        if let prompt {
            let label = prompt.includesComposer ? "Next prompt" : "Prompt being answered"
            rows.append(StatsRow(label: label, value: formatter.tokens(prompt.tokens)))
        } else if let counted {
            rows.append(StatsRow(label: "Last prompt", value: formatter.tokens(counted.promptTokens)))
            rows.append(StatsRow(label: "From the prompt cache", value: formatter.tokens(counted.promptTokensCached)))
            rows.append(StatsRow(label: "Last response", value: formatter.tokens(counted.outputTokens)))
        }
        if conversationEstimate > 0 {
            let label = counted == nil ? "Conversation" : "Added since"
            rows.append(StatsRow(label: label, value: "about " + formatter.tokens(conversationEstimate)))
        }
        if let response {
            let tokens = formatter.tokens(response.tokens)
            rows.append(StatsRow(label: "Response so far", value: isResponseEstimated ? "about " + tokens : tokens))
        }
        if composerEstimate > 0 {
            rows.append(StatsRow(label: "In the composer", value: "about " + formatter.tokens(composerEstimate)))
        }
        if uncountedImages > 0 {
            rows.append(StatsRow(label: "Images not counted yet", value: formatter.integer(uncountedImages)))
        }
        rows.append(StatsRow(label: "In use", value: approximately(formatter.tokens(used))))
        if let window {
            rows.append(StatsRow(label: "Context window", value: formatter.tokens(window)))
            rows.append(StatsRow(label: "Left", value: approximately(formatter.tokens(max(0, window - used)))))
        }
        return rows
    }

    /// What is said under the breakdown: where the numbers come from, when what is
    /// estimated will be counted, and, near the limit, what happens there.
    var notes: [String] {
        var notes: [String] = []
        if let prompt {
            if !prompt.includesComposer {
                notes.append(Self.answeringNote)
            } else {
                notes.append(Self.nextPromptNote)
                if let counted, isCountedBySelectedModel, prompt.tokens < counted.tokens {
                    notes.append(Self.shorterNote)
                }
            }
        } else if counted == nil {
            notes.append(Self.uncountedNote)
            if omitsToolDefinitions { notes.append(Self.toolsNote) }
        } else {
            notes.append(isCountedBySelectedModel ? Self.countedNote : Self.otherModelNote)
        }
        if response?.isCounted == true { notes.append(Self.responseNote) }
        let estimatesText = conversationEstimate + composerEstimate > 0
        if estimatesText || isResponseEstimated { notes.append(Self.estimateNote) }
        if canCount, estimatesText || uncountedImages > 0 { notes.append(Self.countingNote) }
        if uncountedImages > 0 { notes.append(Self.imagesNote) }
        if level != .normal { notes.append(Self.limitNote) }
        return notes
    }

    /// The breakdown as lines of text, for the tooltip and for VoiceOver.
    func help(locale: Locale) -> String {
        (rows(locale: locale).map { "\($0.label): \($0.value)" } + notes).joined(separator: "\n")
    }

    private func approximately(_ text: String) -> String {
        isEstimate ? "about " + text : text
    }
}

/// What a count of a prompt was of, as the context meter tells one prompt from another:
/// the model that counted, what decides the system prompt and the tools, and each message
/// as a fingerprint. Numbers and a model's name only: nothing of what was said.
struct ContextCountKey: Hashable, Sendable {
    var model: ModelRef
    /// The system prompt and, in an agent chat, what decides the tools offered.
    var setup: Int
    /// One fingerprint per message of the prompt, in order: the messages still sent, then
    /// the composer's as the message `send()` would make of it.
    var messages: [Int]

    /// Tells a message apart by what it adds to a prompt: its role, its text, the files
    /// attached to it, the calls it made and the result it carries. Not by its id, so that
    /// the composer's message, counted before it is sent, is the message that is sent; and
    /// not by what changes nothing in a prompt, such as a picture being hidden. Only
    /// compared within one run of the app.
    static func fingerprint(_ message: ChatMessage) -> Int {
        var hasher = Hasher()
        hasher.combine(message.role)
        hasher.combine(message.content)
        hasher.combine(message.toolCalls)
        hasher.combine(message.toolResult?.callID)
        hasher.combine(message.toolResult?.content)
        hasher.combine(message.attachments.map(\.id))
        return hasher.finalize()
    }
}

/// What a chat remembers for its context meter from one look to the next: which counts
/// still hold, the model's last count of a prompt, and the estimate and fingerprint already
/// made for each finished message and each attached file, so that a keystroke or a
/// streamed frame never measures a long attachment twice.
///
/// In memory only, and gone with the chat's view model. It holds ids, numbers and which
/// model answered a response, and no text of the conversation.
@MainActor
@Observable
final class ContextMeterMemory {
    /// The model's count of one prompt, and what that prompt was of.
    struct PromptCount: Hashable, Sendable {
        var key: ContextCountKey
        var tokens: Int
    }

    private(set) var basis = ContextMeter.Basis()
    /// The last count the model made. Observed, so the meter changes when one arrives.
    private(set) var promptCount: PromptCount?
    @ObservationIgnored private var messageEstimates: [UUID: Int] = [:]
    @ObservationIgnored private var attachmentEstimates: [UUID: Int] = [:]
    @ObservationIgnored private var fingerprints: [UUID: Int] = [:]

    /// The conversation was trimmed to fit the context window while it held these messages.
    func conversationTrimmed(_ ids: some Sequence<UUID>) {
        basis.trimmed(ids)
    }

    /// A response by `model` has begun, with this message id.
    func responseBegan(_ id: UUID, by model: ModelRef) {
        basis.responseBegan(id, by: model)
    }

    /// The chat's model is being changed while the conversation holds these messages.
    func modelChanged(from old: ModelRef?, to new: ModelRef, _ ids: some Sequence<UUID>) {
        basis.modelChanged(from: old, to: new, ids)
    }

    /// The model counted the prompt `key` describes. Only the last count is kept.
    func counted(_ tokens: Int, for key: ContextCountKey) {
        promptCount = PromptCount(key: key, tokens: tokens)
    }

    /// The model's count of the prompt `key` describes, if the last count was of it.
    func tokens(for key: ContextCountKey) -> Int? {
        guard let promptCount, promptCount.key == key else { return nil }
        return promptCount.tokens
    }

    /// A message as the meter reads it. The counts are read from the message every time,
    /// because a response gets them when it ends. The estimate of a message that is no
    /// longer streaming does not change, and is made once. A message that is streaming is
    /// counted by the engine, once it has said how far it has got.
    func entry(for message: MessageViewModel) -> ContextMeter.Entry {
        if message.isStreaming {
            return ContextMeter.Entry(message.snapshot, isStreaming: true, generatedTokens: message.liveOutputTokens)
        }
        let estimate = messageEstimates[message.id] ?? ContextMeter.estimatedTokens(of: message.snapshot)
        messageEstimates[message.id] = estimate
        return ContextMeter.Entry(
            id: message.id,
            counted: ContextMeter.Counted(role: message.role, metrics: message.metrics),
            estimatedTokens: estimate,
            images: message.attachments.count { $0.kind == .image }
        )
    }

    /// A finished message's fingerprint (`ContextCountKey.fingerprint(_:)`), made once:
    /// nothing a prompt is made of changes in a message that is no longer streaming.
    func fingerprint(of message: MessageViewModel) -> Int {
        if let known = fingerprints[message.id] { return known }
        let fingerprint = ContextCountKey.fingerprint(message.snapshot)
        fingerprints[message.id] = fingerprint
        return fingerprint
    }

    /// The estimates of the files attached in the composer, added up. Each is what its
    /// chip shows.
    func tokens(of attachments: [Attachment]) -> Int {
        attachments.reduce(0) { total, attachment in
            let estimate = attachmentEstimates[attachment.id] ?? attachment.approximateTokenCount
            attachmentEstimates[attachment.id] = estimate
            return total + estimate
        }
    }
}

extension ChatViewModel {
    /// The meter under the composer. `nil` for a chat with no model, which has no window to
    /// measure against and no tokenizer to count for, and until the chat has loaded.
    ///
    /// The window is the one the next message will be sent with, as far as the chat knows:
    /// the settings are the layers the settings popover shows.
    var contextMeter: ContextMeter? {
        guard isLoaded, let model = selectedModel else { return nil }
        let memory = meterMemory
        // While a response is under way the prompt it was given is what a count could be
        // of. Otherwise it is the prompt the next message would be sent with.
        let isIdle = !isBusy
        let key = contextCountKey(for: model, includingComposer: isIdle)
        let prompt = memory.tokens(for: key).map { ContextMeter.Prompt(tokens: $0, includesComposer: isIdle) }
        return ContextMeter(
            newestFirst: messages.reversed().lazy.map { memory.entry(for: $0) },
            contextStart: ContextMarker.resolve(
                chat.contextStartMessageID,
                among: messages.lazy.map { (id: $0.id, role: $0.role) }
            ),
            basis: memory.basis,
            systemPrompt: systemPromptLayers.resolved().text,
            draft: draft,
            pendingAttachmentTokens: memory.tokens(of: attachments.items),
            pendingImages: attachments.items.count { $0.kind == .image },
            offersTools: isToolChat,
            prompt: prompt,
            canCount: isIdle && knowsNextTools,
            model: model,
            settings: settingsLayers.resolved()
        )
    }

    /// What the context meter would have the model count once typing pauses: the prompt the
    /// next message would be sent with. `nil` when there is nothing to count, or a count
    /// cannot be asked for: a response is under way, a file is still being read, the
    /// composer is empty and the conversation ends with a response (there is no next
    /// prompt), or an agent chat's tools are not known without preparing a turn.
    ///
    /// The bridge runs `countContext()` whenever this changes, for the chat a window shows
    /// (`ElectronChatWindow`, electron/Bridge/ChatSnapshot.swift).
    var contextCountKey: ContextCountKey? {
        guard isLoaded, !isClosing, !isBusy, !attachments.isReading, knowsNextTools, let model = selectedModel,
            composerMessage != nil || messages.last.map({ $0.role != .assistant }) == true
        else { return nil }
        return contextCountKey(for: model, includingComposer: true)
    }

    /// Has the model count the prompt the next message would be sent with, once what it
    /// would hold has stayed the same for `ContextMeter.countDelay`. The inference service
    /// answers only when the chat's model is in memory and nothing else is using it;
    /// otherwise the meter keeps its estimate. A count is kept for what it was of, so a
    /// message sent as it was counted keeps it while its response is written.
    ///
    /// Run by the meter's view whenever `contextCountKey` changes, which cancels the run
    /// before; a cancelled run that is already counting still keeps its count.
    func countContext() async {
        guard let key = contextCountKey, meterMemory.tokens(for: key) == nil else { return }
        do {
            try await environment.sleep(ContextMeter.countDelay)
        } catch {
            return
        }
        guard key == contextCountKey, let model = selectedModel, let request = contextCountRequest() else { return }
        guard let tokens = await environment.inference.countPromptTokens(for: request, using: model) else { return }
        meterMemory.counted(tokens, for: key)
    }

    /// What is typed and attached in the composer, as the message `send()` would make of
    /// it, or `nil` when it would send nothing.
    private var composerMessage: ChatMessage? {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments.items
        guard !text.isEmpty || !files.isEmpty else { return nil }
        return ChatMessage(role: .user, content: text, attachments: files)
    }

    /// Whether the next turn's tools are known without preparing them, which starts
    /// servers. A chat without a tool loop offers none.
    private var knowsNextTools: Bool {
        tools.loop?.knowsTools(servers: usableServerIDs, skills: environment.preferences.skillChoice) ?? true
    }

    /// What a prompt made of the chat as it is now would be: the messages still sent but a
    /// response being written, and with `includingComposer` the composer's message after
    /// them, under the system prompt and the tools in effect.
    private func contextCountKey(for model: ModelDescriptor, includingComposer: Bool) -> ContextCountKey {
        let memory = meterMemory
        let start = ContextMarker.resolve(
            chat.contextStartMessageID,
            among: messages.lazy.map { (id: $0.id, role: $0.role) }
        )
        var fingerprints: [Int] = []
        var isSent = start == nil
        for message in messages where !message.isStreaming {
            if message.id == start { isSent = true }
            if isSent { fingerprints.append(memory.fingerprint(of: message)) }
        }
        if includingComposer, let composed = composerMessage {
            fingerprints.append(ContextCountKey.fingerprint(composed))
        }
        var setup = Hasher()
        setup.combine(systemPromptLayers.resolved().text)
        if let loop = tools.loop {
            // What decides the tools a turn offers (`ToolLoop.preview`).
            setup.combine(ObjectIdentifier(loop))
            setup.combine(loop.session.lastPreparation)
            setup.combine(environment.preferences.enabledTools)
            setup.combine(imageModel?.ref)
            setup.combine(imageModel?.editsImages)
            setup.combine(videoModel?.ref)
        }
        return ContextCountKey(model: model.ref, setup: setup.finalize(), messages: fingerprints)
    }

    /// The request the next message would be sent with, made as `generate(using:)` makes
    /// one, with the composer's message after the conversation; and in an agent chat with
    /// the tools and system prompt its turn would have (`ToolLoop.preview`). `nil` when
    /// those are not known.
    private func contextCountRequest() -> GenerationRequest? {
        let all = messages.map(\.snapshot)
        var history = ContextMarker.history(from: ContextMarker.resolve(chat.contextStartMessageID, in: all), in: all)
        if let composed = composerMessage { history.append(composed) }
        let systemPrompt = systemPromptLayers.resolved().text
        if !systemPrompt.isEmpty {
            // As for a request: the chat's id doubles as the system message's.
            history.insert(
                ChatMessage(id: chat.id, role: .system, content: systemPrompt, createdAt: chat.createdAt),
                at: 0
            )
        }
        let request = GenerationRequest(conversationID: chat.id, messages: history, settings: settingsLayers.resolved())
        guard let loop = tools.loop else { return request }
        return loop.preview(
            request,
            servers: usableServerIDs,
            skills: environment.preferences.skillChoice,
            tools: environment.preferences.enabledTools,
            imageModel: imageModel,
            videoModel: videoModel
        )
    }

    /// Changes when the chat should read its model's saved settings again, because the
    /// window the meter shows may no longer be the one in effect: another model was
    /// selected, or a response was given with another window than the last one. The
    /// meter's view reads them again whenever this changes (`refreshModelSettings`).
    var contextMeterRefreshKey: ContextMeterRefreshKey {
        let last = messages.last { $0.role == .assistant && $0.metrics != nil }
        return ContextMeterRefreshKey(model: selectedModel?.ref, lastWindow: last?.metrics?.contextWindow)
    }
}

/// See `ChatViewModel.contextMeterRefreshKey`.
struct ContextMeterRefreshKey: Hashable, Sendable {
    var model: ModelRef?
    var lastWindow: Int?
}
