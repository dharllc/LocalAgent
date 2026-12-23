import Foundation

/// What kind of tool a call was for, as far as analytics may know. Raw values are the
/// `tool_runs.kind` column values.
///
/// A fixed vocabulary of the app: the six built-in tools, the three skill tools, the image
/// tool and the video tool by the names the app gave them, one word for every tool of every MCP server,
/// and one for a call that named no tool. It can say that a server's tool ran, that a skill
/// was read, saved or removed, or that an image or a video was asked for. It cannot say
/// which server, which tool, which skill or what image or video: a server's name, a tool's
/// name, a skill's name and a prompt are things the user configured or the model wrote,
/// and none is ever put in a row.
public enum ToolRunKind: String, Codable, Sendable, CaseIterable {
    case listFiles = "list_files"
    case readFile = "read_file"
    case search
    case writeFile = "write_file"
    case editFile = "edit_file"
    case runCommand = "run_command"
    /// A skill's instructions, or one of its files, were read: whichever skill.
    case useSkill = "use_skill"
    /// A skill was saved: whichever skill.
    case saveSkill = "save_skill"
    /// A skill was removed: whichever skill.
    case removeSkill = "remove_skill"
    /// The image tool (docs/spec/image-generation.md). The row says that an image was
    /// asked for, never what of.
    case generateImage = "generate_image"
    /// The video tool (docs/spec/video-generation.md). The row says that a video was asked
    /// for, never what of.
    case generateVideo = "generate_video"
    /// A tool of an MCP server, whichever server and whichever tool.
    case mcp
    /// A call that named no tool there is: the model made a name up, or the call could not
    /// be read far enough to tell. The name it wrote is not kept.
    case unknown

    /// The kind of the tool a call was for. A call the loop marked as a server's is `mcp`;
    /// otherwise the name decides, and a name that is not one of the app's own tools is
    /// `unknown`.
    public init(_ call: ToolCall) {
        if call.server != nil {
            self = .mcp
        } else {
            // `mcp` is not the name of a tool, so a call's own name cannot claim it.
            let named = ToolRunKind(rawValue: call.name)
            self = named == .mcp ? .unknown : named ?? .unknown
        }
    }
}

/// How a tool call ended, as far as analytics may know. Raw values are the
/// `tool_runs.outcome` column values.
public enum ToolRunOutcome: String, Codable, Sendable, CaseIterable {
    /// The tool did what was asked.
    case done
    /// The tool ran and failed, or a command exited with a non-zero status or ran out of
    /// time. Also a call that was not run because the turn ended first for a reason other
    /// than Stop.
    case error
    /// The user refused permission. Nothing ran.
    case denied
    /// The user pressed Stop before the call was run, or while it was running.
    case stopped
    /// The call was not valid, so nothing ran: the engine could not read it, it named no
    /// tool there is, or its arguments were not what the tool takes.
    case malformed
}

/// What the tool loop reports about one tool call beside its result, for analytics: what
/// kind of tool, how it ended and how long it ran. Two words from fixed lists and a number.
/// It has nothing of the call itself: no name, no argument, no output.
public struct ToolRun: Hashable, Codable, Sendable {
    public var kind: ToolRunKind
    public var outcome: ToolRunOutcome
    /// How long the tool ran, in milliseconds, without the time spent waiting for the
    /// user's answer to a permission prompt. `nil` when nothing ran: the call was denied,
    /// malformed, or never started.
    public var durationMs: Double?

    public init(kind: ToolRunKind, outcome: ToolRunOutcome, durationMs: Double? = nil) {
        self.kind = kind
        self.outcome = outcome
        self.durationMs = durationMs
    }
}

/// One row of the `tool_runs` table: one tool call, in either privacy mode. Like
/// `GenerationRecord`, this is something an anonymous chat may write to disk, so it has no
/// field that holds, or is derived from, conversation text, and no reference to a chat, a
/// message or a `generations` row. Do not add one. See docs/spec/analytics.md, "Tools".
public struct ToolRunRecord: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var createdAt: Date
    public var run: ToolRun
    public var anonymous: Bool
    public var appVersion: String

    public init(id: UUID = UUID(), createdAt: Date = Date(), run: ToolRun, anonymous: Bool, appVersion: String) {
        self.id = id
        self.createdAt = createdAt
        self.run = run
        self.anonymous = anonymous
        self.appVersion = appVersion
    }
}
