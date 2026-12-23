import Foundation

/// The prompt Settings > MCP Servers offers under "Set up with a coding agent": text to
/// paste into Claude Code, Codex or any other coding agent, which then adds a server to
/// this Mac's `mcp.json`. See docs/spec/mcp.md, "Settings", and
/// docs/adding-an-mcp-server.md, which says the same at more length.
///
/// The prompt stands on its own: the agent it is given to has not seen this repository.
/// It names no web address; the agent finds the server's own instructions itself.
enum AgentSetupPrompt {
    /// The one line the user fills in before sending the prompt.
    static let serverLine = "Server I want: <replace this line>"

    /// - Parameter filePath: The absolute path of this Mac's `mcp.json`.
    static func text(filePath: String) -> String {
        """
        \(serverLine)

        Add the MCP server named above to LocalAgent, a Mac app that runs local models. \
        LocalAgent reads its servers from one file:

            \(filePath)

        The file has this shape. The example is the official filesystem reference server:

            {
              "mcpServers": {
                "filesystem": {
                  "command": "npx",
                  "args": ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents/ExampleProject"]
                }
              }
            }

        An entry may also have "env": {"NAME": "value"} for environment variables, "disabled": true \
        to keep a server without starting it, and "disabledTools": ["tool_name"] to hide some of its tools.

        Rules:
        - Take the command, arguments and environment variables from the server's README. \
        If the first line does not say clearly which server I mean, ask me.
        - Local stdio servers only: a program that LocalAgent starts. No "url": an entry with one \
        is never started. The MCP client uses local processes only.
        - "command" is one program, not a command line. Each argument is its own item in "args".
        - Keep the other entries, and any key you do not recognise, exactly as they are.
        - The key is the server's name. Renaming a key makes it a new server.
        - Secrets go only in "env" and are stored in that file in plain text. Never print existing values. \
        Leave placeholders for me to fill in locally.
        - Ask me before installing anything, enabling a server or testing it. Saving an enabled entry starts its program. \
        Keep it disabled until I approve.
        - If the file does not exist, create it and its folder. Give the file mode 0600 before adding secrets. \
        The file must be valid JSON: \
        no comments and no trailing commas.

        Check your work:
        1. Check the JSON without printing its environment values: \
        python3 -m json.tool '\(filePath.replacingOccurrences(of: "'", with: "'\\''"))' >/dev/null
        2. Only with approval, test from a login shell, for example \
        zsh -l -c 'npx -y @modelcontextprotocol/server-filesystem /Users/me/Documents/ExampleProject'. \
        It should keep running, waiting for input, and not exit. Stop it with Control-C.

        Then tell me what you added. Once enabled, I will see the server in LocalAgent's Settings > MCP Servers \
        within a moment, with a green mark and its tools, or a red mark with the reason if it did not start. \
        No restart is needed.
        """
    }
}
