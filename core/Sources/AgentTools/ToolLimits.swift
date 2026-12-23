/// Every size, count and time limit the tools apply. The defaults are the ones in
/// docs/spec/agent-tools.md; they are kept small because a local model's context is small.
public struct ToolLimits: Hashable, Sendable {
    // MARK: list_files

    /// Entries listed before the listing stops with a notice.
    public var listMaxEntries = 500
    /// Levels of subfolders a recursive listing descends when the model does not say.
    public var listDefaultDepth = 3
    /// The most levels the model may ask for.
    public var listMaxDepth = 10

    // MARK: read_file

    /// Lines returned by one call.
    public var readMaxLines = 500
    /// Bytes of text returned by one call, line numbers included.
    public var readMaxBytes = 32_768
    /// Characters of one line shown before the line is cut off.
    public var readMaxLineLength = 2_000
    /// A file larger than this is refused instead of being loaded.
    public var readMaxFileBytes = 5_000_000

    // MARK: search

    /// Results (files, or matching lines) returned by one call.
    public var searchMaxResults = 100
    /// Characters of a matching line shown.
    public var searchMaxLineLength = 200
    /// A file larger than this is not searched for text.
    public var searchMaxFileBytes = 1_000_000
    /// How long one search may run before it returns what it has.
    public var searchTimeLimit: Duration = .seconds(15)

    // MARK: run_command

    /// The time limit, in seconds, when the model does not give one.
    public var commandDefaultTimeoutSeconds = 120
    /// The longest time limit, in seconds, the model may ask for.
    public var commandMaxTimeoutSeconds = 600
    /// Bytes of output kept: the first quarter and the last three quarters of this.
    public var commandMaxOutputBytes = 16_000

    // MARK: Tools of MCP servers

    /// How long a call to a server's tool may take, in seconds.
    public var serverCallTimeoutSeconds = 120
    /// Bytes of a server tool's result kept, cut as a command's output is: the first
    /// quarter and the last three quarters of this.
    public var serverResultMaxBytes = 16_000
    /// Characters of a server tool's description shown in the system prompt's tool list.
    public var serverToolBriefLength = 80

    // MARK: Skills

    /// Bytes of a skill's instructions, or of one of its files, returned by one call. The
    /// rest is cut off with a notice.
    public var skillMaxBytes = 64_000
    /// Characters of a skill's description shown in the system prompt's list of skills.
    public var skillBriefLength = 240
    /// Other files of a skill named in the result of `use_skill`.
    public var skillListedFiles = 60

    // MARK: generate_image

    /// Characters of an image prompt. The image model reads a few hundred words at most;
    /// a longer prompt is a mistake, and is returned to the chat model to shorten.
    public var imagePromptMaxCharacters = 4_000

    // MARK: generate_video

    /// Characters of a video prompt: as many as an image prompt may have. The video model's
    /// text encoder reads a few hundred words at most.
    public var videoPromptMaxCharacters = 4_000

    // MARK: The diff in a permission prompt

    /// Unchanged lines shown around each change.
    public var diffContextLines = 3
    /// Lines of diff shown before it is cut off with a notice.
    public var diffMaxLines = 2_000
    /// Bytes of diff shown before it is cut off with a notice.
    public var diffMaxBytes = 200_000
    /// Changed lines the diff will line up exactly. Past this, the changed region is shown
    /// as removed and then added in one block.
    public var diffMaxEditDistance = 1_000
    /// Bounds the work of lining up changes: the lines compared times the changes allowed.
    public var diffWorkBudget = 4_000_000

    public init() {}
}
