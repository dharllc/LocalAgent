import AppCore
import Foundation
import Testing

@testable import MCPClient

/// What counts as a server's command: a program, found on the login shell's `PATH` or
/// named by a path. Real child processes, the system's `zsh` and `sh` only.
///
/// Every command name here is made up, a path, or a shell builtin: never the name of a real
/// tool. A login shell adds the system's folders, and whatever else the machine lists, to
/// `PATH` (`/etc/zprofile`), so a real tool's name would run that tool. Every test that
/// expects the shell to find nothing also has the profile point `PATH` at an empty folder
/// (``pathIsEmpty(also:)``), so that nothing on the machine can be found by accident.
extension ProcessTransportTests {
    /// A program name nobody has.
    static let noSuchProgram = "localagent-no-such-program-7f3a"
    /// The name the fixture server is installed under.
    static let fixtureProgram = "localagent-fixture-7f3a"

    /// Writes a profile that points `PATH` at an empty folder, after `more`.
    func pathIsEmpty(also more: String = "") throws {
        try FileManager.default.createDirectory(atPath: home.root + "/empty", withIntermediateDirectories: true)
        try home.write("zsh/.zprofile", more + "PATH='\(home.root)/empty'\n")
    }

    /// The shell's complaint about a command, as it reaches the kept error output. The
    /// number is the line of the launch script that names the program.
    static func complaint(_ text: String, _ command: String) -> String {
        "zsh:3: \(text): \(command)\n"
    }

    /// Starts `command` and waits for its process to end by itself.
    func ended(
        _ command: String,
        _ arguments: [String] = []
    ) async throws -> (output: String, ending: ProcessTransport.Ending?) {
        let server = MCPServerConfiguration(name: "Command", command: command, arguments: arguments)
        let transport = try #require(try launcher().launch(server) as? ProcessTransport)
        for await _ in transport.events {}
        await transport.close()
        return (transport.errorOutput, transport.ending)
    }

    /// Puts the fixture server in the temporary home as a program of its own. It sets its
    /// own `PATH`, for the system's tools the fixture uses, so it runs under any.
    func installFixture(as path: String = "bin/localagent-fixture-7f3a") throws {
        try home.write(
            path,
            "#!/bin/sh\nPATH=/usr/bin:/bin\nexport PATH\nexec /bin/sh '\(Self.fixture)' \"$@\"\n",
            executable: true
        )
    }

    /// Starts `command` as a legacy fixture server and returns the arguments it was given.
    func argumentsReceived(by command: String, _ arguments: [String]) async throws -> String {
        let manager = manager()
        let server = MCPServerConfiguration(name: "Program", command: command, arguments: ["legacy"] + arguments)
        await manager.setConfigurations([server])
        let status = await manager.start(server.id)
        let diagnostics = await manager.errorOutput(of: server.id)
        #expect(status.isRunning, "\(status) \(diagnostics)")
        let result = try await manager.callTool(serverID: server.id, name: "arguments", arguments: [:])
        await manager.stopAll()
        return result.text
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: home.root + "/" + path)
    }

    // MARK: What is not a program

    @Test("A shell builtin is not a program: its arguments are not run as shell syntax")
    func builtinsAreNotRun() async throws {
        try pathIsEmpty()
        try home.write("sourced.zsh", ": > marker-source\n")
        let attempts: [(command: String, arguments: [String])] = [
            ("eval", [": > marker-eval"]),
            ("source", [home.root + "/sourced.zsh"]),
            ("builtin", ["eval", ": > marker-builtin"]),
            ("exec", ["/bin/sh", "-c", ": > marker-exec"]),
            ("print", ["-r", "printed"]),
        ]
        for attempt in attempts {
            let (output, ending) = try await ended(attempt.command, attempt.arguments)
            #expect(output == Self.complaint("command not found", attempt.command))
            #expect(ending == .exited(status: 127))
        }
        // No marker was made: nothing but what the test put there is in the home folder.
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: home.root).sorted() == [
                "bin", "empty", "sourced.zsh", "zsh",
            ]
        )
    }

    @Test(
        "A command that looks like an option is not taken as one by the shell",
        arguments: ["-c", "-a", "-l", "-p", "-v", "-V", "--", "-"]
    )
    func optionsAreNotTaken(option: String) async throws {
        // As an option of `exec`, `-c` would start the program with an empty environment,
        // and `-a` under another name; as one of `command`, `-v` would only look it up.
        try pathIsEmpty()
        let (output, ending) = try await ended(option, ["/bin/sh", "-c", ": > marker-option"])
        #expect(output == Self.complaint("command not found", option))
        #expect(ending == .exited(status: 127))
        #expect(!exists("marker-option"))
    }

    @Test("A function the profile defines under the command's name is not run; the program on PATH is")
    func functionOfTheSameName() async throws {
        // PATH is the home folder's `bin` alone, which is empty to begin with.
        try home.write(
            "zsh/.zprofile",
            "PATH='\(home.binFolder)'\n\(Self.fixtureProgram)() { : > \"$HOME/marker-function\" }\n"
        )
        // Only the function exists: a lazy loader, as some version managers install.
        let (output, ending) = try await ended(Self.fixtureProgram, ["legacy"])
        #expect(output == Self.complaint("command not found", Self.fixtureProgram))
        #expect(ending == .exited(status: 127))

        // With the program on PATH as well, it is the program that runs.
        try installFixture()
        #expect(try await argumentsReceived(by: Self.fixtureProgram, ["one"]) == "[one]")
        #expect(!exists("marker-function"))
    }

    @Test("A profile that changes the shell's options does not make builtins runnable")
    func profileOptions() async throws {
        try pathIsEmpty(also: "setopt posixbuiltins shwordsplit ksharrays\n")
        let (output, ending) = try await ended("eval", [": > marker-eval"])
        #expect(output == Self.complaint("command not found", "eval"))
        #expect(ending == .exited(status: 127))
        #expect(!exists("marker-eval"))

        try installFixture()
        #expect(try await argumentsReceived(by: "bin/" + Self.fixtureProgram, ["two words", ""]) == "[two words][]")
    }

    // MARK: What is a program

    @Test(
        "A program is found by a full path, by a path relative to the home folder, and through a path with spaces",
        arguments: [
            "bin/localagent-fixture-7f3a", "./bin/localagent-fixture-7f3a", "FULL/bin/localagent-fixture-7f3a",
            "FULL/a folder/fixture mcp",
        ]
    )
    func paths(command: String) async throws {
        try installFixture()
        try FileManager.default.createDirectory(atPath: home.root + "/a folder", withIntermediateDirectories: true)
        try installFixture(as: "a folder/fixture mcp")
        let command = command.replacingOccurrences(of: "FULL", with: home.root)
        let arguments = ["two words", #"it's "quoted""#, "$HOME", "; echo injected", "-c", "--", ""]
        #expect(
            try await argumentsReceived(by: command, arguments)
                == #"[two words][it's "quoted"][$HOME][; echo injected][-c][--][]"#
        )
    }

    // MARK: What the shell says when there is no such program

    @Test("A name that is not on PATH is 'command not found'; so is a whole command line typed as the command")
    func notOnPath() async throws {
        try pathIsEmpty()
        try installFixture()
        // The fixture is in the home folder's `bin`, which is not on PATH here.
        for command in [Self.noSuchProgram, Self.fixtureProgram, Self.fixtureProgram + " legacy"] {
            let (output, ending) = try await ended(command, ["legacy"])
            #expect(output == Self.complaint("command not found", command))
            #expect(ending == .exited(status: 127))
        }
    }

    @Test("A path to nothing is 'no such file or directory', and `~` is not expanded")
    func noSuchFile() async throws {
        try pathIsEmpty()
        try installFixture()
        let commands = [
            home.root + "/bin/missing", "bin/missing", "/nonexistent/folder/server", "~/bin/" + Self.fixtureProgram,
            // A command line with a path in it, typed as the command.
            "bin/\(Self.fixtureProgram) legacy",
        ]
        for command in commands {
            let (output, ending) = try await ended(command, ["legacy"])
            #expect(output == Self.complaint("no such file or directory", command))
            #expect(ending == .exited(status: 127))
        }
    }

    @Test("A file that may not be run, a folder, and an empty command are 'permission denied'")
    func notExecutable() async throws {
        try pathIsEmpty()
        try home.write("bin/plain", "#!/bin/sh\nexit 0\n")
        for command in [home.root + "/bin/plain", "bin/plain", home.binFolder, ""] {
            let (output, ending) = try await ended(command, ["legacy"])
            #expect(output == Self.complaint("permission denied", command))
            #expect(ending == .exited(status: 126))
        }
    }
}
