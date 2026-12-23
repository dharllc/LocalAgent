/// A tool call that could not be carried out. The message is written for the model: it
/// becomes the text of an error ``AppCore/ToolResult`` so the model can try again.
struct ToolFailure: Error, Hashable, Sendable {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    /// The call was cancelled: the user pressed Stop, or the task running it was cancelled.
    static let stopped = ToolFailure("Stopped by the user before it finished.")

    /// A call to an MCP server's tool was stopped after it had been sent. It begins as
    /// ``stopped`` does, which is how a stopped call is recognised (`ToolResult.outcome`),
    /// and then says what a stop cannot undo.
    static let stoppedAfterSending = ToolFailure(
        stopped.message
            + " The call had already been sent to the server. The server was told it is cancelled, but may have "
            + "carried it out."
    )
}

/// Why a tool session could not be created.
public enum ToolSessionError: Error, Hashable, Sendable {
    /// The working folder was not given as an absolute path.
    case workingFolderNotAbsolute(String)
    /// Nothing exists at the working folder's path.
    case workingFolderNotFound(String)
    /// The working folder's path leads to something that is not a folder.
    case workingFolderNotADirectory(String)

    /// A plain explanation for the user.
    public var explanation: String {
        switch self {
        case .workingFolderNotAbsolute(let path): "The working folder must be a full path, but got \"\(path)\"."
        case .workingFolderNotFound(let path): "The working folder \"\(path)\" does not exist."
        case .workingFolderNotADirectory(let path): "The working folder \"\(path)\" is not a folder."
        }
    }
}
