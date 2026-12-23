import AgentTools
import AppCore
import Foundation
import Observation

/// The tool side of one chat: its tool loop, the working folder's permission setting, the
/// permission request waiting for an answer, and the files the session changed.
///
/// A plain chat has one too, with nothing in it. The chat view model owns it, decides when
/// a turn runs, and tells it what the turn reports; the message box, the permission prompt
/// and the inspector read it.
///
/// Nothing here is saved by this object. The permission setting is saved, for a persisted
/// chat only, by the tool session itself (`ToolSession.setPermissionMode`); an anonymous
/// chat's stays in the session's memory. The working folder is saved with the chat, by the
/// chat's store. Nothing is logged.
@MainActor
@Observable
final class ToolSessionViewModel {
    static let permissionFailure = "The permission setting for this folder could not be saved."
    static let noFolderHelp =
        "This chat has no working folder. MCP tools ask unless you granted permission for that tool."
    static let alwaysAllowTitle = "Always allow changes in this folder?"
    static let folderMovedProblem =
        "The working folder is not where it was: it was moved or deleted, or its path now leads to another folder."

    @ObservationIgnored private let environment: AppEnvironment
    @ObservationIgnored private let privacyMode: PrivacyMode

    /// The chat's tool loop, once it is an agent chat: with a working folder that exists,
    /// or with no folder at all (it then offers only its servers' tools). `nil` for a
    /// plain chat, and for an agent chat whose folder cannot be used.
    private(set) var loop: ToolLoop?
    /// The servers the last turn wanted tools from and could not get them from.
    private(set) var serverProblems: [ServerProblem] = []
    /// Why the chat's working folder cannot be used, when it cannot: it no longer exists,
    /// or it is not a folder.
    private(set) var folderProblem: String?
    /// The working folder's setting, as last read from the session.
    private(set) var permissionMode: PermissionMode = .ask
    /// The modifying call waiting for the user's decision. At most one: tools run one at a time.
    private(set) var pendingRequest: PermissionRequest? {
        didSet {
            pendingPrompt = pendingRequest.map { PermissionPromptContent($0, privacyMode: privacyMode) }
            // Whatever the call is, a file change, a command or a server's tool.
            if (oldValue == nil) != (pendingRequest == nil) { onPendingRequestChange?() }
        }
    }
    /// Told when a request starts or stops waiting. The chat passes it on to the sidebar.
    @ObservationIgnored var onPendingRequestChange: (@MainActor () -> Void)?
    /// What the prompt for ``pendingRequest`` says. Worked out once, when the request
    /// arrives: a diff can be thousands of lines.
    private(set) var pendingPrompt: PermissionPromptContent?
    /// The files the session created or changed, in the order they were first touched. In
    /// memory only, so it starts empty when a saved chat is opened again.
    private(set) var changedFiles: [ChangedFile] = []
    /// A permission setting that could not be saved. Shown over the message box and in the
    /// permission menu.
    private(set) var errorMessage: String?
    /// Whether the user is being asked to confirm "always allow" from the message box.
    var isConfirmingAlwaysAllow = false
    /// Whether the inspector pane is showing.
    var isInspectorPresented = false

    @ObservationIgnored private(set) var modeTask: Task<Void, Never>?
    @ObservationIgnored private(set) var followTask: Task<Void, Never>?

    init(environment: AppEnvironment, privacyMode: PrivacyMode) {
        self.environment = environment
        self.privacyMode = privacyMode
    }

    // MARK: The session

    /// The session's working folder: absolute, with symbolic links resolved.
    var workingFolder: String? { loop?.session.workingFolder }

    /// Makes the chat's tool loop. A loop that was there before (the folder or the type was
    /// changed before the first message) is stopped and replaced.
    ///
    /// - Parameter folder: The working folder, or `nil` for none: an agent chat can do
    ///   without one, and then has only the tools of its MCP servers. Whether it may send
    ///   with neither is the chat's to say.
    /// - Returns: The folder as the session names it, or `nil` when there is none or it
    ///   cannot be used, in which case ``folderProblem`` says why.
    @discardableResult
    func open(folder: String?, as sessionType: SessionType) -> String? {
        close()
        guard folder != nil || sessionType == .agent else { return nil }
        do {
            let loop = try ToolLoop(
                inference: environment.inference,
                workingFolder: folder,
                sessionType: sessionType,
                privacyMode: privacyMode,
                permissionStore: environment.permissions,
                servers: environment.servers.access,
                skills: environment.skills.store,
                shell: environment.commandShell,
                now: environment.now
            )
            self.loop = loop
            follow()
            return loop.session.workingFolder
        } catch {
            folderProblem = error.explanation
            return nil
        }
    }

    /// Checks that the session's folder is still the directory it was opened on, and its
    /// permission given for. If it was moved or deleted, or its path now leads somewhere
    /// else (a symbolic link put in its place), the session is closed and ``folderProblem``
    /// says so: the chat must be given a folder again, and the folder chosen then gets a
    /// session, and a permission setting, of its own.
    ///
    /// - Returns: Whether the folder is in place. True for a chat with no session.
    @discardableResult
    func checkFolderInPlace() -> Bool {
        guard let session = loop?.session, !session.isWorkingFolderInPlace else { return true }
        close()
        folderProblem = Self.folderMovedProblem
        return false
    }

    /// Ends the session: stops whatever it is doing and forgets what it changed. An
    /// anonymous chat's "always allow" goes with it.
    func close() {
        loop?.stop()
        loop = nil
        followTask?.cancel()
        followTask = nil
        folderProblem = nil
        permissionMode = .ask
        pendingRequest = nil
        serverProblems = []
        changedFiles = []
        errorMessage = nil
        isConfirmingAlwaysAllow = false
    }

    /// Reads the folder's setting and the changed files from the session.
    func refresh() async {
        guard let session = loop?.session else { return }
        let mode = await session.permissionMode()
        let files = await session.changedFiles
        // The session may have been replaced while it was being asked.
        guard session === loop?.session else { return }
        permissionMode = mode
        changedFiles = files
    }

    /// Keeps the permission setting current while the chat is open: "always allow" can be
    /// revoked in Settings, or granted in another chat that works in the same folder. An
    /// anonymous chat's setting is its own, and a chat without a working folder has no
    /// folder setting, so neither has anything to follow.
    private func follow() {
        guard privacyMode == .persisted, workingFolder != nil else {
            followTask = Task { await refresh() }
            return
        }
        let changes = environment.permissionCatalog.changes()
        // The task does not keep this object alive: a chat that is let go of without being
        // closed stops listening (see `deinit`).
        followTask = Task { [weak self] in
            await self?.refresh()
            for await _ in changes {
                await self?.refresh()
            }
        }
    }

    isolated deinit {
        followTask?.cancel()
    }

    // MARK: The permission setting

    /// The message box's name for the setting in effect.
    var permissionLabel: String { Self.label(for: permissionMode) }

    var permissionSymbolName: String {
        switch permissionMode {
        case .ask: "hand.raised"
        case .alwaysAllow: "checkmark.shield"
        }
    }

    /// What the setting in effect means, for its button's tooltip.
    var permissionHelp: String {
        guard workingFolder != nil else { return Self.noFolderHelp }
        return switch permissionMode {
        case .ask: "The model asks before it changes a file or runs a command in this folder."
        case .alwaysAllow: "The model changes files and runs commands in this folder without asking."
        }
    }

    static func label(for mode: PermissionMode) -> String {
        switch mode {
        case .ask: "Ask First"
        case .alwaysAllow: "Always Allow"
        }
    }

    /// What the confirmation says before "always allow" is set from the message box.
    var alwaysAllowExplanation: String {
        PermissionPromptContent.alwaysAllowExplanation(for: workingFolder ?? "this folder")
    }

    /// The message box's choice. Going back to "ask" happens at once. "Always allow" is what
    /// lets commands run unreviewed, so it is confirmed first.
    func choosePermissionMode(_ mode: PermissionMode) {
        guard workingFolder != nil, mode != permissionMode else { return }
        switch mode {
        case .ask: setPermissionMode(.ask)
        case .alwaysAllow: isConfirmingAlwaysAllow = true
        }
    }

    /// The user confirmed "always allow" for this folder.
    func confirmAlwaysAllow() {
        isConfirmingAlwaysAllow = false
        setPermissionMode(.alwaysAllow)
    }

    func cancelAlwaysAllow() {
        isConfirmingAlwaysAllow = false
    }

    /// Changes the setting through the session, which saves it for a persisted chat and
    /// keeps it in memory for an anonymous one.
    private func setPermissionMode(_ mode: PermissionMode) {
        guard let session = loop?.session else { return }
        let previous = modeTask
        modeTask = Task {
            await previous?.value
            do {
                try await session.setPermissionMode(mode)
                errorMessage = nil
            } catch {
                errorMessage = Self.permissionFailure
            }
            await refresh()
        }
    }

    // MARK: Servers

    /// A turn is about to run with these servers switched on, and with the skills the user
    /// has on. This waits for the session, and the turn may be stopped meanwhile, so
    /// nothing else is changed here.
    func beginTurn(servers: [UUID], skills: SkillChoice) async {
        await loop?.session.setServers(servers)
        await loop?.session.setSkills(skills)
    }

    /// The turn is given to the loop. What the last turn could not reach is forgotten:
    /// this one finds out again. A turn that was stopped before it began finds out
    /// nothing, and leaves what the last one found in place.
    func turnStarted() {
        serverProblems = []
    }

    /// The turn could not get tools from these servers, and goes ahead without them.
    func serversUnavailable(_ problems: [ServerProblem]) {
        serverProblems = problems
    }

    /// What the last turn found wrong with a server, if anything.
    func problem(with serverID: UUID) -> ServerProblem? {
        for problem in serverProblems where problem.serverID == serverID {
            return problem
        }
        return nil
    }

    // MARK: The permission prompt

    /// The turn asked for the user's decision on a modifying call.
    func permissionRequested(_ request: PermissionRequest) {
        pendingRequest = request
    }

    /// A call has its result, so a request about it is over: answered, or withdrawn by Stop.
    func callFinished(_ callID: String) {
        if pendingRequest?.callID == callID {
            pendingRequest = nil
        }
    }

    /// The turn is over. Nothing can still be waiting.
    func turnEnded() {
        pendingRequest = nil
    }

    /// The user's decision on the request that is waiting. The call is carried out, or
    /// refused, by the tool session; this only passes the answer on.
    func answer(_ decision: PermissionDecision) {
        guard let request = pendingRequest, let loop else { return }
        pendingRequest = nil
        loop.answer(decision, to: request)
    }

    // MARK: Changed files

    /// Shows a changed file in the Finder. The user's own action.
    func reveal(_ file: ChangedFile) {
        guard let workingFolder else { return }
        environment.fileRevealer.reveal(URL(filePath: workingFolder).appending(path: file.path))
    }

    /// The symbol for a changed file's row.
    func symbolName(for file: ChangedFile) -> String {
        switch file.change {
        case .created: "plus.square"
        case .modified: "pencil.circle"
        }
    }

    /// A changed file's own name. The list of changed files leads with it, and has where the
    /// file is (``folder(of:)``) under it.
    func name(of file: ChangedFile) -> String {
        (file.path as NSString).lastPathComponent
    }

    /// The folder a changed file is in, below the working folder. `nil` for one that is in
    /// the working folder itself.
    func folder(of file: ChangedFile) -> String? {
        let folder = (file.path as NSString).deletingLastPathComponent
        return folder.isEmpty ? nil : folder
    }

    func changeLabel(for file: ChangedFile) -> String {
        switch file.change {
        case .created: "Created"
        case .modified: "Modified"
        }
    }
}
