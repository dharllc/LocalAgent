import AppCore
import Foundation
import Testing

@testable import AppUI

/// The prompt for a coding agent that adds a server to `mcp.json`.
@Suite("Agent setup prompt", .hangBackstop)
struct AgentSetupPromptTests {
    static let path = "/Users/me/Library/Application Support/LocalAgent/mcp.json"

    static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    @Test(
        "It displays the given path and quotes it literally in the shell command",
        arguments: [
            (
                "/Users/me/Library/Application Support/LocalAgent/mcp.json",
                "'/Users/me/Library/Application Support/LocalAgent/mcp.json'"
            ),
            ("/tmp/plain/mcp.json", "'/tmp/plain/mcp.json'"),
            ("/tmp/$USER/mcp.json", "'/tmp/$USER/mcp.json'"),
            ("/Users/o'neil/Data Folder/mcp.json", #"'/Users/o'\''neil/Data Folder/mcp.json'"#),
        ]
    )
    func namesTheFile(path: String, shellPath: String) {
        let text = AgentSetupPrompt.text(filePath: path)
        // On a line of its own, exactly as given.
        #expect(Self.lines(text).contains("    " + path))
        // And in the command that checks it, written so a shell reads it as one word.
        #expect(text.contains("python3 -m json.tool " + shellPath + " >/dev/null"))
    }

    @Test("The line for the user is the first line, and is there once")
    func markedLine() {
        let text = AgentSetupPrompt.text(filePath: Self.path)
        #expect(AgentSetupPrompt.serverLine == "Server I want: <replace this line>")
        #expect(Self.lines(text).first == AgentSetupPrompt.serverLine)
        #expect(text.components(separatedBy: AgentSetupPrompt.serverLine).count == 2)
        #expect(text.components(separatedBy: "Server I want").count == 2)
        #expect(text.components(separatedBy: "<replace").count == 2)
    }

    @Test("The shape it shows is valid JSON and is the filesystem reference server")
    func shape() throws {
        let text = AgentSetupPrompt.text(filePath: Self.path)
        #expect(text.contains(#""command": "npx""#))
        #expect(
            text.contains(
                #""args": ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents/ExampleProject"]"#
            )
        )

        // The indented block that starts with a brace is the example. It parses, and the
        // import reads it as the one server it is.
        let lines = Self.lines(text)
        let start = try #require(lines.firstIndex(of: "    {"))
        let end = try #require(lines.firstIndex(of: "    }"))
        let example = lines[start...end].joined(separator: "\n")
        #expect(
            JSONValue(jsonString: example) == [
                "mcpServers": [
                    "filesystem": [
                        "command": "npx",
                        "args": [
                            "-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents/ExampleProject",
                        ],
                    ]
                ]
            ]
        )
        #expect(
            ServerImport.parse(example).entries == [
                ServerImport.Entry(
                    name: "filesystem",
                    command: "npx",
                    arguments: ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents/ExampleProject"]
                )
            ]
        )
        // The optional keys are named as the file spells them.
        for key in [#""env": {"NAME": "value"}"#, #""disabled": true"#, #""disabledTools": ["tool_name"]"#] {
            #expect(text.contains(key), "\(key)")
        }
    }

    @Test(
        "It states each rule, how to check the work, and what the user will see",
        arguments: [
            // The rules.
            "Local stdio servers only",
            #"No "url""#,
            "The MCP client uses local processes only",
            "the server's README",
            #""command" is one program, not a command line"#,
            "Keep the other entries, and any key you do not recognise, exactly as they are",
            "The key is the server's name. Renaming a key makes it a new server.",
            #"go only in "env""#,
            "stored in that file in plain text",
            "Never print existing values.",
            "Leave placeholders for me to fill in locally.",
            "Ask me before installing anything, enabling a server or testing it.",
            "Keep it disabled until I approve.",
            "If the file does not exist, create it",
            "Give the file mode 0600 before adding secrets.",
            "The file must be valid JSON",
            // Checking.
            "python3 -m json.tool",
            "from a login shell",
            "zsh -l -c 'npx -y @modelcontextprotocol/server-filesystem /Users/me/Documents/ExampleProject'",
            "keep running, waiting for input, and not exit",
            // What the user sees.
            "Settings > MCP Servers within a moment",
            "a green mark and its tools",
            "a red mark with the reason",
            "No restart is needed.",
        ]
    )
    func says(phrase: String) {
        let text = AgentSetupPrompt.text(filePath: Self.path)
        // Whatever the line breaks, the words are there in order.
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(flat.contains(phrase), "\(phrase)")
    }

    @Test("It has no web address, is short, and is the same text for the same path")
    func plainAndStable() {
        let text = AgentSetupPrompt.text(filePath: Self.path)
        #expect(!text.lowercased().contains("http"))
        #expect(!text.contains("://"))
        #expect(!text.contains("www."))
        #expect(Self.lines(text).count <= 40)
        #expect(!text.hasSuffix("\n"))
        #expect(text == AgentSetupPrompt.text(filePath: Self.path))
        #expect(text != AgentSetupPrompt.text(filePath: "/elsewhere/mcp.json"))
    }
}
