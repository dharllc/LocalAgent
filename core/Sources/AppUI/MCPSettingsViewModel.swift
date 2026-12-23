import AgentTools
import AppCore
import AppKit
import Foundation
import MCPClient
import Observation
import Persistence

/// Settings > MCP Servers: the servers the user added, what each one's process is doing,
/// its tools with their switches and permissions, and the calls made to it since the app
/// was launched. See docs/spec/mcp.md, "Settings".
///
/// What is shown comes from the app's ``ServerDirectory``. Every change made here is saved
/// through the directory's store and then read back by the directory, so the server manager
/// has it before any chat's next turn.
///
/// A server's error output and its statistics are held here in memory, for display. Nothing
/// here is logged, and neither of those is saved.
@MainActor
@Observable
final class MCPSettingsViewModel {
    /// Said where servers are added (docs/decisions.md, 0009).
    static let explanation =
        "A server is a program on this Mac that LocalAgent starts. What that program does, including using the "
        + "network, is up to the program. The built-in MCP client uses local processes only."
    /// Said where an environment variable is entered.
    static let secretsNote =
        "Values are stored unencrypted in the file mcp.json, beside the app's database. \"Delete everything\" "
        + "in Privacy removes the file."
    static let commandExample = "npx -y @example/server /path"
    static let commandNote =
        "The command is one program. If you enter a whole command line, it is split into the program and its "
        + "arguments when you save."
    static let argumentsNote =
        "Each row is one argument, passed to the program exactly as written. It may contain spaces."
    static let toolsNote =
        "A tool that is switched off is never offered to a model. A call asks first unless its tool is set to "
        + "Always Allow."
    static let importNote =
        "Paste what you copied: the JSON other apps keep their MCP servers in, one server's settings, or a "
        + "command line such as npx -y @example/server /path. Only servers that are local programs are added."
    static let setupNote =
        "Three ways to add a server: paste what its README gives you, hand the job to a coding agent, or fill in "
        + "the form. Servers are kept in the file mcp.json, which you or a coding agent can also edit directly; "
        + "LocalAgent follows the file as it changes."
    static let agentPromptCopied =
        "Copied. Paste it into your coding agent and say which server you want on its first line."
    static let pathCopied = "The path was copied."
    static let detailsCopied = "The details were copied."
    static let nothingToPaste = "The clipboard holds no text."
    static let grantsRevokedNotice =
        "What this server starts was changed, so Always Allow was taken back from its tools: each asks again."
    static let fileProblemTitle = "mcp.json could not be read"
    static let fileProblemAdvice =
        "The servers from the last good read stay in use, and LocalAgent does not write the file until it reads "
        + "again. Fix the file, or hand the message to a coding agent."
    static let importExample =
        "{\"mcpServers\": {\"files\": {\"command\": \"npx\", \"args\": [\"-y\", \"@example/server\", \"/path\"]}}}"
    static let emptyMessage = "No servers yet."
    static let toolsUnknownMessage = "Test the server to see its tools."
    static let noToolsMessage = "The server offers no tools."
    static let noCallsMessage = "No calls since the app was launched."
    static let noCostMessage = "No tool is offered, so nothing is added to the prompt."
    static let removalMessage = "Its tools' permissions are removed with it. This cannot be undone."
    static let saveFailure = "The server could not be saved."
    static let removeFailure = "The server could not be removed."
    static let importFailure = "The servers could not be saved."
    static let permissionFailure = "The tool's permission could not be saved."
    static let deletedMeanwhile = "Everything was deleted, so this change was not made."

    /// One entry of the servers file in the list: a server, or an entry that is not one.
    struct ServerRow: Identifiable, Hashable {
        var id: UUID
        var name: String
        /// Whether the entry is a server the app can start. One that is not has no switch
        /// and no details: it is shown with the reason.
        var isUsable: Bool
        var isEnabled: Bool
        /// Whether it works: the state that colours the mark, with its word and symbol.
        var mark: ServerMark
        /// Said on the row when what the server starts was changed: its tools ask again.
        var changeNotice: String?

        var state: ServerMark.State { mark.state }
        /// For example "Running · 3 tools".
        var statusText: String { mark.word }
        /// Why a server that does not work does not, in words to act on.
        var failureReason: String? { mark.reason }
        /// The last lines a failed server wrote to its error stream, if it wrote any.
        var errorOutput: String? { mark.errorOutput }
    }

    /// One tool of the selected server.
    struct ToolRow: Identifiable, Hashable {
        var id: MCPToolDescriptor.ID
        var name: String
        /// The server's name for people, when it gives one.
        var title: String?
        var description: String
        /// Off: the tool is never offered to a model.
        var isOffered: Bool
        var permission: PermissionMode
    }

    @ObservationIgnored private let directory: ServerDirectory
    @ObservationIgnored private let locale: Locale
    /// The last change being saved. Changes are saved one after another.
    @ObservationIgnored private(set) var saveTask: Task<Void, Never>?
    @ObservationIgnored private(set) var testTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private(set) var statisticsTask: Task<Void, Never>?

    private(set) var selectedServerID: UUID?
    /// What went wrong with the last change, in the app's words.
    private(set) var errorMessage: String?

    /// The sheet that adds or edits a server.
    var draft = ServerDraft()
    var isEditorPresented = false
    @ObservationIgnored private var namesWhenEditorOpened: Set<String> = []
    /// What is wrong with the sheet's fields, after an attempt to save them.
    private(set) var draftProblem: String?
    private(set) var splitNote: (serverID: UUID, text: String)?

    /// The sheet that imports servers from JSON.
    var importText = ""
    var isImportPresented = false
    /// An import is being saved.
    private(set) var isImporting = false
    private(set) var importReport: ServerImport.Report?

    /// The server whose removal is waiting for confirmation.
    private(set) var pendingRemoval: MCPServerConfiguration?

    /// The servers being tested or restarted.
    @ObservationIgnored private let revealer: any FileRevealing
    @ObservationIgnored private let pasteboard: NSPasteboard
    private(set) var testing: Set<UUID> = []
    private var statistics: [UUID: MCPServerManager.CallStatistics] = [:]
    /// What the last copy or paste did, said under the buttons.
    private(set) var notice: String?

    /// - Parameter pasteboard: Where Paste reads from and the copy buttons write to. The
    ///   app passes the general pasteboard.
    init(environment: AppEnvironment, pasteboard: NSPasteboard = .general, locale: Locale = .autoupdatingCurrent) {
        directory = environment.servers
        revealer = environment.fileRevealer
        self.pasteboard = pasteboard
        self.locale = locale
    }

    private var manager: MCPServerManager { directory.manager }

    // MARK: The list

    var rows: [ServerRow] {
        directory.marks.map { mark in
            let server = directory.server(mark.id)
            return ServerRow(
                id: mark.id,
                name: mark.name,
                isUsable: server != nil,
                isEnabled: server?.isEnabled == true,
                mark: mark,
                changeNotice: directory.grantsRevoked.contains(mark.id) ? Self.grantsRevokedNotice : nil
            )
        }
    }

    /// How many servers do not work, for a badge on the section. 0 shows none.
    var failedCount: Int { ServerMark.failedCount(of: directory.marks) }

    /// Whether there is nothing in the file yet, in which case the section is the setup.
    var isEmpty: Bool { directory.hasLoaded && directory.entries.isEmpty }

    /// What to say in place of the list. `nil` when there are servers, or before they are read.
    var emptyMessage: String? { isEmpty ? Self.emptyMessage : nil }

    /// What is wrong with the servers file, with the line and column when they are known.
    /// `nil` while the file reads.
    var fileProblem: String? { directory.fileProblem?.description }

    /// The section was opened: every server that is switched on and not running is
    /// checked, so that its mark is true without anyone asking. Then nothing more: the
    /// directory follows the statuses.
    func run() async {
        await directory.loaded()
        directory.checkAll()
    }

    // MARK: The file

    /// The path of the servers file with the home folder shortened to `~`.
    var filePath: String? {
        directory.fileURL.map {
            ModelPickerViewModel.abbreviate($0.path(percentEncoded: false), home: NSHomeDirectory())
        }
    }

    /// Shows the servers file in the Finder, or its folder while there is no file yet.
    func revealFile() {
        guard let url = directory.fileURL else { return }
        let exists = FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        revealer.reveal(exists ? url : url.deletingLastPathComponent())
    }

    func copyPath() {
        guard let url = directory.fileURL else { return }
        copy(url.path(percentEncoded: false), saying: Self.pathCopied)
    }

    /// Copies a ready-made prompt for a coding agent, which says where the file is, what
    /// goes in it and how to check the result. The user pastes it into the agent.
    func copyAgentPrompt() {
        guard let url = directory.fileURL else { return }
        copy(AgentSetupPrompt.text(filePath: url.path(percentEncoded: false)), saying: Self.agentPromptCopied)
    }

    /// Copies why a server does not work, its command and what it wrote, for pasting to a
    /// coding agent. The user's own copy: nothing is stored.
    func copyDetails(of id: UUID) {
        guard let mark = directory.mark(of: id) else { return }
        copy(mark.details, saying: Self.detailsCopied)
    }

    private func copy(_ text: String, saying notice: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        self.notice = notice
    }

    /// "Try Again" on a server that failed: it is stopped and started again.
    func tryAgain(_ id: UUID) {
        directory.recheck(id)
    }

    // MARK: Selection

    /// Shows a server's details. `nil` shows none.
    func select(_ id: UUID?) {
        selectedServerID = id
        refreshStatistics()
    }

    /// The selection, for the list. A server that has been removed is not selected.
    var selection: UUID? {
        get { selectedServer?.id }
        set { select(newValue) }
    }

    var selectedServer: MCPServerConfiguration? {
        selectedServerID.flatMap { directory.server($0) }
    }

    /// The selected server's arguments as they are shown: each as written, and `""` for
    /// one with nothing in it.
    var selectedArguments: [String] {
        (selectedServer?.arguments ?? []).map { $0.isEmpty ? "\"\"" : $0 }
    }

    /// The names of the selected server's environment variables, sorted. Their values may
    /// be secrets and are shown only where they are edited.
    var selectedVariableNames: [String] {
        (selectedServer?.environment.keys).map { $0.sorted() } ?? []
    }

    /// "The command line was split into a program and 3 arguments.", after the selected
    /// server was saved from a sheet whose command field held a whole command line.
    var selectedSplitNote: String? {
        splitNote?.serverID == selectedServer?.id ? splitNote?.text : nil
    }

    // MARK: Saving

    /// Does one change after every one asked for before it, in this window or another, so
    /// that changes are saved in the order they were made (`ServerDirectory.change`).
    ///
    /// A change that "Delete everything" overtook is not made: the sheet that asked for it
    /// is told, and `dropped` puts back whatever said it was under way.
    private func enqueue(
        _ work: @escaping @MainActor (ServerChanges) async -> Void,
        ifDeleted dropped: (@MainActor () -> Void)? = nil
    ) {
        saveTask = directory.change(work) { [self] in
            errorMessage = Self.deletedMeanwhile
            dropped?()
        }
    }

    /// Makes a change and reports how it went. The directory has read it back by then, so
    /// the manager has it. If the store fails, `failure` is shown and nothing else changes.
    /// Returns whether the change was saved.
    private func save(orReport failure: String, _ change: () async throws -> Void) async -> Bool {
        do {
            try await change()
            errorMessage = nil
            return true
        } catch let error as MCPServerStoreError {
            // The store's own words: a name that is taken, or a file that cannot be read.
            errorMessage = error.message
            return false
        } catch {
            errorMessage = failure
            return false
        }
    }

    /// Changes a server that exists, as it is when the change's turn comes.
    private func update(_ id: UUID, _ change: @escaping @MainActor (inout MCPServerConfiguration) -> Void) {
        enqueue { [self] changes in
            guard var server = directory.server(id) else { return }
            change(&server)
            _ = await save(orReport: Self.saveFailure) { try await changes.save(server) }
        }
    }

    /// A server that is switched off is stopped, and is not offered to any chat.
    func setEnabled(_ isEnabled: Bool, for id: UUID) {
        update(id) { $0.isEnabled = isEnabled }
    }

    // MARK: Adding and editing

    func beginAdding() {
        present(ServerDraft())
    }

    func beginEditing(_ id: UUID) {
        guard let server = directory.server(id) else { return }
        present(ServerDraft(editing: server))
    }

    private func present(_ draft: ServerDraft) {
        self.draft = draft
        namesWhenEditorOpened = Set(directory.entries.map(\.name))
        draftProblem = nil
        errorMessage = nil
        isEditorPresented = true
    }

    func cancelEditing() {
        isEditorPresented = false
    }

    /// What the sheet says is wrong: with its fields, or with saving them.
    var editorMessage: String? { draftProblem ?? errorMessage }

    /// Saves the sheet. With something wrong in its fields it stays open and says what; it
    /// also stays open if the store fails. A whole command line in the command field is
    /// split into the program and its arguments here.
    func saveDraft() {
        let resolved: ServerDraft.Resolved
        do {
            resolved = try draft.resolved()
        } catch {
            draftProblem = error.message
            return
        }
        let original = directory.server(draft.serverID)
        // A server being edited keeps what the sheet does not show: its switches.
        var server = original ?? MCPServerConfiguration(name: resolved.name, command: resolved.command)
        server.name = resolved.name
        server.id = MCPServerIdentity.id(forName: resolved.name)
        server.command = resolved.command
        server.arguments = resolved.arguments
        server.environment = resolved.environment
        // A server is told apart by its name, so two cannot share one. The very server
        // being saved is not another: saving the sheet again after it was saved is no clash.
        let namesake = directory.entries.first { $0.name == resolved.name }
        let alreadyShown = namesWhenEditorOpened.contains(resolved.name) && namesake == MCPServerEntry(server)
        if original?.name != resolved.name, namesake != nil, !alreadyShown {
            draftProblem = MCPServerStoreError.nameTaken(resolved.name).message
            return
        }
        // The check every route into the file shares.
        draftProblem = server.problem
        guard draftProblem == nil else { return }
        enqueue { [self] changes in
            // A second Save may have been queued behind the one that closed the sheet.
            guard isEditorPresented else { return }
            let saved = await save(orReport: Self.saveFailure) {
                if let original {
                    // With another name this is a rename, which makes it another server.
                    try await changes.replace(named: original.name, with: server)
                } else {
                    let outcome = try await changes.add([MCPServerAddition(server)])
                    // Repeating an addition already shown as identical is harmless. A
                    // name taken outside the app since the check belongs to that entry.
                    guard outcome == [.added] || (alreadyShown && outcome == [.alreadyThere]) else {
                        throw MCPServerStoreError.nameTaken(server.name)
                    }
                }
            }
            guard saved else { return }
            isEditorPresented = false
            splitNote = resolved.splitNote.map { (server.id, $0) }
            select(server.id)
        }
    }

    // MARK: Importing

    func beginImport() {
        importText = ""
        importReport = nil
        errorMessage = nil
        isImportPresented = true
    }

    func finishImport() {
        isImportPresented = false
    }

    /// Reads the pasted text and adds the servers it describes, in its order. The report
    /// says what was added, what was left out and why. Text that cannot be read adds nothing.
    ///
    /// What is saved is what the sheet showed (``pastePreview``): a server whose name is
    /// free is added, one that is there already and the same is left alone, and one whose
    /// name has a different server takes its place only because the sheet said it would.
    /// They are saved in one write of the file, all or none, and judged again against the
    /// file as it is then. So adding the same text twice, or again after a failure,
    /// changes nothing the second time, and nothing is written over unseen.
    func runImport() {
        guard !isImporting else { return }
        let parsed = pastePreview
        let plan = parsed.plan(over: directory.entries)
        guard !plan.isEmpty else {
            importReport = Self.report(of: parsed)
            return
        }
        let additions = plan.compactMap(\.addition)
        guard !additions.isEmpty else {
            // Nothing to write: everything is there already, or is left out.
            importReport = Self.report(of: parsed, plan: plan, outcomes: [])
            if !plan.contains(where: { $0.effect != .alreadyThere }) { importText = "" }
            return
        }
        isImporting = true
        enqueue { [self] changes in
            var outcomes: [MCPServerAddition.Outcome] = []
            let saved = await save(orReport: Self.importFailure) { outcomes = try await changes.add(additions) }
            isImporting = false
            guard saved else { return }
            importReport = Self.report(of: parsed, plan: plan, outcomes: outcomes)
            // What a name was taken for is still in the sheet, to be read again.
            if !outcomes.contains(.nameTaken) { importText = "" }
            // The first server that was written is shown. With none written, the selection stays.
            let written = zip(additions, outcomes).first { $0.1 == .added || $0.1 == .replaced }?.0.server.name
            if let written { select(MCPServerIdentity.id(forName: written)) }
        } ifDeleted: { [self] in
            isImporting = false
        }
    }

    /// What the text in the sheet is understood as, shown before anything is saved: each
    /// server's name, command, arguments and variables, what adding it would do to the
    /// servers there are, and what was left out and why.
    var pastePreview: ServerPaste {
        ServerPaste.parse(
            importText,
            existingNames: Set(directory.entries.map(\.name)),
            existingServers: directory.servers
        ).planned(over: directory.entries)
    }

    /// The Paste button: reads the clipboard and opens the sheet on what is there, so the
    /// user sees what was understood and saves it, or corrects the text first.
    func paste() {
        guard let text = pasteboard.string(forType: .string), !text.allSatisfy(\.isWhitespace) else {
            notice = Self.nothingToPaste
            return
        }
        beginImport()
        importText = text
    }

    /// What a paste came to, in the sheet's words: what was added, what took another
    /// server's place, what was there already, and what was left out and why.
    ///
    /// - Parameters:
    ///   - plan: What the sheet showed adding each server would do.
    ///   - outcomes: What the store did with the ones it was asked to add, in their order.
    static func report(
        of paste: ServerPaste,
        plan: [ServerPaste.Planned] = [],
        outcomes: [MCPServerAddition.Outcome] = []
    ) -> ServerImport.Report {
        var report = ServerImport.Report(summary: paste.problem?.message ?? paste.summary)
        var written: [String] = []
        var notes: [String] = []
        var remaining = ArraySlice(outcomes)
        for item in plan {
            let name = item.server.name
            if case .leftOut(let reason) = item.effect {
                notes.append("\(name): \(reason)")
                continue
            }
            // The store's word for it where it was asked. Where it was not, the server was
            // there already.
            let outcome = item.addition == nil ? nil : remaining.popFirst()
            switch outcome ?? .alreadyThere {
            case .added:
                written.append(name)
            case .replaced:
                written.append(name)
                notes.append("\"\(name)\" took the place of the server that had that name.")
            case .alreadyThere:
                notes.append("\"\(name)\" was already there, set up the same. Nothing was changed.")
            case .nameTaken:
                notes.append(
                    "A server named \"\(name)\" was added or changed since this was read, so it was left as it is "
                        + "and the pasted one was not added. The text is still here: read what adding would do now."
                )
            }
        }
        if !plan.isEmpty {
            report.summary =
                written.isEmpty
                ? "No server was added."
                : "Added \(written.count) \(written.count == 1 ? "server" : "servers"): "
                    + written.joined(separator: ", ") + "."
        }
        report.notes = paste.skipped.map { "\($0.name): \($0.message)" } + notes
        return report
    }

    // MARK: Removing

    func requestRemoval(of id: UUID) {
        pendingRemoval = directory.server(id)
    }

    func cancelRemoval() {
        pendingRemoval = nil
    }

    /// Whether the confirmation is showing. Dismissing it cancels the removal.
    var isConfirmingRemoval: Bool {
        get { pendingRemoval != nil }
        set {
            if !newValue {
                pendingRemoval = nil
            }
        }
    }

    var removalTitle: String {
        "Remove \"\(pendingRemoval?.name ?? "")\"?"
    }

    /// The user confirmed. The store removes the "always allow" of the server's tools
    /// with it, and the manager stops its process.
    func confirmRemoval() {
        guard let id = pendingRemoval?.id else { return }
        pendingRemoval = nil
        enqueue { [self] changes in
            guard await save(orReport: Self.removeFailure, { try await changes.remove(id) }) else { return }
            statistics[id] = nil
        }
    }

    // MARK: Test and Restart

    /// "Restart" for a server that is running, "Test" for one that is not.
    func testLabel(for id: UUID) -> String {
        directory.status(of: id).isRunning ? "Restart" : "Test"
    }

    func isTesting(_ id: UUID) -> Bool {
        testing.contains(id)
    }

    /// A server that is switched off is never started, and one start at a time is enough.
    func canTest(_ id: UUID) -> Bool {
        directory.server(id)?.isEnabled == true && !testing.contains(id) && directory.status(of: id) != .starting
    }

    /// Starts the server, or stops it and starts it again if it is running, and waits for
    /// it to answer or fail. Its tools, its error output and its statistics are read again
    /// afterwards. This asks for the tool list and calls no tool.
    func test(_ id: UUID) {
        guard canTest(id) else { return }
        testing.insert(id)
        let manager = manager
        let directory = directory
        testTasks[id] = Task {
            // A change still being saved may be this server's command.
            await saveTask?.value
            let status =
                await manager.status(of: id).isRunning ? await manager.restart(id) : await manager.start(id)
            _ = status
            await directory.noteTools(of: id)
            statistics[id] = await manager.statistics(of: id)
            testing.remove(id)
        }
    }

    // MARK: Tools

    /// The selected server's tools, every one, switched off or not. `nil` until the server
    /// has run since the app was launched.
    var toolRows: [ToolRow]? {
        guard let server = selectedServer, let tools = directory.tools[server.id] else { return nil }
        return tools.map { tool in
            ToolRow(
                id: tool.id,
                name: tool.name,
                title: tool.title,
                description: tool.description,
                isOffered: !server.disabledTools.contains(tool.name),
                permission: directory.alwaysAllowed.contains(tool.id) ? .alwaysAllow : .ask
            )
        }
    }

    /// What to say in place of the selected server's tools, when there are none to list.
    var toolsMessage: String? {
        guard let rows = toolRows else { return Self.toolsUnknownMessage }
        return rows.isEmpty ? Self.noToolsMessage : nil
    }

    /// Tools of the selected server that are set to "always allow" and are not in its
    /// list: the server no longer offers them, or it has not run since the app was
    /// launched, so its list is not known. They are shown so that they can be revoked.
    var unlistedAlwaysAllowed: [MCPToolDescriptor.ID] {
        guard let server = selectedServer else { return [] }
        let listed = Set((directory.tools[server.id] ?? []).map(\.id))
        return directory.alwaysAllowed
            .filter { $0.serverID == server.id && !listed.contains($0) }
            .sorted { $0.name < $1.name }
    }

    /// The heading over ``unlistedAlwaysAllowed``.
    var unlistedHeading: String {
        selectedServer.flatMap { directory.tools[$0.id] } == nil
            ? "Tools set to always allow"
            : "Set to always allow, no longer offered by the server"
    }

    /// Switches a tool of a server on or off for good. One that is off is never offered to
    /// a model, and costs no context.
    func setTool(_ name: String, isOffered: Bool, for serverID: UUID) {
        update(serverID) { server in
            if isOffered {
                server.disabledTools.remove(name)
            } else {
                server.disabledTools.insert(name)
            }
        }
    }

    /// Sets a tool to "ask" or "always allow". `.ask` revokes. It takes effect at the
    /// tool's next call, also in chats that are open.
    func setPermission(_ mode: PermissionMode, for tool: MCPToolDescriptor.ID) {
        enqueue { [self] changes in
            // The store's own words when it refuses: the server is not there any more.
            _ = await save(orReport: Self.permissionFailure) { try await changes.setPermission(mode, for: tool) }
        }
    }

    // MARK: Context cost

    /// About how much the selected server's offered tools add to every prompt, for example
    /// "About 1,240 tokens in every prompt (approximate)". `nil` until its tools are known.
    var contextCost: String? {
        guard let server = selectedServer, let offered = directory.offeredTools(of: server.id) else { return nil }
        guard !offered.isEmpty else { return Self.noCostMessage }
        return Self.contextCost(tokens: ServerToolTable.approximateTokens(of: offered), locale: locale)
    }

    static func contextCost(tokens: Int, locale: Locale) -> String {
        "About \(tokens.formatted(.number.locale(locale))) tokens in every prompt (approximate)"
    }

    // MARK: Statistics

    /// Reads the selected server's statistics from the manager. They are counted in
    /// memory since the app was launched, and change as chats call the server's tools, so
    /// the view asks again each time it appears.
    func refreshStatistics() {
        guard let id = selectedServer?.id else { return }
        let previous = statisticsTask
        let manager = manager
        statisticsTask = Task {
            await previous?.value
            statistics[id] = await manager.statistics(of: id)
        }
    }

    /// The calls made to the selected server since the app was launched. `nil` until read.
    var statisticsText: String? {
        guard let id = selectedServer?.id, let statistics = statistics[id] else { return nil }
        return Self.statisticsText(statistics, locale: locale)
    }

    /// For example "12 calls since the app was launched, 2 failed. Median duration 1.2 s."
    static func statisticsText(_ statistics: MCPServerManager.CallStatistics, locale: Locale) -> String {
        guard statistics.callCount > 0 else { return noCallsMessage }
        let count = statistics.callCount.formatted(.number.locale(locale))
        let calls = "\(count) \(statistics.callCount == 1 ? "call" : "calls") since the app was launched"
        let failed =
            statistics.failureCount == 0
            ? "none failed" : "\(statistics.failureCount.formatted(.number.locale(locale))) failed"
        let median = statistics.medianDuration.map { " Median duration \(durationText($0, locale: locale))." } ?? ""
        return "\(calls), \(failed).\(median)"
    }

    /// Whole milliseconds below a second ("340 ms"), seconds with one decimal from there
    /// ("1.2 s").
    static func durationText(_ duration: Duration, locale: Locale) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        let milliseconds = (seconds * 1000).rounded()
        if milliseconds < 1000 {
            return "\(Int(milliseconds).formatted(.number.locale(locale))) ms"
        }
        return "\(seconds.formatted(.number.precision(.fractionLength(1)).locale(locale))) s"
    }
}
