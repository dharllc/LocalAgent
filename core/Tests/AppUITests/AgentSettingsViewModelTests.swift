import AgentTools
import AppCore
import AppKit
import Foundation
import Testing

@testable import AppUI

/// Settings > Agent, and the small pieces around tool chats: step limits in preferences,
/// the sidebar's mark for a tool chat, and the menu commands.
@MainActor
@Suite("Agent settings", .hangBackstop)
struct AgentSettingsViewModelTests {
    let harness = Harness()

    // MARK: Folders with "always allow"

    @Test("The folders set to always allow are listed, follow changes, and can be revoked")
    func foldersAreListedAndRevoked() async throws {
        let home = NSHomeDirectory()
        harness.permissions.seed(alwaysAllow: "/work/zeta", home + "/Projects/alpha")
        let model = harness.session.makeSettings().agent
        #expect(model.emptyMessage == nil, "nothing is said before the first load")

        let running = Task { await model.run() }
        await eventually { model.hasLoaded }
        #expect(model.folders == ["\(home)/Projects/alpha", "/work/zeta"].sorted())
        #expect(model.displayPath(home + "/Projects/alpha") == "~/Projects/alpha")
        #expect(model.displayPath("/work/zeta") == "/work/zeta")
        #expect(model.emptyMessage == nil)
        #expect(model.errorMessage == nil)
        await eventually { self.harness.permissions.subscriberCount == 1 }

        // A chat grants another folder while Settings is open.
        try await harness.permissions.setPermissionMode(.alwaysAllow, forWorkingFolder: "/work/beta")
        await eventually { model.folders.contains("/work/beta") }

        // Revoking removes the folder, here and in the saved settings.
        model.revoke("/work/zeta")
        await model.revokeTask?.value
        #expect(!model.folders.contains("/work/zeta"))
        #expect(!harness.permissions.allowed.contains("/work/zeta"))
        #expect(harness.permissions.writes.contains("revoke /work/zeta"))

        model.revoke("/work/beta")
        model.revoke(home + "/Projects/alpha")
        await model.revokeTask?.value
        #expect(model.folders.isEmpty)
        #expect(model.emptyMessage == AgentSettingsViewModel.emptyMessage)

        harness.permissions.finishChanges()
        await running.value
    }

    @Test("A list that cannot be read, and a revoke that fails, say so without repeating the error")
    func failures() async {
        harness.permissions.seed(alwaysAllow: "/work/zeta")
        let model = harness.session.makeSettings().agent

        harness.permissions.fail("list")
        await model.reload()
        #expect(model.errorMessage == AgentSettingsViewModel.loadFailure)
        #expect(model.folders.isEmpty)
        #expect(model.emptyMessage == nil, "an unreadable list is not an empty one")
        #expect(model.hasLoaded)

        harness.permissions.fail("revoke")
        await model.reload()
        #expect(model.errorMessage == nil)
        #expect(model.folders == ["/work/zeta"])
        model.revoke("/work/zeta")
        await model.revokeTask?.value
        #expect(model.errorMessage == AgentSettingsViewModel.revokeFailure)
        #expect(model.errorMessage?.contains(FakeFailure.secret) == false)
        #expect(model.folders == ["/work/zeta"])
    }

    // MARK: Tools

    @Test("Every tool is listed and on, and a switch is saved as it is made")
    func toolsAreSavedAsTheyChange() {
        let model = harness.session.makeSettings().agent
        #expect(model.tools == ToolKind.allCases)
        #expect(model.tools.allSatisfy(model.isOn))
        #expect(!model.canResetTools)
        #expect(model.toolsNote == nil)

        model.setTool(.runCommand, isOn: false)
        #expect(!model.isOn(.runCommand))
        #expect(model.canResetTools)
        #expect(harness.preferences.enabledTools == [.listFiles, .readFile, .search, .writeFile, .editFile])
        model.setTool(.writeFile, isOn: false)
        #expect(harness.preferences.enabledTools == [.listFiles, .readFile, .search, .editFile])
        #expect(harness.preferences.disabledTools == ["write_file", "run_command"])
        #expect(model.toolsNote == nil, "some are still on")

        // A relaunch reads what was saved.
        #expect(Preferences(defaults: harness.defaults).enabledTools == [.listFiles, .readFile, .search, .editFile])
        let reopened = harness.session.makeSettings().agent
        #expect(!reopened.isOn(.runCommand))
        #expect(reopened.isOn(.editFile))

        // Both windows show the one list there is.
        model.setTool(.runCommand, isOn: true)
        #expect(reopened.isOn(.runCommand))
        #expect(harness.preferences.disabledTools == ["write_file"])
        model.setTool(.writeFile, isOn: true)
        #expect(!model.canResetTools)
        #expect(!harness.defaultsDump.contains(Preferences.Key.disabledTools))
    }

    @Test("Turning every tool on again is saved at once too")
    func resetTools() {
        harness.preferences.setEnabledTools([.readFile])
        let model = harness.session.makeSettings().agent
        #expect(model.tools.filter(model.isOn) == [.readFile])
        #expect(model.canResetTools)

        model.resetTools()
        #expect(model.tools.allSatisfy(model.isOn))
        #expect(!model.canResetTools)
        #expect(harness.preferences.enabledTools == ToolKind.allCases)
        #expect(!harness.defaultsDump.contains(Preferences.Key.disabledTools))
    }

    @Test("Every tool can be turned off, and the page says what that means for as long as they are")
    func everyToolOff() {
        let model = harness.session.makeSettings().agent
        for tool in model.tools { model.setTool(tool, isOn: false) }
        // The image tool is still on, so a chat with an image model still has a tool.
        #expect(model.toolsNote == nil)
        model.setImageTool(isOn: false)
        #expect(model.toolsNote == AgentSettingsViewModel.noToolsNote)
        #expect(harness.preferences.enabledTools.isEmpty)
        #expect(!harness.preferences.isImageToolEnabled)
        #expect(harness.session.makeSettings().agent.toolsNote == AgentSettingsViewModel.noToolsNote)

        model.setTool(.readFile, isOn: true)
        #expect(model.toolsNote == nil)
    }

    @Test("The image tool is on until it is turned off, and is kept in the same list")
    func imageTool() {
        let model = harness.session.makeSettings().agent
        #expect(model.isImageToolOn)
        #expect(harness.preferences.isImageToolEnabled)
        #expect(!model.canResetTools)

        model.setImageTool(isOn: false)
        #expect(!model.isImageToolOn)
        #expect(model.canResetTools)
        #expect(!harness.preferences.isImageToolEnabled)
        #expect(harness.preferences.disabledTools == ["generate_image"])
        // The six basic tools are untouched by it, and it by them.
        #expect(harness.preferences.enabledTools == ToolKind.allCases)
        model.setTool(.search, isOn: false)
        #expect(harness.preferences.disabledTools == ["search", "generate_image"])

        // A window opened afterwards starts from what was saved, and Turn All On brings it back.
        let reopened = harness.session.makeSettings().agent
        #expect(!reopened.isImageToolOn)
        reopened.resetTools()
        #expect(reopened.isImageToolOn)
        #expect(harness.preferences.isImageToolEnabled)
        #expect(!harness.defaultsDump.contains(Preferences.Key.disabledTools))
    }

    @Test("Each tool has a line saying what it does, and the ones that change things are marked")
    func toolRows() {
        let model = harness.session.makeSettings().agent
        let summaries = model.tools.map(model.summary)
        #expect(Set(summaries).count == ToolKind.allCases.count)
        #expect(summaries.allSatisfy { !$0.isEmpty && !$0.hasSuffix(".") })
        #expect(model.summary(of: .runCommand) == "Run a shell command in the working folder")
        #expect(model.tools.filter { model.permissionNote(for: $0) != nil } == [.writeFile, .editFile, .runCommand])
        #expect(model.permissionNote(for: .runCommand) == "Asks unless allowed")
    }

    // MARK: Step limits

    @Test("The step limit starts at the agent's default, is kept within bounds, and is saved")
    func stepLimits() {
        let model = harness.session.makeSettings().agent
        #expect(model.stepLimitRange == 1...10_000)
        #expect(model.stepLimit == 10_000)
        #expect(model.stepLimitRangeLabel == "1 to \(10_000.formatted())")
        #expect(!model.canResetStepLimits)
        #expect(!harness.defaultsDump.contains(Preferences.Key.stepLimits))

        model.setStepLimit(2_500)
        #expect(model.stepLimit == 2_500)
        #expect(model.canResetStepLimits)
        // A second Preferences over the same defaults is a relaunch.
        #expect(Preferences(defaults: harness.defaults).stepLimit(for: .agent) == 2_500)
        model.setStepLimit(1)
        #expect(Preferences(defaults: harness.defaults).stepLimit(for: .agent) == 1)

        // Out of bounds is brought inside, whether it is set or was saved that way.
        model.setStepLimit(10_001)
        #expect(model.stepLimit == 10_000)
        model.setStepLimit(-3)
        #expect(model.stepLimit == 1)
        harness.defaults.set(["agent": 10_001, "other": "text"], forKey: Preferences.Key.stepLimits)
        #expect(Preferences(defaults: harness.defaults).stepLimit(for: .agent) == 10_000)
        harness.defaults.set(["agent": 0], forKey: Preferences.Key.stepLimits)
        #expect(Preferences(defaults: harness.defaults).stepLimit(for: .agent) == 1)

        // Setting the default again removes the saved value; a plain chat has no steps.
        model.setStepLimit(10_000)
        harness.preferences.setStepLimit(7, for: .chat)
        #expect(harness.preferences.stepLimits.isEmpty)
        #expect(harness.preferences.stepLimit(for: .chat) == 0)
        #expect(!model.canResetStepLimits)
        #expect(!harness.defaultsDump.contains(Preferences.Key.stepLimits))

        model.setStepLimit(12)
        model.resetStepLimits()
        #expect(model.stepLimit == 10_000)
        #expect(!harness.preferences.hasCustomStepLimits)
    }

    @Test("A step limit saved for the coding agent, when there were two tool types, is the agent's now")
    func stepLimitsFromTheTwoToolTypes() {
        // What an earlier version saved: one limit for each of the two types.
        harness.defaults.set(["chat_with_tools": 15, "coding_agent": 60], forKey: Preferences.Key.stepLimits)
        let preferences = Preferences(defaults: harness.defaults)
        #expect(preferences.stepLimit(for: .agent) == 60)
        #expect(preferences.stepLimits == ["agent": 60])
        #expect(preferences.hasCustomStepLimits)

        // Saving a limit writes it under the one name and drops the old entries.
        preferences.setStepLimit(70, for: .agent)
        #expect(harness.defaults.dictionary(forKey: Preferences.Key.stepLimits) as? [String: Int] == ["agent": 70])

        // Only "chat with tools" had been changed: the agent keeps its default, as the coding agent did.
        #expect(Preferences.currentStepLimits(["chat_with_tools": 15]).isEmpty)
        // A limit saved for the agent since comes before an old one.
        #expect(Preferences.currentStepLimits(["agent": 30, "coding_agent": 60]) == ["agent": 30])
        #expect(Preferences.currentStepLimits(["coding_agent": "sixty"]).isEmpty)
        #expect(Preferences.currentStepLimits([:]).isEmpty)
    }

    // MARK: Sidebar and commands

    @Test("The sidebar marks agent chats with the agent's symbol")
    func sidebarSymbols() {
        let sidebar = harness.session.makeWindow(chatID: UUID()).sidebar
        let plain = ChatSummary(id: UUID(), title: "Plain", updatedAt: Harness.now)
        let agent = ChatSummary(id: UUID(), title: "Agent", updatedAt: Harness.now, sessionType: .agent)

        #expect(sidebar.symbolName(for: plain) == nil)
        #expect(sidebar.symbolName(for: agent) == SessionType.agent.symbolName)
        #expect(SessionType.agent.symbolName != SessionType.chat.symbolName)
    }

    @Test("Show Inspector reaches the window's chat, and only a tool chat has an inspector")
    func inspectorCommand() async throws {
        let model = harness.session.makeWindow(chatID: UUID())
        await model.chat.load()
        let target = CommandRouter.Target.persisted(model)

        target.chat.toggleInspector()
        #expect(!model.chat.tools.isInspectorPresented, "a plain chat has nothing to inspect")

        let folder = try WorkFolder()
        model.chat.setSessionType(.agent)
        model.chat.setWorkingFolder(folder.url)
        target.chat.toggleInspector()
        #expect(model.chat.tools.isInspectorPresented)
        target.chat.toggleInspector()
        #expect(!model.chat.tools.isInspectorPresented)
    }

    @Test("Deleting everything says that the folders set to always allow go too")
    func deleteEverythingExplanation() {
        #expect(PrivacyAction.deleteEverything.explanation.contains("always allow"))
    }
}
