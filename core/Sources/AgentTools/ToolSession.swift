import AppCore
import Foundation
import Inference
import MCPClient
import Synchronization

/// The tools of one chat: its working folder, the MCP servers switched on in it, its
/// permission gate, and the files it has changed. One per agent chat,
/// for as long as the chat is open.
///
/// ``execute(_:offered:isStopped:)`` is the only way to run a tool. Nothing else in this module that reads or
/// changes a file, starts a command, or calls a server's tool is public, and the code that
/// does those things cannot be reached without going through the gate (see
/// `PermissionGate.swift`).
///
/// Calls run one at a time, in the order they were made, so the user is never asked two
/// things at once.
public actor ToolSession {
    /// What one turn offers the model (``offer(_:)``).
    public struct Offer: Hashable, Sendable {
        /// The built-in tools: none in a chat without a working folder.
        public let builtIn: [ToolKind]
        /// Whether the image tool, `generate_image`, is offered (``ImageTool``).
        public let imageTool: Bool
        /// Whether the video tool, `generate_video`, is offered (``VideoTool``).
        public let videoTool: Bool
        /// The tools of the chat's MCP servers, under the names they are offered by.
        public let serverTools: [OfferedServerTool]
        /// The skills the model may ask for, and the skill tools that go with them. Empty
        /// in a chat without a working folder.
        public let skills: SkillOffer
        /// The definitions the engine is handed: the built-in tools, then the skill
        /// tools, the image tool, the video tool, then the servers'.
        public let specs: [ToolSpec]
        /// The session's system prompt for exactly these tools. Empty when there is
        /// nothing to describe.
        public let systemPrompt: String
    }

    /// What ``prepareTools(isStopped:waiting:)`` found.
    public struct Preparation: Hashable, Sendable {
        /// The servers switched on in the chat whose tools could not be had. The turn goes
        /// ahead without them.
        public var unavailable: [ServerProblem] = []
    }

    /// What the last ``prepareTools(isStopped:waiting:)`` was made for (``lastPreparation``).
    /// The tools a turn offers are known without preparing again, which starts servers,
    /// only while the chat has the same servers and skills on.
    public struct PreparedSelection: Hashable, Sendable {
        /// The servers switched on in the chat, as ``setServers(_:)`` gave them.
        public var servers: [UUID]
        /// The skills the user had on, as ``setSkills(_:)`` gave them.
        public var skills: SkillChoice
        /// Which preparation it was, counting from 1. Every turn makes one, and what it
        /// finds can differ from the last even for the same servers and skills.
        public var number: Int
    }

    /// The working folder: absolute, with symbolic links resolved. This is the path that
    /// "always allow" is saved under. `nil` for an agent chat that has no folder: it
    /// offers only the tools of its servers.
    public nonisolated let workingFolder: String?
    public nonisolated let privacyMode: PrivacyMode
    /// The tools, system prompt and step limit for this session's type, with every tool
    /// on. A turn may offer fewer (``execute(_:offered:isStopped:)``), never more.
    public nonisolated let profile: ToolSessionProfile

    private let folder: WorkingFolder?
    private let servers: ServerToolAccess
    /// Where the skills are kept. `nil` for a session that has nothing to do with skills.
    private let skillStore: (any SkillStore)?
    /// Which skills the user has on, and whether one may be saved (``setSkills(_:)``).
    private var skillChoice = SkillChoice()
    /// What the turn in progress offers of skills: what the last preparation found.
    private let offeredSkills = Mutex(SkillOffer())
    /// Makes the images of `generate_image` and the videos of `generate_video`. `nil` for a
    /// session that makes neither.
    private let inference: (any InferenceServing)?
    /// The image model the turn in progress may use, when it offers the image tool.
    private let imageModel = Mutex<ModelDescriptor?>(nil)
    /// Gives each image its seed.
    private let imageSeed: @Sendable () -> UInt64
    /// The video model the turn in progress may use, when it offers the video tool.
    private let videoModel = Mutex<ModelDescriptor?>(nil)
    /// Gives each video its seed.
    private let videoSeed: @Sendable () -> UInt64
    /// The servers switched on in the chat, in the order their tools are named.
    private var serverIDs: [UUID]
    /// The server tools the turn in progress offers: what the last preparation found.
    private let offered = Mutex(ServerToolTable(servers: []))
    /// What the last preparation was made for. `nil` until a turn has prepared its tools.
    private let prepared = Mutex<PreparedSelection?>(nil)
    /// The preparation in progress, so that ``cancel()`` can reach it.
    private let preparing = Mutex<Task<[MCPServerManager.ServerTools], Never>?>(nil)
    private let gate: PermissionGate
    private let limits: ToolLimits
    private let shell: CommandShell
    private let clock: SessionClock

    /// The call most recently started. The next one waits for it.
    private var latest: Task<ToolResult, Never>?
    /// Calls that have not returned yet, so that ``cancel()`` can reach them from anywhere.
    private let running = Mutex<[Int: Task<ToolResult, Never>]>([:])
    private var callCount = 0
    private var changes: [ChangedFile] = []
    /// How long the call that is running has waited for the user's answer to a permission
    /// prompt. Calls run one at a time, so there is one such wait at a time.
    private var permissionWait: Duration = .zero

    /// - Parameters:
    ///   - workingFolder: The folder the user chose. It must exist and be a folder. `nil`
    ///     for an agent chat that has none and works with its servers' tools alone. Whether
    ///     a chat with neither may send is the window's to decide, since servers can be
    ///     switched on later.
    ///   - sessionType: Decides the tools offered. A plain chat offers none.
    ///   - privacyMode: The chat's mode. In an anonymous chat "always allow" lasts only as
    ///     long as this session and `permissionStore` is never read or written.
    ///   - permissionStore: Where "always allow" is saved for persisted chats. Pass the
    ///     app's one store whatever the chat's mode is; the session decides whether to use it.
    ///   - servers: The app's server manager and the store of "always allow" for servers'
    ///     tools. As with `permissionStore`, an anonymous chat never reads or writes the store.
    ///   - serverIDs: The servers switched on in the chat. See ``setServers(_:)``.
    ///   - skills: Where the skills are kept. `nil`, as in a test that is about something
    ///     else, for a session that offers no skill and neither of the skill tools.
    ///   - inference: The service that makes the images of `generate_image` and the videos
    ///     of `generate_video`. Without one the session never offers either tool.
    ///   - imageSeed: Gives each image its seed: a random one in the app, so that asking
    ///     again makes another picture. Tests pass a fixed one.
    ///   - videoSeed: Gives each video its seed, as `imageSeed` does each image.
    ///   - askPermission: Shows the user what a modifying call will do and returns the answer.
    public init(
        workingFolder: String?,
        sessionType: SessionType,
        privacyMode: PrivacyMode,
        permissionStore: any PermissionStore,
        servers: ServerToolAccess = .none(),
        serverIDs: [UUID] = [],
        skills: (any SkillStore)? = nil,
        inference: (any InferenceServing)? = nil,
        imageSeed: @escaping @Sendable () -> UInt64 = ToolSession.randomImageSeed,
        videoSeed: @escaping @Sendable () -> UInt64 = ToolSession.randomVideoSeed,
        limits: ToolLimits = ToolLimits(),
        shell: CommandShell = .login(),
        clock: any Clock<Duration> = ContinuousClock(),
        askPermission: @escaping PermissionPrompt
    ) throws(ToolSessionError) {
        var folder: WorkingFolder?
        if let workingFolder { folder = try WorkingFolder(path: workingFolder) }
        self.folder = folder
        self.workingFolder = folder?.path
        self.privacyMode = privacyMode
        self.profile = ToolSessionProfile(sessionType)
        self.servers = servers
        self.serverIDs = serverIDs
        self.skillStore = skills
        self.inference = inference
        self.imageSeed = imageSeed
        self.videoSeed = videoSeed
        self.gate = PermissionGate(
            workingFolder: folder?.path,
            privacyMode: privacyMode,
            persistentStore: permissionStore,
            serverToolStore: servers.permissions,
            acceptsSavedGrants: servers.acceptsSavedGrants,
            prompt: askPermission
        )
        self.limits = limits
        self.shell = shell
        self.clock = SessionClock(clock)
    }

    /// A seed for one image: any of the four billion a 32-bit seed can be.
    public static let randomImageSeed: @Sendable () -> UInt64 = { UInt64(UInt32.random(in: .min ... .max)) }

    /// A seed for one video, chosen as an image's is.
    public static let randomVideoSeed: @Sendable () -> UInt64 = randomImageSeed

    // MARK: What the engine and the loop need

    /// What a turn offers the model, and the one place that decides it. Three things can
    /// take a tool away, and they are separate:
    ///
    /// - **A built-in tool** is offered when the chat has a working folder and the user
    ///   left the tool on in Settings > Agent (`enabled`).
    /// - **The image tool** is offered when the turn was given an image model
    ///   (``setImageModel(_:)``): one is installed and the user left the tool on. It needs
    ///   no folder. **The video tool** is offered in the same way, when the turn was given a
    ///   video model (``setVideoModel(_:)``).
    /// - **A server's tool** is offered when its server is switched on in the chat and in
    ///   Settings, could be started, and the tool is not switched off for that server
    ///   (`disabledTools` in `mcp.json`; the manager leaves those out). This is what the
    ///   last ``prepareTools(isStopped:waiting:)`` found.
    ///
    /// A tool that is off by either is not in ``Offer/specs``, is not named in
    /// ``Offer/systemPrompt``, and is refused if called (``execute(_:offered:isStopped:)``).
    ///
    /// - **The skill tools** are a third kind, and what the last preparation found too: in
    ///   a chat with a working folder, `use_skill` while a skill that can be used is
    ///   switched on, and in a saved chat while changing skills is left on, `save_skill`,
    ///   and `remove_skill` while there is a skill to remove (docs/spec/skills.md).
    ///
    /// - Parameter enabled: The built-in tools the user left on. `nil` is every one.
    public nonisolated func offer(_ enabled: [ToolKind]? = nil) -> Offer {
        offer(enabled, imageModel: imageModel.withLock { $0 }, videoModel: videoModel.withLock { $0 })
    }

    /// What a turn given these image and video models would offer, decided as ``offer(_:)``
    /// decides it, with the servers' tools and the skills of the last preparation. Nothing
    /// about the session changes: this is how a turn's first request is known before the
    /// turn begins (``ToolLoop/preview(_:servers:skills:tools:imageModel:videoModel:)``).
    ///
    /// - Parameters:
    ///   - enabled: The built-in tools the user left on. `nil` is every one.
    ///   - imageModel: The image model the turn would be given, as ``setImageModel(_:)``.
    ///   - videoModel: The video model the turn would be given, as ``setVideoModel(_:)``.
    public nonisolated func offer(
        _ enabled: [ToolKind]?,
        imageModel: ModelDescriptor?,
        videoModel: ModelDescriptor?
    ) -> Offer {
        let builtIn = tools(enabled)
        let imageTool = offersImageTool(with: imageModel)
        let editing = imageTool && imageModel?.editsImages == true
        let videoTool = offersVideoTool(with: videoModel)
        let serverTools = serverTools
        let skills = offeredSkills.withLock { $0 }
        return Offer(
            builtIn: builtIn,
            imageTool: imageTool,
            videoTool: videoTool,
            serverTools: serverTools,
            skills: skills,
            specs: builtIn.map { $0.spec(among: builtIn) } + skills.tools.map(\.spec)
                + (imageTool ? [ImageTool.spec(editing: editing)] : []) + (videoTool ? [VideoTool.spec] : [])
                + serverTools.map(\.spec),
            systemPrompt: ToolSessionProfile(profile.sessionType, offering: builtIn).systemPrompt(
                workingFolder: workingFolder,
                serverTools: serverTools,
                imageTool: imageTool,
                imageEditing: editing,
                videoTool: videoTool,
                briefLength: limits.serverToolBriefLength,
                skills: skills
            )
        )
    }

    /// Says which image model the next turn may make images with, or `nil` for none: no
    /// image model is installed, or the user turned the tool off. The loop calls it at the
    /// start of every turn, so either change applies from the next turn.
    public nonisolated func setImageModel(_ model: ModelDescriptor?) {
        imageModel.withLock { $0 = model }
    }

    /// Whether the turn in progress offers `generate_image`: it was given an image model,
    /// the session can make images, and the chat is an agent chat.
    public nonisolated var offersImageTool: Bool {
        offersImageTool(with: imageModel.withLock { $0 })
    }

    /// Whether a turn given this image model offers `generate_image`.
    private nonisolated func offersImageTool(with model: ModelDescriptor?) -> Bool {
        inference != nil && profile.sessionType == .agent && model != nil
    }

    /// Whether the turn's image tool can change a picture of the conversation: it is
    /// offered, and its image model can (`ModelDescriptor.editsImages`). Only then does
    /// `generate_image` take `image`.
    nonisolated var editsImages: Bool {
        offersImageTool && imageModel.withLock { $0?.editsImages == true }
    }

    /// Says which video model the next turn may make videos with, or `nil` for none: no
    /// video model is installed with its text encoder, or the user turned the tool off. The loop
    /// calls it at the start of every turn, so either change applies from the next turn.
    public nonisolated func setVideoModel(_ model: ModelDescriptor?) {
        videoModel.withLock { $0 = model }
    }

    /// Whether the turn in progress offers `generate_video`: it was given a video model,
    /// the session can make videos, and the chat is an agent chat.
    public nonisolated var offersVideoTool: Bool {
        offersVideoTool(with: videoModel.withLock { $0 })
    }

    /// Whether a turn given this video model offers `generate_video`.
    private nonisolated func offersVideoTool(with model: ModelDescriptor?) -> Bool {
        inference != nil && profile.sessionType == .agent && model != nil
    }

    /// The names of the tools a turn offers besides the six basic ones: the skill tools,
    /// the image tool, the video tool, then the servers'.
    private nonisolated var otherToolNames: [String] {
        offeredSkills.withLock { $0.tools.map(\.rawValue) } + (offersImageTool ? [ImageTool.name] : [])
            + (offersVideoTool ? [VideoTool.name] : []) + serverTools.map(\.offeredName)
    }

    /// The built-in tools this session offers with every one on: the session type's, when
    /// the chat has a working folder, and none when it has not.
    nonisolated var builtInTools: [ToolKind] { folder == nil ? [] : profile.tools }

    /// The server tools the turn in progress offers: what the last preparation found.
    public nonisolated var serverTools: [OfferedServerTool] { offered.withLock { $0.tools } }

    /// What the last ``prepareTools(isStopped:waiting:)`` was made for, or `nil` before a
    /// turn has prepared its tools.
    public nonisolated var lastPreparation: PreparedSelection? { prepared.withLock { $0 } }

    /// The tools to offer the model with every built-in tool on: those, then the servers'
    /// as last prepared. A turn offers the built-in ones the user left on, which may be
    /// fewer (``offer(_:)``).
    public nonisolated var toolSpecs: [ToolSpec] { offer().specs }

    /// Whether the working folder is still the directory this session was made for, and
    /// its permission given for: there, a directory, and not turned into a link to another
    /// place. When it is not, every call to a built-in tool is refused; the window should
    /// close the session and ask for the folder again. A session without a folder has
    /// nothing that could be out of place.
    public nonisolated var isWorkingFolderInPlace: Bool { folder?.isInPlace ?? true }

    /// The system prompt for this session's type, working folder and server tools, with
    /// every built-in tool on. A turn's prompt names only the tools it offers (``offer(_:)``).
    public nonisolated var systemPrompt: String { offer().systemPrompt }

    /// Changes which servers are switched on in the chat. It takes effect when the next
    /// turn prepares its tools; a turn in progress keeps the tools it began with.
    public func setServers(_ serverIDs: [UUID]) {
        self.serverIDs = serverIDs
    }

    /// Changes which skills are switched on, and whether one may be saved. Like the
    /// servers, it takes effect when the next turn prepares its tools.
    public func setSkills(_ choice: SkillChoice) {
        skillChoice = choice
    }

    /// Reads the skills folder and makes what it holds what the session offers: the skills
    /// that can be used and are switched on, `use_skill` when there is one, and in a saved
    /// chat while changing skills is left on, `save_skill` and, with a skill to remove,
    /// `remove_skill`.
    ///
    /// A chat without a working folder is offered nothing of skills. And an anonymous chat
    /// is never offered `save_skill` or `remove_skill`: a skill is written from the
    /// conversation, and an anonymous chat writes nothing of its conversation to disk
    /// (hard rule 3), and changes none of what the user saved.
    private func prepareSkills() async {
        var offer = SkillOffer(briefLength: limits.skillBriefLength)
        if let skillStore, folder != nil, profile.sessionType != .chat {
            let entries = await skillStore.skills()
            offer.skills = usable(entries).map { OfferedSkill(name: $0.name, description: $0.description) }
            if !offer.skills.isEmpty { offer.tools.append(.useSkill) }
            if skillChoice.allowsSaving, privacyMode == .persisted {
                offer.tools.append(.saveSkill)
                // Any folder there can be removed, also one that cannot be used.
                if !entries.isEmpty { offer.tools.append(.removeSkill) }
            }
        }
        offeredSkills.withLock { $0 = offer }
    }

    /// The skills that can be used and are switched on, as the folder holds them now.
    private func usableSkills(in store: any SkillStore) async -> [SkillEntry] {
        usable(await store.skills())
    }

    private func usable(_ entries: [SkillEntry]) -> [SkillEntry] {
        let switchedOff = skillChoice.switchedOff
        return entries.filter { $0.isUsable && !switchedOff.contains($0.name) }
    }

    /// The skill tool of this name, if the turn in progress offers it.
    private nonisolated func offeredSkillTool(named name: String) -> SkillTool? {
        guard let tool = SkillTool(rawValue: name) else { return nil }
        return offeredSkills.withLock { $0.tools.contains(tool) } ? tool : nil
    }

    /// Finds the tools of the servers switched on in the chat, starting any that is not
    /// running, and makes them what the session offers. The loop calls it at the start of
    /// every turn, so a change made in Settings or in the chat's menu applies from the
    /// next turn.
    ///
    /// A server that was removed or switched off since it was chosen is skipped. One that
    /// cannot be started, or does not give its list, is reported and left out: the turn
    /// goes ahead with the tools there are.
    ///
    /// - Parameters:
    ///   - isStopped: Whether the turn has been stopped. Asked once the wait can be
    ///     cancelled, so that a stop from any moment on ends it.
    ///   - waiting: Called with the names of the servers that have to be started first,
    ///     when there are any. That can take a while.
    public func prepareTools(
        isStopped: @Sendable () -> Bool = { false },
        waiting: @Sendable ([String]) -> Void = { _ in }
    ) async -> Preparation {
        // What this preparation is for: the choices as they are now, whatever changes them
        // while it waits.
        let selection = (servers: serverIDs, skills: skillChoice)
        defer {
            prepared.withLock { last in
                last = PreparedSelection(
                    servers: selection.servers,
                    skills: selection.skills,
                    number: (last?.number ?? 0) + 1
                )
            }
        }
        await prepareSkills()
        let manager = servers.manager
        var wanted: [MCPServerConfiguration] = []
        if !selection.servers.isEmpty {
            // The manager keeps one configuration per identifier.
            let configured = Dictionary(uniqueKeysWithValues: await manager.configurations.map { ($0.id, $0) })
            wanted = selection.servers.compactMap { configured[$0] }.filter(\.isEnabled)
        }
        guard !wanted.isEmpty else {
            offered.withLock { $0 = ServerToolTable(servers: []) }
            return Preparation()
        }
        let statuses = await manager.statuses
        let starting = wanted.filter { statuses[$0.id]?.isRunning != true }.map(\.name)
        if !starting.isEmpty { waiting(starting) }

        let identifiers = wanted.map(\.id)
        let fetch = Task { await manager.tools(of: identifiers) }
        preparing.withLock { $0 = fetch }
        if isStopped() { fetch.cancel() }
        let lists = await fetch.value
        preparing.withLock { $0 = nil }

        // A server can be running and still not give its list: it was asked again because
        // the list had gone stale. That is told apart from one that could not be started,
        // because seeing the server running does not put it right.
        var after: [UUID: MCPServerStatus] = [:]
        if lists.contains(where: { $0.failure != nil }) { after = await manager.statuses }
        var found: [ServerToolTable.Server] = []
        var preparation = Preparation()
        for (configuration, list) in zip(wanted, lists) {
            if let failure = list.failure {
                preparation.unavailable.append(
                    ServerProblem(
                        serverID: configuration.id,
                        serverName: configuration.name,
                        reason: failure.message,
                        isRunning: after[configuration.id]?.isRunning == true
                    )
                )
            } else {
                found.append(
                    ServerToolTable.Server(
                        id: configuration.id,
                        name: configuration.name,
                        tools: list.tools,
                        definition: list.definition
                    )
                )
            }
        }
        let table = ServerToolTable(servers: found)
        offered.withLock { $0 = table }
        return preparation
    }

    /// Marks a call with the server and the tool it is for, when its name is one a
    /// server's tool is offered under. Other calls come back as they are.
    public nonisolated func annotated(_ call: ToolCall) -> ToolCall {
        var call = call
        call.server = offered.withLock { $0[call.name] }?.reference
        return call
    }

    /// Checks a call's name and arguments without running anything.
    ///
    /// - Parameter offered: The tools the turn offers, as for ``execute(_:offered:isStopped:)``.
    /// - Returns: `nil` if the call is well formed, or the error result ``execute(_:offered:isStopped:)``
    ///   would return for it. The loop uses this to count malformed calls towards
    ///   ``ToolSessionProfile/malformedCallRetryLimit``.
    public nonisolated func validate(_ call: ToolCall, offered: [ToolKind]? = nil) -> ToolResult? {
        do {
            if let tool = self.offered.withLock({ $0[call.name] }) {
                try tool.check(call)
            } else if let tool = offeredSkillTool(named: call.name) {
                _ = try SkillRequest.parse(call, as: tool)
            } else if call.name == ImageTool.name, offersImageTool {
                _ = try ImageTool.parse(call, limits: limits, editing: editsImages)
            } else if call.name == VideoTool.name, offersVideoTool {
                _ = try VideoTool.parse(call, limits: limits)
            } else {
                _ = try parse(call, offered: tools(offered))
            }
            return nil
        } catch {
            return Self.failed(call, error)
        }
    }

    /// Checks a call to a built-in tool. A name that is no tool the turn offers fails with
    /// the names of all that are, the skill tools, the image tool and the servers' included.
    private nonisolated func parse(_ call: ToolCall, offered: [ToolKind]) throws(ToolFailure) -> ToolRequest {
        try ToolRequest.parse(call, offered: offered, otherNames: otherToolNames, limits: limits)
    }

    /// Runs one tool call: checks it, keeps it inside the working folder, asks permission
    /// if it modifies anything, and carries it out.
    ///
    /// It never throws. Whatever goes wrong becomes the text of a result with
    /// ``AppCore/ToolResult/isError`` set, which is returned to the model like any other.
    /// A call the user denies comes back with ``AppCore/ToolResult/wasDenied`` set.
    ///
    /// Cancelling the task that calls this, or calling ``cancel()``, stops the call: a
    /// running command is killed, and a call waiting for permission is not carried out.
    ///
    /// - Parameter offered: The tools the turn offers: the ones the user left on in
    ///   Settings > Agent. A call to any other tool is answered with an error and does
    ///   nothing. `nil` is every tool of the session's type; a tool that type does not
    ///   have cannot be added here.
    /// - Parameter isStopped: Whether the turn the call belongs to has been stopped. Asked
    ///   once ``cancel()`` can reach the call, so that a stop from any moment on ends it:
    ///   one that came just before, while the call was on its way here, found nothing to
    ///   cancel. Such a call is answered as stopped. It asks nothing and does nothing.
    /// - Parameter images: The images of the conversation so far, in order
    ///   (``ConversationImages/of(_:)``): the pictures `generate_image` can start from, by
    ///   their places in this list. Not used by any other tool.
    /// - Parameter imageProgress: Told where an image has got to while `generate_image`
    ///   makes it: the image model loading, the prompt being read, each step, the decode.
    ///   Not called for any other tool.
    /// - Parameter videoProgress: Told where a video has got to while `generate_video`
    ///   makes it, in the same stages. Not called for any other tool.
    public func execute(
        _ call: ToolCall,
        offered: [ToolKind]? = nil,
        isStopped: @Sendable () -> Bool = { false },
        images: [Attachment] = [],
        imageProgress: @escaping @Sendable (ImageGenerationProgress) -> Void = { _ in },
        videoProgress: @escaping @Sendable (VideoGenerationProgress) -> Void = { _ in }
    ) async -> ToolResult {
        let previous = latest
        let tools = tools(offered)
        let progress = MediaProgress(image: imageProgress, video: videoProgress)
        let task = Task {
            _ = await previous?.value
            return await perform(call, offered: tools, images: images, progress: progress)
        }
        latest = task
        callCount += 1
        let key = callCount
        running.withLock { $0[key] = task }
        defer { running.withLock { $0[key] = nil } }
        if isStopped() { task.cancel() }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Stop: ends every call that is running or waiting, at once. A running command is
    /// killed together with everything it started. Calls made afterwards run normally.
    public nonisolated func cancel() {
        running.withLock { calls in
            for call in calls.values { call.cancel() }
        }
        preparing.withLock { $0?.cancel() }
    }

    /// How many calls have been made and have not returned yet: the one running and the
    /// ones waiting behind it.
    nonisolated var callsInFlight: Int {
        running.withLock { $0.count }
    }

    // MARK: What the window needs

    /// The files this session has created or changed with `write_file` and `edit_file`, in
    /// the order they were first touched. Kept in memory only. What a command changed is
    /// not known and not listed.
    public var changedFiles: [ChangedFile] { changes }

    /// The working folder's permission setting, as this session sees it.
    public func permissionMode() async -> PermissionMode {
        await gate.mode()
    }

    /// Changes the working folder's permission setting: saved for a persisted chat, kept
    /// for the life of this session for an anonymous one.
    public func setPermissionMode(_ mode: PermissionMode) async throws {
        try await gate.setMode(mode)
    }

    /// Makes every server tool this chat allowed for itself ask again. It concerns an
    /// anonymous chat, whose "always allow" is the session's own and is listed nowhere. A
    /// persisted chat's grants are the saved ones (Settings > MCP Servers).
    public func forgetServerToolGrants() async {
        await gate.forgetSessionGrants()
    }

    // MARK: Running a call

    /// The built-in tools a turn may call: those the session offers that the turn offers.
    private nonisolated func tools(_ offered: [ToolKind]?) -> [ToolKind] {
        builtInTools.filter { offered?.contains($0) ?? true }
    }

    /// Runs a call and times it on the session's clock: from here, where the call begins
    /// to run (the wait behind an earlier call is over), to its result. The time the user
    /// took to answer a permission prompt is taken off: it is not the tool's.
    ///
    /// A call that was denied has no duration, because nothing ran. One that failed, or
    /// was stopped, has the time until then.
    private func perform(
        _ call: ToolCall,
        offered: [ToolKind],
        images: [Attachment],
        progress: MediaProgress
    ) async -> ToolResult {
        let began = clock.now()
        permissionWait = .zero
        var result: ToolResult
        do {
            result = try await run(call, offered: offered, images: images, progress: progress)
        } catch {
            result = Self.failed(call, error)
        }
        if !result.wasDenied {
            result.durationMs = Self.milliseconds(clock.now() - began - permissionWait)
        }
        return result
    }

    /// A span of the session's clock as milliseconds, never negative.
    static func milliseconds(_ span: Duration) -> Double {
        let (seconds, attoseconds) = span.components
        return max(0, Double(seconds) * 1000 + Double(attoseconds) * 1e-15)
    }

    private func run(
        _ call: ToolCall,
        offered: [ToolKind],
        images: [Attachment],
        progress: MediaProgress
    ) async throws(ToolFailure) -> ToolResult {
        guard !Task.isCancelled else { throw .stopped }
        if let tool = self.offered.withLock({ $0[call.name] }) {
            return try await callServer(tool, call)
        }
        // The image tool works without a folder. It is the turn's when the turn was given
        // an image model.
        if call.name == ImageTool.name, offersImageTool, let model = imageModel.withLock({ $0 }), let inference {
            return try await makeImage(call, with: model, using: inference, images: images, progress: progress.image)
        }
        // So does the video tool, when the turn was given a video model.
        if call.name == VideoTool.name, offersVideoTool, let model = videoModel.withLock({ $0 }), let inference {
            return try await makeVideo(call, with: model, using: inference, progress: progress.video)
        }
        // A session without a folder has no built-in tools: any other name is unknown to it.
        guard let folder else { throw ToolRequest.unknownTool(call, offered: otherToolNames) }
        if let tool = offeredSkillTool(named: call.name), let skillStore {
            return try await callSkillTool(tool, call, in: folder, store: skillStore)
        }
        let request = try parse(call, offered: offered)
        // Before anything is read, written, run or asked about: the folder must still be
        // the one this session is for. See `WorkingFolder.isInPlace`. A server's tool does
        // not work in the folder and its permission was not given for it, so only the
        // built-in tools are held to this.
        try folder.verifyInPlace()
        let (limits, clock) = (limits, clock)

        switch request {
        case .listFiles(let path, let recursive, let maxDepth):
            return try await Self.succeeded(call) { () throws(ToolFailure) in
                try ListFilesTool.run(
                    path: path,
                    recursive: recursive,
                    maxDepth: maxDepth,
                    in: folder,
                    limits: limits,
                    shouldStop: { Task.isCancelled }
                )
            }

        case .readFile(let path, let startLine, let endLine):
            return try await Self.succeeded(call) { () throws(ToolFailure) in
                try ReadFileTool.run(path: path, startLine: startLine, endLine: endLine, in: folder, limits: limits)
            }

        case .search(let glob, let regex, let path, let ignoreCase):
            let deadline = clock.now() + limits.searchTimeLimit
            return try await Self.succeeded(call) { () throws(ToolFailure) in
                try SearchTool.run(
                    glob: glob,
                    regex: regex,
                    path: path,
                    ignoreCase: ignoreCase,
                    in: folder,
                    limits: limits,
                    interruption: { Task.isCancelled ? .cancelled : clock.now() >= deadline ? .timeLimit : nil }
                )
            }

        case .writeFile(let path, let content):
            return try await change(call, in: folder) { () throws(ToolFailure) in
                try FileChange.prepareWrite(path: path, content: content, in: folder, limits: limits)
            }

        case .editFile(let path, let oldText, let newText, let replaceAll):
            return try await change(call, in: folder) { () throws(ToolFailure) in
                try FileChange.prepareEdit(
                    path: path,
                    oldText: oldText,
                    newText: newText,
                    replaceAll: replaceAll,
                    in: folder,
                    limits: limits
                )
            }

        case .runCommand(let command, let timeoutSeconds):
            let prepared = PreparedCommand(command: command, timeLimitSeconds: timeoutSeconds)
            guard let authorization = try await permission(for: prepared, call, in: folder) else {
                return Self.denied(call)
            }
            let outcome = try await CommandRunner.run(
                authorization,
                in: folder,
                shell: shell,
                limits: limits,
                clock: clock
            )
            return Self.report(outcome, of: prepared, for: call)
        }
    }

    /// `generate_image`: check the call, have the image made, and keep it with the result
    /// as a PNG. Nothing is asked: the image changes nothing on the Mac. Stop ends it at
    /// the image model's next step.
    ///
    /// A call that names a picture of the conversation (`image`) starts from it: the
    /// picture goes to the image model with the prompt, and the image is made at the
    /// picture's own proportions unless a shape was asked for.
    ///
    /// What goes wrong becomes a result the model can read. An `InferenceError` explains
    /// itself in the app's own words, which hold nothing of the conversation.
    private func makeImage(
        _ call: ToolCall,
        with model: ModelDescriptor,
        using inference: any InferenceServing,
        images: [Attachment],
        progress: @escaping @Sendable (ImageGenerationProgress) -> Void
    ) async throws(ToolFailure) -> ToolResult {
        let editing = model.editsImages
        let request = try ImageTool.parse(call, limits: limits, editing: editing)
        let start = try request.source.map { source throws(ToolFailure) in
            try ConversationImages.pick(source, in: images)
        }
        let size = try Self.size(of: request, startingFrom: start?.image)
        let generation = ImageGenerationRequest(
            prompt: request.prompt,
            width: size.width,
            height: size.height,
            seed: imageSeed(),
            references: start?.image.data.map { [$0] } ?? []
        )
        let made: Result<GeneratedPixels, any Error>
        do {
            made = .success(try await inference.generateImage(generation, using: model, progress: progress))
        } catch {
            made = .failure(error)
        }
        guard !Task.isCancelled else { throw .stopped }
        switch made {
        case .success(let pixels):
            guard let png = await Self.png(of: pixels) else {
                throw ToolFailure(ImageTool.failedResult(ImageTool.notEncodedReason))
            }
            return ToolResult(
                callID: call.id,
                toolName: call.name,
                content: ImageTool.madeResult(
                    request,
                    width: pixels.width,
                    height: pixels.height,
                    number: editing ? images.count + 1 : nil,
                    from: start?.number
                ),
                attachments: [ImageTool.attachment(png: png)]
            )
        case .failure(let error):
            // An error of another type could quote anything, so only its type is passed on.
            let known = (error as? InferenceError) ?? .generationFailed(detail: String(reflecting: type(of: error)))
            throw ToolFailure(ImageTool.failedResult(known.userMessage))
        }
    }

    /// The size an image is made at: the shape asked for; else, starting from a picture,
    /// that picture's own proportions as the image model reads it
    /// (`ImageGenerationRequest.referenceSize`); else square.
    static func size(
        of request: ImageTool.Request,
        startingFrom picture: Attachment?
    ) throws(ToolFailure) -> (width: Int, height: Int) {
        if let shape = request.shape { return (shape.width, shape.height) }
        guard let picture else { return (ImageShape.square.width, ImageShape.square.height) }
        guard let data = picture.data, let pixels = ImageTool.pixelSize(of: data) else {
            throw ToolFailure(ImageTool.unreadableImage)
        }
        guard let size = ImageGenerationRequest.referenceSize(width: pixels.width, height: pixels.height) else {
            throw ToolFailure(ImageTool.tooSmallImage)
        }
        return size
    }

    /// Encodes away from the actor: a megapixel takes a moment.
    @concurrent
    private static func png(of pixels: GeneratedPixels) async -> Data? {
        PNGEncoder.encode(pixels)
    }

    /// `generate_video`: check the call, have the video made, and keep it with the result
    /// as an MP4. Nothing is asked: the video changes nothing on the Mac. Stop ends it at
    /// the video model's next step.
    ///
    /// What goes wrong becomes a result the model can read. An `InferenceError` explains
    /// itself in the app's own words, which hold nothing of the conversation.
    private func makeVideo(
        _ call: ToolCall,
        with model: ModelDescriptor,
        using inference: any InferenceServing,
        progress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws(ToolFailure) -> ToolResult {
        let request = try VideoTool.parse(call, limits: limits)
        let generation = request.generation(seed: videoSeed())
        let made: Result<GeneratedVideo, any Error>
        do {
            made = .success(try await inference.generateVideo(generation, using: model, progress: progress))
        } catch {
            made = .failure(error)
        }
        guard !Task.isCancelled else { throw .stopped }
        switch made {
        case .success(let video):
            guard let mp4 = await Self.mp4(of: video) else {
                throw ToolFailure(VideoTool.failedResult(VideoTool.notEncodedReason))
            }
            return ToolResult(
                callID: call.id,
                toolName: call.name,
                content: VideoTool.madeResult(
                    request,
                    width: video.width,
                    height: video.height,
                    seconds: video.seconds
                ),
                attachments: [VideoTool.attachment(mp4: mp4)]
            )
        case .failure(let error):
            // An error of another type could quote anything, so only its type is passed on.
            let known = (error as? InferenceError) ?? .generationFailed(detail: String(reflecting: type(of: error)))
            throw ToolFailure(VideoTool.failedResult(known.userMessage))
        }
    }

    /// Encodes away from the actor: seconds of frames take a moment.
    @concurrent
    private static func mp4(of video: GeneratedVideo) async -> Data? {
        await MP4Encoder.encode(video)
    }

    /// A tool of an MCP server: check that nothing required is missing, ask, and send the
    /// call. Every such call asks, whatever the server says the tool does.
    private func callServer(_ tool: OfferedServerTool, _ call: ToolCall) async throws(ToolFailure) -> ToolResult {
        try tool.check(call)
        let prepared = PreparedServerCall(
            server: tool.reference,
            arguments: call.arguments,
            timeLimitSeconds: limits.serverCallTimeoutSeconds,
            serverDefinition: tool.definition
        )
        guard let authorization = try await permission(for: prepared, call) else { return Self.denied(call) }
        let outcome = await ServerToolCall.perform(authorization, using: servers.manager)
        // Stopped. Before the call was sent, nothing happened; after, the client has told
        // the server, which may have acted all the same, and the result says so.
        guard !Task.isCancelled else { throw ServerToolCall.stopped(after: outcome) }
        return ServerToolCall.report(outcome, for: call, limits: limits)
    }

    /// `use_skill`, `save_skill` and `remove_skill`. Reading a skill asks nothing. Saving
    /// or removing one is worked out, shown to the user, who is asked every time, and then
    /// handed to the store.
    private func callSkillTool(
        _ tool: SkillTool,
        _ call: ToolCall,
        in folder: WorkingFolder,
        store: any SkillStore
    ) async throws(ToolFailure) -> ToolResult {
        let request = try SkillRequest.parse(call, as: tool)
        let limits = limits
        if case .remove(let name) = request {
            let prepared = try await SkillAccess.prepareRemoval(of: name, store: store, limits: limits)
            guard let authorization = try await permission(for: prepared, call) else { return Self.denied(call) }
            let message = try await SkillAccess.remove(authorization, from: store)
            return ToolResult(callID: call.id, toolName: call.name, content: message)
        }
        guard case .use(let name, let file) = request else {
            // A folder to copy is a folder of the working folder, which must be in place.
            try folder.verifyInPlace()
            let prepared: PreparedSkillSave
            switch try await SkillAccess.prepare(request, in: folder, store: store, limits: limits) {
            case .unchanged(let message): return ToolResult(callID: call.id, toolName: call.name, content: message)
            case .save(let save): prepared = save
            }
            guard let authorization = try await permission(for: prepared, call, in: folder) else {
                return Self.denied(call)
            }
            let message = try await SkillAccess.apply(authorization, in: folder, to: store)
            return ToolResult(callID: call.id, toolName: call.name, content: message)
        }
        // Read as the folder holds it now, so a skill saved earlier in the turn can be used.
        let usable = await usableSkills(in: store)
        guard let skill = usable.first(where: { $0.name == name }) else {
            throw SkillAccess.unknownSkill(name, among: usable)
        }
        return try await Self.succeeded(call) { () throws(ToolFailure) in
            try SkillAccess.read(skill, file: file, limits: limits)
        }
    }

    /// `write_file` and `edit_file`: work the change out, ask, write, and note the file.
    private func change(
        _ call: ToolCall,
        in folder: WorkingFolder,
        prepare: @Sendable () throws(ToolFailure) -> FileChange.Preparation
    ) async throws(ToolFailure) -> ToolResult {
        let prepared: PreparedFileChange
        switch try await Self.offActor(prepare) {
        case .unchanged(let message): return ToolResult(callID: call.id, toolName: call.name, content: message)
        case .change(let change): prepared = change
        }
        guard let authorization = try await permission(for: prepared, call, in: folder) else {
            return Self.denied(call)
        }
        let message = try await Self.offActor { () throws(ToolFailure) in
            try FileChange.apply(authorization, in: folder)
        }
        // A file this session created stays "created" however often it is changed afterwards.
        if !changes.contains(where: { $0.path == prepared.preview.path }) {
            changes.append(ChangedFile(path: prepared.preview.path, change: prepared.preview.change))
        }
        return ToolResult(callID: call.id, toolName: call.name, content: message)
    }

    /// Takes a modifying action through the gate.
    ///
    /// - Parameter folder: The working folder a built-in tool acts in, which is checked
    ///   again once the user has answered. `nil` for a server's tool.
    /// - Returns: The authorization to carry it out, or `nil` if the user denied it.
    /// - Throws: `ToolFailure.stopped` if the call was stopped while the user was being
    ///   asked. That is not a denial, and the model is not told it was one.
    private func permission<Action: GatedAction>(
        for action: Action,
        _ call: ToolCall,
        in folder: WorkingFolder? = nil
    ) async throws(ToolFailure) -> Authorization<Action>? {
        // Under "always allow" this returns at once; under "ask" it takes as long as the
        // user does. Either way the wait is not time the tool spent.
        let asked = clock.now()
        let authorization = await gate.authorize(action, for: call)
        permissionWait += clock.now() - asked
        guard !Task.isCancelled else { throw .stopped }
        // The user may have taken a while to answer. What they approved was for this
        // folder; if it is no longer in place, it is not carried out.
        if authorization != nil { try folder?.verifyInPlace() }
        return authorization
    }

    /// Runs file work away from the actor, so that a long search does not keep the window
    /// from reading ``changedFiles``.
    @concurrent
    private static func offActor<Value: Sendable>(
        _ work: @Sendable () throws(ToolFailure) -> Value
    ) async throws(ToolFailure) -> Value {
        try work()
    }

    // MARK: Results

    private static func succeeded(
        _ call: ToolCall,
        with output: @Sendable () throws(ToolFailure) -> String
    ) async throws(ToolFailure) -> ToolResult {
        ToolResult(callID: call.id, toolName: call.name, content: try await offActor(output))
    }

    private static func failed(_ call: ToolCall, _ failure: ToolFailure) -> ToolResult {
        ToolResult(callID: call.id, toolName: call.name, content: failure.message, isError: true)
    }

    private static func denied(_ call: ToolCall) -> ToolResult {
        ToolResult(
            callID: call.id,
            toolName: call.name,
            content: "The user denied permission for this. Do not try the same thing again:"
                + " do it another way, or ask the user what they want.",
            isError: true,
            wasDenied: true
        )
    }

    /// Where an image or a video being made has got to, for its call's row: the two ways
    /// ``execute(_:offered:isStopped:images:imageProgress:videoProgress:)`` is told, handed
    /// on together to the one place that makes each.
    struct MediaProgress: Sendable {
        var image: @Sendable (ImageGenerationProgress) -> Void
        var video: @Sendable (VideoGenerationProgress) -> Void
    }

    /// The exit status, or how the command was ended, and then its output.
    static func report(_ outcome: CommandOutcome, of command: PreparedCommand, for call: ToolCall) -> ToolResult {
        let heading =
            switch outcome.ending {
            case .exited(let status): "Exit status: \(status)"
            case .signalled(let signal): "The command was ended by signal \(signal)."
            case .timedOut:
                "The command did not finish within \(command.timeLimitSeconds) seconds and was stopped."
                    + " Its output up to then:"
            case .cancelled: ToolFailure.stopped.message + " Its output up to then:"
            }
        return ToolResult(
            callID: call.id,
            toolName: call.name,
            content: heading + "\n" + (outcome.output.isEmpty ? "(no output)" : outcome.output),
            isError: outcome.ending != .exited(status: 0)
        )
    }
}
