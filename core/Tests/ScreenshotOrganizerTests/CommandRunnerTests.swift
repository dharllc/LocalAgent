import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("Running a program and waiting for it")
struct CommandRunnerTests {
    let runner = CommandRunner.system

    @Test("A program's output and its exit status are returned")
    func echo() {
        #expect(
            runner.run("/bin/echo", ["hello", "there"]) == CommandRunner.Result(status: 0, output: "hello there\n")
        )
    }

    @Test("A status other than zero is returned as it is")
    func failure() {
        #expect(runner.run("/usr/bin/false", []) == CommandRunner.Result(status: 1, output: ""))
        #expect(runner.run("/bin/sh", ["-c", "exit 37"]).status == 37)
    }

    @Test("What a program writes as an error is part of its output")
    func errorOutput() {
        let result = runner.run("/bin/sh", ["-c", "echo out; echo problem >&2; exit 3"])
        #expect(result.status == 3)
        #expect(result.output == "out\nproblem\n")
    }

    @Test("A program that cannot be started is a failure that says why")
    func missing() {
        let result = runner.run("/nonexistent/localagent-test-program", [])
        #expect(result.status == -1)
        #expect(result.output == "No such file or directory")
    }

    @Test("A program ended by a signal is a failure")
    func signalled() {
        #expect(runner.run("/bin/sh", ["-c", "kill -9 $$"]).status == -1)
    }

    @Test("Arguments are passed as they are, with no shell between")
    func noShell() {
        #expect(
            runner.run("/bin/echo", ["$HOME; rm -rf *", "a b"]).output
                == "$HOME; rm -rf *  a b\n".replacing("  ", with: " ")
        )
    }

    @Test("A program's input is closed, so one that reads it does not wait")
    func inputClosed() {
        #expect(runner.run("/bin/cat", []) == CommandRunner.Result(status: 0, output: ""))
    }

    @Test("No more of a program's output is kept than the limit")
    func outputLimit() {
        let result = runner.run("/bin/sh", ["-c", "head -c 3000000 /dev/zero | tr '\\0' 'a'"])
        #expect(result.status == 0)
        #expect(result.output.utf8.count >= CommandRunner.maxOutputBytes)
        #expect(result.output.utf8.count < CommandRunner.maxOutputBytes + 65_536)
    }

    @Test("A runner of a test's own answers what it is told to")
    func scripted() {
        let log = CommandLog()
        log.answer("print", status: 113, output: "Could not find service")
        #expect(log.runner.run("/bin/launchctl", ["print", "gui/501/x"]).status == 113)
        #expect(
            log.runner.run("/bin/launchctl", ["bootout", "gui/501/x"]) == CommandRunner.Result(status: 0, output: "")
        )
        #expect(log.subcommands == ["print", "bootout"])
    }
}
