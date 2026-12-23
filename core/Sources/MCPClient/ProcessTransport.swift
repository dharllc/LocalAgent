import AppCore
import Darwin
import Foundation
import Synchronization

/// Starts MCP servers as child processes of the app.
///
/// The server is started through the user's login shell, `/bin/zsh -l -c …`, so that it
/// sees the `PATH` the user's `~/.zprofile` sets up. That is where `npx`, `uvx` and
/// Homebrew's tools are found; an app opened from the Finder has only the system's
/// default `PATH`. The shell is not interactive, so `~/.zshrc` is not read.
///
/// The command and its arguments are never pasted into shell syntax. They are handed to
/// the shell as positional parameters and the shell replaces itself with the program
/// (``script(limits:)``), so each reaches the program exactly as configured. The command
/// names a program: a file on the shell's `PATH`, or a path. A shell builtin, an option of
/// `exec`, or a function the profile defines is not one, and is not run.
public struct ProcessLauncher: MCPServerLaunching {
    /// Full path of the shell.
    public var shellExecutable: String
    /// The environment the server starts with, before the configuration's own values.
    public var inheritedEnvironment: [String: String]
    /// The server's working directory.
    public var directory: String
    public var limits: MCPLimits
    public var clock: MCPClock

    /// What the app uses: zsh, the app's own environment, the user's home folder.
    public init(
        shellExecutable: String = "/bin/zsh",
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        directory: String = NSHomeDirectory(),
        limits: MCPLimits = MCPLimits(),
        clock: MCPClock = .continuous
    ) {
        self.shellExecutable = shellExecutable
        self.inheritedEnvironment = inheritedEnvironment
        self.directory = directory
        self.limits = limits
        self.clock = clock
    }

    /// What the shell is told to run, once it has read the user's profile. Three lines.
    ///
    /// 1. `emulate -R zsh` puts the shell's options back to zsh's own, whatever the profile
    ///    set. One of them (`POSIX_BUILTINS`) would make the last line run builtins.
    ///
    /// 2. The watcher. Descriptor 5 is the reading end of a pipe whose writing end only the
    ///    app holds, and never writes to: it reaches its end when the app's process ends,
    ///    however that happens. A copy of the shell, in the server's process group but not
    ///    the server's child, waits for that and then does what ``ProcessTransport/close()``
    ///    would have: waits ``MCPLimits/exitGrace`` (the server's input closed with the
    ///    app), sends the group `SIGTERM`, which it ignores itself, waits
    ///    ``MCPLimits/terminateGrace`` and sends the group, itself included, `SIGKILL`. It
    ///    holds none of the server's streams. While the app lives, the watcher is killed
    ///    with the rest of the group when the server ends. Nothing is watched if
    ///    descriptor 5 is not a pipe, so that a profile that closed it costs the watcher and
    ///    not the server.
    ///
    /// 3. The shell replaces itself with the program its positional parameters name.
    ///    `command` takes the first of them as a program to be found on `PATH`, or as a
    ///    path: not as a builtin (`eval`, `source`), not as a function the profile defined,
    ///    and, after `--`, not as an option of `exec` or of `command`. Each of those ends
    ///    as "command not found".
    ///
    /// While the shell reads the user's profile, its input is empty and its output goes to
    /// the error stream, so nothing a profile reads or writes can get into the protocol's
    /// stream. The real input and output wait on descriptors 4 and 3 and are put in place
    /// in the last line, for the program only, which gets neither them nor descriptor 5
    /// under those numbers.
    static func script(limits: MCPLimits) -> String {
        let watcher = [
            "trap '' TERM", "exec 3>&- 4<&- >/dev/null 2>&1", "read -r -u 5 _",
            "/bin/sleep \(seconds(limits.exitGrace))", "kill -TERM 0",
            "/bin/sleep \(seconds(limits.terminateGrace))", "kill -KILL 0",
        ]
        return """
            emulate -R zsh
            [[ -p /dev/fd/5 ]] && ( { \(watcher.joined(separator: "; ")) } &! )
            exec command -- "$@" <&4 4<&- >&3 3>&- 5<&-
            """
    }

    /// A length of time as `sleep` takes it: seconds, in digits and a decimal point.
    static func seconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.3f", max(0, Double(seconds) + Double(attoseconds) / 1e18))
    }

    public func launch(_ configuration: MCPServerConfiguration) throws(MCPError) -> any MCPTransport {
        var environment = inheritedEnvironment.merging(configuration.environment) { _, configured in configured }
        environment["PWD"] = directory
        let script = Self.script(limits: limits)
        return try ProcessTransport(
            executable: shellExecutable,
            // The word after the script is the shell's own name for itself (`$0`).
            arguments: ["-l", "-c", script, "mcp-server", configuration.command] + configuration.arguments,
            environment: environment,
            directory: directory,
            limits: limits,
            clock: clock
        )
    }
}

/// A running server: a process in a process group of its own, with a pipe to its input,
/// one from its output, and one from its error stream.
///
/// Three things run beside the caller: a thread that reads both of the server's streams,
/// a thread that waits for the process to end, and a queue that writes to its input, so
/// that a server slow to read never holds up the caller.
///
/// Neither direction holds more than a limit in memory. What the server writes waits in
/// an ``EventBacklog``, and while that is full the server is not read. What is written to
/// a server that does not read waits up to ``MCPLimits/maxUnsentBytes``, and past that is
/// dropped.
public final class ProcessTransport: MCPTransport {
    /// How the process ended.
    enum Ending: Hashable, Sendable {
        case exited(status: Int32)
        case signalled(Int32)
    }

    private struct State {
        /// Set once the child has been waited for. After that its process id may belong to
        /// some other process, so it must not be signalled.
        var isReaped = false
        var isInputClosed = false
        /// Bytes handed to ``send(_:)`` and not yet written, or given up.
        var unsentBytes = 0
        var ending: Ending?
        var errorTail: TailBuffer
    }

    public let events: AsyncStream<MCPTransportEvent>

    /// What the server wrote and ``events`` has not handed out yet.
    private let backlog: EventBacklog
    private let identifier: pid_t
    private let inputDescriptor: Int32
    /// The writing end of the lifeline. Held, and never written to, until the server has ended.
    private let lifelineDescriptor: Int32
    private let state: Mutex<State>
    private let writing = DispatchQueue(label: "MCPClient.ProcessTransport.writing")
    /// Set when the process has been waited for and everything it wrote has been read.
    private let finished = Latch()
    private let limits: MCPLimits
    private let clock: MCPClock

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        directory: String,
        limits: MCPLimits,
        clock: MCPClock
    ) throws(MCPError) {
        // The server's ends of the three pipes, and a pipe that wakes the reading thread
        // when the process has ended. If a pipe cannot be made its descriptors stay
        // invalid and the spawn below fails.
        let input = Self.makePipe()
        let output = Self.makePipe()
        let errors = Self.makePipe()
        let wake = Self.makePipe()
        // The lifeline: nothing is ever written to it. The app holds its writing end, so
        // its reading end, which the shell's watcher holds, reaches its end when the app's
        // process ends without having stopped the server. See `ProcessLauncher.script`.
        let lifeline = Self.makePipe()
        // Moved out of the way of the low numbers the file actions below assign.
        let serverEnds = [input.read, output.write, errors.write, lifeline.read].map { descriptor in
            defer { Darwin.close(descriptor) }
            return fcntl(descriptor, F_DUPFD_CLOEXEC, 10)
        }
        defer { serverEnds.forEach { Darwin.close($0) } }
        // Writing to a server that has gone must fail, not raise a signal in the app.
        _ = fcntl(input.write, F_SETNOSIGPIPE, 1)
        // The first write and a request's withdrawal share a lock. Only the dedicated
        // writing queue waits for a full pipe, outside that lock.
        _ = fcntl(input.write, F_SETFL, O_NONBLOCK)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // See `ProcessLauncher.script` for why the protocol's streams start on 4 and 3.
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, serverEnds[2], 1)
        posix_spawn_file_actions_adddup2(&actions, serverEnds[2], 2)
        posix_spawn_file_actions_adddup2(&actions, serverEnds[1], 3)
        posix_spawn_file_actions_adddup2(&actions, serverEnds[0], 4)
        posix_spawn_file_actions_adddup2(&actions, serverEnds[3], 5)
        posix_spawn_file_actions_addchdir(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A process group of its own, so the server and everything it starts can be
        // signalled together and nothing else is.
        posix_spawnattr_setpgroup(&attributes, 0)
        // The app's signal handling is not inherited.
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        // Close-on-exec by default: the server inherits none of the app's open files (the
        // database among them), only the descriptors set up above.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))

        let argumentStrings = ([executable] + arguments).map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argumentStrings + variables).forEach { free($0) } }

        var child: pid_t = 0
        let failure = posix_spawn(&child, executable, &actions, &attributes, argumentStrings, variables)
        guard failure == 0 else {
            [input.write, output.read, errors.read, wake.read, wake.write, lifeline.write].forEach { Darwin.close($0) }
            throw .launchFailed(reason: String(cString: strerror(failure)))
        }

        identifier = child
        inputDescriptor = input.write
        lifelineDescriptor = lifeline.write
        state = Mutex(State(errorTail: TailBuffer(limit: limits.errorOutputTailBytes)))
        self.limits = limits
        self.clock = clock
        let backlog = EventBacklog(maxLines: limits.maxBacklogLines, maxBytes: limits.maxBacklogBytes)
        self.backlog = backlog
        events = AsyncStream(unfolding: { await backlog.next() })

        // Their own threads, because both block.
        Thread.detachNewThread { [self] in read(output: output.read, errors: errors.read, wake: wake.read) }
        Thread.detachNewThread { [self] in waitForEnd(wake: wake.write) }
    }

    private static func makePipe() -> (read: Int32, write: Int32) {
        var descriptors: [Int32] = [-1, -1]
        pipe(&descriptors)
        // Not passed on to any other process the app starts, however it starts it. A copy
        // of a server's input held elsewhere would keep the server from seeing it closed.
        for descriptor in descriptors { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        return (descriptors[0], descriptors[1])
    }

    // MARK: MCPTransport

    public func send(_ line: String) {
        send(line, tracking: MCPRequestDelivery())
    }

    public func send(_ line: String, tracking delivery: MCPRequestDelivery) {
        let bytes = Array(line.utf8) + [UInt8(ascii: "\n")]
        // A server that does not read its input cannot make the app hold what is written
        // to it without end. The line that reaches the limit is still taken whole.
        let isTaken = state.withLock { state in
            guard state.unsentBytes < limits.maxUnsentBytes else { return false }
            state.unsentBytes += bytes.count
            return true
        }
        guard isTaken else { return }
        writing.async { [self] in
            defer { state.withLock { $0.unsentBytes -= bytes.count } }
            guard !state.withLock({ $0.isInputClosed }) else { return }
            var offset = 0
            while offset < bytes.count {
                let written = bytes[offset...].withUnsafeBytes { buffer in
                    delivery.write {
                        let count = Darwin.write(inputDescriptor, buffer.baseAddress, buffer.count)
                        return count < 0 ? -Int(errno) : count
                    }
                }
                if written == -Int(EAGAIN) || written == -Int(EINTR) {
                    var descriptor = pollfd(fd: inputDescriptor, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, -1)
                    continue
                }
                // The request was withdrawn, or the server closed its input.
                guard written > 0 else { return }
                offset += written
            }
        }
    }

    /// Shuts the server down the way the protocol's stdio binding asks: its input is
    /// closed, which is the signal to exit; a server still running after ``MCPLimits/exitGrace``
    /// is sent `SIGTERM`; and after ``MCPLimits/terminateGrace`` more, its whole process
    /// group is sent `SIGKILL`.
    ///
    /// What the server wrote and nobody has taken is dropped, and ``events`` ends at once.
    public func close() async {
        // Also lets the reading thread go, if a full backlog was holding it: it has to
        // read the server's output to its end for this to return.
        backlog.close()
        closeInput()
        let escalation = Task { [self] in
            guard (try? await clock.sleep(limits.exitGrace)) != nil else { return }
            signalGroup(SIGTERM)
            guard (try? await clock.sleep(limits.terminateGrace)) != nil else { return }
            signalGroup(SIGKILL)
        }
        await finished.wait()
        escalation.cancel()
    }

    public var errorOutput: String {
        state.withLock { $0.errorTail.text }
    }

    // MARK: For tests

    var processIdentifier: pid_t { identifier }

    /// How the process ended; `nil` while it runs.
    var ending: Ending? {
        state.withLock { $0.ending }
    }

    /// Lines the server wrote that wait to be taken from ``events``.
    var backlogCount: Int { backlog.count }

    /// Whether the server's output is not being read because the backlog is full.
    var isHoldingBack: Bool { backlog.isProducerWaiting }

    /// Bytes waiting to be written to the server.
    var unsentBytes: Int {
        state.withLock { $0.unsentBytes }
    }

    // MARK: The process

    /// Closes the server's input, after everything already queued for it has been written.
    private func closeInput() {
        writing.async { [self] in
            let wasOpen = state.withLock { state in
                defer { state.isInputClosed = true }
                return !state.isInputClosed
            }
            if wasOpen { Darwin.close(inputDescriptor) }
        }
    }

    /// Signals the server and everything in its process group. Does nothing once the
    /// server has ended.
    private func signalGroup(_ signal: Int32) {
        state.withLock { state in
            guard !state.isReaped else { return }
            kill(-identifier, signal)
        }
    }

    /// Waits for the process to end, kills whatever it left running in its group, and
    /// wakes the reading thread.
    private func waitForEnd(wake: Int32) {
        // Without collecting the process, so that its identifier, which is also its
        // group's, still belongs to it when the group is signalled below.
        var information = siginfo_t()
        while waitid(P_PID, id_t(identifier), &information, WEXITED | WNOWAIT) != 0, errno == EINTR {}
        Self.killRemaining(inGroup: identifier)
        state.withLock { state in
            var status: Int32 = 0
            waitpid(identifier, &status, 0)
            state.isReaped = true
            let signal = status & 0x7F
            state.ending = signal == 0 ? .exited(status: (status >> 8) & 0xFF) : .signalled(signal)
        }
        Darwin.close(wake)
        // The group, the watcher in it, has just been killed: nothing is left to watch this.
        Darwin.close(lifelineDescriptor)
        closeInput()
    }

    /// A child being created when a group is signalled can join just after that signal.
    /// Keep the leader unreaped and repeat until no live member takes the signal. Bound
    /// the wait, as for the process group of a stopped shell command.
    static func killRemaining(
        inGroup group: pid_t,
        signal: (pid_t, Int32) -> Int32 = Darwin.kill,
        pause: () -> Void = { usleep(1_000) }
    ) {
        var attempts = 0
        while attempts < 2_000, signal(-group, SIGKILL) == 0 {
            attempts += 1
            pause()
        }
    }

    /// Reads the server's output and its error stream until the process has ended and
    /// what it wrote has been taken.
    ///
    /// The end of the output ends ``events`` at once, also while the process is still
    /// running. After the process has ended, only what is already waiting is read: a
    /// process the server left behind outside its group may hold the streams open, and is
    /// not waited for.
    ///
    /// While the backlog is full this thread waits in ``EventBacklog/add(_:)`` and reads
    /// neither stream, so the server's writes wait too.
    private func read(output: Int32, errors: Int32, wake: Int32) {
        var descriptors = [output, errors, wake].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        var lines = LineBuffer(limit: limits.maxLineBytes)
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var hasEnded = false
        while true {
            for index in descriptors.indices { descriptors[index].revents = 0 }
            let ready = poll(&descriptors, 3, hasEnded ? 0 : -1)
            if ready <= 0, hasEnded { break }
            if descriptors[0].revents != 0 {
                let count = Darwin.read(output, &chunk, chunk.count)
                for event in lines.append(chunk.prefix(max(count, 0))) { backlog.add(event) }
                if count <= 0 {
                    descriptors[0].fd = -1
                    backlog.finish()
                }
            }
            if descriptors[1].revents != 0 {
                let count = Darwin.read(errors, &chunk, chunk.count)
                state.withLock { $0.errorTail.append(chunk.prefix(max(count, 0))) }
                if count <= 0 { descriptors[1].fd = -1 }
            }
            if descriptors[2].revents != 0 {
                hasEnded = true
                descriptors[2].fd = -1
            }
        }
        backlog.finish()
        [output, errors, wake].forEach { Darwin.close($0) }
        finished.set()
    }
}

/// Something that happens once, and can be waited for by any number of tasks.
final class Latch: Sendable {
    private struct State {
        var isSet = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func set() {
        let waiters = state.withLock { state in
            defer { state.waiters = [] }
            state.isSet = true
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let isSet = state.withLock { state in
                if !state.isSet { state.waiters.append(continuation) }
                return state.isSet
            }
            if isSet { continuation.resume() }
        }
    }
}
