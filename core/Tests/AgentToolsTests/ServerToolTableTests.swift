import AppCore
import Foundation
import Testing

@testable import AgentTools

/// The names server tools are offered under, and what the model is told about them.
@Suite("Server tool names")
struct ServerToolTableTests {
    static func tool(
        _ name: String,
        server: UUID,
        title: String? = nil,
        description: String = "",
        schema: [String: JSONValue] = ["type": "object"]
    ) -> MCPToolDescriptor {
        MCPToolDescriptor(serverID: server, name: name, title: title, description: description, inputSchema: schema)
    }

    static func server(_ name: String, _ tools: String..., id: UUID = UUID()) -> ServerToolTable.Server {
        ServerToolTable.Server(id: id, name: name, tools: tools.map { tool($0, server: id) })
    }

    @Test("A tool is offered as the server's short name, two underscores, and the tool's name")
    func plainNames() throws {
        let notes = Self.server("Notes", "search", "add-note")
        let table = ServerToolTable(servers: [notes, Self.server("My Files (work)", "read_file")])
        #expect(table.tools.map(\.offeredName) == ["Notes__search", "Notes__add-note", "My_Files_work__read_file"])

        // The way back is a lookup, and gives the server and the tool exactly.
        let found = try #require(table["Notes__add-note"])
        #expect(found.tool.id == MCPToolDescriptor.ID(serverID: notes.id, name: "add-note"))
        #expect(found.serverName == "Notes")
        #expect(
            found.reference
                == ToolCallServer(serverID: notes.id, serverName: "Notes", toolName: "add-note", toolTitle: nil)
        )
        #expect(found.spec.name == "Notes__add-note")
        // A name that only looks like one is not guessed at.
        #expect(table["Notes__search "] == nil)
        #expect(table["Notes__missing"] == nil)
        #expect(table["search"] == nil)
        #expect(ServerToolTable(servers: []).tools.isEmpty)
    }

    @Test(
        "A server's short name keeps letters, digits and hyphens, and joins the rest with one underscore",
        arguments: [
            ("Notes", "Notes"),
            ("my server", "my_server"),
            ("  spaced   out  ", "spaced_out"),
            ("a__b", "a_b"),
            ("_lead_and_trail_", "lead_and_trail"),
            ("git-hub", "git-hub"),
            ("Café ☕ 2", "Caf_2"),
            ("日本語", "server"),
            ("", "server"),
            ("!!!", "server"),
            ("abcdefghijklmnopqrstuvwxyz0123456789", "abcdefghijklmnopqrstuvwx"),
            ("abcdefghijklmnopqrstuvw xyz", "abcdefghijklmnopqrstuvw"),
        ]
    )
    func slugs(name: String, slug: String) {
        #expect(ServerToolTable.slug(name) == slug)
        #expect(!ServerToolTable.slug(name).contains("__"))
    }

    @Test("Servers whose names shorten alike, and tools whose names clean up alike, are numbered in order")
    func collisions() {
        let table = ServerToolTable(servers: [
            Self.server("my server", "run"),
            Self.server("my_server", "run"),
            Self.server("my server 2", "run"),
            Self.server("My.Server", "a.b", "a b", "a_b", "a_b_2"),
        ])
        #expect(
            table.tools.map(\.offeredName) == [
                "my_server__run",
                "my_server_2__run",
                // Its own short name was taken by the numbered one before it.
                "my_server_2_2__run",
                "My_Server__a_b", "My_Server__a_b_2", "My_Server__a_b_3", "My_Server__a_b_2_2",
            ]
        )
        // Every name is unique, and each leads back to its own tool.
        #expect(Set(table.tools.map(\.offeredName)).count == table.tools.count)
        #expect(table["My_Server__a_b_2"]?.tool.name == "a b")
        #expect(table["My_Server__a_b_2_2"]?.tool.name == "a_b_2")
        // The same servers in the same order always get the same names.
        #expect(table == table)
    }

    @Test("A name is cut to 64 characters, and stays unique when the cut makes two alike")
    func longNames() {
        let long = String(repeating: "x", count: 80)
        let table = ServerToolTable(servers: [
            Self.server("abcdefghijklmnopqrstuvwxyz", long + "1", long + "2", "", "tool")
        ])
        let names = table.tools.map(\.offeredName)
        #expect(names.allSatisfy { $0.count <= 64 })
        #expect(names[0] == "abcdefghijklmnopqrstuvwx__" + String(repeating: "x", count: 38))
        #expect(names[1] == "abcdefghijklmnopqrstuvwx__" + String(repeating: "x", count: 36) + "_2")
        // A tool with no name at all still gets one, and it does not take another's.
        #expect(names[2] == "abcdefghijklmnopqrstuvwx__tool")
        #expect(names[3] == "abcdefghijklmnopqrstuvwx__tool_2")
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        #expect(names.allSatisfy { $0.allSatisfy(allowed.contains) })
    }

    @Test("No built-in tool's name can be mistaken for a server tool's")
    func builtInNamesCannotCollide() {
        for kind in ToolKind.allCases {
            #expect(!kind.rawValue.contains(ServerToolTable.separator), "\(kind.rawValue)")
        }
        #expect(!ToolLoop.unreadableToolName.contains(ServerToolTable.separator))
        // Every offered name has the separator, whatever the server and the tool are called.
        let table = ServerToolTable(servers: [Self.server("read_file", "read_file"), Self.server("", "")])
        #expect(table.tools.map(\.offeredName) == ["read_file__read_file", "server__tool"])
        #expect(table.tools.allSatisfy { ToolKind(rawValue: $0.offeredName) == nil })
    }

    @Test(
        "Web search hints name only the arguments this server offers",
        arguments: [["query", "objective", "numResults"], ["query", "numResults"], ["query"], []]
    )
    func webSearchArguments(_ names: [String]) {
        let id = UUID()
        let properties: [String: JSONValue] = [
            "query": ["type": "string"], "objective": ["type": "string"], "numResults": ["type": "number"],
        ]
        var schema: [String: JSONValue] = ["type": "object", "additionalProperties": false]
        if !names.isEmpty {
            schema["properties"] = .object(properties.filter { names.contains($0.key) })
        }
        let tool = Self.tool("web_search_exa", server: id, schema: schema)
        let table = ServerToolTable(servers: [.init(id: id, name: "Exa", tools: [tool])])
        let prompt = ToolSessionProfile(.agent).systemPrompt(workingFolder: nil, serverTools: table.tools)
        #expect(prompt.contains("Use Exa__web_search_exa"))
        for name in properties.keys {
            #expect(prompt.contains(name) == names.contains(name))
        }
        #expect(prompt.contains("public information. Searches leave this Mac.") == names.isEmpty)
    }

    @Test("The system prompt gets a few words of each description, not the whole of it")
    func briefs() {
        let id = UUID()
        func brief(_ description: String, title: String? = nil, limit: Int = 80) -> String {
            let tool = Self.tool("t", server: id, title: title, description: description)
            return OfferedServerTool(offeredName: "S__t", serverName: "S", tool: tool).brief(maxLength: limit)
        }
        #expect(brief("Search the notes. Returns the matching lines.") == "Search the notes")
        #expect(brief("Search   the\tnotes\nSecond line.") == "Search the notes")
        #expect(brief("One sentence.") == "One sentence")
        #expect(brief("No full stop") == "No full stop")
        #expect(brief("Twelve words of which only a few fit in here", limit: 12) == "Twelve words…")
        #expect(brief("", title: "Add a Note") == "Add a Note")
        #expect(brief("") == "a tool of S")
        #expect(brief("\n\n") == "a tool of S")
        // Whatever of a server's goes into the app's own instructions is one line: a title
        // with line breaks or control characters in it adds no lines to the prompt.
        #expect(brief("", title: "Add\na note\r\n\tnow\u{0}\u{1B}!") == "Add a note now !")
        #expect(brief("", title: " \n ") == "a tool of S")
        let tool = Self.tool("t", server: id)
        let named = OfferedServerTool(offeredName: "S__t", serverName: "My\nServer", tool: tool)
        #expect(named.brief(maxLength: 80) == "a tool of My Server")
        #expect(OfferedServerTool.oneLine("a\u{7}b  c\nd") == "a b c d")
    }

    @Test("A call must give what the schema requires, and nothing else is checked")
    func requiredArguments() throws {
        let id = UUID()
        let schema: [String: JSONValue] = [
            "type": "object",
            "properties": ["query": ["type": "string"], "limit": ["type": "integer"], "mode": [:]],
            "required": ["query", "mode"],
        ]
        let tool = OfferedServerTool(
            offeredName: "Notes__search",
            serverName: "Notes",
            tool: Self.tool("search", server: id, schema: schema)
        )
        #expect(tool.requiredArguments == ["query", "mode"])
        #expect(
            tool.usage
                == "Arguments of Notes__search: query (string, required), mode (required), limit (integer, optional)."
        )
        // Given, whatever its type or value: the server is the judge.
        try tool.check(ToolCall(name: "Notes__search", arguments: ["query": 7, "mode": nil, "extra": true]))

        #expect(throws: ToolFailure.self) { try tool.check(ToolCall(name: "Notes__search", arguments: ["limit": 3])) }
        do {
            try tool.check(ToolCall(name: "Notes__search", arguments: ["mode": "all"]))
            Issue.record("A call without a required argument passed")
        } catch {
            #expect(
                error.message
                    == "The call to Notes__search is not valid:\n- Missing required argument \"query\".\n"
                    + tool.usage
            )
        }

        // A number JSON cannot write cannot be sent, or shown as it would be sent.
        for bad in [JSONValue.double(.infinity), .array([1, .double(.nan)]), .object(["deep": [.double(-.infinity)]])] {
            do {
                try tool.check(ToolCall(name: "Notes__search", arguments: ["query": "x", "mode": bad]))
                Issue.record("A call with a number that cannot be sent passed")
            } catch {
                #expect(
                    error.message.contains(
                        "- A number in the arguments is infinite or not a number, which cannot be sent."
                    )
                )
                #expect(!error.message.contains("Missing required"))
            }
        }
        #expect(!JSONValue.object(["a": [1, 2.5, "x", nil, true]]).hasNonFiniteNumber)

        // A schema that requires nothing, or says nothing, accepts every call.
        let free = OfferedServerTool(offeredName: "S__t", serverName: "S", tool: Self.tool("t", server: id))
        #expect(free.requiredArguments.isEmpty)
        #expect(free.usage == "S__t takes no arguments.")
        try free.check(ToolCall(name: "S__t"))
        let odd = OfferedServerTool(
            offeredName: "S__t",
            serverName: "S",
            tool: Self.tool("t", server: id, schema: ["required": "query"])
        )
        #expect(odd.requiredArguments.isEmpty)
    }

    @Test("The context cost of tool definitions is estimated from their size, and says so")
    func approximateTokens() {
        let id = UUID()
        #expect(ServerToolTable.approximateTokens(of: []) == 0)
        let small = Self.tool("t", server: id)
        let large = Self.tool(
            "search",
            server: id,
            description: String(repeating: "word ", count: 200),
            schema: ["type": "object", "properties": ["query": ["type": "string", "description": "What to find"]]]
        )
        let one = ServerToolTable.approximateTokens(of: [small])
        let two = ServerToolTable.approximateTokens(of: [small, large])
        // The definition as JSON, in bytes, at three and a half bytes to the token.
        let bytes = ToolSpec(name: "t", description: "", parameters: ["type": "object"]).functionSchema.jsonString()
            .utf8.count
        #expect(one == Int((Double(bytes) / 3.5).rounded(.up)))
        #expect(two > one + 250)
        // The six built-in definitions come to about what was measured for them on a real
        // model (roughly 1,300 of the 1,650 tokens in docs/spec/agent-tools.md, "The
        // context window"), which is what the divisor was chosen from.
        let builtIn = ToolKind.allCases.map { kind in
            Self.tool(kind.rawValue, server: id, description: kind.spec.description, schema: kind.spec.parameters)
        }
        #expect((1_000...1_600).contains(ServerToolTable.approximateTokens(of: builtIn)))
    }
}
