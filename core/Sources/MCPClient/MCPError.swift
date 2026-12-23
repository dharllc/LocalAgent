import AppCore
import Foundation

/// Why something asked of an MCP server did not happen.
///
/// ``message`` is safe to show the user and to hand to the model. Only two cases carry
/// text a server wrote (``serverError(code:message:)`` and ``handshakeRefused(message:)``).
/// That text is server-provided content: it may be shown and given to the model, and is
/// never logged or stored by this module.
public enum MCPError: Error, Hashable, Sendable {
    /// The server's process could not be started. `reason` is the system's description.
    case launchFailed(reason: String)
    /// The process ended: before it answered, or while a request was waiting.
    case serverExited
    /// The server answered neither the probe nor the handshake in time.
    case startupTimedOut
    /// The server answered the `initialize` handshake with an error.
    case handshakeRefused(message: String)
    /// The server speaks no protocol revision this app does.
    case unsupportedProtocolVersion(serverSupports: [String])
    /// The server needs something of the client that this app does not offer.
    case missingClientCapability
    /// The request was not answered within its time limit.
    case timedOut
    /// The caller stopped before the first byte was sent, including while the request
    /// waited behind other writes. The server never saw it.
    case cancelled
    /// The caller stopped after the transport started writing the request. The client
    /// sends `notifications/cancelled` and ignores the answer. The server may have acted.
    case cancelledAfterSending
    /// The server answered with a JSON-RPC error.
    case serverError(code: Int, message: String)
    /// The server's answer was not what the protocol says it must be. `detail` is written
    /// by the app and names what was wrong, never what the server sent.
    case invalidResponse(detail: String)
    /// The server sent a line longer than the client reads.
    case responseTooLarge(limitBytes: Int)
    /// The server asked for more input (an `input_required` result). The app supplies none.
    case inputRequired
    /// The connection is not open: it was never started, or it was closed.
    case notRunning
    /// The server was stopped, or its configuration changed, while the request waited.
    case serverStopped
    /// Every server has been stopped for good because the app is quitting
    /// (``MCPServerManager/shutDown()``). Nothing is started after that.
    case shutDown
    /// The server now starts another program than the one the call was made for: its
    /// command, arguments or environment were changed in the meantime. Nothing was sent.
    case serverChanged
    /// No server with that identifier is configured.
    case unknownServer
    /// The server is switched off.
    case serverDisabled
    /// The tool is switched off for this server.
    case toolDisabled(name: String)

    /// A sentence for the user and for the model.
    public var message: String {
        switch self {
        case .launchFailed(let reason):
            "The server could not be started: \(reason)."
        case .serverExited:
            "The server's process ended unexpectedly."
        case .startupTimedOut:
            "The server did not answer in time after it was started."
        case .handshakeRefused(let message):
            "The server refused the connection: \(message)"
        case .unsupportedProtocolVersion(let versions):
            versions.isEmpty
                ? "The server speaks no version of the protocol that this app supports."
                : "The server speaks protocol versions this app does not support: "
                    + versions.joined(separator: ", ") + "."
        case .missingClientCapability:
            "The server needs a feature of the client that this app does not provide."
        case .timedOut:
            "The server did not answer within the time limit."
        case .cancelled:
            "The request was cancelled."
        case .cancelledAfterSending:
            "The request was cancelled after it was sent. The server was told, and may have acted on it all the same."
        case .serverError(let code, let message):
            "The server reported an error (\(code)): \(message)"
        case .invalidResponse(let detail):
            "The server sent an answer the app could not use: \(detail)."
        case .responseTooLarge(let limitBytes):
            "The server sent an answer larger than the app reads (\(limitBytes / 1_048_576) MB)."
        case .inputRequired:
            "The server asked for input this app does not provide, so the call was not completed."
        case .notRunning:
            "The server is not running."
        case .serverStopped:
            "The server was stopped."
        case .shutDown:
            "The app is quitting, so its servers are stopped and none is started."
        case .serverChanged:
            "The server was set up differently after this call was made, so the call was not sent."
        case .unknownServer:
            "This server is not configured."
        case .serverDisabled:
            "This server is switched off."
        case .toolDisabled(let name):
            "The tool \(name) is switched off."
        }
    }
}

extension MCPError {
    /// Whether a request that failed this way can have reached the server, so that the
    /// server may have acted on it. `false` only where the client knows that it wrote
    /// nothing: the caller was cancelled first, or there was no running server to write to.
    public var mayHaveReachedServer: Bool {
        switch self {
        case .cancelled, .notRunning, .shutDown, .serverChanged, .unknownServer, .serverDisabled, .toolDisabled,
            .launchFailed:
            false
        default:
            true
        }
    }
}

extension MCPToolCallResult {
    /// A call that failed before a tool result came back, as a result for the model.
    public init(failure: MCPError) {
        self.init(text: failure.message, isError: true)
    }
}
