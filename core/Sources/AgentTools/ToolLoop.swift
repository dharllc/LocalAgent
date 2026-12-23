import AppCore
import Foundation
import Inference
import Synchronization

/// Runs a chat's tool session: the model answers, the tools it calls are run, their
/// results go back to it, and so on until it answers without calling one. See
/// docs/spec/agent-tools.md, "The loop".
///
/// One loop per chat with a tool session type, for as long as the chat is open. It makes
/// and owns the chat's ``ToolSession``, so the session's permission questions arrive as
/// events of the turn that caused them.
///
/// ```swift
/// let loop = try ToolLoop(inference: inference, workingFolder: path, sessionType: .agent,
///                         privacyMode: .persisted, permissionStore: store)
/// for await event in loop.run(request, using: model, stepLimit: limit) {
///     switch event {
///     case .responseFinished(let message, let metrics): // record metrics, append message
///     case .toolFinished(let message, let run):         // append message, record the run
///     case .permissionRequested(let request):           // show it; later: loop.answer(.allowOnce, to: request)
///     case .ended(let ending):                          // .stepLimitReached: offer Continue
///     default:                                          // streaming display
///     }
/// }
/// ```
///
/// The loop holds no window and saves nothing. It hands every message of the turn to the
/// caller, finished and in order (see ``ToolLoopEvent``), and keeps no conversation between
/// turns: each ``run(_:using:)`` is given the history to continue from.
///
/// Nothing here logs. Tool arguments and results only ever travel through the event stream.
public final class ToolLoop: Sendable {
    /// The name a tool call is listed under when the engine could not read which tool it
    /// was for. No tool has this name.
    public static let unreadableToolName = "unreadable_tool_call"

    /// The chat's tools: its working folder, the files it changed, its permission setting.
    /// Do not run tools through it directly; calls belong to a turn.
    public let session: ToolSession

    private let inference: any InferenceServing
    private let permissions: PermissionBroker
    private let now: @Sendable () -> Date
    private let state = Mutex(State())

    private struct State {
        /// Turns are numbered from 1 in the order they were started, and run in that order.
        var lastTurn = 0
        /// Every turn up to this one has been stopped by ``ToolLoop/stop()``.
        var stoppedThrough = 0
        /// Turns whose reader went away before they were over.
        var abandoned: Set<Int> = []
        /// Every turn up to this one is over.
        var finishedThrough = 0
        /// The turn in progress, if one is.
        var running: Int?
        /// The turn most recently started. The next one waits for it.
        var latest: Task<Void, Never>?
        /// Where the turn in progress sends its events.
        var events: AsyncStream<ToolLoopEvent>.Continuation?
        /// The conversation whose response is being generated right now, if one is.
        var generating: UUID?

        func isStopped(_ turn: Int) -> Bool {
            turn <= stoppedThrough || abandoned.contains(turn)
        }
    }

    private struct Turn {
        let number: Int
        let request: GenerationRequest
        let model: ModelDescriptor
        /// The most steps this turn may take.
        let stepLimit: Int
        /// The built-in tools the user left on (Settings > Agent). `nil` is every one. What
        /// the turn offers is worked out from this once its servers' tools are known
        /// (``ToolSession/offer(_:)``).
        let enabled: [ToolKind]?
        /// The image model this turn may make images with: `nil` when none is installed or
        /// the user turned the image tool off.
        let imageModel: ModelDescriptor?
        /// The video model this turn may make videos with: `nil` when none is installed
        /// with its text encoder, or the user turned the video tool off.
        let videoModel: ModelDescriptor?
        let events: AsyncStream<ToolLoopEvent>.Continuation
    }

    /// One model response, as the loop needs it.
    private struct Response {
        enum Ending {
            case complete
            case stopped
            case failed(InferenceError)
        }

        /// The assistant message, or `nil` when there is nothing to keep.
        var message: ChatMessage?
        var calls: [Call] = []
        var ending: Ending
        var contextStart: UUID?
    }

    /// A tool call of a response: one the engine parsed, or one it refused, with the call
    /// that stands in for it in the conversation.
    private enum Call {
        case parsed(ToolCall)
        case refused(RejectedToolCall, standIn: ToolCall)

        var listed: ToolCall {
            switch self {
            case .parsed(let call): call
            case .refused(_, let standIn): standIn
            }
        }
    }

    /// Makes the loop and the tool session it drives.
    ///
    /// - Parameters:
    ///   - inference: The service that generates the model's responses.
    ///   - workingFolder: The folder the user chose. It must exist and be a folder. `nil`
    ///     for an agent chat that has none: it offers only its servers' tools.
    ///   - sessionType: `.agent`, which has the tools. A plain chat's loop has none and
    ///     answers as the service would (``ToolSessionProfile``).
    ///   - privacyMode: The chat's mode. An anonymous chat's "always allow" is never saved.
    ///   - permissionStore: Where "always allow" is saved for persisted chats.
    ///   - servers: The app's MCP server manager, and where "always allow" for a server's
    ///     tool is saved for persisted chats.
    ///   - serverIDs: The servers switched on in the chat (``ToolSession/setServers(_:)``).
    ///   - skills: Where the skills are kept, for `use_skill` and `save_skill`. `nil` for
    ///     a chat that is offered neither (``ToolSession/setSkills(_:)``).
    ///   - imageSeed: Gives each generated image its seed. Random unless a test says otherwise.
    ///   - videoSeed: Gives each generated video its seed. Random unless a test says otherwise.
    ///   - now: Stamps the messages the loop makes.
    /// - Throws: ``ToolSessionError`` when the working folder cannot be used.
    public init(
        inference: any InferenceServing,
        workingFolder: String?,
        sessionType: SessionType,
        privacyMode: PrivacyMode,
        permissionStore: any PermissionStore,
        servers: ServerToolAccess = .none(),
        serverIDs: [UUID] = [],
        skills: (any SkillStore)? = nil,
        limits: ToolLimits = ToolLimits(),
        shell: CommandShell = .login(),
        clock: any Clock<Duration> = ContinuousClock(),
        imageSeed: @escaping @Sendable () -> UInt64 = ToolSession.randomImageSeed,
        videoSeed: @escaping @Sendable () -> UInt64 = ToolSession.randomVideoSeed,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws(ToolSessionError) {
        let permissions = PermissionBroker()
        self.inference = inference
        self.permissions = permissions
        self.now = now
        self.session = try ToolSession(
            workingFolder: workingFolder,
            sessionType: sessionType,
            privacyMode: privacyMode,
            permissionStore: permissionStore,
            servers: servers,
            serverIDs: serverIDs,
            skills: skills,
            inference: inference,
            imageSeed: imageSeed,
            videoSeed: videoSeed,
            limits: limits,
            shell: shell,
            clock: clock,
            askPermission: permissions.prompt
        )
        permissions.onRequest { [weak self] request in
            self?.state.withLock { $0.events }?.yield(.permissionRequested(request))
        }
    }

    // MARK: - A turn

    /// Runs one turn: generates, runs the tools the model calls, and generates again, until
    /// the model answers without calling a tool, the step limit is reached, the user stops,
    /// or a response fails. The stream's last event is always `.ended`.
    ///
    /// - Parameters:
    ///   - request: The conversation to continue, as for `InferenceServing.generate`: an
    ///     optional leading `.system` message with the user's own system prompt, then the
    ///     messages, ending with the user's new message. To continue after
    ///     `.stepLimitReached`, pass the conversation as it then is, ending with the tool
    ///     results the loop produced, and no new message. `request.tools` is ignored: the
    ///     tools are the session's. The session's system prompt is put in front of the
    ///     user's (``systemPrompt(session:user:)``).
    ///   - model: The model to use. One without tool support fails the turn with
    ///     `InferenceError.toolsNotSupported`.
    ///   - stepLimit: The most steps this turn may take before it ends with
    ///     `.stepLimitReached`: the user's setting for the session type. `nil` is the
    ///     session type's default (``ToolSessionProfile/stepLimit``). A value outside
    ///     ``ToolSessionProfile/stepLimitRange`` is brought inside it.
    ///   - tools: The built-in tools this turn offers: the ones the user left on in
    ///     Settings > Agent. `nil` is every tool of the session's type. The model is shown
    ///     only these and the tools of the chat's servers, the system prompt names only
    ///     these, and a call to any other is answered with an error and does nothing.
    ///   - imageModel: The image model this turn may make images with, which is what gives
    ///     it the `generate_image` tool: the installed one, unless the user turned the tool
    ///     off in Settings > Agent. `nil` for a turn without the tool.
    ///   - videoModel: The video model this turn may make videos with, which is what gives
    ///     it the `generate_video` tool, in the same way. `nil` for a turn without the tool.
    ///
    /// A second turn started while one is running waits for it. Dropping the stream of a
    /// turn that is not over stops that turn, as ``stop()`` would, and no other.
    public func run(
        _ request: GenerationRequest,
        using model: ModelDescriptor,
        stepLimit: Int? = nil,
        tools: [ToolKind]? = nil,
        imageModel: ModelDescriptor? = nil,
        videoModel: ModelDescriptor? = nil
    ) -> AsyncStream<ToolLoopEvent> {
        let (stream, events) = AsyncStream<ToolLoopEvent>.makeStream()
        let range = ToolSessionProfile.stepLimitRange
        let limit = min(max(stepLimit ?? session.profile.stepLimit, range.lowerBound), range.upperBound)
        let number = state.withLock { state in
            state.lastTurn += 1
            let turn = Turn(
                number: state.lastTurn,
                request: request,
                model: model,
                stepLimit: limit,
                enabled: tools,
                imageModel: imageModel,
                videoModel: videoModel,
                events: events
            )
            let previous = state.latest
            state.latest = Task {
                await previous?.value
                await self.drive(turn)
            }
            return turn.number
        }
        events.onTermination = { termination in
            // The reader went away without waiting for the end.
            if case .cancelled = termination { self.abandon(number) }
        }
        return stream
    }

    /// Stop: ends the turn at once. The response being generated is cancelled and what the
    /// model had produced is kept; a running command is killed; a call waiting for the
    /// user's answer is not carried out. Tool calls that were not run get a result that
    /// says so, and the stream ends with `.ended(.stopped)`. A turn waiting behind the one
    /// that is running is stopped too.
    public func stop() {
        let generating = state.withLock { state in
            state.stoppedThrough = state.lastTurn
            return state.generating
        }
        session.cancel()
        if let generating {
            Task { await inference.cancelGeneration(conversationID: generating) }
        }
    }

    /// The reader of a turn went away before the turn was over: that turn is stopped, and
    /// no other. A turn that is already over is left alone, so a reader that lets go of its
    /// stream late cannot stop the turn that came after.
    func abandon(_ turn: Int) {
        let (isRunning, generating) = state.withLock { state -> (Bool, UUID?) in
            guard turn > state.finishedThrough else { return (false, nil) }
            state.abandoned.insert(turn)
            return (state.running == turn, state.running == turn ? state.generating : nil)
        }
        if isRunning { session.cancel() }
        if let generating {
            Task { await inference.cancelGeneration(conversationID: generating) }
        }
    }

    /// Answers a `.permissionRequested` event.
    ///
    /// - Returns: False when the request is no longer waiting: it was answered already, or
    ///   its call was stopped.
    @discardableResult
    public func answer(_ decision: PermissionDecision, to request: PermissionRequest) -> Bool {
        permissions.answer(decision, to: request.callID)
    }

    /// The permission requests waiting for an answer, oldest first. There is at most one:
    /// tools run one at a time.
    public var pendingPermissionRequests: [PermissionRequest] {
        permissions.pending
    }

    /// Whether the tools of a turn with these servers and skills on are known without
    /// preparing them, which starts servers: the last preparation was made for them
    /// (``ToolSession/lastPreparation``).
    public func knowsTools(servers: [UUID], skills: SkillChoice) -> Bool {
        guard let prepared = session.lastPreparation else { return false }
        return prepared.servers == servers && prepared.skills == skills
    }

    /// The request the first step of a turn would send, were the turn run now with these
    /// arguments: `request` with the session's tools and system prompt, as
    /// ``run(_:using:stepLimit:tools:imageModel:videoModel:)`` makes them. For counting its
    /// tokens (docs/spec/ui.md, "Context meter"): nothing is run, started or changed.
    ///
    /// `nil` when the tools cannot be known without preparing them, which starts servers:
    /// no turn has prepared them yet, or the last one did for other servers or skills.
    ///
    /// - Parameters:
    ///   - servers: The servers the turn would have on, as the chat hands them over.
    ///   - skills: The skills the user has on, likewise.
    ///   - enabled: The built-in tools the user left on, as for `run`.
    ///   - imageModel: The image model the turn would be given, as for `run`.
    ///   - videoModel: The video model the turn would be given, as for `run`.
    public func preview(
        _ request: GenerationRequest,
        servers: [UUID],
        skills: SkillChoice,
        tools enabled: [ToolKind]? = nil,
        imageModel: ModelDescriptor? = nil,
        videoModel: ModelDescriptor? = nil
    ) -> GenerationRequest? {
        guard knowsTools(servers: servers, skills: skills) else { return nil }
        let offer = turnOffer(enabled, imageModel: imageModel, videoModel: videoModel)
        var preview = request
        preview.tools = offer.specs
        preview.messages = conversation(of: request, offering: offer)
        return preview
    }

    /// The system prompt a turn is run with: the session's own, which says where the model
    /// is working and what its tools are, and then the user's, if there is one.
    ///
    /// The user's comes last and is introduced as theirs, so that an instruction such as
    /// "answer in French" still applies, while the model is not left to guess which part
    /// describes the tools.
    public static func systemPrompt(session: String, user: String) -> String {
        if user.allSatisfy(\.isWhitespace) { return session }
        if session.isEmpty { return user }
        return session + "\n\nThe user's own instructions for this chat:\n" + user
    }

    // MARK: - Driving a turn

    private func drive(_ turn: Turn) async {
        state.withLock { state in
            state.running = turn.number
            state.events = turn.events
        }
        let ending = await steps(of: turn)
        // The turn is marked as over before its last event is sent, so that a reader who
        // lets go of the stream on seeing that event is not taken for one who walked away.
        state.withLock { state in
            state.running = nil
            state.events = nil
            state.finishedThrough = turn.number
            state.abandoned.remove(turn.number)
        }
        turn.events.yield(.ended(ending))
        turn.events.finish()
    }

    private func steps(of turn: Turn) async -> ToolLoopEnding {
        // A turn that was stopped while it waited behind another does nothing at all: it
        // does not look for its servers' tools either, which would start them.
        if isStopped(turn) { return .stopped }
        // The tools of the chat's servers are found first, which starts any server that is
        // not running. Stop ends the wait.
        let preparation = await session.prepareTools(isStopped: { self.isStopped(turn) }) { names in
            turn.events.yield(.startingServers(names))
        }
        if isStopped(turn) { return .stopped }
        if !preparation.unavailable.isEmpty {
            turn.events.yield(.serversUnavailable(preparation.unavailable))
        }

        // What this turn offers, decided once and in one place: the built-in tools the user
        // left on, the image tool when the turn has an image model, the video tool when it
        // has a video model, and the servers' tools as just found. The turn keeps it to its
        // end, whatever is switched meanwhile.
        session.setImageModel(turn.imageModel)
        session.setVideoModel(turn.videoModel)
        let offer = turnOffer(turn.enabled, imageModel: turn.imageModel, videoModel: turn.videoModel)
        var request = turn.request
        request.tools = offer.specs
        var history = conversation(for: turn, offering: offer)
        let stepLimit = turn.stepLimit
        var malformedInARow = 0

        for step in 1...stepLimit {
            request.messages = history
            guard let response = await respond(to: request, step: step, of: turn) else { return .stopped }
            if let start = response.contextStart, let index = history.firstIndex(where: { $0.id == start }) {
                // The service left the oldest turns out. Leave them out from here on too, so
                // the next step continues what the prompt cache now holds.
                history = Array(history.prefix { $0.role == .system }) + history[index...]
            }
            if let message = response.message { history.append(message) }

            switch response.ending {
            case .failed(let error):
                answerWithoutRunning(response.calls, saying: Self.interruptedResult, in: &history, of: turn)
                return .failed(error)
            case .stopped:
                answerWithoutRunning(response.calls, saying: Self.stoppedResult, in: &history, of: turn)
                return .stopped
            case .complete:
                break
            }
            if response.calls.isEmpty { return .answered }

            var gaveUp = false
            for call in response.calls {
                let result: ToolResult
                var isMalformed = false
                if isStopped(turn) {
                    result = Self.notRun(call.listed, saying: Self.stoppedResult)
                } else if gaveUp {
                    result = Self.notRun(call.listed, saying: Self.gaveUpResult)
                } else if let problem = problem(with: call, offered: offer.builtIn) {
                    result = problem
                    isMalformed = true
                    malformedInARow += 1
                    gaveUp = malformedInARow >= session.profile.malformedCallRetryLimit
                } else {
                    malformedInARow = 0
                    turn.events.yield(.toolStarted(call.listed))
                    // The session is given the call together with the way to find out that
                    // the turn was stopped while the call was on its way there: a stop at
                    // that moment has nothing to cancel yet.
                    let stopped: @Sendable () -> Bool = { self.isStopped(turn) }
                    // An image or a video being made says where it has got to, which the
                    // call's row shows.
                    let (events, callID) = (turn.events, call.listed.id)
                    let made: @Sendable (ImageGenerationProgress) -> Void = {
                        events.yield(.toolProgress(callID: callID, $0))
                    }
                    let filmed: @Sendable (VideoGenerationProgress) -> Void = {
                        events.yield(.toolVideoProgress(callID: callID, $0))
                    }
                    // The pictures generate_image can start from: the conversation's, as this
                    // turn has it, the images made earlier in the turn included.
                    let images = call.listed.name == ImageTool.name ? ConversationImages.of(history) : []
                    result = await session.execute(
                        call.listed,
                        offered: offer.builtIn,
                        isStopped: stopped,
                        images: images,
                        imageProgress: { made($0) },
                        videoProgress: { filmed($0) }
                    )
                }
                keep(result, of: call.listed, isMalformed: isMalformed, in: &history, of: turn)
            }
            if isStopped(turn) { return .stopped }
            if gaveUp { return .malformedCallLimitReached(calls: malformedInARow) }
        }
        return .stepLimitReached(steps: stepLimit)
    }

    /// Generates one response and reports it as it streams.
    ///
    /// - Returns: `nil` when the turn was stopped before the response was asked for.
    private func respond(to request: GenerationRequest, step: Int, of turn: Turn) async -> Response? {
        // Asking for the response and noting that one is on its way happen together, so
        // that a stop either prevents the request or finds it to cancel. `generate` only
        // puts the request in line; it does not wait.
        let generation = state.withLock { state -> AsyncStream<GenerationEvent>? in
            guard !state.isStopped(turn.number) else { return nil }
            state.generating = request.conversationID
            return inference.generate(request, using: turn.model)
        }
        guard let generation else { return nil }

        let events = turn.events
        var message = ChatMessage(role: .assistant, content: "", createdAt: now())
        var calls: [Call] = []
        var contextStart: UUID?
        var hasStarted = false
        var metrics: GenerationMetrics?
        // The service promises a last event. If the stream just stops, that is a failure.
        var ending = Response.Ending.failed(.generationFailed(detail: "the response ended early"))
        for await event in generation {
            switch event {
            case .queued:
                events.yield(.queued)
            case .loading(let progress):
                events.yield(.loading(progress))
            case .contextTrimmed(let firstIncludedMessageID):
                contextStart = firstIncludedMessageID
                events.yield(.contextTrimmed(firstIncludedMessageID: firstIncludedMessageID))
            case .started:
                hasStarted = true
                events.yield(.responseStarted(step: step, messageID: message.id))
            case .reading(let fraction):
                events.yield(.reading(fraction))
            case .thinking(let text):
                message.thinking += text
                events.yield(.thinking(text))
            case .text(let text):
                message.content += text
                events.yield(.text(text))
            case .progress(let progress):
                events.yield(.progress(progress))
            case .toolCallDraft(let draft):
                let written = ToolCall(id: "", name: draft.name, arguments: draft.arguments)
                events.yield(.toolCallDraft(session.annotated(written), index: calls.count, isComplete: false))
            case .toolCall(let call):
                calls.append(.parsed(session.annotated(call)))
                events.yield(.toolCallDraft(calls[calls.count - 1].listed, index: calls.count - 1, isComplete: true))
            case .rejectedToolCall(let rejection):
                let name = rejection.toolName ?? Self.unreadableToolName
                calls.append(.refused(rejection, standIn: ToolCall(id: rejection.id, name: name)))
                events.yield(.toolCallDraft(calls[calls.count - 1].listed, index: calls.count - 1, isComplete: true))
            case .finished(let measured):
                metrics = measured
                ending = measured.stopReason == .cancelled ? .stopped : .complete
            case .failed(let error, let measured):
                metrics = measured
                ending = .failed(error)
            }
        }
        state.withLock { $0.generating = nil }

        // A response that never started (stopped while waiting for the model, or refused
        // before it was loaded) leaves nothing behind: no message and no metrics row.
        guard hasStarted else { return Response(ending: ending, contextStart: contextStart) }

        message.toolCalls = calls.map(\.listed)
        message.metrics = metrics
        switch ending {
        case .complete:
            message.status = .complete
        case .stopped:
            message.status = .cancelled
        case .failed(let error):
            message.status = .interrupted
            message.errorDescription = error.userMessage
        }
        // Stopped or failed before the model produced anything: there is nothing to keep.
        let isEmpty = message.content.allSatisfy(\.isWhitespace) && message.thinking.isEmpty && calls.isEmpty
        let kept = message.status == .complete || !isEmpty ? message : nil
        events.yield(.responseFinished(message: kept, metrics: metrics))
        return Response(message: kept, calls: kept == nil ? [] : calls, ending: ending, contextStart: contextStart)
    }

    /// What a turn with these built-in tools on and these image and video models offers:
    /// the session's decision, made in one place (``ToolSession/offer(_:imageModel:videoModel:)``),
    /// for a turn that runs and for a preview of one alike.
    private func turnOffer(
        _ enabled: [ToolKind]?,
        imageModel: ModelDescriptor?,
        videoModel: ModelDescriptor?
    ) -> ToolSession.Offer {
        session.offer(enabled, imageModel: imageModel, videoModel: videoModel)
    }

    /// The conversation a turn starts from: the request's messages under one system prompt.
    private func conversation(for turn: Turn, offering offer: ToolSession.Offer) -> [ChatMessage] {
        conversation(of: turn.request, offering: offer)
    }

    /// `request`'s messages under one system prompt: the session's for `offer`, then the
    /// user's own.
    private func conversation(of request: GenerationRequest, offering offer: ToolSession.Offer) -> [ChatMessage] {
        let own = request.messages.filter { $0.role == .system }
        let prompt = Self.systemPrompt(
            session: offer.systemPrompt,
            user: own.map(\.content).filter { !$0.allSatisfy(\.isWhitespace) }.joined(separator: "\n\n")
        )
        let rest = request.messages.filter { $0.role != .system }
        guard !prompt.isEmpty else { return rest }
        // The same identifier on every step and every turn, as for a plain chat.
        let id = own.first?.id ?? request.conversationID
        return [ChatMessage(id: id, role: .system, content: prompt, createdAt: now())] + rest
    }

    private func isStopped(_ turn: Turn) -> Bool {
        state.withLock { $0.isStopped(turn.number) }
    }

    /// The error result for a call that cannot be run as it is, or `nil` for one that can.
    private func problem(with call: Call, offered: [ToolKind]) -> ToolResult? {
        switch call {
        case .parsed(let call):
            return session.validate(call, offered: offered)
        case .refused(let rejection, let standIn):
            // For a tool that does not exist the session has the better answer: it names
            // the tools there are.
            let unknown = rejection.reason == .unknownTool ? session.validate(standIn, offered: offered) : nil
            return unknown ?? Self.notRun(standIn, saying: Self.explanation(of: rejection.reason))
        }
    }

    /// Keeps a call's result: adds the tool message to the conversation and hands it over,
    /// with what analytics may know of the call (``run(of:result:isMalformed:)``).
    private func keep(
        _ result: ToolResult,
        of call: ToolCall,
        isMalformed: Bool = false,
        in history: inout [ChatMessage],
        of turn: Turn
    ) {
        let message = ChatMessage(role: .tool, content: result.content, createdAt: now(), toolResult: result)
        history.append(message)
        turn.events.yield(.toolFinished(message, run(of: call, result: result, isMalformed: isMalformed)))
    }

    /// What analytics may know of a call: the kind of tool, how the call ended, how long
    /// the tool ran. The kind is one of the six built-in names, one of the three skill
    /// tools' names, `mcp` for any server's tool, or `unknown`; nothing the model wrote,
    /// nothing a server is called and no skill's name is in it.
    ///
    /// The outcome is the result's own (``AppCore/ToolResult/outcome``), except that a call
    /// the loop did not run because it was not valid is `malformed`, where its row in the
    /// transcript says "Error".
    private func run(of call: ToolCall, result: ToolResult, isMalformed: Bool) -> ToolRun {
        ToolRun(
            // A call the engine refused is not marked with its server, so it is looked up.
            kind: ToolRunKind(session.annotated(call)),
            outcome: isMalformed ? .malformed : ToolRunOutcome(result.outcome),
            durationMs: result.durationMs
        )
    }

    /// Answers every call of a response that did not end normally. None of them is run.
    private func answerWithoutRunning(
        _ calls: [Call],
        saying text: String,
        in history: inout [ChatMessage],
        of turn: Turn
    ) {
        for call in calls {
            keep(Self.notRun(call.listed, saying: text), of: call.listed, in: &history, of: turn)
        }
    }

    // MARK: - Results for calls that are not run

    static let stoppedResult = "Not run: the user stopped the turn first."
    private static let interruptedResult = "Not run: the response was interrupted before it was complete."
    private static let gaveUpResult = "Not run: too many tool calls in a row were not valid, so the turn was ended."

    private static func notRun(_ call: ToolCall, saying text: String) -> ToolResult {
        ToolResult(callID: call.id, toolName: call.name, content: text, isError: true)
    }

    /// What was wrong with a call the engine refused, written for the model.
    private static func explanation(of reason: RejectedToolCall.Reason) -> String {
        let problem =
            switch reason {
            case .malformed:
                "it could not be read. Check that it is complete and well formed. In JSON, a line break"
                    + " inside a string is written \\n and a quotation mark \\\"."
            case .incomplete:
                "the response ended before the call was complete. If the call was long, do the work in"
                    + " smaller steps."
            case .missingName:
                "it did not say which tool to call."
            case .unknownTool:
                "it named a tool that does not exist."
            case .invalidArguments:
                "its arguments were not a JSON object."
            case .tooLarge:
                "it was too large. Do the work in smaller steps."
            }
        return "Nothing was done, because the tool call was not valid: \(problem)"
            + " Write the call again in the format you were given."
    }
}
