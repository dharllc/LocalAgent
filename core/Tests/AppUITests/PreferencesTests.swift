import AgentTools
import AppCore
import AppKit
import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("Preferences", .hangBackstop)
struct PreferencesTests {
    let suiteName = "AppUITests.Preferences.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() {
        defaults = InMemoryDefaults(suite: suiteName)
    }

    private func cleanUp() {
        InMemoryDefaults.discard(suite: suiteName)
    }

    @Test("Defaults: system appearance, stats shown, catalog folders, 15 minutes, no model")
    func defaultValues() {
        defer { cleanUp() }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.appearance == .system)
        #expect(preferences.showStatsLine)
        #expect(preferences.defaultSessionType == .chat)
        #expect(preferences.displayThinking)
        #expect(preferences.renderHTML)
        #expect(preferences.disabledTools.isEmpty)
        #expect(preferences.enabledTools == ToolKind.allCases)
        #expect(preferences.modelFolders.isEmpty)
        #expect(preferences.idleUnload == .minutes(15))
        #expect(preferences.responsesAtOnce == 3)
        #expect(preferences.lastModel == nil)
        #expect(preferences.defaultModelFolders == nil)
        #expect(preferences.defaultWorkingFolder == nil)
        #expect(preferences.imageModel == nil)
    }

    @Test("Values survive a relaunch")
    func roundTrip() {
        defer { cleanUp() }
        let ref = ModelRef(sourceFolder: "/models", repoID: "org/model", revision: "r1")
        let first = Preferences(defaults: defaults)
        first.appearance = .dark
        first.defaultSessionType = .agent
        first.showStatsLine = false
        first.displayThinking = false
        first.renderHTML = false
        first.setEnabledTools([.readFile, .listFiles, .search])
        first.modelFolders = ["/models", "/more"]
        first.idleUnload = .minutes(30)
        first.responsesAtOnce = 2
        first.lastModel = ref
        first.defaultWorkingFolder = "/work/project"
        first.defaultModelFolders = ["/runtime-only"]
        first.imageModel = "Z-Image-Turbo"
        first.videoModel = "video-installation"

        let second = Preferences(defaults: defaults)
        #expect(second.appearance == .dark)
        #expect(second.defaultSessionType == .agent)
        #expect(second.showStatsLine == false)
        #expect(second.displayThinking == false)
        #expect(second.renderHTML == false)
        #expect(second.disabledTools == ["write_file", "edit_file", "run_command"])
        #expect(second.enabledTools == [.listFiles, .readFile, .search])
        #expect(second.modelFolders == ["/models", "/more"])
        #expect(second.idleUnload == .minutes(30))
        #expect(second.responsesAtOnce == 2)
        #expect(second.lastModel == ref)
        #expect(second.defaultWorkingFolder == "/work/project")
        #expect(second.defaultModelFolders == nil, "Runtime state is not saved")
        #expect(second.imageModel == "Z-Image-Turbo")
        #expect(second.videoModel == "video-installation")

        second.idleUnload = .never
        second.lastModel = nil
        second.defaultWorkingFolder = nil
        second.imageModel = nil
        second.displayThinking = true
        second.setEnabledTools(Set(ToolKind.allCases))
        let third = Preferences(defaults: defaults)
        #expect(third.idleUnload == .never)
        #expect(third.lastModel == nil)
        #expect(third.defaultWorkingFolder == nil)
        #expect(defaults.object(forKey: Preferences.Key.defaultWorkingFolder) == nil)
        #expect(third.imageModel == nil)
        #expect(defaults.object(forKey: Preferences.Key.imageModel) == nil)
        #expect(third.displayThinking)
        #expect(third.enabledTools == ToolKind.allCases)
        // Every tool on is the default, and the default is not saved: a tool added later starts on.
        #expect(defaults.object(forKey: Preferences.Key.disabledTools) == nil)
    }

    @Test("Tools are turned off by name, and every one can be")
    func tools() {
        defer { cleanUp() }
        let preferences = Preferences(defaults: defaults)
        preferences.setEnabledTools([])
        #expect(preferences.enabledTools.isEmpty)
        #expect(preferences.disabledTools == ToolKind.allCases.map(\.rawValue))
        preferences.setEnabledTools([.runCommand])
        #expect(preferences.enabledTools == [.runCommand])
        #expect(defaults.stringArray(forKey: Preferences.Key.disabledTools)?.contains("run_command") == false)

        // A saved name that is no tool turns nothing off.
        defaults.set(["run_command", "launch_rocket"], forKey: Preferences.Key.disabledTools)
        let odd = Preferences(defaults: defaults)
        #expect(odd.enabledTools == [.listFiles, .readFile, .search, .writeFile, .editFile])
        defaults.set("run_command", forKey: Preferences.Key.disabledTools)
        #expect(Preferences(defaults: defaults).enabledTools == ToolKind.allCases)
    }

    @Test("Unreadable stored values fall back to the defaults")
    func invalidStoredValues() {
        defer { cleanUp() }
        defaults.set("sepia", forKey: Preferences.Key.appearance)
        defaults.set("unrecognized", forKey: Preferences.Key.defaultSessionType)
        defaults.set(["repoID": "org/model"], forKey: Preferences.Key.lastModel)
        defaults.set(-5, forKey: Preferences.Key.idleUnloadMinutes)
        defaults.set(9, forKey: Preferences.Key.responsesAtOnce)
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.appearance == .system)
        #expect(preferences.lastModel == nil)
        #expect(preferences.idleUnload == .never)
        #expect(preferences.responsesAtOnce == 3)
        #expect(preferences.defaultSessionType == .chat)
    }

    @Test("How many chats answer at once: one to four, three unless chosen")
    func responsesAtOnce() {
        #expect(ResponsesAtOnce.default == 3)
        #expect(ResponsesAtOnce.choices == [1, 2, 3, 4])
        #expect(ResponsesAtOnce.choice(nil) == 3)
        #expect(ResponsesAtOnce.choice(1) == 1)
        #expect(ResponsesAtOnce.choice(0) == 3)
        #expect(ResponsesAtOnce.choice(5) == 3)
    }

    @Test("The standard suite is the default")
    func standardSuite() {
        // Reads only; the test process's own defaults are left untouched.
        let preferences = Preferences()
        #expect(AppearancePreference.allCases.contains(preferences.appearance))
    }

    @Test("Idle unload choices")
    func idleUnload() {
        #expect(IdleUnloadPreference.default == .minutes(15))
        #expect(IdleUnloadPreference.minutes(15).interval == .seconds(900))
        #expect(IdleUnloadPreference.never.interval == nil)
        #expect(
            IdleUnloadPreference.choices.map(\.label) == ["5 minutes", "15 minutes", "30 minutes", "1 hour", "Never"]
        )
        #expect(IdleUnloadPreference.choices.map(\.id) == [5, 15, 30, 60, 0])
        #expect(IdleUnloadPreference(storedValue: 45) == .minutes(45))
        #expect(IdleUnloadPreference(storedValue: 0) == .never)
    }

    @Test("Appearance choices")
    func appearance() {
        #expect(AppearancePreference.allCases.map(\.label) == ["System", "Light", "Dark"])
        #expect(AppearancePreference.allCases.map(\.id) == ["system", "light", "dark"])
        #expect(AppearancePreference.system.nsAppearance == nil)
        #expect(AppearancePreference.light.nsAppearance?.name == .aqua)
        #expect(AppearancePreference.dark.nsAppearance?.name == .darkAqua)
    }
}
