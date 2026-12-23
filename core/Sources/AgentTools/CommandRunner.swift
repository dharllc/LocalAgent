import Foundation
import Synchronization

/// The shell `run_command` starts, and the environment it starts it with.
public struct CommandShell: Hashable, Sendable {
    /// Full path of the shell.
    public var executable: String
    /// Arguments before the command text, which is passed as one last argument.
    public var arguments: [String]
    /// The complete environment of the command. `PWD` is set to the working folder.
    public var environment: [String: String]

    public init(executable: String, arguments: [String], environment: [String: String]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }

    /// What the app uses: `/bin/zsh -l -c <command>`.
    ///
    /// zsh is the shell macOS gives every user, so the model can be told which syntax it
    /// is writing. It runs as a login shell so that it reads the user's `~/.zprofile`,
    /// which is where a `PATH` with Homebrew and other tools usually comes from; an app
    /// opened from the Finder has only the system's default `PATH`. It is not interactive,
    /// so `~/.zshrc` is not read.
    ///
    /// The environment is the app's own, with a few values set so that tools write plain
    /// text and never wait for a person: no colours, no pager, no password prompt.
    public static func login(
        inheriting environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CommandShell {
        CommandShell(
            executable: "/bin/zsh",
            arguments: ["-l", "-c"],
            environment: environment.merging(quietEnvironment) { _, quiet in quiet }
        )
    }

    /// Set over the inherited environment by ``login(inheriting:)``.
    public static let quietEnvironment = [
        "TERM": "dumb",
        "NO_COLOR": "1",
        "PAGER": "cat",
        "GIT_PAGER": "cat",
        "GIT_TERMINAL_PROMPT": "0",
    ]
}

/// A `run_command` call, ready to go through the gate.
struct PreparedCommand: GatedAction, Hashable {
    /// The command line exactly as the model wrote it. This is what the user is shown and
    /// what the shell is given.
    let command: String
    let timeLimitSeconds: Int

    var permissionAction: PermissionAction {
        .runCommand(command: command, timeLimitSeconds: timeLimitSeconds)
    }
}

/// How a command ended, and what it wrote.
struct CommandOutcome: Hashable, Sendable {
    enum Ending: Hashable, Sendable {
        case exited(status: Int32)
        /// Ended by a signal that did not come from the app.
        case signalled(Int32)
        /// Still running at its time limit, and killed.
        case timedOut
        /// Still running when the user pressed Stop, and killed.
        case cancelled
    }

    let ending: Ending
    /// Everything written to standard output and standard error, in the order it arrived.
    let output: String
}

enum CommandRunner {
    /// Runs a command the gate allowed, with the working folder as its current directory,
    /// and waits for it to end, be stopped, or run out of time.
    ///
    /// **The command is not confined.** It can read, change and delete anything the user
    /// can, in or out of the working folder. That is why it cannot be started without an
    /// authorization.
    static func run(
        _ authorization: Authorization<PreparedCommand>,
        in folder: WorkingFolder,
        shell: CommandShell,
        limits: ToolLimits,
        clock: SessionClock
    ) async throws(ToolFailure) -> CommandOutcome {
        let command = authorization.action
        let process = try SpawnedProcess(shell: shell, command: command.command, directory: folder.path)
        return await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    // The sleep throws when the command ends first and the group is cancelled.
                    guard (try? await clock.sleep(.seconds(command.timeLimitSeconds))) != nil else { return }
                    process.terminate(.timedOut)
                }
                let outcome = await process.outcome(maxOutputBytes: limits.commandMaxOutputBytes)
                group.cancelAll()
                return outcome
            }
        } onCancel: {
            process.terminate(.cancelled)
        }
    }
}

/// A running command: a shell in a process group of its own, with one pipe carrying both
/// of its output streams and no input.
final class SpawnedProcess: Sendable {
    enum Termination: Sendable {
        case timedOut
        case cancelled
    }

    private struct State {
        /// Set once the child has been waited for. After that its process id may belong to
        /// some other process, so it must not be signalled.
        var isReaped = false
        var termination: Termination?
    }

    private let identifier: pid_t
    private let outputDescriptor: Int32
    private let state = Mutex(State())

    init(shell: CommandShell, command: String, directory: String) throws(ToolFailure) {
        // If the pipe cannot be made the descriptors stay invalid and the spawn below fails.
        var pipeDescriptors: [Int32] = [-1, -1]
        pipe(&pipeDescriptors)
        let (readEnd, writeEnd) = (pipeDescriptors[0], pipeDescriptors[1])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // No input: reading from descriptor 0 gives end of file at once.
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        // Descriptors 1 and 2, the two output streams, both go to the pipe.
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        posix_spawn_file_actions_addchdir(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A process group of its own, so the command and everything it starts can be
        // killed together and nothing else is.
        posix_spawnattr_setpgroup(&attributes, 0)
        // The app's signal handling is not inherited.
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        // Close-on-exec by default: the command inherits none of the app's open files
        // (the database among them), only the three descriptors set up above.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var environment = shell.environment
        environment["PWD"] = directory
        let arguments = ([shell.executable] + shell.arguments + [command]).map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }

        var child: pid_t = 0
        let failure = posix_spawn(&child, shell.executable, &actions, &attributes, arguments, variables)
        close(writeEnd)
        guard failure == 0 else {
            close(readEnd)
            throw ToolFailure("Could not start the command: \(String(cString: strerror(failure))).")
        }
        identifier = child
        outputDescriptor = readEnd
    }

    /// Kills the command and everything in its process group, at once. There is no polite
    /// request first: Stop means stop. Does nothing if the command has already ended, or
    /// has already been killed.
    func terminate(_ reason: Termination) {
        state.withLock { state in
            guard !state.isReaped, state.termination == nil else { return }
            state.termination = reason
            kill(-identifier, SIGKILL)
        }
    }

    /// Waits for the command to end and returns what it wrote. Call once.
    func outcome(maxOutputBytes: Int) async -> CommandOutcome {
        await withCheckedContinuation { continuation in
            // Its own thread, because it blocks until the command ends.
            Thread.detachNewThread {
                continuation.resume(returning: self.waitForOutcome(maxOutputBytes: maxOutputBytes))
            }
        }
    }

    private func waitForOutcome(maxOutputBytes: Int) -> CommandOutcome {
        var output = OutputBuffer(limit: maxOutputBytes)
        let status = collect(into: &output)
        close(outputDescriptor)

        let signal = status & 0x7F
        let termination = state.withLock { $0.termination }
        let ending: CommandOutcome.Ending
        if signal == SIGKILL, let termination {
            ending = termination == .timedOut ? .timedOut : .cancelled
        } else if signal == 0 {
            ending = .exited(status: (status >> 8) & 0xFF)
        } else {
            ending = .signalled(signal)
        }
        return CommandOutcome(ending: ending, output: output.text)
    }

    /// Reads the command's output until the command has ended.
    ///
    /// - Returns: The status `waitpid` reports.
    private func collect(into output: inout OutputBuffer) -> Int32 {
        var chunk = [UInt8](repeating: 0, count: Self.chunkBytes)
        var isAtEnd = false
        var status: Int32 = 0
        repeat {
            if isAtEnd {
                // The command closed its output and is still running. Wait for it to end,
                // without collecting it, so the collecting stays under the lock below.
                var information = siginfo_t()
                waitid(P_PID, id_t(identifier), &information, WEXITED | WNOWAIT)
            } else {
                isAtEnd = readOutput(waiting: Self.pollMilliseconds, into: &output, using: &chunk)
            }
        } while !reapIfEnded(into: &status)
        // The command has ended. Take what it wrote last, if it is already there. A
        // process it left in the background may hold the output open and go on writing;
        // that is not waited for.
        if !isAtEnd { _ = readOutput(waiting: 0, into: &output, using: &chunk) }
        return status
    }

    /// How long one wait for output lasts before checking whether the command has ended
    /// while something else still holds its output open.
    private static let pollMilliseconds: Int32 = 50

    /// As much as a pipe holds on macOS, so one read takes everything that is waiting.
    private static let chunkBytes = 65_536

    /// Waits up to `milliseconds` for output, and takes what is there.
    ///
    /// The read is only made when there is something to read or the output has been
    /// closed, so it never blocks, even while a background process keeps the pipe open.
    ///
    /// - Returns: `true` at the end of the output: every writer has closed it. A read that
    ///   fails counts as the end too; the command is then simply waited for.
    private func readOutput(
        waiting milliseconds: Int32,
        into output: inout OutputBuffer,
        using chunk: inout [UInt8]
    ) -> Bool {
        var descriptor = pollfd(fd: outputDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, milliseconds) > 0 else { return false }
        let count = read(outputDescriptor, &chunk, chunk.count)
        output.append(chunk.prefix(max(count, 0)))
        return count <= 0
    }

    /// Collects the command's exit status if it has ended.
    ///
    /// - Returns: Whether it has ended.
    private func reapIfEnded(into status: inout Int32) -> Bool {
        state.withLock { state in
            // Looked at without collecting it, so that its identifier, which is also its
            // group's, still belongs to it while the group is signalled below.
            var information = siginfo_t()
            let hasEnded =
                waitid(P_PID, id_t(identifier), &information, WEXITED | WNOHANG | WNOWAIT) == 0
                && information.si_pid == identifier
            guard hasEnded else { return false }
            if state.termination != nil { Self.killRemaining(inGroup: identifier) }
            waitpid(identifier, &status, 0)
            state.isReaped = true
            return true
        }
    }

    /// Kills what is left of the group of a command that was stopped.
    ///
    /// One signal to a process group reaches the processes that are in it at that moment.
    /// A process that one of them was creating just then joins the group afterwards and
    /// is missed: its parent is killed and it runs on, with nothing left to stop it. A
    /// command that starts processes all the time, as a build does, is likely to be doing
    /// so when Stop is pressed. So the signal is repeated until no process is left to take
    /// it, which also covers whatever the missed ones started in the meantime. Processes
    /// that have ended and not been collected, the command itself among them, do not count.
    ///
    /// The repetition is bounded so that a process the system cannot kill does not keep
    /// the command from being reported as stopped.
    private static func killRemaining(inGroup group: pid_t) {
        var signals = 0
        while signals < 2_000, kill(-group, SIGKILL) == 0 {
            signals += 1
            usleep(1_000)
        }
    }
}

/// The output of a command, bounded: the beginning and the end are kept and the middle is
/// counted. The end is where a failing build or test run says what went wrong.
struct OutputBuffer {
    private let headLimit: Int
    private let tailLimit: Int
    private var head: [UInt8] = []
    private var tail: [UInt8] = []
    private var total = 0

    init(limit: Int) {
        headLimit = limit / 4
        tailLimit = limit - headLimit
    }

    mutating func append(_ bytes: ArraySlice<UInt8>) {
        total += bytes.count
        let room = headLimit - head.count
        head.append(contentsOf: bytes.prefix(room))
        tail.append(contentsOf: bytes.dropFirst(room))
        if tail.count > tailLimit { tail.removeFirst(tail.count - tailLimit) }
    }

    /// Bytes that are not UTF-8 become replacement characters.
    var text: String {
        let omitted = total - head.count - tail.count
        guard omitted > 0 else { return String(decoding: head + tail, as: UTF8.self) }
        return String(decoding: head, as: UTF8.self)
            + "\n[... \(omitted) bytes of output left out ...]\n"
            + String(decoding: tail, as: UTF8.self)
    }
}
