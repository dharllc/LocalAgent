import AppCore
import Foundation
import System
import Testing

@testable import Persistence

/// Servers the tests save, with values that are awkward to store.
enum ServerSamples {
    /// Arguments with spaces, quotes and other alphabets, a variable that could be a
    /// secret, a tool switched off.
    static func awkward(name: String = "Notes-X1Z4") -> MCPServerConfiguration {
        MCPServerConfiguration(
            name: name,
            command: "/opt/tools/notes-server-C7Q2",
            arguments: ["--vault", "My \"Vault\" A5K8", "日本語-ARG", ""],
            environment: ["NOTES_KEY_R2D9": "secret-value-T6M1", "EMPTY": ""],
            isEnabled: true,
            disabledTools: ["purge-W3E7"]
        )
    }

    static func tool(_ server: MCPServerConfiguration, _ name: String) -> MCPToolDescriptor.ID {
        MCPToolDescriptor.ID(serverID: server.id, name: name)
    }
}

/// A temporary folder holding a servers file, removed when released.
final class ServerFolder: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "ServerFileStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var file: URL { url.appending(path: "mcp.json", directoryHint: .notDirectory) }

    func write(_ text: String) throws {
        try Data(text.utf8).write(to: file)
    }

    var text: String? {
        FileManager.default.contents(atPath: file.path(percentEncoded: false)).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    var exists: Bool { FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }
}

/// Counts the signals of a change stream.
actor SignalCounter {
    private(set) var count = 0
    private var task: Task<Void, Never>?

    func follow(_ stream: AsyncStream<Void>) {
        task = Task { for await _ in stream { self.count += 1 } }
    }

    private func bump() { count += 1 }

    func settled() async -> Int {
        for _ in 0..<200 { await Task.yield() }
        return count
    }

    deinit { task?.cancel() }
}

@Suite("Server identity")
struct ServerIdentityTests {
    @Test("A server's identifier is made from its name, the same every time")
    func deterministic() {
        // Fixed values: every saved permission and every chat's servers depend on them.
        #expect(MCPServerIdentity.id(forName: "Notes") == MCPServerIdentity.id(forName: "Notes"))
        #expect(MCPServerIdentity.id(forName: "filesystem").uuidString == Self.expected["filesystem"])
        #expect(MCPServerIdentity.id(forName: "Notes").uuidString == Self.expected["Notes"])
        #expect(MCPServerIdentity.id(forName: "").uuidString == Self.expected[""])
        // Letter case tells names apart; the Unicode form of the same letters does not.
        #expect(MCPServerIdentity.id(forName: "notes") != MCPServerIdentity.id(forName: "Notes"))
        #expect(MCPServerIdentity.id(forName: "caf\u{E9}") == MCPServerIdentity.id(forName: "cafe\u{301}"))
        // A valid UUID of the kind kept for values an application derives: version 8.
        let id = MCPServerIdentity.id(forName: "Notes")
        #expect(id.uuid.6 >> 4 == 8)
        #expect(id.uuid.8 >> 6 == 2)
        // A configuration takes its name's identifier unless it is given another.
        #expect(MCPServerConfiguration(name: "Notes", command: "x").id == id)
        let other = UUID()
        #expect(MCPServerConfiguration(id: other, name: "Notes", command: "x").id == other)
        #expect(MCPServerEntry(MCPServerConfiguration(id: other, name: "Notes", command: "x")).id == id)
    }

    static let expected: [String: String] = [
        "filesystem": "FB3105CD-B293-8458-8DE3-04D087AE5C9E", "Notes": "38A944C5-8807-84EB-AA0E-9123D2EEFA97",
        "": "D38962C7-DE77-8FE0-9821-179EFF964A7C",
    ]

    @Test("An entry is a server, or the reason it is not one")
    func entries() {
        let usable = MCPServerEntry(MCPServerConfiguration(name: "Notes", command: "notes"))
        #expect(usable.isUsable)
        #expect(usable.reason == nil)
        #expect(usable.configuration?.name == "Notes")
        let remote = MCPServerEntry(name: "Remote")
        #expect(!remote.isUsable)
        #expect(remote.reason == MCPServerEntry.notSupportedReason)
        #expect(remote.id == MCPServerIdentity.id(forName: "Remote"))
        let broken = MCPServerEntry(name: "Broken", invalid: "The entry has no \"command\".")
        #expect(broken.configuration == nil)
        #expect(broken.reason == "The entry has no \"command\".")
        let list = MCPServerList(entries: [usable, remote, broken])
        #expect(list.servers.map(\.name) == ["Notes"])
        #expect(MCPServerFileProblem(message: "Bad.").description == "Bad.")
        #expect(MCPServerFileProblem(message: "Bad.", line: 4, column: 12).description == "Line 4, column 12: Bad.")
    }
}

@Suite("The servers file")
struct ServerFileStoreTests {
    let folder: ServerFolder
    let store: ServerFileStore

    init() throws {
        folder = try ServerFolder()
        store = ServerFileStore(fileURL: folder.file)
    }

    // MARK: Reading

    @Test("A file that is not there, or is empty, holds no servers, and that is not a problem")
    func missingFile() async throws {
        #expect(await store.list() == MCPServerList())
        #expect(store.fileURL == folder.file)
        try folder.write("  \n")
        await store.reload()
        #expect(await store.list() == MCPServerList())
        #expect(await store.servers().isEmpty)
    }

    @Test("The standard shape is read, in the file's order, with the app's two extra keys")
    func standardShape() async throws {
        try folder.write(
            """
            {
              "theme": "dark",
              "mcpServers": {
                "zeta": {"command": "npx", "args": ["-y", "@example/zeta", 8080, true], "env": {"KEY": "v", "PORT": 3}},
                "alpha": {"command": "/usr/bin/alpha", "disabled": true, "disabledTools": ["wipe", "drop"], "type": "stdio"},
                "middle": {"command": "uvx", "args": [], "env": {}, "disabled": false, "note": null}
              }
            }
            """
        )
        let list = await store.list()
        #expect(list.problem == nil)
        #expect(list.entries.map(\.name) == ["zeta", "alpha", "middle"])
        let zeta = try #require(list.entries[0].configuration)
        #expect(zeta.id == MCPServerIdentity.id(forName: "zeta"))
        #expect(zeta.command == "npx")
        // A number or true/false among the arguments and values is taken as its text.
        #expect(zeta.arguments == ["-y", "@example/zeta", "8080", "true"])
        #expect(zeta.environment == ["KEY": "v", "PORT": "3"])
        #expect(zeta.isEnabled)
        let alpha = try #require(list.entries[1].configuration)
        #expect(!alpha.isEnabled)
        #expect(alpha.disabledTools == ["wipe", "drop"])
        #expect(list.entries[2].configuration == MCPServerConfiguration(name: "middle", command: "uvx"))
        #expect(list.servers.count == 3)
    }

    @Test("An entry the app cannot use is reported with its reason and does not affect the others")
    func unusableEntries() async throws {
        try folder.write(
            """
            {"mcpServers": {
              "remote": {"url": "example.invalid/mcp"},
              "sse": {"command": "x", "type": "sse"},
              "streaming": {"command": "x", "transport": "streamable-http"},
              "good": {"command": "good"},
              "nothing": {},
              "text": "npx",
              "badCommand": {"command": 7},
              "blank": {"command": "  "},
              "badArgs": {"command": "x", "args": "one two"},
              "nestedArgs": {"command": "x", "args": [["a"]]},
              "badEnv": {"command": "x", "env": ["A=1"]},
              "badEnvValue": {"command": "x", "env": {"A": {}}},
              "badDisabled": {"command": "x", "disabled": "yes"},
              "badTools": {"command": "x", "disabledTools": [1]},
              "badType": {"command": "x", "type": 5},
              " ": {"command": "x"}
            }}
            """
        )
        let list = await store.list()
        #expect(list.problem == nil)
        #expect(list.servers.map(\.name) == ["good"])
        let reasons = Dictionary(uniqueKeysWithValues: list.entries.map { ($0.name, $0.status) })
        let notSupported = MCPServerEntry.Status.notSupported(reason: MCPServerEntry.notSupportedReason)
        #expect(reasons["remote"] == notSupported)
        #expect(reasons["sse"] == notSupported)
        #expect(reasons["streaming"] == notSupported)
        #expect(reasons["nothing"] == .invalid(reason: "The entry has no \"command\"."))
        #expect(reasons["text"] == .invalid(reason: "The entry is not a JSON object."))
        #expect(reasons["badCommand"] == .invalid(reason: "\"command\" must be text."))
        #expect(reasons["blank"] == .invalid(reason: "\"command\" is empty."))
        #expect(reasons["badArgs"] == .invalid(reason: "\"args\" must be a list of text values."))
        #expect(reasons["nestedArgs"] == .invalid(reason: "\"args\" must be a list of text values."))
        #expect(reasons["badEnv"] == .invalid(reason: "\"env\" must be an object of names and text values."))
        #expect(reasons["badEnvValue"] == .invalid(reason: "\"env\" must be an object of names and text values."))
        #expect(reasons["badDisabled"] == .invalid(reason: "\"disabled\" must be true or false."))
        #expect(reasons["badTools"] == .invalid(reason: "\"disabledTools\" must be a list of tool names."))
        #expect(reasons["badType"] == .invalid(reason: "\"type\" must be text."))
        #expect(reasons[" "] == .invalid(reason: "The entry has no name."))

        // The check every route shares: what an edit of the file gets wrong is red too.
        try folder.write(
            """
            {"mcpServers": {
              "equals": {"command": "x", "env": {"A=B": "1"}},
              "unnamed": {"command": "x", "env": {"": "1"}},
              "fine": {"command": "x", "env": {"A": "="}}
            }}
            """
        )
        await store.reload()
        let checked = await store.list()
        #expect(checked.servers.map(\.name) == ["fine"])
        #expect(checked.entries[0].reason == "The environment variable name \"A=B\" has \"=\" in it.")
        #expect(checked.entries[1].reason == "An environment variable has no name.")
        await #expect(throws: MCPServerStoreError.invalid("The command is empty.")) {
            try await store.saveServer(MCPServerConfiguration(name: "blank", command: " "))
        }
        await #expect(throws: MCPServerStoreError.invalid("The command is empty.")) {
            try await store.replaceServer(named: "fine", with: MCPServerConfiguration(name: "fine", command: " "))
        }
    }

    @Test(
        "A file that is not JSON, or not this shape, is a problem with its place",
        arguments: [
            ("{\"mcpServers\": {\"a\": {\"command\": \"x\",}}}", 1, 38),
            ("{\n  \"mcpServers\": {\n    \"a\": {\"command\" \"x\"}\n  }\n}", 3, 21),
            ("{\"mcpServers\": {", 1, 17),
            ("{\"a\": 1, \"a\": 2}", 1, 10),
            ("not json", 1, 1),
            ("{\"mcpServers\": {}} trailing", 1, 20),
        ]
    )
    func notJSON(text: String, line: Int, column: Int) async throws {
        try folder.write(text)
        let problem = try #require(await store.list().problem)
        #expect(problem.line == line)
        #expect(problem.column == column)
        #expect(problem.description.hasPrefix("Line \(line), column \(column): "))
    }

    @Test("JSON of another shape is a problem without a place")
    func wrongShape() async throws {
        for text in ["[1, 2]", "\"mcpServers\"", "{\"mcpServers\": [\"a\"]}", "{\"mcpServers\": 5}"] {
            try folder.write(text)
            await store.reload()
            let problem = try #require(await store.list().problem, "\(text)")
            #expect(problem.line == nil)
            #expect([ServerFileDocument.wrongShape, ServerFileDocument.serversNotAnObject].contains(problem.message))
        }
        // A file with other keys and no servers is fine: it has none. So is a null.
        for text in ["{\"theme\": \"dark\"}", "{\"mcpServers\": null}"] {
            try folder.write(text)
            await store.reload()
            #expect(await store.list() == MCPServerList())
        }
        // Something at the path that is not a file cannot be opened.
        try FileManager.default.removeItem(at: folder.file)
        try FileManager.default.createDirectory(at: folder.file, withIntermediateDirectories: false)
        await store.reload()
        #expect(await store.list().problem?.message == ServerFileStore.cannotOpen)
    }

    @Test("A broken file loses nothing: the last good read stays, and the app does not write the file")
    func brokenFileKeepsTheLastGoodRead() async throws {
        let notes = ServerSamples.awkward()
        try await store.saveServer(notes)
        #expect(await store.servers() == [notes])
        let counter = SignalCounter()
        await counter.follow(store.serverChanges())
        await Task.yield()

        let broken = "{\"mcpServers\": {\"Notes-X1Z4\": {\"command\": "
        try folder.write(broken)
        await store.reload()
        let list = await store.list()
        #expect(list.servers == [notes], "the servers known stay in effect")
        #expect(list.problem?.line == 1)
        #expect(await counter.settled() == 1)

        // Nothing is written while the file cannot be read: not a save, not a removal.
        var other = notes
        other.isEnabled = false
        for write in [
            { try await store.saveServer(other) },
            { try await store.saveServer(MCPServerConfiguration(name: "New", command: "new")) },
            { try await store.replaceServer(named: notes.name, with: other) },
            { try await store.removeServer(notes.id) },
        ] {
            do {
                try await write()
                Issue.record("A file that cannot be read was written")
            } catch let error as MCPServerStoreError {
                guard case .fileUnreadable(let problem) = error else {
                    Issue.record("\(error)")
                    continue
                }
                #expect(problem == list.problem)
                #expect(error.message.hasPrefix("mcp.json cannot be read, so it was not changed. Line 1, column"))
            }
        }
        #expect(folder.text == broken)
        #expect(await store.servers() == [notes])

        // Put right, by whoever broke it, the problem goes and writing works again.
        try folder.write("{\"mcpServers\": {\"Notes-X1Z4\": {\"command\": \"fixed\"}}}")
        await store.reload()
        #expect(await store.list().problem == nil)
        #expect(await store.servers().map(\.command) == ["fixed"])
        try await store.saveServer(MCPServerConfiguration(name: "New", command: "new"))
        #expect(await store.servers().map(\.name) == ["Notes-X1Z4", "New"])
    }

    // MARK: Writing

    @Test("Both the first save and a replacement keep new contents private until published", arguments: [false, true])
    func privateWrite(replacing: Bool) throws {
        if replacing {
            try folder.write("previous contents")
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: folder.file.path)
        }
        try ServerFileStore.writePrivately(to: folder.file) { file in
            #expect(try file.stat().permissions == .ownerReadWrite)
            _ = try file.writeAll("new contents".utf8)
            #expect(folder.text == (replacing ? "previous contents" : nil))
        }
        #expect(folder.text == "new contents")
        #expect(try FilePath(folder.file.path).stat().permissions == .ownerReadWrite)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == ["mcp.json"])
    }

    @Test("A failed write or rename removes the private temporary file and keeps the original")
    func privateWriteFailure() throws {
        try folder.write("previous contents")
        #expect(throws: CancellationError.self) {
            try ServerFileStore.writePrivately(to: folder.file) { file in
                _ = try file.writeAll("partial contents".utf8)
                throw CancellationError()
            }
        }
        let directory = folder.url.appending(path: "directory", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(throws: MCPServerStoreError.writeFailed) {
            try ServerFileStore.writePrivately(to: directory) { _ in }
        }
        #expect(throws: MCPServerStoreError.writeFailed) {
            try ServerFileStore.writePrivately(to: folder.file.appending(path: "impossible")) { _ in }
        }
        #expect(folder.text == "previous contents")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.url.path).sorted() == ["directory", "mcp.json"]
        )
    }

    @Test("A server saved is written to the file, readable by the user only, and read back exactly")
    func roundTrip() async throws {
        let notes = ServerSamples.awkward()
        #expect(!folder.exists)
        try await store.saveServer(notes)
        #expect(await store.servers() == [notes])
        // Another store over the same file, as after a relaunch, reads the same.
        #expect(await ServerFileStore(fileURL: folder.file).servers() == [notes])
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.file.path(percentEncoded: false))
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        // Indented, the keys of an entry in a fixed order, so a change reads well as a diff.
        #expect(
            folder.text == """
                {
                  "mcpServers": {
                    "Notes-X1Z4": {
                      "command": "/opt/tools/notes-server-C7Q2",
                      "args": [
                        "--vault",
                        "My \\"Vault\\" A5K8",
                        "日本語-ARG",
                        ""
                      ],
                      "env": {
                        "EMPTY": "",
                        "NOTES_KEY_R2D9": "secret-value-T6M1"
                      },
                      "disabledTools": [
                        "purge-W3E7"
                      ]
                    }
                  }
                }

                """
        )
        // Saving what is there already writes nothing and signals nothing.
        let counter = SignalCounter()
        await counter.follow(store.serverChanges())
        await Task.yield()
        let before = try FileManager.default.attributesOfItem(atPath: folder.file.path(percentEncoded: false))[
            .modificationDate
        ]
        try await store.saveServer(notes)
        #expect(await counter.settled() == 0)
        #expect(
            try FileManager.default.attributesOfItem(atPath: folder.file.path(percentEncoded: false))[.modificationDate]
                as? Date == before as? Date
        )
        // The folder is made if it is not there.
        let deep = ServerFileStore(fileURL: folder.url.appending(path: "a/b/mcp.json"))
        try await deep.saveServer(notes)
        #expect(await deep.servers() == [notes])
    }

    @Test("Rewriting keeps what the app does not understand: unknown keys, other entries, the order")
    func rewritePreservesTheRest() async throws {
        try folder.write(
            """
            {
              "$schema": "x",
              "mcpServers": {
                "remote": {"url": "example.invalid/mcp", "headers": {"A": "b"}},
                "notes": {"command": "notes", "args": ["--old"], "autoApprove": ["search"], "env": {"B": "2", "A": "1"}},
                "broken": {"args": 5}
              },
              "other": [1, 2.50, {"deep": null}]
            }
            """
        )
        var notes = try #require(await store.servers().first)
        #expect(notes.name == "notes")
        notes.arguments = ["--new", "path with space"]
        notes.isEnabled = false
        notes.disabledTools = ["wipe"]
        notes.environment["C"] = "3"
        try await store.saveServer(notes)
        try await store.saveServer(MCPServerConfiguration(name: "added", command: "uvx", arguments: ["thing"]))

        #expect(
            folder.text == """
                {
                  "$schema": "x",
                  "mcpServers": {
                    "remote": {
                      "url": "example.invalid/mcp",
                      "headers": {
                        "A": "b"
                      }
                    },
                    "notes": {
                      "command": "notes",
                      "args": [
                        "--new",
                        "path with space"
                      ],
                      "autoApprove": [
                        "search"
                      ],
                      "env": {
                        "B": "2",
                        "A": "1",
                        "C": "3"
                      },
                      "disabled": true,
                      "disabledTools": [
                        "wipe"
                      ]
                    },
                    "broken": {
                      "args": 5
                    },
                    "added": {
                      "command": "uvx",
                      "args": [
                        "thing"
                      ]
                    }
                  },
                  "other": [
                    1,
                    2.50,
                    {
                      "deep": null
                    }
                  ]
                }

                """
        )
        #expect(await store.list().entries.map(\.name) == ["remote", "notes", "broken", "added"])

        // Switched on again, and its lists emptied: the keys go, the unknown one stays.
        notes.isEnabled = true
        notes.disabledTools = []
        notes.arguments = []
        notes.environment = [:]
        try await store.saveServer(notes)
        let entry = try #require(folder.text)
        #expect(
            entry.contains(
                "\"notes\": {\n      \"command\": \"notes\",\n      \"autoApprove\": [\n        \"search\"\n      ]\n    }"
            )
        )

        // An invalid entry can be made a server by saving one under its name; a server
        // reached at a web address is left as it is.
        try await store.saveServer(MCPServerConfiguration(name: "broken", command: "fixed"))
        #expect(await store.servers().map(\.name) == ["notes", "broken", "added"])
        await #expect(throws: MCPServerStoreError.notSupported("remote")) {
            try await store.saveServer(MCPServerConfiguration(name: "remote", command: "x"))
        }
        #expect(MCPServerStoreError.notSupported("remote").message.contains("not a local server"))
        // A file with no "mcpServers" gets it after what is there.
        try folder.write("{\"theme\": \"dark\"}")
        try await store.saveServer(MCPServerConfiguration(name: "first", command: "x"))
        #expect(folder.text?.hasPrefix("{\n  \"theme\": \"dark\",\n  \"mcpServers\": {\n    \"first\"") == true)
    }

    @Test("Repair removes malformed transport fields while preserving stdio and leaving remote entries alone")
    func repairMalformedTransport() async throws {
        try folder.write(
            """
            {"mcpServers": {
              "partial": {"type": "stdio", "transport": 5, "custom": "keep"},
              "both": {"type": false, "transport": {}},
              "remote": {"type": false, "transport": "sse"}
            }}
            """
        )
        let entries = await store.list().entries
        let repaired = ["partial", "both"].map { MCPServerConfiguration(name: $0, command: "local") }
        let additions = zip(repaired, entries).map { MCPServerAddition($0, replacing: $1) }
        #expect(try await store.addServers(additions) == [.replaced, .replaced])
        #expect(await ServerFileStore(fileURL: folder.file).servers() == repaired)
        let text = try #require(folder.text)
        let map = try #require(try OrderedJSON.parse(text)["mcpServers"])
        #expect(map["partial"]?["type"] == .string("stdio"))
        #expect(map["partial"]?["transport"] == nil)
        #expect(map["partial"]?["custom"] == .string("keep"))
        #expect(map["both"]?["type"] == nil)
        #expect(map["both"]?["transport"] == nil)
        await #expect(throws: MCPServerStoreError.notSupported("remote")) {
            try await store.saveServer(MCPServerConfiguration(name: "remote", command: "local"))
        }
        #expect(folder.text == text)
    }

    @Test("Renaming keeps the entry's place and makes it another server; a taken name is refused")
    func renaming() async throws {
        let permissions = InMemoryMCPServerStore()
        let store = ServerFileStore(fileURL: folder.file, permissions: permissions)
        let first = MCPServerConfiguration(name: "first", command: "one")
        let second = MCPServerConfiguration(name: "second", command: "two")
        try await store.saveServer(first)
        try await store.saveServer(second)
        await permissions.setPermissionMode(.alwaysAllow, forTool: ServerSamples.tool(first, "search"))
        await permissions.setPermissionMode(.alwaysAllow, forTool: ServerSamples.tool(second, "search"))

        // The same name: an edit in place, and the tools' permissions stay.
        var edited = first
        edited.command = "uno"
        try await store.replaceServer(named: "first", with: edited)
        #expect(await permissions.toolsWithAlwaysAllow().count == 2)

        var renamed = edited
        renamed.name = "primero"
        try await store.replaceServer(named: "first", with: renamed)
        let servers = await store.servers()
        #expect(servers.map(\.name) == ["primero", "second"])
        #expect(servers[0].id == MCPServerIdentity.id(forName: "primero"))
        #expect(servers[0].id != first.id)
        #expect(servers[0].command == "uno")
        // The old server's tools ask again; the other server's are untouched.
        #expect(await permissions.toolsWithAlwaysAllow() == [ServerSamples.tool(second, "search")])

        await #expect(throws: MCPServerStoreError.nameTaken("second")) {
            try await store.replaceServer(named: "primero", with: second)
        }
        await #expect(throws: MCPServerStoreError.serverNotFound("gone")) {
            try await store.replaceServer(named: "gone", with: second)
        }
        #expect(MCPServerStoreError.nameTaken("second").message == "There is already a server named \"second\".")
        #expect(MCPServerStoreError.serverNotFound("gone").message == "There is no server named \"gone\".")
        #expect(MCPServerStoreError.writeFailed.message == "mcp.json could not be written.")
    }

    @Test("Removing a server takes its entry out of the file and its tools' permissions with it")
    func removing() async throws {
        let permissions = InMemoryMCPServerStore()
        let store = ServerFileStore(fileURL: folder.file, permissions: permissions)
        let notes = ServerSamples.awkward()
        let other = MCPServerConfiguration(name: "Other", command: "other")
        try await store.saveServer(notes)
        try await store.saveServer(other)
        await permissions.setPermissionMode(.alwaysAllow, forTool: ServerSamples.tool(notes, "search"))
        await permissions.setPermissionMode(.alwaysAllow, forTool: ServerSamples.tool(other, "search"))

        try await store.removeServer(notes.id)
        #expect(await store.servers() == [other])
        #expect(await permissions.toolsWithAlwaysAllow() == [ServerSamples.tool(other, "search")])
        // Nothing of it is left in the file.
        let text = try #require(folder.text)
        for needle in ["Notes-X1Z4", "notes-server-C7Q2", "A5K8", "NOTES_KEY_R2D9", "secret-value-T6M1", "purge-W3E7"] {
            #expect(!text.contains(needle), "\(needle)")
        }
        // Removing a server that is not there is not an error, and changes nothing.
        try await store.removeServer(UUID())
        #expect(folder.text == text)
        // The rewrite left nothing beside the file: no temporary copy with the old values.
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.url.path(percentEncoded: false)) == ["mcp.json"]
        )
    }

    @Test("Delete everything removes the file itself, readable or not")
    func removeAll() async throws {
        try await store.saveServer(ServerSamples.awkward())
        let counter = SignalCounter()
        await counter.follow(store.serverChanges())
        await Task.yield()
        try await store.removeAll()
        #expect(!folder.exists)
        #expect(await store.list() == MCPServerList())
        #expect(await counter.settled() == 1)
        // Nothing to remove is not an error.
        try await store.removeAll()
        #expect(await counter.settled() == 1)

        try folder.write("{ secret-value-T6M1 not json")
        await store.reload()
        #expect(await store.list().problem != nil)
        try await store.removeAll()
        #expect(!folder.exists)
        #expect(await store.list() == MCPServerList())
    }

    @Test("A file that cannot be written says so and changes nothing")
    func writeFailure() async throws {
        // The file's "folder" is a file, so nothing can be made inside it.
        try folder.write("{}")
        let impossible = ServerFileStore(fileURL: folder.file.appending(path: "mcp.json"))
        await #expect(throws: MCPServerStoreError.writeFailed) {
            try await impossible.saveServer(MCPServerConfiguration(name: "a", command: "b"))
        }
        #expect(await impossible.servers().isEmpty)
    }

    // MARK: Changes from outside

    @Test("A change made outside the app is seen at the next reload: created, changed, replaced, deleted")
    func outsideChanges() async throws {
        let counter = SignalCounter()
        await counter.follow(store.serverChanges())
        await Task.yield()
        #expect(await store.list().entries.isEmpty)

        // Created.
        try folder.write("{\"mcpServers\": {\"a\": {\"command\": \"one\"}}}")
        await store.reload()
        #expect(await store.servers().map(\.command) == ["one"])
        #expect(await counter.settled() == 1)

        // Read again with nothing changed: no signal.
        await store.reload()
        #expect(await counter.settled() == 1)

        // Changed in place.
        try folder.write("{\"mcpServers\": {\"a\": {\"command\": \"two\"}}}")
        await store.reload()
        #expect(await store.servers().map(\.command) == ["two"])

        // Replaced by another file moved over it, as an editor saves.
        let beside = folder.url.appending(path: "mcp.json.tmp")
        try Data("{\"mcpServers\": {\"a\": {\"command\": \"three\"}, \"b\": {\"command\": \"x\"}}}".utf8).write(
            to: beside
        )
        _ = try FileManager.default.replaceItemAt(folder.file, withItemAt: beside)
        await store.reload()
        #expect(await store.servers().map(\.command) == ["three", "x"])

        // A change made outside since the last read is not written over by the app's own.
        try folder.write("{\"mcpServers\": {\"a\": {\"command\": \"four\"}, \"c\": {\"command\": \"y\"}}}")
        try await store.saveServer(MCPServerConfiguration(name: "d", command: "z"))
        #expect(await store.servers().map(\.name) == ["a", "c", "d"])
        #expect(await store.servers().first?.command == "four")

        // Deleted.
        try FileManager.default.removeItem(at: folder.file)
        await store.reload()
        #expect(await store.list() == MCPServerList())
        // Each change was signalled (a subscriber that falls behind is told once for several).
        #expect(await counter.settled() >= 2)

        // Whatever watches the folder for the app is kept alive by the store.
        await store.retain(counter)
    }

    // MARK: The in-memory twin

    @Test("The in-memory store behaves like the file's where they overlap")
    func inMemory() async throws {
        let memory = InMemoryMCPServerStore(servers: [MCPServerConfiguration(id: UUID(), name: "seed", command: "s")])
        #expect(memory.fileURL == nil)
        #expect(await memory.servers().map(\.id) == [MCPServerIdentity.id(forName: "seed")])
        let counter = SignalCounter()
        await counter.follow(memory.serverChanges())
        await Task.yield()

        let notes = ServerSamples.awkward()
        try await memory.saveServer(notes)
        try await memory.saveServer(notes)
        #expect(await memory.list().entries.map(\.name) == ["seed", "Notes-X1Z4"])
        #expect(await counter.settled() == 1)
        var edited = notes
        edited.isEnabled = false
        try await memory.saveServer(edited)
        #expect(await memory.servers().last == edited)

        await memory.setPermissionMode(.alwaysAllow, forTool: ServerSamples.tool(notes, "search"))
        try await memory.replaceServer(named: notes.name, with: edited)
        #expect(await memory.toolsWithAlwaysAllow().count == 1)
        var renamed = edited
        renamed.name = "Renamed"
        try await memory.replaceServer(named: notes.name, with: renamed)
        #expect(await memory.servers().map(\.name) == ["seed", "Renamed"])
        #expect(await memory.servers().last?.id == MCPServerIdentity.id(forName: "Renamed"))
        #expect(await memory.toolsWithAlwaysAllow().isEmpty)
        await #expect(throws: MCPServerStoreError.nameTaken("seed")) {
            try await memory.replaceServer(named: "Renamed", with: MCPServerConfiguration(name: "seed", command: "x"))
        }
        await #expect(throws: MCPServerStoreError.serverNotFound("gone")) {
            try await memory.replaceServer(named: "gone", with: renamed)
        }

        let renamedID = MCPServerIdentity.id(forName: "Renamed")
        await memory.setPermissionMode(.alwaysAllow, forTool: MCPToolDescriptor.ID(serverID: renamedID, name: "search"))
        await memory.removeServer(renamedID)
        await memory.removeServer(UUID())
        #expect(await memory.toolsWithAlwaysAllow().isEmpty)
        await memory.reload()
        await memory.removeAll()
        await memory.removeAll()
        #expect(await memory.list() == MCPServerList())
    }
}

@Suite("Saved permissions of server tools")
struct ToolPermissionStoreTests {
    @Test("Ask is no row; always allow is one; removing a server's removes only its own")
    func permissions() async throws {
        let disk = try await DiskDatabase()
        let store = disk.database.toolPermissions
        let notes = ServerSamples.awkward()
        let other = MCPServerConfiguration(name: "Other", command: "other")
        let search = ServerSamples.tool(notes, "search-J5H2")
        let counter = SignalCounter()
        await counter.follow(store.toolPermissionChanges())
        await Task.yield()

        #expect(try await store.permissionMode(forTool: search) == .ask)
        try await store.setPermissionMode(.ask, forTool: search)
        #expect(try disk.count("mcp_tool_permissions") == 0)
        try await store.setPermissionMode(.alwaysAllow, forTool: search)
        try await store.setPermissionMode(.alwaysAllow, forTool: search)
        try await store.setPermissionMode(.alwaysAllow, forTool: ServerSamples.tool(other, "search-J5H2"))
        #expect(try await store.permissionMode(forTool: search) == .alwaysAllow)
        #expect(try await store.toolsWithAlwaysAllow() == [search, ServerSamples.tool(other, "search-J5H2")])
        #expect(await counter.settled() == 2)
        #expect(try disk.directory.filesContaining("search-J5H2") == ["localagent.sqlite"])

        // A row whose mode this version does not know counts as ask.
        try RawDatabase.execute(disk.url, "UPDATE mcp_tool_permissions SET mode = 'sometimes'")
        #expect(try await store.permissionMode(forTool: search) == .ask)
        #expect(try await store.toolsWithAlwaysAllow().isEmpty)
        try RawDatabase.execute(disk.url, "UPDATE mcp_tool_permissions SET mode = 'always_allow'")

        try await store.removePermissions(ofServer: notes.id)
        try await store.removePermissions(ofServer: notes.id)
        #expect(try await store.toolsWithAlwaysAllow() == [ServerSamples.tool(other, "search-J5H2")])
        #expect(await counter.settled() == 3)
        // Revoking removes the row, and the tool's name from the file.
        try await store.setPermissionMode(.ask, forTool: ServerSamples.tool(other, "search-J5H2"))
        #expect(try disk.count("mcp_tool_permissions") == 0)
        #expect(try disk.directory.filesContaining("search-J5H2").isEmpty)
    }
}

@Suite("Delete everything and the servers file")
struct ServerFileErasureTests {
    @Test("Delete everything leaves nothing of a server in any file; the other two commands leave the file")
    func deletion() async throws {
        let disk = try await DiskDatabase()
        let file = disk.url.deletingLastPathComponent().appending(path: "mcp.json")
        let servers = ServerFileStore(fileURL: file, permissions: disk.database.toolPermissions)
        let eraser = AppDataEraser(database: disk.database.eraser, servers: servers)
        let notes = ServerSamples.awkward()
        try await servers.saveServer(notes)
        try await disk.database.toolPermissions.setPermissionMode(
            .alwaysAllow,
            forTool: ServerSamples.tool(notes, "search-J5H2")
        )
        let needles = [
            "Notes-X1Z4", "notes-server-C7Q2", "A5K8", "日本語-ARG", "NOTES_KEY_R2D9", "secret-value-T6M1", "purge-W3E7",
        ]
        // The search can find them.
        for needle in needles {
            #expect(try disk.directory.filesContaining(needle) == ["mcp.json"], "\(needle)")
        }
        #expect(try disk.directory.filesContaining("search-J5H2") == ["localagent.sqlite"])

        try await eraser.deleteAllChats()
        try await eraser.deleteAllAnalytics()
        #expect(await servers.servers() == [notes])
        #expect(try disk.count("mcp_tool_permissions") == 1)

        try await eraser.deleteEverything()
        #expect(await servers.list() == MCPServerList())
        #expect(try disk.count("mcp_tool_permissions") == 0)
        for needle in needles + ["search-J5H2"] {
            #expect(try disk.directory.filesContaining(needle).isEmpty, "\(needle)")
        }
        #expect(try disk.directory.filesContaining("mcpServers").isEmpty)
    }
}
