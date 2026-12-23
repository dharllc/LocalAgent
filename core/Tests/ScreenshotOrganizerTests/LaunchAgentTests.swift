import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("The launch agent")
struct LaunchAgentTests {
    let scratch = Scratch()
    let commands = CommandLog()

    static let tool = "/Applications/LocalAgent.app/Contents/MacOS/localagent-cli"
    static let watcher = LaunchAgent.Job(
        executable: tool,
        arguments: ["organize-screenshot", "--watch"],
        everyMinutes: nil
    )
    static let schedule = LaunchAgent.Job(
        executable: tool,
        arguments: ["organize-screenshot", "--new", "--started-by", "schedule"],
        everyMinutes: 15
    )

    private var file: String { scratch.path + "/Library/LaunchAgents/\(LaunchAgent.label).plist" }
    private var agent: LaunchAgent { LaunchAgent(file: file, userID: 501, commands: commands.runner) }

    private func call(_ arguments: String...) -> CommandLog.Call {
        CommandLog.Call(executable: "/bin/launchctl", arguments: arguments)
    }

    @Test("The agent is named for the app, which it is listed under")
    func names() {
        #expect(LaunchAgent.label == "com.dharllc.LocalAgent.screenshot-organizer")
        #expect(LaunchAgent.appBundleIdentifier == "com.dharllc.LocalAgent.Electron")
    }

    @Test("The watcher starts at login, is started again when it fails, and writes no log")
    func watcherDefinition() {
        let list = LaunchAgent.propertyList(for: Self.watcher)
        #expect(list["Label"] as? String == LaunchAgent.label)
        #expect(list["ProgramArguments"] as? [String] == [Self.tool, "organize-screenshot", "--watch"])
        #expect(list["RunAtLoad"] as? Bool == true)
        #expect(list["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
        #expect(list["ThrottleInterval"] as? Int == 30)
        #expect(list["AssociatedBundleIdentifiers"] as? [String] == ["com.dharllc.LocalAgent.Electron"])
        #expect(list["StartInterval"] == nil)
        // The saved runs are the record. A launch agent's output would be a log of file names.
        #expect(list["StandardOutPath"] == nil)
        #expect(list["StandardErrorPath"] == nil)
        #expect(list.count == 6)
    }

    @Test("A schedule starts the tool every so many minutes, and does not keep it alive")
    func scheduleDefinition() {
        let list = LaunchAgent.propertyList(for: Self.schedule)
        #expect(
            list["ProgramArguments"] as? [String] == [
                Self.tool, "organize-screenshot", "--new", "--started-by", "schedule",
            ]
        )
        #expect(list["StartInterval"] as? Int == 900)
        #expect(list["RunAtLoad"] as? Bool == true)
        #expect(list["KeepAlive"] == nil)
        #expect(list["ThrottleInterval"] == nil)
        #expect(list["StandardOutPath"] == nil)
        #expect(list.count == 5)
    }

    @Test("Installing writes the definition, then unloads any earlier one and loads this one")
    func install() throws {
        try agent.install(Self.watcher)

        let data = try #require(FileManager.default.contents(atPath: file))
        let written = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(written["Label"] as? String == LaunchAgent.label)
        #expect(written["ProgramArguments"] as? [String] == [Self.tool, "organize-screenshot", "--watch"])
        #expect(String(decoding: data, as: UTF8.self).hasPrefix("<?xml"))
        #expect(
            commands.calls == [
                call("bootout", "gui/501/com.dharllc.LocalAgent.screenshot-organizer"),
                call("bootstrap", "gui/501", file),
            ]
        )
    }

    @Test("Installing again replaces the definition")
    func reinstall() throws {
        try agent.install(Self.watcher)
        try agent.install(Self.schedule)

        let data = try #require(FileManager.default.contents(atPath: file))
        let written = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(written["StartInterval"] as? Int == 900)
        #expect(commands.subcommands == ["bootout", "bootstrap", "bootout", "bootstrap"])
    }

    @Test("An agent launchd will not load is a failure that says what launchctl answered")
    func bootstrapFails() {
        commands.answer(
            "bootstrap",
            status: 5,
            output: "Bootstrap failed: 5: Input/output error\nTry re-running as root.\n"
        )
        #expect(
            throws: OrganizeFailure.launchAgent(
                "launchctl could not load the launch agent: Bootstrap failed: 5: Input/output error"
            )
        ) {
            try agent.install(Self.watcher)
        }

        commands.answer("bootstrap", status: 1, output: "")
        #expect(throws: OrganizeFailure.launchAgent("launchctl could not load the launch agent: no reason was given."))
        {
            try agent.install(Self.watcher)
        }
    }

    @Test("A definition that cannot be written is a failure, and launchctl is not run")
    func cannotWrite() {
        scratch.file("Library", Data())
        #expect(throws: OrganizeFailure.launchAgent("The launch agent could not be written to \(file).")) {
            try agent.install(Self.watcher)
        }
        #expect(commands.calls.isEmpty)
    }

    @Test("Uninstalling unloads the agent and removes its definition, and nothing to do is not a failure")
    func uninstall() throws {
        try agent.install(Self.watcher)
        try agent.uninstall()
        #expect(!FileManager.default.fileExists(atPath: file))
        #expect(commands.calls.last == call("bootout", "gui/501/com.dharllc.LocalAgent.screenshot-organizer"))

        try agent.uninstall()
        #expect(commands.subcommands == ["bootout", "bootstrap", "bootout", "bootout"])
    }

    @Test("An agent still loaded after a failed stop keeps its definition for a retry")
    func failedStop() throws {
        try agent.install(Self.watcher)
        commands.answer("bootout", status: 1)
        commands.answer("print", status: 0)
        #expect(throws: OrganizeFailure.launchAgent("The screenshot organizer could not be stopped.")) {
            try agent.uninstall()
        }
        #expect(FileManager.default.fileExists(atPath: file))
        commands.answer("print", status: 113)
        try agent.uninstall()
    }

    @Test("With no definition there is no agent, and launchd is not asked")
    func notInstalled() {
        #expect(agent.status() == .notInstalled)
        #expect(commands.calls.isEmpty)
    }

    @Test("A definition launchd does not have is not loaded")
    func notLoaded() throws {
        try agent.install(Self.watcher)
        commands.answer("print", status: 113, output: "Could not find service")
        #expect(agent.status() == .notLoaded)
        #expect(commands.calls.last == call("print", "gui/501/com.dharllc.LocalAgent.screenshot-organizer"))
    }

    @Test("What launchd prints says whether the tool is running, and as which process")
    func loaded() throws {
        try agent.install(Self.watcher)
        commands.answer(
            "print",
            status: 0,
            output: """
                gui/501/com.dharllc.LocalAgent.screenshot-organizer = {
                \tactive count = 1
                \tpath = \(file)
                \tstate = running
                \tprogram = \(Self.tool)
                \tpid = 4242
                \tstate = active
                }
                """
        )
        #expect(agent.status() == .loaded(running: true, pid: 4242))

        commands.answer("print", status: 0, output: "\tstate = not running\n\tlast exit code = 0\n")
        #expect(agent.status() == .loaded(running: false, pid: nil))

        commands.answer("print", status: 0, output: "")
        #expect(agent.status() == .loaded(running: false, pid: nil))
    }

    @Test("Starting the agent asks launchd to, and says whether it did")
    func start() {
        #expect(agent.start())
        #expect(commands.calls == [call("kickstart", "gui/501/com.dharllc.LocalAgent.screenshot-organizer")])

        commands.answer("kickstart", status: 113)
        #expect(!agent.start())
    }

    @Test("A value is read from the first line that sets its key")
    func values() {
        let output = "  state = running\n  pid = 12\n  note = a = b\n  state = other\n  bare line\n"
        #expect(LaunchAgent.value(of: "state", in: output) == "running")
        #expect(LaunchAgent.value(of: "pid", in: output) == "12")
        #expect(LaunchAgent.value(of: "note", in: output) == "a = b")
        #expect(LaunchAgent.value(of: "missing", in: output) == nil)
        #expect(LaunchAgent.value(of: "state", in: "") == nil)
    }

    @Test("Only the first line of what launchctl wrote is passed on")
    func oneLine() {
        #expect(LaunchAgent.oneLine("first\nsecond") == "first")
        #expect(LaunchAgent.oneLine("\n\nfirst") == "first")
        #expect(LaunchAgent.oneLine("") == "no reason was given.")
        #expect(LaunchAgent.oneLine("\n") == "no reason was given.")
    }
}
