import AppCore

/// How a session type is named and explained in the window. See docs/spec/agent-tools.md,
/// "Session types".
extension SessionType {
    /// The order the types are offered in when a chat starts.
    static let choices: [SessionType] = [.chat, .agent]

    /// Whether the model is given tools, and so whether the chat needs a working folder or
    /// an MCP server.
    var usesTools: Bool { self != .chat }

    var label: String {
        switch self {
        case .chat: "Chat"
        case .agent: "Agent"
        }
    }

    var symbolName: String {
        switch self {
        case .chat: "bubble.left.and.text.bubble.right"
        case .agent: "wrench.and.screwdriver"
        }
    }

    /// One or two sentences for the start of a chat.
    var explanation: String {
        switch self {
        case .chat:
            "Everything runs on this Mac. Type a message to begin."
        case .agent:
            "Agent uses your enabled tools and asks before changes unless you’ve already granted permission."
        }
    }
}
