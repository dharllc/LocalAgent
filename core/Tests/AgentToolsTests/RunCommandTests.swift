import AppCore
import Foundation
import Testing

@testable import AgentTools

/// Every command here is harmless and quick: `echo`, `printf`, `pwd`, `cat`, `sleep`,
/// `false`, and a shell signalling itself. They run with `sh` and a fixed environment in a
/// temporary folder. Where a test needs a command to be running, it waits for a sign from
/// the command, not for a length of time.
@Suite("run_command")
struct RunCommandTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
    }

    /// A session whose working folder is set to always allow, so that commands run unasked.
    func session(
        limits: ToolLimits = ToolLimits(),
        shell: CommandShell = .test,
        clock: any Clock<Duration> = TestClock()
    ) throws -> ToolSession {
        try ToolSession.make(
            in: sandbox,
            store: SpyStore(modes: [sandbox.work: .alwaysAllow]),
            limits: limits,
            shell: shell,
            clock: clock
        )
    }

    /// The process id a command wrote to a file in the working folder, once it is there.
    func processID(in file: String) async throws -> pid_t {
        let sandbox = sandbox
        try await waitUntil { sandbox.read(file)?.hasSuffix("\n") == true }
        return try #require(pid_t(sandbox.read(file)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""))
    }

    // MARK: Running

    @Test("Runs a command and returns its exit status and output")
    func runsACommand() async throws {
        let result = try await session().run("run_command", ["command": "echo hello"])
        #expect(
            result.untimed == ToolResult(callID: "call-1", toolName: "run_command", content: "Exit status: 0\nhello\n")
        )
    }

    @Test("Both output streams arrive together, in the order they were written")
    func combinesOutput() async throws {
        let result = try await session().run("run_command", ["command": "echo out; echo err 1>&2; echo again"])
        #expect(result.content == "Exit status: 0\nout\nerr\nagain\n")
    }

    @Test("A non-zero exit status is reported and marks the result as an error")
    func reportsExitStatus() async throws {
        let session = try session()
        let failed = await session.run("run_command", ["command": "false"])
        #expect(failed.content == "Exit status: 1\n(no output)")
        #expect(failed.isError)
        #expect(failed.wasDenied == false)

        let three = await session.run("run_command", ["command": "echo bye; exit 3"])
        #expect(three.content == "Exit status: 3\nbye\n")
        #expect(three.isError)
    }

    @Test("The working folder is the current directory")
    func workingDirectory() async throws {
        let result = try await session().run("run_command", ["command": "pwd; echo \"$PWD\""])
        #expect(result.content == "Exit status: 0\n\(sandbox.work)\n\(sandbox.work)\n")
    }

    @Test("The command gets no input: reading gives end of file at once")
    func noInput() async throws {
        let session = try session()
        let cat = await session.run("run_command", ["command": "cat; echo \"end:$?\""])
        #expect(cat.content == "Exit status: 0\nend:0\n")
        let read = await session.run("run_command", ["command": "read line; echo \"got:[$line]\""])
        #expect(read.content == "Exit status: 0\ngot:[]\n")
    }

    @Test("The environment is the shell configuration's, and nothing else")
    func environment() async throws {
        let shell = CommandShell(
            executable: "/bin/sh",
            arguments: ["-c"],
            environment: ["PATH": "/usr/bin:/bin", "MARKER": "set"]
        )
        let result = try await session(shell: shell).run(
            "run_command",
            ["command": "echo \"$MARKER-${HOME:-none}-${USER:-none}\""]
        )
        #expect(result.content == "Exit status: 0\nset-none-none\n")
    }

    @Test("The command inherits none of the app's open files")
    func doesNotInheritOpenFiles() async throws {
        try sandbox.write("held.txt", "x")
        // Opened without close-on-exec, so that an ordinary spawn would hand it down.
        let descriptor = open(sandbox.work + "/held.txt", O_RDONLY)
        try #require(descriptor > 2)
        defer { close(descriptor) }
        // In the shell, /dev/fd/N exists exactly when the shell itself has descriptor N open.
        let check = "if [ -e /dev/fd/\(descriptor) ]; then echo inherited; else echo closed; fi"
        let result = try await session().run("run_command", ["command": .string(check)])
        #expect(result.content == "Exit status: 0\nclosed\n")
    }

    @Test("The app's shell is a login zsh with a quiet environment")
    func loginShell() async throws {
        // A home folder inside the sandbox, so that no file of the real one is read.
        let shell = CommandShell.login(inheriting: [
            "HOME": sandbox.root, "ZDOTDIR": sandbox.root, "TERM": "xterm-256color",
        ])
        #expect(shell.executable == "/bin/zsh")
        #expect(shell.arguments == ["-l", "-c"])
        #expect(shell.environment["TERM"] == "dumb")
        #expect(shell.environment["HOME"] == sandbox.root)

        let command =
            "[[ -o login ]] && echo \"login $ZSH_NAME $TERM $NO_COLOR $PAGER $GIT_PAGER $GIT_TERMINAL_PROMPT\""
        let result = try await session(shell: shell).run("run_command", ["command": .string(command)])
        #expect(result.content == "Exit status: 0\nlogin zsh dumb 1 cat cat 0\n")

        // By default it starts from the app's own environment.
        let inherited = CommandShell.login()
        #expect(inherited.environment["PATH"] == ProcessInfo.processInfo.environment["PATH"])
        #expect(inherited.environment["NO_COLOR"] == "1")
    }

    // MARK: Output

    @Test("Long output keeps its beginning and its end and says how much is missing")
    func outputLimit() async throws {
        var limits = ToolLimits()
        limits.commandMaxOutputBytes = 40
        let result = try await session(limits: limits).run("run_command", ["command": "printf 'HEAD-%0100d-TAIL' 0"])
        #expect(
            result.content
                == "Exit status: 0\nHEAD-00000\n[... 70 bytes of output left out ...]\n"
                + String(repeating: "0", count: 25) + "-TAIL"
        )
    }

    @Test("A flood of output is read to the end without filling memory or stalling the command")
    func largeOutput() async throws {
        let flood = "i=0; while [ $i -lt 100 ]; do printf '%05000d' 0; i=$((i+1)); done; echo; echo done"
        let result = try await session().run("run_command", ["command": .string(flood)])
        #expect(result.content.hasPrefix("Exit status: 0\n0000"))
        #expect(result.content.contains("\n[... 484006 bytes of output left out ...]\n"))
        #expect(result.content.hasSuffix("0000\ndone\n"))
        #expect(result.content.utf8.count < 17_000)
    }

    @Test("Output that is not text does not break the result")
    func nonTextOutput() async throws {
        let result = try await session().run("run_command", ["command": "printf '\\377\\376ok'"])
        #expect(result.content == "Exit status: 0\n\u{FFFD}\u{FFFD}ok")
    }

    @Test("A command that closes its output and carries on is still waited for")
    func closesOutputEarly() async throws {
        let result = try await session().run(
            "run_command",
            ["command": "echo before; exec 1>&- 2>&-; sleep 0.2; exit 4"]
        )
        #expect(result.content == "Exit status: 4\nbefore\n")
    }

    @Test("A process left in the background does not keep the command from returning")
    func backgroundProcess() async throws {
        let session = try session()
        let result = await session.run("run_command", ["command": "sleep 300 & echo $! > child.txt; echo started"])
        #expect(result.content == "Exit status: 0\nstarted\n")
        // The command has returned and what it left behind is still running: it was not
        // waited for. The app leaves such a process alone; the test does not leave it behind.
        let child = try await processID(in: "child.txt")
        defer { kill(child, SIGKILL) }
        #expect(processExists(child))
    }

    // MARK: Ending

    @Test("A command ended by a signal says which")
    func signalled() async throws {
        let session = try session()
        let terminated = await session.run("run_command", ["command": "echo first; kill -TERM $$"])
        #expect(terminated.content == "The command was ended by signal 15.\nfirst\n")
        #expect(terminated.isError)
        // Killed, but not by the app: it is not mistaken for a timeout or a stop.
        let killed = await session.run("run_command", ["command": "kill -KILL $$"])
        #expect(killed.content == "The command was ended by signal 9.\n(no output)")
    }

    @Test("A command still running at its time limit is stopped and says so")
    func timesOut() async throws {
        // On this clock every time limit is over as soon as it starts.
        let session = try session(clock: TestClock(sleep: .returnsAtOnce))
        let result = await session.run("run_command", ["command": "sleep 30"])
        #expect(
            result.content
                == "The command did not finish within 120 seconds and was stopped. Its output up to then:\n(no output)"
        )
        #expect(result.isError)
        #expect(result.wasDenied == false)

        let shorter = await session.run("run_command", ["command": "sleep 30", "timeout_seconds": 5])
        #expect(shorter.content.hasPrefix("The command did not finish within 5 seconds and was stopped."))
    }

    @Test("At the time limit, everything the command started is killed with it")
    func timeoutKillsTheProcessGroup() async throws {
        let clock = TestClock(sleep: .endsWhenReleased)
        let session = try session(clock: clock)
        async let pending = session.run(
            "run_command",
            ["command": "echo started; sleep 300 & echo $! > child.txt; echo $$ > shell.txt; wait"]
        )

        let child = try await processID(in: "child.txt")
        let shell = try await processID(in: "shell.txt")
        #expect(processExists(child))
        clock.release()

        let result = await pending
        #expect(
            result.content
                == "The command did not finish within 120 seconds and was stopped. Its output up to then:\nstarted\n"
        )
        try await waitUntil { !processExists(child) && !processExists(shell) }
    }

    @Test("Stop kills a running command, and everything it started, at once")
    func stopKillsTheProcessGroup() async throws {
        let session = try session()
        async let pending = session.run(
            "run_command",
            ["command": "echo started; sleep 300 & echo $! > child.txt; echo $$ > shell.txt; wait"]
        )

        let child = try await processID(in: "child.txt")
        let shell = try await processID(in: "shell.txt")
        session.cancel()

        let result = await pending
        #expect(result.content == "Stopped by the user before it finished. Its output up to then:\nstarted\n")
        #expect(result.isError)
        try await waitUntil { !processExists(child) && !processExists(shell) }

        // The session goes on working afterwards.
        #expect(await session.run("run_command", ["command": "echo next"]).content == "Exit status: 0\nnext\n")
    }

    @Test("Cancelling the task that runs the call kills the command too")
    func taskCancellationKillsTheCommand() async throws {
        let session = try session()
        let task = Task { await session.run("run_command", ["command": "echo $$ > shell.txt; sleep 300"]) }
        // Also when the test gives up before it gets there, so the command is never left running.
        defer { task.cancel() }
        let shell = try await processID(in: "shell.txt")
        task.cancel()

        let result = await task.value
        #expect(result.content.hasPrefix("Stopped by the user before it finished."))
        try await waitUntil { !processExists(shell) }
    }

    @Test("A process that joined the command's group while it was being stopped is killed too")
    func stopKillsWhatTheSignalMissed() async throws {
        let process = try SpawnedProcess(
            shell: .test,
            command: "echo $$ > shell.txt; sleep 300",
            directory: sandbox.work
        )
        let shell = try await processID(in: "shell.txt")
        process.terminate(.cancelled)
        // One signal to a process group misses a process that was being created at that
        // moment: it becomes a member just afterwards, with nobody left to stop it. A
        // process started into the group now, after the signal, stands in for it.
        let late = try startSleeper(inGroup: shell)

        let outcome = await process.outcome(maxOutputBytes: 100)

        // Once the command is reported as stopped, nothing of its group is running.
        var status: Int32 = 0
        let wasKilled = waitpid(late, &status, WNOHANG) == late
        if !wasKilled {
            kill(late, SIGKILL)
            waitpid(late, &status, 0)
        }
        #expect(outcome.ending == .cancelled)
        #expect(wasKilled)
        #expect(status & 0x7F == SIGKILL)
    }

    @Test("A call made by a task that is already cancelled starts nothing")
    func cancelledBeforeStarting() async throws {
        let session = try session()
        let task = Task {
            try? await Task.sleep(for: .seconds(86_400))
            return await session.run("run_command", ["command": "echo ran > ran.txt"])
        }
        task.cancel()
        let result = await task.value
        #expect(result.content == "Stopped by the user before it finished.")
        #expect(result.isError)
        #expect(!sandbox.exists("ran.txt"))
    }

    @Test("A command that has ended is not signalled afterwards")
    func terminateAfterTheEnd() async throws {
        let process = try SpawnedProcess(shell: .test, command: "echo done", directory: sandbox.work)
        let outcome = await process.outcome(maxOutputBytes: 100)
        #expect(outcome == CommandOutcome(ending: .exited(status: 0), output: "done\n"))
        // Its process id may belong to something else by now. This must do nothing.
        process.terminate(.cancelled)
        process.terminate(.timedOut)
    }

    // MARK: Not starting

    @Test("A command that cannot be started is an error")
    func cannotStart() async throws {
        let noShell = CommandShell(executable: sandbox.root + "/no-such-shell", arguments: ["-c"], environment: [:])
        let result = try await session(shell: noShell).run("run_command", ["command": "echo hello"])
        #expect(result.isError)
        #expect(result.content == "Could not start the command: No such file or directory.")

        // The working folder was removed after the session began: the call is refused
        // before a command is even prepared (`WorkingFolderInPlaceTests`).
        let session = try session()
        try FileManager.default.removeItem(atPath: sandbox.work)
        let gone = await session.run("run_command", ["command": "echo hello"])
        #expect(gone.isError)
        #expect(gone.content == WorkingFolder.notInPlaceMessage)
    }

    @Test("Denied: the command does not run")
    func denied() async throws {
        let prompter = Prompter(.deny)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        let result = await session.run("run_command", ["command": "echo ran > ran.txt", "timeout_seconds": 30])
        #expect(result.wasDenied)
        #expect(result.isError)
        #expect(!sandbox.exists("ran.txt"))
        // The user was shown the exact command and its time limit.
        #expect(prompter.requests.map(\.action) == [.runCommand(command: "echo ran > ran.txt", timeLimitSeconds: 30)])
        #expect(prompter.requests.first?.toolName == "run_command")
    }

    @Test("The command is not confined to the working folder, which is why it is always gated")
    func notConfined() async throws {
        // Stated plainly in the spec. Shown here on the sandbox's own neighbouring folder.
        let result = try await session().run("run_command", ["command": "echo reached > ../outside/from-command.txt"])
        #expect(result.isError == false)
        #expect(sandbox.read("from-command.txt", in: sandbox.outside) == "reached\n")
    }

    // MARK: Parts

    @Test("Each way a command can end is reported in words")
    func reports() {
        let call = ToolCall(id: "c", name: "run_command")
        let command = PreparedCommand(command: "x", timeLimitSeconds: 7)
        func report(_ ending: CommandOutcome.Ending, _ output: String) -> ToolResult {
            ToolSession.report(CommandOutcome(ending: ending, output: output), of: command, for: call)
        }
        #expect(
            report(.exited(status: 0), "ok\n")
                == ToolResult(callID: "c", toolName: "run_command", content: "Exit status: 0\nok\n")
        )
        #expect(report(.exited(status: 2), "").content == "Exit status: 2\n(no output)")
        #expect(report(.exited(status: 2), "").isError)
        #expect(report(.signalled(11), "").content == "The command was ended by signal 11.\n(no output)")
        #expect(
            report(.timedOut, "partial").content
                == "The command did not finish within 7 seconds and was stopped. Its output up to then:\npartial"
        )
        #expect(
            report(.cancelled, "").content
                == "Stopped by the user before it finished. Its output up to then:\n(no output)"
        )
        #expect(report(.cancelled, "").isError)
    }

    @Test("The output buffer keeps the first quarter and the last three quarters of its limit")
    func outputBuffer() {
        var buffer = OutputBuffer(limit: 8)
        #expect(buffer.text == "")
        buffer.append(Array("a".utf8)[...])
        buffer.append(Array("bcd".utf8)[...])
        #expect(buffer.text == "abcd")
        buffer.append(Array("efgh".utf8)[...])
        #expect(buffer.text == "abcdefgh")
        buffer.append(Array("ijkl".utf8)[...])
        #expect(buffer.text == "ab\n[... 4 bytes of output left out ...]\nghijkl")
        buffer.append(Array("0123456789".utf8)[...])
        #expect(buffer.text == "ab\n[... 14 bytes of output left out ...]\n456789")
    }
}
