import AppCore
import Foundation
import MCPClient

/// Whether an MCP server works, as the mark beside it says: a state, its word, its symbol,
/// and for a server that does not work the reason in words a person can act on. See
/// docs/spec/mcp.md, "Status".
///
/// The state decides the mark's colour in the views (green, red, amber, grey). Colour is
/// never the only sign: every state has its own word and its own symbol.
struct ServerMark: Identifiable, Hashable {
    enum State: Hashable {
        /// Started, and it answered with its tools. Green.
        case running
        /// It could not be started, it stopped by itself, or its entry cannot be used. Red.
        case failed
        /// Being started. Amber.
        case starting
        /// Switched off. Grey.
        case off
        /// Switched on and not started yet: it has not been checked. Grey.
        case unchecked

        var symbolName: String {
            switch self {
            case .running: "checkmark.circle.fill"
            case .failed: "xmark.octagon.fill"
            case .starting: "clock.fill"
            case .off: "pause.circle"
            case .unchecked: "circle.dashed"
            }
        }
    }

    /// How many of a failed server's last lines of error output are shown.
    static let errorOutputLineCount = 12

    var id: UUID
    var name: String
    var state: State
    /// For example "Running · 12 tools", "Failed", "Starting…", "Switched off".
    var word: String
    /// For a server that does not work: what went wrong, and what to do about it.
    var reason: String?
    /// The last lines a failed server wrote to its error stream, if it wrote any.
    var errorOutput: String?
    /// The program and its arguments as configured, for "Copy Details". `nil` for an entry
    /// that is not a usable server.
    var commandLine: String?

    init(_ entry: MCPServerEntry, status: MCPServerStatus, errorOutput: String) {
        id = entry.id
        name = entry.name
        guard let server = entry.configuration else {
            state = .failed
            if case .notSupported = entry.status { word = "Not supported" } else { word = "Not valid" }
            reason = entry.reason
            return
        }
        commandLine = ([server.command] + server.arguments).map(ServerCommandLine.quoted).joined(separator: " ")
        guard server.isEnabled else {
            state = .off
            word = "Switched off"
            return
        }
        switch status {
        case .stopped:
            state = .unchecked
            word = "Not started"
        case .starting:
            state = .starting
            word = "Starting…"
        case .running(let toolCount, _, _):
            state = .running
            word = "Running · \(toolCount) \(toolCount == 1 ? "tool" : "tools")"
        case .failed(let failure):
            state = .failed
            word = "Failed"
            let lines = Self.lastLines(of: errorOutput, count: Self.errorOutputLineCount)
            self.errorOutput = lines.isEmpty ? nil : lines
            reason = Self.explanation(of: failure, command: server.command, errorOutput: errorOutput)
        }
    }

    // MARK: Reasons

    /// What usually provides a program that servers are started with.
    static let providers: [String: String] = [
        "npx": "Node.js", "npm": "Node.js", "node": "Node.js",
        "uvx": "uv", "uv": "uv",
        "python": "Python", "python3": "Python", "pip": "Python", "pipx": "pipx",
        "bunx": "Bun", "bun": "Bun", "deno": "Deno", "docker": "Docker",
    ]

    /// Why a server failed, in words a person can act on. The common failures are told
    /// apart by what the shell or the client said: the program is not there, it may not be
    /// run, it exited at once, or it never answered.
    static func explanation(of failure: String, command: String, errorOutput: String) -> String {
        let lines = errorOutput.split(whereSeparator: \.isNewline)
        /// Whether the launch shell said this about the command, in a line of its own such
        /// as `zsh:3: command not found: npx` (docs/spec/mcp.md, "Starting a server"). The
        /// same words from the server's own program, about some file of its own, are not
        /// the shell's.
        func shellSaid(_ complaint: String) -> Bool {
            lines.contains { $0.hasPrefix("zsh:") && $0.hasSuffix(": \(complaint): \(command)") }
        }
        let program = URL(filePath: command).lastPathComponent
        if shellSaid("command not found") || shellSaid("no such file or directory") {
            let hint = providers[program].map { " \(program) comes with \($0): install it, then try again." } ?? ""
            return command.contains("/")
                ? "There is no program at \(command). Check the path." + hint
                : "The program \"\(command)\" was not found. LocalAgent looks where your login shell does "
                    + "(the PATH set in ~/.zprofile)." + hint
        }
        if shellSaid("permission denied") {
            return "\(command) may not be run: permission denied. Make it executable (chmod +x), or check the path."
        }
        if failure == MCPError.serverExited.message {
            return errorOutput.allSatisfy(\.isWhitespace)
                ? "The server's program exited by itself, without saying why."
                : "The server's program exited by itself. What it wrote last is below."
        }
        if failure == MCPError.startupTimedOut.message {
            return "The program started but did not answer as an MCP server in time. "
                + "Check that the command starts a server that speaks over standard input and output."
        }
        return failure
    }

    /// The last `count` lines of a text, without the empty lines at its end.
    static func lastLines(of text: String, count: Int) -> String {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        while lines.last?.allSatisfy(\.isWhitespace) == true { lines.removeLast() }
        return lines.suffix(count).joined(separator: "\n")
    }

    /// What "Copy Details" puts on the clipboard for a server that does not work: the
    /// reason, the command as configured, and what the server wrote. It is the user's own
    /// copy, for pasting to a coding agent; the app keeps it nowhere.
    var details: String {
        var parts = ["MCP server \"\(name)\": \(word)."]
        if let reason { parts.append(reason) }
        if let commandLine { parts.append("Command: \(commandLine)") }
        if let errorOutput { parts.append("Error output:\n\(errorOutput)") }
        return parts.joined(separator: "\n")
    }

    // MARK: The badge

    /// The servers that do not work, for a badge: 0 when there is nothing to see to.
    static func failedCount(of marks: [ServerMark]) -> Int {
        marks.filter { $0.state == .failed }.count
    }
}
