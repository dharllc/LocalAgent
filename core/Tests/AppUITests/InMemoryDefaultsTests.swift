import AgentTools
import AppCore
import Foundation
import Testing

@testable import AppUI

/// The stand-in the other tests use for `UserDefaults`, held to the real thing.
@MainActor
@Suite("In-memory user defaults", .hangBackstop)
struct InMemoryDefaultsTests {
    private static let preferencesFolder = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Preferences", directoryHint: .isDirectory)

    private static func hasFile(_ suite: String) -> Bool {
        FileManager.default.fileExists(atPath: preferencesFolder.appending(path: "\(suite).plist").path)
    }

    /// Uses a suite every way the app's code does, and then some, and says what it read
    /// back. The same script is run on the real thing and on the stand-in.
    private func exercise(_ suite: String, open: () -> UserDefaults) -> [String] {
        var seen: [String] = []
        func note(_ label: String, _ value: Any?) {
            // The kind of value, not its class: Foundation has several private classes of
            // array and dictionary, and which one comes back is not part of the contract.
            let kind =
                switch value {
                case nil: "nothing"
                case is Bool: "Bool"
                case is Int: "Int"
                case is NSNumber: "number"
                case is String: "String"
                case is Data: "Data"
                case is [Any]: "array"
                case is [String: Any]: "dictionary"
                case .some(let other): "\(type(of: other))"
                }
            seen.append("\(label): " + (value.map { "\($0) (\(kind))" } ?? "nil"))
        }
        let defaults = open()
        note("saved before anything is", defaults.persistentDomain(forName: suite))
        note("read before anything is", defaults.object(forKey: Preferences.Key.appearance))

        // Through the app's own type: every preference set away from its default, read by
        // a second `Preferences` over a suite opened again, as after a relaunch.
        let first = Preferences(defaults: defaults)
        first.appearance = .dark
        first.showStatsLine = false
        first.displayThinking = false
        first.renderHTML = false
        first.modelFolders = ["/models", "/more"]
        first.idleUnload = .minutes(30)
        first.lastModel = ModelRef(sourceFolder: "/models", repoID: "org/model", revision: "r1")
        first.defaultGenerationSettings = GenerationSettingsOverrides(temperature: 0.4)
        first.defaultSystemPrompt = "Answer briefly."
        first.setStepLimit(70, for: .agent)
        first.setEnabledTools([.readFile, .listFiles, .search])
        first.defaultWorkingFolder = "/work/project"
        first.disabledSkills = ["notes"]
        first.agentSavesSkills = false
        first.showMenuBarIcon = false
        let records = ServerDirectory.LaunchRecords.defaults(defaults)
        records.save(["server": "fingerprint"])

        let second = Preferences(defaults: open())
        note("appearance", second.appearance)
        note("showStatsLine", second.showStatsLine)
        note("displayThinking", second.displayThinking)
        note("renderHTML", second.renderHTML)
        note("modelFolders", second.modelFolders)
        note("idleUnload", second.idleUnload)
        note("lastModel", second.lastModel)
        note("defaultGenerationSettings", second.defaultGenerationSettings)
        note("defaultSystemPrompt", second.defaultSystemPrompt)
        note("stepLimits", second.stepLimits)
        note("disabledTools", second.disabledTools)
        note("defaultWorkingFolder", second.defaultWorkingFolder)
        note("disabledSkills", second.disabledSkills)
        note("agentSavesSkills", second.agentSavesSkills)
        note("showMenuBarIcon", second.showMenuBarIcon)
        note("launch records", ServerDirectory.LaunchRecords.defaults(open()).load())

        // Going back to a default removes the key.
        second.defaultSystemPrompt = ""
        second.defaultWorkingFolder = nil
        second.setEnabledTools(Set(ToolKind.allCases))
        records.save([:])

        // The accessors themselves, on values of each kind and on a kind they did not ask for.
        let raw = open()
        raw.set(true, forKey: "raw.bool")
        raw.set(7, forKey: "raw.int")
        raw.set(1.5, forKey: "raw.double")
        raw.set("YES", forKey: "raw.string")
        raw.set(["a", "b"], forKey: "raw.strings")
        raw.set(["a", 2] as [Any], forKey: "raw.mixed")
        raw.set(["k": 1, "nested": ["x": "y"]] as [String: Any], forKey: "raw.dictionary")
        raw.set(Data([1, 2, 3]), forKey: "raw.data")
        raw.set("gone", forKey: "raw.removed")
        raw.removeObject(forKey: "raw.removed")
        raw.set("gone", forKey: "raw.nil")
        raw.set(nil as String?, forKey: "raw.nil")
        let reader = open()
        for key in ["raw.bool", "raw.int", "raw.double", "raw.string", "raw.strings", "raw.mixed", "raw.missing"] {
            note("\(key) bool", reader.bool(forKey: key))
            note("\(key) integer", reader.integer(forKey: key))
            note("\(key) string", reader.string(forKey: key))
            note("\(key) stringArray", reader.stringArray(forKey: key))
            note("\(key) as Bool", reader.object(forKey: key) as? Bool)
            note("\(key) as Int", reader.object(forKey: key) as? Int)
        }
        note("dictionary", (reader.dictionary(forKey: "raw.dictionary")).map { NSDictionary(dictionary: $0) })
        note("dictionary of a string", reader.dictionary(forKey: "raw.string"))
        note("data", reader.data(forKey: "raw.data").map { [UInt8]($0) })
        note("removed", reader.object(forKey: "raw.removed"))
        note("set to nil", reader.object(forKey: "raw.nil"))

        // What is saved, which is what the privacy tests search.
        let saved = reader.persistentDomain(forName: suite) ?? [:]
        note("saved keys", saved.keys.sorted())
        note("saved", NSDictionary(dictionary: saved))
        for key in saved.keys.sorted() {
            note("in dictionaryRepresentation: \(key)", reader.dictionaryRepresentation()[key])
        }

        // Emptied, it has nothing, for whoever opens it next.
        reader.removePersistentDomain(forName: suite)
        note("after removal", open().persistentDomain(forName: suite))
        note("appearance after removal", Preferences(defaults: open()).appearance)
        reader.set(1, forKey: "raw.last")
        reader.removeObject(forKey: "raw.last")
        note("after its last key goes", open().persistentDomain(forName: suite))
        return seen
    }

    /// The one test that writes through the preferences service. Its suite is kept in a
    /// temporary folder, not in `~/Library/Preferences`, and the folder is removed.
    @Test("The stand-in saves and gives back what the real user defaults do")
    func matchesTheRealThing() throws {
        let real = try RealDefaultsSuite()
        defer { real.remove() }
        let fromTheRealThing = exercise(real.name) { real.open() }

        let name = "AppUITests.InMemory.\(UUID().uuidString)"
        defer { InMemoryDefaults.discard(suite: name) }
        let fromTheStandIn = exercise(name) { InMemoryDefaults(suite: name) }

        #expect(fromTheStandIn.count > 80)
        #expect(fromTheStandIn.count == fromTheRealThing.count)
        for (ours, theirs) in zip(fromTheStandIn, fromTheRealThing) {
            #expect(ours == theirs)
        }
        #expect(fromTheStandIn.contains("appearance: dark (AppearancePreference)"))
        #expect(fromTheStandIn.contains("raw.string bool: true (Bool)"))
        #expect(fromTheStandIn.contains("raw.bool as Int: 1 (Int)"))
        #expect(fromTheStandIn.contains("set to nil: nil"))

        real.remove()
        #expect(!FileManager.default.fileExists(atPath: real.folder.path(percentEncoded: false)))
        #expect(!Self.hasFile("suite"))
    }

    @Test("Nothing reaches the preferences folder, and a suite is shared by name and by nothing else")
    func staysInMemory() {
        let name = "AppUITests.InMemory.\(UUID().uuidString)"
        let other = "AppUITests.InMemory.\(UUID().uuidString)"
        defer {
            InMemoryDefaults.discard(suite: name)
            InMemoryDefaults.discard(suite: other)
        }
        let defaults = InMemoryDefaults(suite: name)
        let preferences = Preferences(defaults: defaults)
        preferences.appearance = .light
        preferences.modelFolders = ["/models"]
        defaults.setPersistentDomain(["replaced": true], forName: other)
        #expect(defaults.synchronize())

        #expect(InMemoryDefaults(suite: name).string(forKey: Preferences.Key.appearance) == "light")
        #expect(
            InMemoryDefaults(suite: name).dictionaryRepresentation().keys.sorted() == ["appearance", "modelFolders"]
        )
        #expect(InMemoryDefaults(suite: other).object(forKey: Preferences.Key.appearance) == nil)
        #expect(InMemoryDefaults(suite: other).bool(forKey: "replaced"))
        #expect(defaults.persistentDomain(forName: other)?.keys.sorted() == ["replaced"])

        // The real user defaults know none of it, and there is no file: not for the suite,
        // and not for the name the stand-in gives its superclass.
        #expect(UserDefaults.standard.persistentDomain(forName: name) == nil)
        #expect(!Self.hasFile(name))
        #expect(!Self.hasFile(other))
        #expect(!Self.hasFile(InMemoryDefaults.unusedSuiteName))

        InMemoryDefaults.discard(suite: name)
        #expect(defaults.object(forKey: Preferences.Key.appearance) == nil)
        #expect(defaults.dictionaryRepresentation().isEmpty)
        #expect(defaults.persistentDomain(forName: name) == nil)
    }

    @Test("The harnesses keep their preferences in memory")
    func theHarnessesUseIt() async throws {
        let harness = Harness()
        harness.preferences.appearance = .dark
        #expect(harness.defaults is InMemoryDefaults)
        #expect(harness.defaultsDump.contains("dark"))
        #expect(!Self.hasFile(harness.suiteName))

        let sandbox = try LiveSandbox()
        let live = try await LiveHarness(sandbox: sandbox)
        live.environment.preferences.appearance = .dark
        #expect(live.defaults is InMemoryDefaults)
        #expect(try sandbox.preferencesDump().contains("dark"))
        #expect(!Self.hasFile(sandbox.suiteName))
        // A second launch over the same sandbox reads what the first one saved.
        let relaunched = try await LiveHarness(sandbox: sandbox)
        #expect(relaunched.environment.preferences.appearance == .dark)
    }

    /// Crude, but it keeps a later test from going back to one file per test in
    /// `~/Library/Preferences`, which is what stopped every app on the Mac from saving its
    /// preferences.
    @Test("No test opens a real preferences suite, but for the one kept in a temporary folder")
    func noTestOpensARealSuite() throws {
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let opening = "UserDefaults(" + "suiteName:"
        var checked = 0
        var offenders: [String] = []
        for case let file as URL in try #require(
            FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil)
        )
        where file.pathExtension == "swift" {
            checked += 1
            let code = try String(contentsOf: file, encoding: .utf8)
                .split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            if code.contains(where: { $0.contains(opening) }) {
                offenders.append(
                    String(file.path(percentEncoded: false).dropFirst(tests.path(percentEncoded: false).count))
                )
            }
        }
        #expect(checked > 100)
        #expect(offenders == ["AppUITests/Support/InMemoryDefaults.swift"])
    }
}
