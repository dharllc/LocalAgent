import Foundation
import Testing

/// Hard rule 5 as a property of the source, not only of its behaviour: there is no way to
/// run a modifying tool that does not pass the permission gate.
///
/// The compiler already enforces most of this. The code that writes a file, starts a
/// command or calls a tool of an MCP server takes an `Authorization`, whose initializer is
/// `fileprivate` to `PermissionGate.swift`. These tests keep that arrangement from being
/// loosened quietly: they fail if the initializer is opened up, if an authorization is made
/// anywhere but in the gate's one function, if a file is written, a process started or a
/// server's tool called outside the three places that require an authorization, or if the
/// module's public surface grows a second way in.
@Suite("The gate cannot be bypassed")
struct GateStructureTests {
    /// This file is `Tests/AgentToolsTests/GateStructureTests.swift`.
    static let sources = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Sources/AgentTools", directoryHint: .isDirectory)

    /// Each source file's lines, with `//` comments removed.
    static func code() throws -> [String: [String]] {
        try code(in: sources)
    }

    /// The same for any folder of sources, every level of it. Keys are paths below the folder.
    static func code(in folder: URL) throws -> [String: [String]] {
        var files: [String: [String]] = [:]
        let root = folder.path(percentEncoded: false)
        for name in try FileManager.default.subpathsOfDirectory(atPath: root) where name.hasSuffix(".swift") {
            let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            files[name] = text.components(separatedBy: "\n").map { line in
                line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line
            }
        }
        return files
    }

    /// The Swift package's root, `core/`.
    static let repository = sources.deletingLastPathComponent().deletingLastPathComponent()

    /// The files in which `pattern` (a regular expression) matches a line of code.
    static func files(matching pattern: String) throws -> [String] {
        let expression = try NSRegularExpression(pattern: pattern)
        return try code().filter { _, lines in
            lines.contains { line in
                expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
            }
        }.keys.sorted()
    }

    @Test("The scan reads the module's sources and can find things in them")
    func readsTheSources() throws {
        let code = try Self.code()
        #expect(code.count >= 15)
        #expect(code.keys.contains("PermissionGate.swift"))
        #expect(code.keys.contains("ToolSession.swift"))
        #expect(try Self.files(matching: #"public actor ToolSession\b"#) == ["ToolSession.swift"])
        // Comments are not code.
        #expect(try Self.files(matching: "hard rule 5") == [])
    }

    @Test("An authorization can only be made in the gate's file, and is made in one place")
    func authorizationIsMadeInOnePlace() throws {
        let gate = try #require(try Self.code()["PermissionGate.swift"])
        #expect(gate.contains { $0.contains("fileprivate init(_ action: Action)") })
        // No other initializer, and nothing wider than fileprivate.
        let struct_ = try #require(gate.firstIndex { $0.contains("struct Authorization<Action: GatedAction>") })
        let body = gate[struct_...].prefix { !$0.hasPrefix("}") }
        #expect(body.filter { $0.contains("init(") }.count == 1)
        #expect(!gate[struct_].contains("public"))

        #expect(try Self.files(matching: #"\bAuthorization\("#) == ["PermissionGate.swift"])
        #expect(gate.filter { $0.contains("Authorization(") }.count == 1)
        // That one place is reached only after the gate said yes.
        let made = try #require(gate.firstIndex { $0.contains("return Authorization(action)") })
        #expect(gate[made - 1].contains("guard await allows(request) else { return nil }"))
    }

    @Test("Files are written and processes started only where an authorization is required")
    func effectsNeedAnAuthorization() throws {
        // Every way this module could change a file.
        let writes =
            #"\.write\(to:|createDirectory|createFile|removeItem|moveItem|copyItem|replaceItem|trashItem|FileHandle\(forWriting|forUpdating|setAttributes|createSymbolicLink|linkItem|\bfopen\b|\brename\(|\bunlink\(|\btruncate\("#
        #expect(try Self.files(matching: writes) == ["FileChange.swift"])
        // Every way it could start a process.
        let spawns = #"posix_spawn\(|posix_spawnp\(|\bProcess\(\)|NSTask|\bfork\(|\bexecv|\bsystem\(|\bpopen\("#
        #expect(try Self.files(matching: spawns) == ["CommandRunner.swift"])

        let code = try Self.code()
        let fileChange = try #require(code["FileChange.swift"]).joined(separator: "\n")
        let apply = try #require(fileChange.range(of: "static func apply("))
        #expect(fileChange[apply.upperBound...].contains("_ authorization: Authorization<PreparedFileChange>"))
        // Nothing before `apply` in the file writes anything: preparing only reads.
        for effect in [".write(to:", "createDirectory"] {
            #expect(!fileChange[..<apply.lowerBound].contains(effect), "\(effect) before apply")
        }

        // The only code that makes a `SpawnedProcess` is `CommandRunner.run`, which takes
        // its command from an authorization.
        #expect(try Self.files(matching: #"\bSpawnedProcess\("#) == ["CommandRunner.swift"])
        let runner = try #require(code["CommandRunner.swift"]).joined(separator: "\n")
        #expect(runner.components(separatedBy: "SpawnedProcess(").count == 2)
        #expect(runner.contains("_ authorization: Authorization<PreparedCommand>,"))
        #expect(
            runner.contains(
                "let command = authorization.action\n        let process = try SpawnedProcess(shell: shell, command: command.command"
            )
        )
    }

    @Test("A server's tool is called only where an authorization is required")
    func serverCallsNeedAnAuthorization() throws {
        // In this module, the manager's `callTool` is reached in one file, once.
        #expect(try Self.files(matching: #"\bcallTool\("#) == ["ServerToolCall.swift"])
        let code = try Self.code()
        let caller = try #require(code["ServerToolCall.swift"]).joined(separator: "\n")
        #expect(caller.components(separatedBy: "callTool(").count == 2)
        // That one place takes an authorization, and takes the server, the tool and the
        // arguments from inside it.
        let perform = try #require(caller.range(of: "static func perform("))
        let call = try #require(caller.range(of: "callTool("))
        #expect(perform.upperBound < call.lowerBound)
        let between = caller[perform.upperBound..<call.lowerBound]
        #expect(between.contains("_ authorization: Authorization<PreparedServerCall>,"))
        #expect(between.contains("let call = authorization.action"))
        #expect(!between.contains("static func"), "callTool is not in perform")
        let sent = caller[call.upperBound...].prefix(260)
        for argument in [
            "serverID: call.server.serverID", "name: call.server.toolName", "arguments: call.arguments",
        ] {
            #expect(sent.contains(argument), "\(argument)")
        }
        // Every call to a server's tool is a modifying call: the action that goes through
        // the gate names the tool, so the gate looks up that tool's setting and no other.
        #expect(caller.contains("struct PreparedServerCall: GatedAction"))
        #expect(caller.contains("var serverTool: MCPToolDescriptor.ID? {"))
        // The session reaches `perform` only with what the gate returned.
        let session = try #require(code["ToolSession.swift"]).joined(separator: "\n")
        #expect(session.components(separatedBy: "ServerToolCall.perform(").count == 2)
        #expect(
            session.contains(
                """
                guard let authorization = try await permission(for: prepared, call) else { return Self.denied(call) }
                        let outcome = await ServerToolCall.perform(authorization, using: servers.manager)
                """
            )
        )
        // Nothing else in this module speaks to a server: no connection is made and no
        // process launched here.
        #expect(
            try Self.files(matching: #"\bMCPConnection\b|\bProcessTransport\b|\bProcessLauncher\b|\.launch\("#) == []
        )
    }

    @Test("A skill is saved only where an authorization is required")
    func skillSavesNeedAnAuthorization() throws {
        // This module writes no skill itself: the skills folder is the store's. It asks
        // the store to change something in one file, in one function.
        let changes = #"\.importSkill\(|[sS]tore\.save\(|[sS]tore\.remove(All)?\("#
        #expect(try Self.files(matching: changes) == ["SkillAccess.swift"])
        let code = try Self.code()
        let access = try #require(code["SkillAccess.swift"]).joined(separator: "\n")
        let apply = try #require(access.range(of: "static func apply("))
        #expect(access[apply.upperBound...].contains("_ authorization: Authorization<PreparedSkillSave>,"))
        #expect(access[apply.upperBound...].contains("let save = authorization.action"))
        // Nothing before `apply` changes a skill: preparing only reads.
        for change in ["store.save(", ".importSkill("] {
            #expect(!access[..<apply.lowerBound].contains(change), "\(change) before apply")
            #expect(access.components(separatedBy: change).count == 2, "\(change) is called once")
        }
        // A skill is removed in one place too, which takes an authorization of its own
        // and takes the skill's name from inside it. Nothing removes them all.
        #expect(access.components(separatedBy: "store.remove(").count == 2)
        #expect(!access.contains("store.removeAll("))
        let remove = try #require(access.range(of: "static func remove("))
        let removed = try #require(access.range(of: "store.remove("))
        #expect(remove.upperBound < removed.lowerBound)
        let between = access[remove.upperBound..<removed.lowerBound]
        #expect(between.contains("_ authorization: Authorization<PreparedSkillRemoval>,"))
        #expect(between.contains("let removal = authorization.action"))
        #expect(!between.contains("static func"), "store.remove is not in remove")
        #expect(access[removed.upperBound...].hasPrefix("removal.name)"))
        #expect(access.contains("struct PreparedSkillRemoval: GatedAction"))
        #expect(access.components(separatedBy: "var asksEveryTime: Bool { true }").count == 3)
        // Saving a skill asks every time: its action says so, and the gate gives such an
        // action no setting to fall under.
        #expect(access.contains("struct PreparedSkillSave: GatedAction"))
        #expect(access.contains("var asksEveryTime: Bool { true }"))
        let gate = try #require(code["PermissionGate.swift"]).joined(separator: "\n")
        #expect(gate.contains("let settled = action.asksEveryTime ? PermissionScope.skills : nil"))
        #expect(gate.contains("case .skills: .ask"))
        // The session reaches `apply` only with what the gate returned.
        let session = try #require(code["ToolSession.swift"]).joined(separator: "\n")
        #expect(session.components(separatedBy: "SkillAccess.apply(").count == 2)
        #expect(session.components(separatedBy: "SkillAccess.remove(").count == 2)
        #expect(
            session.contains(
                """
                guard let authorization = try await permission(for: prepared, call) else { return Self.denied(call) }
                            let message = try await SkillAccess.remove(authorization, from: store)
                """
            )
        )
        #expect(
            session.contains(
                """
                guard let authorization = try await permission(for: prepared, call, in: folder) else {
                                return Self.denied(call)
                            }
                            let message = try await SkillAccess.apply(authorization, in: folder, to: store)
                """
            )
        )
    }

    @Test("Outside the tool session, nothing in the app calls a server's tool")
    func nothingElseCallsAServer() throws {
        // The window, Settings and the app shell (the Electron bridge) have the server
        // manager, to show statuses and to test a server. None of them may call a tool: only
        // the tool session does, and only through the gate.
        var scanned = 0
        let bridge = Self.repository.deletingLastPathComponent().appending(path: "electron/Bridge")
        let folders =
            ["Sources/AppUI", "Sources/Persistence", "Sources/Inference", "Sources/ModelCatalog"]
            .map { ($0, Self.repository.appending(path: $0)) } + [("electron/Bridge", bridge)]
        for (folder, url) in folders {
            for (file, lines) in try Self.code(in: url) {
                scanned += 1
                #expect(!lines.contains { $0.contains("callTool(") }, "\(folder)/\(file) calls a server's tool")
            }
        }
        #expect(scanned > 60)
        // The scan can find the call where it is allowed to be.
        let client = try Self.code(in: Self.repository.appending(path: "Sources/MCPClient"))
        #expect(client.values.contains { lines in lines.contains { $0.contains("public func callTool(") } })
    }

    @Test("The session is the only public way in")
    func publicSurface() throws {
        let expression = try NSRegularExpression(
            pattern: #"^\s*public (?:nonisolated |static )*(?:func|init)\b\s*([A-Za-z_]*)"#
        )
        var declared: [String] = []
        for (file, lines) in try Self.code() {
            for line in lines {
                guard let match = expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
                    continue
                }
                let name = String(line[Range(match.range(at: 1), in: line)!])
                declared.append("\(file): \(name.isEmpty ? "init" : name)")
            }
        }
        // Every public function and initializer in the module. A new one must be looked
        // at: does it read or change anything without going through `execute`?
        #expect(
            declared.sorted() == [
                "CommandRunner.swift: init",
                "CommandRunner.swift: login",
                "ImageTool.swift: shape",  // reads a call's argument for its row
                "ImageTool.swift: target",
                "PermissionGate.swift: init",  // ChangedFile
                "PermissionGate.swift: init",  // InMemoryPermissionStore
                "PermissionGate.swift: init",  // InMemoryServerToolPermissionStore
                "PermissionGate.swift: permissionMode",
                "PermissionGate.swift: permissionMode",  // a server tool's, in memory
                "PermissionGate.swift: removeAll",  // takes grants back; gives none
                "PermissionGate.swift: setPermissionMode",
                "PermissionGate.swift: setPermissionMode",
                "ServerToolCall.swift: init",  // ServerToolAccess: the manager is handed in, not used
                "ServerToolCall.swift: init",  // ServerProblem
                "ServerToolCall.swift: none",
                "ServerToolTable.swift: approximateTokens",
                "ServerToolTable.swift: init",  // names only: nothing here speaks to a server
                "ServerToolTable.swift: init",
                "SkillTool.swift: brief",  // a skill's description as one line
                "SkillTool.swift: init",  // OfferedSkill
                "SkillTool.swift: init",  // SkillChoice
                "SkillTool.swift: init",  // SkillOffer
                "SkillTool.swift: target",
                "ToolKind.swift: target",
                "ToolLimits.swift: init",
                "ToolLoop.swift: answer",  // answers the gate's own question
                "ToolLoop.swift: init",
                "ToolLoop.swift: knowsTools",  // reads what the last preparation was for; starts nothing
                "ToolLoop.swift: preview",  // the request a turn would send, to count it; runs nothing
                "ToolLoop.swift: run",  // runs tools through `session.execute`, see below
                "ToolLoop.swift: stop",
                "ToolLoop.swift: systemPrompt",
                "ToolSession.swift: annotated",
                "ToolSession.swift: cancel",
                "ToolSession.swift: execute",
                "ToolSession.swift: forgetServerToolGrants",  // takes grants back; gives none
                "ToolSession.swift: init",
                "ToolSession.swift: offer",  // says what a turn offers; runs nothing
                "ToolSession.swift: offer",  // the same for given image and video models; changes nothing
                "ToolSession.swift: permissionMode",
                "ToolSession.swift: prepareTools",  // lists servers' tools; calls none
                "ToolSession.swift: setImageModel",  // says which image model a turn may use; makes nothing
                "ToolSession.swift: setPermissionMode",
                "ToolSession.swift: setServers",
                "ToolSession.swift: setSkills",  // which skills are on; saves none
                "ToolSession.swift: setVideoModel",  // says which video model a turn may use; makes nothing
                "ToolSession.swift: validate",
                "ToolSessionProfile.swift: init",
                "ToolSessionProfile.swift: systemPrompt",
                "VideoTool.swift: target",  // reads a call's argument for its row
            ]
        )
        // The types that do the work are not public at all.
        let internals =
            #"public (?:\w+ )*(?:enum|struct|final class|class|actor) (?:FileChange|CommandRunner|SpawnedProcess|ListFilesTool|ReadFileTool|SearchTool|WorkingFolder|PermissionGate|Authorization|PreparedFileChange|PreparedCommand|PreparedServerCall|ServerToolCall|ToolRequest|SkillAccess|PreparedSkillSave|PreparedSkillRemoval|SkillRequest)\b"#
        #expect(try Self.files(matching: internals) == [])
    }

    @Test("The tool loop runs tools through the session and in no other way")
    func theLoopGoesThroughTheSession() throws {
        let code = try Self.code()
        // The loop, and the broker that carries the gate's question to the window, name
        // none of the types that do the work, so neither can reach around the session.
        let workers =
            #"\b(?:FileChange|CommandRunner|SpawnedProcess|ListFilesTool|ReadFileTool|SearchTool|WorkingFolder|PermissionGate|Authorization|PreparedFileChange|PreparedCommand|PreparedServerCall|ServerToolCall|MCPServerManager|ToolRequest|SkillAccess|PreparedSkillSave|PreparedSkillRemoval|SkillRequest)\b"#
        let naming = try Self.files(matching: workers)
        for file in ["ToolLoop.swift", "ToolLoopEvent.swift", "PermissionBroker.swift"] {
            #expect(code.keys.contains(file))
            #expect(!naming.contains(file), "\(file) names a type that does the work")
        }
        // A call is run in exactly one place, by the session, which gates it.
        let loop = try #require(code["ToolLoop.swift"]).joined(separator: "\n")
        #expect(loop.components(separatedBy: ".execute(").count == 2)
        // With the call as the model made it, the turn's tools and the turn's stop, however
        // the line is broken.
        #expect(
            loop.range(
                of:
                    #"result = await session\.execute\(\s*call\.listed,\s*offered: offer\.builtIn,\s*isStopped: stopped,"#,
                options: .regularExpression
            ) != nil
        )
        // What the turn offers comes from one place, the session, and from nowhere else:
        // the loop builds no tool list and no system prompt of its own.
        #expect(loop.components(separatedBy: "session.offer(").count == 2)
        #expect(loop.contains("request.tools = offer.specs"))
        #expect(!loop.contains("ToolSessionProfile("))
        #expect(!loop.contains(".toolSpecs"))
        // The broker decides nothing: the only decision it ever makes up is a denial, for
        // a question that was withdrawn.
        let broker = try #require(code["PermissionBroker.swift"]).joined(separator: "\n")
        #expect(!broker.contains(".allowOnce"))
        #expect(!broker.contains(".alwaysAllow"))
        // And the loop never answers a question itself: it only passes the user's answer on.
        #expect(!loop.contains(".allowOnce"))
        #expect(!loop.contains(".alwaysAllow"))
        #expect(loop.components(separatedBy: "permissions.answer(").count == 2)
    }
}
