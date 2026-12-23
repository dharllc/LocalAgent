import Darwin
import Foundation

/// Runs a program and waits for it: `launchctl`, to install and ask after the launch agent,
/// and the command-line tool itself when the app starts a run. Tests record what was asked
/// for and answer from a script.
public struct CommandRunner: Sendable {
    public struct Result: Hashable, Sendable {
        /// The exit status, or -1 when the program could not be started or was ended by a
        /// signal.
        public var status: Int32
        /// What it wrote, to either of its output streams.
        public var output: String

        public init(status: Int32, output: String) {
            self.status = status
            self.output = output
        }
    }

    public var run: @Sendable (_ executable: String, _ arguments: [String]) -> Result

    public init(run: @escaping @Sendable (String, [String]) -> Result) {
        self.run = run
    }

    /// The most output kept of a program.
    static let maxOutputBytes = 1 << 20

    /// Starts the program directly, with no shell, its input closed and both of its output
    /// streams on one pipe, and waits until it ends.
    public static let system = CommandRunner { executable, arguments in
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return Result(status: -1, output: "") }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, ends[1], 1)
        posix_spawn_file_actions_adddup2(&actions, ends[1], 2)
        posix_spawn_file_actions_addclose(&actions, ends[0])
        posix_spawn_file_actions_addclose(&actions, ends[1])

        var child: pid_t = 0
        var strings: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { strings.forEach { free($0) } }
        let failure = posix_spawn(&child, executable, &actions, nil, &strings, environ)
        close(ends[1])
        guard failure == 0 else {
            close(ends[0])
            return Result(status: -1, output: String(cString: strerror(failure)))
        }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(ends[0], &buffer, buffer.count)
            if count <= 0 { break }
            if output.count < maxOutputBytes { output.append(contentsOf: buffer[0..<count]) }
        }
        close(ends[0])
        var status: Int32 = 0
        waitpid(child, &status, 0)
        // The low seven bits say how it ended: 0 for an exit, whose status is the next byte.
        let exited = status & 0x7f == 0
        return Result(status: exited ? (status >> 8) & 0xff : -1, output: String(decoding: output, as: UTF8.self))
    }
}
