import AgentTools
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// What surrounds a tool chat's turns: choosing its type and working folder, the folder's
/// permission setting, reopening a saved chat, and regenerate and edit.
@MainActor
@Suite("Tool chats: session, folder and permission setting", .hangBackstop)
struct ToolChatSessionTests {
    // MARK: Type and folder

    @Test("The type and the working folder are chosen before the first message, and fixed by it")
    func typeAndFolderAreFixedByTheFirstMessage() async throws {
        let engine = ScriptedEngine(responses: [.reply("Hello.")])
        let harness = Harness(models: [.tools], engine: engine)
        let folder = try WorkFolder()
        let other = try WorkFolder("other")
        let (chat, store) = await harness.makeChat(selecting: .tools)

        // On first launch a new chat is a plain chat, with nothing to set up.
        #expect(chat.chat.sessionType == .chat)
        #expect(!chat.isToolChat)
        #expect(chat.canConfigureSession)
        #expect(!chat.canChooseFolder)
        #expect(chat.sessionNotice == nil)
        #expect(chat.workingFolderName == nil)
        #expect(chat.workingFolderDisplayPath == nil)
        #expect(chat.sessionHelp == "Chat")
        #expect(chat.startExplanation == SessionType.chat.explanation)
        chat.chooseWorkingFolder()
        chat.setWorkingFolder(folder.url)
        chat.toggleInspector()
        #expect(!chat.isChoosingFolder)
        #expect(chat.chat.workingDirectory == nil)
        #expect(!chat.tools.isInspectorPresented)

        // A tool type needs a folder before anything can be sent.
        chat.setSessionType(.agent)
        #expect(chat.isToolChat)
        #expect(chat.canChooseFolder)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)
        #expect(chat.composerNotice == ChatViewModel.noFolderNotice)
        #expect(chat.offersFolderChoice)
        #expect(chat.startExplanation == SessionType.agent.explanation)
        chat.draft = "Hello"
        #expect(!chat.canSend)
        chat.send()
        #expect(chat.messages.isEmpty)
        #expect(chat.draft == "Hello")

        // The chooser, cancelled: nothing changes.
        chat.chooseWorkingFolder()
        #expect(chat.isChoosingFolder)
        chat.isChoosingFolder = false
        chat.workingFolderChosen(.failure(CocoaError(.userCancelled)))
        #expect(chat.chat.workingDirectory == nil)
        #expect(chat.tools.workingFolder == nil)
        #expect(harness.permissions.subscriberCount == 0, "with no folder there is no folder setting to follow")

        // The chooser, with a folder.
        chat.workingFolderChosen(.success(folder.url))
        #expect(chat.chat.workingDirectory == folder.path)
        #expect(chat.tools.workingFolder == folder.path)
        #expect(chat.workingFolderName == "work")
        #expect(chat.workingFolderDisplayPath == folder.path)
        #expect(chat.sessionHelp == "Agent in \(folder.path)")
        #expect(chat.sessionNotice == nil)
        #expect(!chat.offersFolderChoice)
        #expect(chat.canSend)
        #expect(chat.tools.loop?.session.profile.sessionType == .agent)
        chat.toggleInspector()
        #expect(chat.tools.isInspectorPresented)

        // Both can still be changed: the type keeps the folder, and a new session is made.
        chat.setSessionType(.agent)
        #expect(chat.chat.workingDirectory == folder.path)
        #expect(chat.tools.loop?.session.profile.sessionType == .agent)
        chat.setSessionType(.agent)
        chat.setWorkingFolder(other.url)
        #expect(chat.chat.workingDirectory == other.path)
        #expect(chat.workingFolderName == "other")
        // Going back to a plain chat drops the folder, so a plain chat never saves one.
        chat.setSessionType(.chat)
        #expect(chat.chat.workingDirectory == nil)
        #expect(chat.tools.loop == nil)
        chat.setSessionType(.agent)
        chat.setWorkingFolder(folder.url)
        await chat.saveTask?.value
        // Nothing of the chat is saved before the first message. The folder chosen last is
        // in preferences, as the default for the next agent chat.
        #expect(store.storedMessages.isEmpty)
        #expect(harness.preferences.defaultWorkingFolder == folder.path)

        chat.send()
        await chat.generationTask?.value

        // From the first message on, the type and the folder are fixed.
        #expect(chat.messages.count == 2)
        #expect(!chat.canConfigureSession)
        #expect(!chat.canChooseFolder)
        chat.setSessionType(.chat)
        chat.setWorkingFolder(other.url)
        chat.chooseWorkingFolder()
        #expect(chat.chat.sessionType == .agent)
        #expect(chat.chat.workingDirectory == folder.path)
        #expect(!chat.isChoosingFolder)
        #expect(store.storedChat.sessionType == .agent)
        #expect(harness.preferences.defaultSessionType == .agent)
        #expect(store.storedChat.workingDirectory == folder.path)
        #expect(harness.preferences.defaultWorkingFolder == folder.path)
    }

    @Test("Changing a saved chat's mode sets the default for the next chat, even before sending")
    func remembersSessionType() async {
        let harness = Harness()
        let (first, _) = await harness.makeChat()
        first.setSessionType(.agent)
        #expect(Preferences(defaults: harness.defaults).defaultSessionType == .agent)

        let (second, _) = await harness.makeChat()
        #expect(second.chat.sessionType == .agent)
        #expect(!second.isChoosingFolder)
        second.setSessionType(.chat)
        #expect(Preferences(defaults: harness.defaults).defaultSessionType == .chat)
        let (third, _) = await harness.makeChat()
        #expect(third.chat.sessionType == .chat)
        #expect(first.chat.sessionType == .agent)
    }

    @Test("The folder chosen in a saved chat is the default for new agent chats, until another is chosen")
    func chosenFolderBecomesTheDefault() async throws {
        let harness = Harness(models: [.tools], engine: ScriptedEngine())
        let folder = try WorkFolder()
        let other = try WorkFolder("other")
        #expect(harness.preferences.defaultWorkingFolder == nil)

        let (first, _) = await harness.makeChat(selecting: .tools)
        first.setSessionType(.agent)
        first.workingFolderChosen(.success(folder.url))
        #expect(harness.preferences.defaultWorkingFolder == folder.path)
        // It is in user defaults, so it is still the default after a relaunch.
        #expect(Preferences(defaults: harness.defaults).defaultWorkingFolder == folder.path)

        // The next agent chat starts in it, ready to send, with nothing to choose.
        let (second, _) = await harness.makeChat(selecting: .tools)
        #expect(second.chat.sessionType == .agent)
        #expect(second.chat.workingDirectory == folder.path)
        #expect(second.tools.workingFolder == folder.path)
        #expect(second.sessionNotice == nil)
        #expect(!second.offersFolderChoice)
        // Back to a plain chat and to an agent again: the default once more.
        second.setSessionType(.chat)
        #expect(second.chat.workingDirectory == nil)
        second.setSessionType(.agent)
        #expect(second.chat.workingDirectory == folder.path)

        // "New Agent Chat…" does not ask when there is a default.
        let (opened, _) = await harness.makeChat(selecting: .tools, startingAs: .agent)
        #expect(opened.chat.workingDirectory == folder.path)
        #expect(!opened.isChoosingFolder)

        // A choice that cannot be used leaves the default as it was.
        try other.write("file.txt", "not a folder")
        second.setWorkingFolder(other.url.appending(path: "file.txt"))
        #expect(second.tools.folderProblem != nil)
        #expect(harness.preferences.defaultWorkingFolder == folder.path)

        // Choosing another folder makes that one the default.
        second.setWorkingFolder(other.url)
        #expect(second.chat.workingDirectory == other.path)
        #expect(harness.preferences.defaultWorkingFolder == other.path)
        let (third, _) = await harness.makeChat(selecting: .tools)
        #expect(third.chat.workingDirectory == other.path)
        // A chat that already had its folder keeps it.
        #expect(opened.chat.workingDirectory == folder.path)
    }

    @Test("A default folder that is gone is passed over, and the chat asks for one")
    func defaultFolderThatIsGone() async throws {
        let harness = Harness(models: [.tools], engine: ScriptedEngine())
        let folder = try WorkFolder()
        harness.preferences.defaultWorkingFolder = folder.path + "/missing"

        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)
        #expect(chat.chat.workingDirectory == nil)
        #expect(chat.tools.folderProblem == nil)
        #expect(chat.sessionNotice == ChatViewModel.noFolderNotice)
        #expect(chat.offersFolderChoice)

        // A file where the folder was is not a folder to work in either.
        try folder.write("missing", "a file now")
        let (asked, _) = await harness.makeChat(selecting: .tools, startingAs: .agent)
        #expect(asked.chat.workingDirectory == nil)
        #expect(asked.isChoosingFolder)

        asked.isChoosingFolder = false
        asked.workingFolderChosen(.success(folder.url))
        #expect(harness.preferences.defaultWorkingFolder == folder.path)
    }

    @Test("A replacement chat inherits Agent mode after deletion has forgotten its default folder")
    func defaultAfterDeletion() async throws {
        let harness = Harness()
        let folder = try WorkFolder()
        harness.preferences.defaultSessionType = .agent
        harness.preferences.defaultWorkingFolder = folder.path
        let window = harness.session.makeWindow(chatID: UUID())
        harness.session.register(window)
        await harness.session.deleteAllChats {
            await window.chat.loadTask?.value
            harness.preferences.defaultWorkingFolder = nil
        }
        #expect(window.chat.chat.sessionType == .agent)
        #expect(window.chat.chat.workingDirectory == nil)
        #expect(window.chat.tools.workingFolder == nil)
    }

    @Test("An anonymous agent chat starts in the default folder, and a folder chosen in it is saved nowhere")
    func anonymousChatNeverSetsTheDefault() async throws {
        let harness = Harness(models: [.tools], engine: ScriptedEngine())
        let folder = try WorkFolder()
        let secret = try WorkFolder("secret")

        // With no default, an anonymous chat's choice does not make one.
        let (first, _) = await harness.makeChat(mode: .anonymous, selecting: .tools)
        first.setSessionType(.agent)
        first.setWorkingFolder(secret.url)
        #expect(first.chat.workingDirectory == secret.path)
        #expect(harness.preferences.defaultWorkingFolder == nil)
        #expect(harness.defaults.object(forKey: Preferences.Key.defaultSessionType) == nil)
        #expect(!harness.defaultsDump.contains("AppUIToolTests"))

        // It starts with the default a saved chat set, which reads preferences and writes nothing.
        harness.preferences.defaultWorkingFolder = folder.path
        harness.preferences.defaultSessionType = .agent
        let (second, _) = await harness.makeChat(mode: .anonymous, selecting: .tools)
        #expect(second.chat.sessionType == .agent)
        #expect(second.chat.workingDirectory == folder.path)
        second.setWorkingFolder(secret.url)
        #expect(second.chat.workingDirectory == secret.path)
        #expect(harness.preferences.defaultWorkingFolder == folder.path)
        #expect(!harness.defaultsDump.contains(secret.path))
        second.setSessionType(.chat)
        #expect(second.chat.sessionType == .chat)
        #expect(Preferences(defaults: harness.defaults).defaultSessionType == .agent)
    }

    /// Two things could leave a folder in preferences: the app's own default working
    /// folder, which the owner asked for, and the system's open panel, which remembers
    /// where it last was whichever chat it was shown for. The first stays; the second is
    /// removed every time a chooser closes and at launch, so that a folder chosen in an
    /// anonymous chat, and the folder an attached file was in, are kept nowhere.
    @Test("Of the folders a chooser showed, preferences keep only the default working folder of a saved chat")
    func theChooserLeavesOnlyTheDefault() async throws {
        let harness = Harness(models: [.tools], engine: ScriptedEngine())
        let defaults = harness.defaults
        let folder = try WorkFolder()
        let secret = try WorkFolder("secret")
        /// What the system's panel does when it closes: note where it was.
        func panelRemembers(_ path: String) {
            for key in Preferences.openPanelFolderKeys {
                defaults.set("a bookmark to \(path)", forKey: key)
            }
        }
        func panelKeysLeft() -> [String] {
            Preferences.openPanelFolderKeys.filter { defaults.object(forKey: $0) != nil }
        }

        // A saved chat: the panel's memory goes, and the app's own default is set.
        let (saved, _) = await harness.makeChat(selecting: .tools)
        saved.setSessionType(.agent)
        panelRemembers(folder.path)
        saved.workingFolderChosen(.success(folder.url))
        #expect(panelKeysLeft().isEmpty)
        #expect(harness.preferences.defaultWorkingFolder == folder.path)
        #expect(defaults.string(forKey: Preferences.Key.defaultWorkingFolder) == folder.path)

        // An anonymous chat: the panel's memory goes, and nothing takes its place. The
        // folder chosen is with the chat and nowhere in preferences.
        let (anonymous, _) = await harness.makeChat(mode: .anonymous, selecting: .tools)
        anonymous.setSessionType(.agent)
        #expect(anonymous.chat.workingDirectory == folder.path, "it starts in the default, which only reads it")
        panelRemembers(secret.path)
        #expect(harness.defaultsDump.contains(secret.path), "the search can find a path that is there")
        anonymous.workingFolderChosen(.success(secret.url))
        #expect(anonymous.chat.workingDirectory == secret.path)
        #expect(panelKeysLeft().isEmpty)
        #expect(harness.preferences.defaultWorkingFolder == folder.path)
        #expect(!harness.defaultsDump.contains(secret.path))

        // The attach button's chooser, in either kind of chat: where the file was is not
        // kept, and the default working folder is not disturbed by forgetting it.
        for chat in [saved, anonymous] {
            panelRemembers(secret.path)
            chat.attachmentsChosen(.failure(CocoaError(.userCancelled)))
            #expect(panelKeysLeft().isEmpty)
            #expect(!harness.defaultsDump.contains(secret.path))
            #expect(harness.preferences.defaultWorkingFolder == folder.path)
        }

        // And at launch, for whatever an earlier run left: the same.
        panelRemembers(secret.path)
        await harness.environment.applyPreferences()
        #expect(panelKeysLeft().isEmpty)
        #expect(Preferences(defaults: defaults).defaultWorkingFolder == folder.path)
        #expect(!harness.defaultsDump.contains(secret.path))
    }

    @Test("A folder that cannot be used is said so, and another can be chosen")
    func unusableFolder() async throws {
        let harness = Harness(models: [.tools], engine: ScriptedEngine())
        let folder = try WorkFolder()
        try folder.write("file.txt", "not a folder")
        let (chat, _) = await harness.makeChat(selecting: .tools)
        chat.setSessionType(.agent)

        chat.setWorkingFolder(folder.url.appending(path: "file.txt"))

        #expect(chat.tools.loop == nil)
        let problem = try #require(chat.tools.folderProblem)
        #expect(problem.contains("is not a folder"))
        #expect(chat.sessionNotice == problem + ChatViewModel.folderProblemAdvice)
        #expect(chat.offersFolderChoice)
        #expect(!chat.canSend)

        chat.setWorkingFolder(folder.url)
        #expect(chat.tools.folderProblem == nil)
        #expect(chat.sessionNotice == nil)
    }

    @Test("A new chat can start as a tool type, in the default folder when there is one")
    func startingType() async throws {
        let folder = try WorkFolder()
        let harness = Harness(models: [.tools], engine: ScriptedEngine())
        harness.preferences.defaultWorkingFolder = folder.path
        let session = AppSession(environment: harness.environment, pasteboard: harness.pasteboard)

        // "New Agent Chat…": the router notes the type for the chat about to open.
        let id = UUID()
        session.commands.requestSessionType(.agent, forChat: id)
        let window = session.makeWindow(chatID: id)
        await window.chat.load()

        #expect(window.chat.chat.sessionType == .agent)
        #expect(window.chat.chat.workingDirectory == folder.path)
        #expect(!window.chat.isChoosingFolder)
        // The menu request is consumed. An ordinary new window inherits the saved choice.
        #expect(session.commands.takeRequestedSessionType(forChat: id) == nil)
        let next = session.makeWindow(chatID: UUID())
        await next.chat.load()
        #expect(next.chat.chat.sessionType == .agent)
        #expect(next.chat.chat.workingDirectory == folder.path)

        // Without a default folder the chooser is shown.
        harness.preferences.defaultWorkingFolder = nil
        let (asked, _) = await harness.makeChat(selecting: .tools, startingAs: .agent)
        #expect(asked.chat.sessionType == .agent)
        #expect(asked.isChoosingFolder)
        #expect(harness.preferences.defaultSessionType == .agent)

        // A chat that already has messages keeps its type.
        let store = FakeChatStore(mode: .persisted, messages: [ChatMessage(role: .user, content: "Hi")])
        let (existing, _) = await harness.makeChat(store: store, startingAs: .agent)
        #expect(existing.chat.sessionType == .chat)
        #expect(!existing.isChoosingFolder)
        #expect(harness.preferences.defaultSessionType == .agent)

        // And one that could not be loaded is left alone.
        let broken = FakeChatStore(mode: .persisted)
        broken.fail(.chat)
        let (failed, _) = await harness.makeChat(store: broken, selecting: nil, startingAs: .agent)
        #expect(failed.chat.sessionType == .chat)
        #expect(failed.storageError != nil)
    }

    @Test("An anonymous tool chat says what is and is not kept")
    func anonymousExplanation() async throws {
        let fixture = try await ToolChat(mode: .anonymous)
        #expect(
            fixture.chat.startExplanation
                == ChatViewModel.anonymousExplanation + " " + SessionType.agent.explanation + " "
                + ChatViewModel.anonymousToolNote
        )
        let harness = Harness()
        let (plain, _) = await harness.makeChat(mode: .anonymous)
        #expect(plain.startExplanation == ChatViewModel.anonymousExplanation)
    }

    @Test("Session types are named, drawn and explained")
    func sessionTypeInfo() {
        #expect(SessionType.choices == [.chat, .agent])
        #expect(SessionType.choices.map(\.label) == ["Chat", "Agent"])
        #expect(SessionType.choices.map(\.usesTools) == [false, true])
        #expect(Set(SessionType.choices.map(\.symbolName)).count == 2)
        #expect(Set(SessionType.choices.map(\.explanation)).count == 2)
        #expect(SessionType.agent.explanation.contains("asks before changes unless you’ve already granted permission"))
    }

    // MARK: Reopening a saved chat

    static func savedTurn(in folder: String) -> (chat: Chat, messages: [ChatMessage]) {
        let write = ToolCall.write("a.txt", "one\n")
        let run = ToolCall.run("make test")
        let lost = ToolCall.read("b.txt", id: "read-lost")
        let messages = [
            ChatMessage(role: .user, content: "Do the work"),
            ChatMessage(role: .assistant, content: "Writing.", toolCalls: [write, run]),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(callID: "write-1", toolName: "write_file", content: "Created a.txt (1 lines).")
            ),
            ChatMessage(
                role: .tool,
                content: "",
                toolResult: ToolResult(
                    callID: "run-1",
                    toolName: "run_command",
                    content: "The user denied permission for this.",
                    isError: true,
                    wasDenied: true
                )
            ),
            ChatMessage(role: .assistant, content: "", toolCalls: [lost]),
        ]
        return (Chat(title: "Saved", sessionType: .agent, workingDirectory: folder), messages)
    }

    @Test("A reopened tool chat shows its tool rows with their outcomes, and can carry on")
    func reopenedChat() async throws {
        let folder = try WorkFolder()
        let saved = Self.savedTurn(in: folder.path)
        let engine = ScriptedEngine(responses: [.reply("Carrying on.")])
        let harness = Harness(models: [.tools], engine: engine)
        harness.permissions.seed(alwaysAllow: folder.path)
        let store = FakeChatStore(mode: .persisted, chat: saved.chat, messages: saved.messages, log: harness.log)
        let (chat, _) = await harness.makeChat(store: store, selecting: .tools)
        await chat.tools.refresh()

        #expect(chat.isToolChat)
        #expect(chat.tools.workingFolder == folder.path)
        #expect(chat.tools.permissionMode == .alwaysAllow)
        #expect(!chat.canConfigureSession)
        #expect(!chat.canChooseFolder)
        #expect(chat.transcriptMessages.map(\.role) == [.user, .assistant, .assistant])
        let rows = chat.messages.flatMap(\.toolCalls)
        #expect(rows.map(\.name) == ["write_file", "run_command", "read_file"])
        #expect(rows.map(\.state) == [.finished(.succeeded), .finished(.denied), .unanswered])
        #expect(rows[2].statusLabel == "No result")
        #expect(rows[0].output == "Created a.txt (1 lines).")
        // The changed files are the session's, in memory: a reopened chat starts with none.
        #expect(chat.tools.changedFiles.isEmpty)
        // The turn did not end with an answer, so the chat offers to continue it.
        #expect(chat.footer == .turn(.unfinished))
        #expect(ToolTurnNotice.unfinished.actionTitle == "Continue")
        #expect(chat.placeholder(for: chat.messages[4]) == nil)
        #expect(!chat.canCopy(chat.messages[4]))

        chat.continueTurn()
        await chat.generationTask?.value

        #expect(chat.messages.last?.content == "Carrying on.")
        #expect(chat.footer == .none)
        // The model is shown each call with its result; the call with no result is left out.
        let sent = try #require(await engine.requests.first)
        #expect(sent.messages.filter { $0.role != .system }.count == 5)
        #expect(sent.conversationID == saved.chat.id)
    }

    @Test("A saved chat whose folder is gone stays readable, says so, and lets the folder be chosen again")
    func missingFolder() async throws {
        let folder = try WorkFolder()
        let gone = folder.path + "/no-longer-here"
        let saved = Self.savedTurn(in: gone)
        let engine = ScriptedEngine(responses: [.reply("Back to work.")])
        let harness = Harness(models: [.tools], engine: engine)
        let store = FakeChatStore(mode: .persisted, chat: saved.chat, messages: saved.messages, log: harness.log)
        let (chat, _) = await harness.makeChat(store: store, selecting: .tools)

        #expect(chat.messages.count == 5)
        #expect(chat.tools.loop == nil)
        let problem = try #require(chat.tools.folderProblem)
        #expect(problem.contains("does not exist"))
        #expect(chat.sessionNotice == problem + ChatViewModel.folderProblemAdvice)
        #expect(chat.composerNotice == chat.sessionNotice)
        #expect(chat.workingFolderName == "no-longer-here")
        #expect(chat.offersFolderChoice)
        #expect(chat.canChooseFolder)
        #expect(!chat.canConfigureSession)
        chat.draft = "Carry on"
        #expect(!chat.canSend)
        chat.continueTurn()
        chat.retry()
        chat.editAndResend("Do other work")
        chat.revealWorkingFolder()
        chat.tools.choosePermissionMode(.alwaysAllow)
        #expect(await engine.requests.isEmpty)
        #expect(harness.revealed.all.isEmpty)
        #expect(!chat.tools.isConfirmingAlwaysAllow)
        // The type cannot be changed, only the folder.
        chat.setSessionType(.chat)
        #expect(chat.chat.sessionType == .agent)

        chat.chooseWorkingFolder()
        #expect(chat.isChoosingFolder)
        chat.workingFolderChosen(.success(folder.url))
        await chat.saveTask?.value

        #expect(chat.tools.folderProblem == nil)
        #expect(chat.sessionNotice == nil)
        #expect(chat.chat.workingDirectory == folder.path)
        #expect(store.storedChat.workingDirectory == folder.path)
        #expect(!chat.canChooseFolder, "with a usable folder the choice is fixed again")
        #expect(chat.canSend)
        chat.send()
        await chat.generationTask?.value
        #expect(chat.messages.last?.content == "Back to work.")
    }

    // MARK: Regenerate, retry, edit

    @Test("Regenerate in a tool chat asks first, then runs the whole turn again from the user's message")
    func regenerateRerunsTheTurn() async throws {
        let fixture = try await ToolChat(
            [
                .calling(.write("a.txt", "one\n"), saying: "Writing."),
                .reply("Written."),
                .calling(.write("a.txt", "two\n", id: "write-2"), saying: "Writing again."),
                .reply("Written again."),
            ],
            allowed: true
        )
        await fixture.run("Write it")
        let chat = fixture.chat
        let answer = try #require(chat.messages.last)
        #expect(chat.canRegenerate(answer))
        #expect(chat.regenerateHelp == ChatViewModel.toolRegenerateHelp)
        #expect(chat.editNotice == ChatViewModel.editNotice)

        // The tools ran, and what they did cannot be undone: the user is asked first.
        chat.regenerate()
        #expect(chat.isConfirmingRerun)
        #expect(chat.phase == .idle)
        chat.cancelRerun()
        #expect(!chat.isConfirmingRerun)
        #expect(chat.messages.count == 4)
        #expect(await fixture.engine.requests.count == 2)

        chat.regenerate()
        chat.confirmRerun()
        #expect(!chat.isConfirmingRerun)
        await chat.generationTask?.value

        // Everything after the user's message was replaced. The first write is not undone;
        // the second run wrote over it.
        #expect(chat.messages.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(chat.messages.map(\.content).last == "Written again.")
        #expect(chat.messages[0].content == "Write it")
        #expect(fixture.folder.read("a.txt") == "two\n")
        #expect(fixture.store.storedMessages.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(fixture.store.storedMessages[1].content == "Writing again.")
        let requests = await fixture.requests()
        #expect(requests.count == 4)
        #expect(requests[2].map(\.content) == ["Write it"])
        // A file this session created stays "created" however often it is written.
        #expect(fixture.tools.changedFiles == [ChangedFile(path: "a.txt", change: .created)])
    }

    @Test("Regenerate needs no confirmation when the turn ran no tools")
    func regenerateWithoutToolActivity() async throws {
        let fixture = try await ToolChat([.reply("First."), .reply("Second.")])
        await fixture.run("Hello")
        #expect(fixture.chat.editNotice == nil)

        fixture.chat.regenerate()
        #expect(!fixture.chat.isConfirmingRerun)
        await fixture.chat.generationTask?.value

        #expect(fixture.chat.messages.map(\.content) == ["Hello", "Second."])
        #expect(fixture.store.storedMessages.map(\.content) == ["Hello", "Second."])
    }

    @Test("A message left unanswered in a tool chat is answered by Generate, with nothing removed")
    func regenerateAnswersAnUnansweredMessage() async throws {
        let fixture = try await ToolChat([.reply("Here.")])
        await fixture.engine.setLoadFailure(CocoaError(.fileNoSuchFile))
        await fixture.run("Hello")
        #expect(fixture.chat.messages.map(\.role) == [.user])
        await fixture.engine.setLoadFailure(nil)

        fixture.chat.regenerate()
        #expect(!fixture.chat.isConfirmingRerun)
        await fixture.chat.generationTask?.value

        #expect(fixture.chat.messages.map(\.content) == ["Hello", "Here."])
        #expect(!fixture.store.calls.contains(.removeMessages))
    }

    @Test("Edit and resend in a tool chat replaces the turn, tool results included")
    func editAndResend() async throws {
        let fixture = try await ToolChat(
            [.calling(.write("a.txt", "one\n")), .reply("Written."), .reply("Nothing to do.")],
            allowed: true
        )
        await fixture.run("Write it")
        let chat = fixture.chat
        #expect(chat.canEdit(chat.messages[0]))

        chat.beginEdit()
        #expect(chat.editDraft == "Write it")
        chat.editDraft = "Never mind"
        chat.commitEdit()
        await chat.generationTask?.value

        #expect(chat.messages.map(\.content) == ["Never mind", "Nothing to do."])
        #expect(chat.messages.map(\.role) == [.user, .assistant])
        #expect(fixture.store.storedMessages.map(\.role) == [.user, .assistant])
        // What the tool did stays done.
        #expect(fixture.folder.read("a.txt") == "one\n")
        #expect(chat.editNotice == nil)
    }

    @Test("Retry in a plain chat is regenerate, as before")
    func retryInAPlainChat() async throws {
        let harness = Harness()
        let (chat, store) = await harness.makeChat()
        let first = harness.inference.enqueueRun()
        chat.send("Hello")
        await first.emit(.started, .text("Partial"))
        await first.end(.failed(.generationFailed(detail: "x"), nil))
        await chat.generationTask?.value
        #expect(chat.messages.last?.status == .interrupted)
        #expect(chat.regenerateHelp == ChatViewModel.plainRegenerateHelp)
        #expect(chat.editNotice == nil)

        let second = harness.inference.enqueueRun()
        chat.retry()
        await second.emit(.started, .text("Whole"))
        await second.end(.finished(.fixture()))
        await chat.generationTask?.value

        #expect(chat.messages.map(\.content) == ["Hello", "Whole"])
        #expect(store.storedMessages.map(\.content) == ["Hello", "Whole"])
        #expect(!chat.isConfirmingRerun)
    }

    @Test(
        "A model that strains memory is asked about before a tool turn is continued, retried or run again",
        arguments: ["continue", "retry", "rerun"]
    )
    func memoryWarningBeforeContinuing(action: String) async throws {
        let folder = try WorkFolder()
        let saved = Self.savedTurn(in: folder.path)
        // A model larger than the Mac the harness pretends to be.
        let large = ModelDescriptor.fixture("mlx-community/Huge-70B-4bit", size: 120 << 30, supportsTools: true)
        let harness = Harness(models: [large])
        harness.inference.setPhysicalMemory(gibibytes: 64)
        let store = FakeChatStore(mode: .persisted, chat: saved.chat, messages: saved.messages, log: harness.log)
        let (chat, _) = await harness.makeChat(store: store, selecting: large)
        let act = {
            switch action {
            case "continue": chat.continueTurn()
            case "retry": chat.retry()
            default:
                chat.regenerate()
                chat.confirmRerun()
            }
        }

        // Declined: nothing is loaded and nothing is sent.
        act()
        #expect(chat.memoryPrompt != nil)
        #expect(chat.phase == .idle)
        chat.cancelMemoryPrompt()
        #expect(harness.inference.calls.isEmpty)

        // Agreed: what was asked for carries on.
        act()
        let run = harness.inference.enqueueRun()
        chat.confirmMemoryPrompt()
        #expect(chat.phase == .preparing)
        await run.emit(.started, .text("Again."))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        #expect(harness.inference.calls.count == 1)
        #expect(chat.messages.last?.content == "Again.")
        // Continue and Retry keep the turn so far; running it again replaces it.
        #expect(chat.messages.count == (action == "rerun" ? 2 : 6))
    }

    @Test("Regenerate replaces a response that has no user message before it")
    func regenerateWithNoUserMessage() async throws {
        let harness = Harness()
        let orphan = ChatMessage(role: .assistant, content: "An answer to nothing")
        let store = FakeChatStore(mode: .persisted, messages: [orphan], log: harness.log)
        let (chat, _) = await harness.makeChat(store: store)

        let run = harness.inference.enqueueRun()
        chat.regenerate()
        await run.emit(.started, .text("Another"))
        await run.end(.finished(.fixture()))
        await chat.generationTask?.value

        #expect(chat.messages.map(\.content) == ["Another"])
        #expect(store.storedMessages.map(\.content) == ["Another"])
    }

    // MARK: The permission setting

    @Test("Always allow from the toolbar is confirmed first, then saved; Ask takes effect at once")
    func permissionSettingFromTheToolbar() async throws {
        let fixture = try await ToolChat()
        let tools = fixture.tools
        #expect(tools.permissionMode == .ask)
        #expect(tools.permissionLabel == "Ask First")
        #expect(tools.permissionSymbolName == "hand.raised")
        #expect(tools.permissionHelp.contains("asks before"))
        #expect(tools.alwaysAllowExplanation.contains(fixture.folder.path))
        #expect(fixture.harness.permissions.subscriberCount == 1)

        // Choosing the setting it already has does nothing.
        tools.choosePermissionMode(.ask)
        #expect(tools.modeTask == nil)

        tools.choosePermissionMode(.alwaysAllow)
        #expect(tools.isConfirmingAlwaysAllow)
        #expect(fixture.harness.permissions.writes.isEmpty)
        tools.cancelAlwaysAllow()
        #expect(!tools.isConfirmingAlwaysAllow)
        #expect(fixture.harness.permissions.writes.isEmpty)

        tools.choosePermissionMode(.alwaysAllow)
        tools.confirmAlwaysAllow()
        #expect(!tools.isConfirmingAlwaysAllow)
        await tools.modeTask?.value
        #expect(tools.permissionMode == .alwaysAllow)
        #expect(tools.permissionSymbolName == "checkmark.shield")
        #expect(tools.permissionHelp.contains("without asking"))
        #expect(fixture.harness.permissions.allowed == [fixture.folder.path])
        #expect(tools.errorMessage == nil)

        tools.choosePermissionMode(.ask)
        #expect(!tools.isConfirmingAlwaysAllow)
        await tools.modeTask?.value
        #expect(tools.permissionMode == .ask)
        #expect(fixture.harness.permissions.allowed.isEmpty)
    }

    @Test("A setting revoked in Settings shows in the open chat, and its next change asks again")
    func revokedWhileOpen() async throws {
        let fixture = try await ToolChat([.calling(.write("a.txt", "one\n"))], allowed: true)
        #expect(fixture.tools.permissionMode == .alwaysAllow)

        try await fixture.harness.permissions.revokeAlwaysAllow(forWorkingFolder: fixture.folder.path)
        await eventually { fixture.tools.permissionMode == .ask }

        await fixture.runUntilAsked()
        #expect(!fixture.folder.exists("a.txt"))
        fixture.chat.stop()
        await fixture.chat.generationTask?.value
    }

    @Test("A setting that cannot be saved says so, and the chat keeps asking")
    func permissionSettingThatCannotBeSaved() async throws {
        let fixture = try await ToolChat()
        fixture.harness.permissions.fail("set")

        fixture.tools.choosePermissionMode(.alwaysAllow)
        fixture.tools.confirmAlwaysAllow()
        await fixture.tools.modeTask?.value

        #expect(fixture.tools.errorMessage == ToolSessionViewModel.permissionFailure)
        #expect(fixture.tools.permissionMode == .ask)
        // Nothing of the store's error is repeated.
        #expect(fixture.tools.errorMessage?.contains(FakeFailure.secret) == false)

        fixture.harness.permissions.fail()
        fixture.tools.choosePermissionMode(.alwaysAllow)
        fixture.tools.confirmAlwaysAllow()
        await fixture.tools.modeTask?.value
        #expect(fixture.tools.errorMessage == nil)
        #expect(fixture.tools.permissionMode == .alwaysAllow)
    }

    @Test("A plain chat's tool side is empty and every intent on it does nothing")
    func plainChatHasNoTools() async throws {
        let harness = Harness()
        let (chat, _) = await harness.makeChat()
        let tools = chat.tools

        tools.choosePermissionMode(.alwaysAllow)
        tools.confirmAlwaysAllow()
        tools.answer(.allowOnce)
        chat.answerPermission(.allowOnce)
        tools.reveal(ChangedFile(path: "a.txt", change: .modified))
        chat.revealWorkingFolder()
        await tools.refresh()

        #expect(tools.loop == nil)
        #expect(tools.workingFolder == nil)
        #expect(tools.modeTask == nil)
        #expect(!tools.isConfirmingAlwaysAllow)
        #expect(tools.alwaysAllowExplanation.contains("this folder"))
        #expect(tools.symbolName(for: ChangedFile(path: "a.txt", change: .modified)) == "pencil.circle")
        #expect(tools.changeLabel(for: ChangedFile(path: "a.txt", change: .modified)) == "Modified")
        #expect(harness.revealed.all.isEmpty)
        #expect(harness.permissions.calls.isEmpty)
        #expect(chat.permissionPrompt(for: ToolCallViewModel(.list(), isLive: true)) == nil)
    }

    @Test("A setting read while the folder is being changed is not shown for the new folder")
    func refreshForAReplacedSession() async throws {
        let fixture = try await ToolChat(allowed: true)
        let other = try WorkFolder("other")
        #expect(fixture.tools.permissionMode == .alwaysAllow)

        // The folder changes while the old session is being asked for its setting.
        async let refreshed: Void = fixture.tools.refresh()
        fixture.chat.setWorkingFolder(other.url)
        await refreshed
        await fixture.settle()

        #expect(fixture.tools.workingFolder == other.path)
        #expect(fixture.tools.permissionMode == .ask)
    }

    @Test("An edited file is listed as modified, and its prompt shows the change")
    func editIsListedAsModified() async throws {
        let fixture = try await ToolChat([.calling(.edit("notes.txt", "old", "new")), .reply("Edited.")])
        try fixture.folder.write("notes.txt", "an old line\n")

        await fixture.runUntilAsked()
        let prompt = try #require(fixture.tools.pendingPrompt)
        #expect(prompt.title == "Change this file?")
        #expect(prompt.summary == "+1 −1 lines")
        guard case .diff(let lines, let isTruncated) = prompt.detail else {
            Issue.record("the prompt for an edit shows a diff")
            return
        }
        #expect(!isTruncated)
        #expect(lines.map(\.kind) == [.fileHeader, .fileHeader, .hunkHeader, .removed, .added])
        fixture.chat.answerPermission(.allowOnce)
        await fixture.chat.generationTask?.value

        #expect(fixture.folder.read("notes.txt") == "an new line\n")
        #expect(fixture.tools.changedFiles == [ChangedFile(path: "notes.txt", change: .modified)])
    }
}
