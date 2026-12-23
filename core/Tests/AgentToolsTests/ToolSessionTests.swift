import AppCore
import Foundation
import Synchronization
import Testing

@testable import AgentTools

@Suite("Tool session")
struct ToolSessionTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
        try sandbox.write("a.txt", "alpha\n")
    }

    // MARK: Starting

    @Test("A session needs a working folder that exists and is a folder")
    func needsAWorkingFolder() throws {
        func start(_ path: String) throws(ToolSessionError) -> ToolSession {
            try ToolSession(
                workingFolder: path,
                sessionType: .agent,
                privacyMode: .persisted,
                permissionStore: InMemoryPermissionStore(),
                askPermission: { _ in .deny }
            )
        }
        #expect(throws: ToolSessionError.workingFolderNotFound(sandbox.root + "/gone")) {
            try start(sandbox.root + "/gone")
        }
        #expect(throws: ToolSessionError.workingFolderNotADirectory(sandbox.work + "/a.txt")) {
            try start(sandbox.work + "/a.txt")
        }
        #expect(throws: ToolSessionError.workingFolderNotAbsolute("relative/path")) { try start("relative/path") }

        // With the defaults for limits, shell and clock, as the app creates it.
        let session = try start(sandbox.work)
        #expect(session.workingFolder == sandbox.work)
        #expect(session.privacyMode == .persisted)
        #expect(session.profile == ToolSessionProfile(.agent))
    }

    // MARK: Session types

    @Test("An agent chat offers the six tools; a plain chat offers none")
    func toolsBySessionType() async throws {
        let names = ["list_files", "read_file", "search", "write_file", "edit_file", "run_command"]
        let agent = try ToolSession.make(in: sandbox, type: .agent)
        let chat = try ToolSession.make(in: sandbox, type: .chat)

        #expect(agent.toolSpecs.map(\.name) == names)
        #expect(chat.toolSpecs.isEmpty)

        #expect(await agent.run("read_file", ["path": "a.txt"]).content == "1\talpha")
        let refused = await chat.run("read_file", ["path": "a.txt"])
        #expect(refused.isError)
        #expect(refused.content == "There is no tool named \"read_file\". This chat has no tools.")
    }

    @Test("An agent chat has the tools, a step limit and a system prompt; a plain chat has none of them")
    func profiles() {
        let chat = ToolSessionProfile(.chat)
        #expect(chat.sessionType == .chat)
        #expect(chat.tools.isEmpty)
        #expect(chat.stepLimit == 0)
        #expect(chat.malformedCallRetryLimit == 0)
        #expect(chat.systemPrompt(workingFolder: "/w") == "")

        let agent = ToolSessionProfile(.agent)
        #expect(agent.sessionType == .agent)
        #expect(agent.tools == ToolKind.allCases)
        #expect(agent.stepLimit == 10_000)
        #expect(agent.malformedCallRetryLimit == 3)
        #expect(!agent.systemPrompt(workingFolder: "/w").isEmpty)
        #expect(agent.toolSpecs == ToolKind.allCases.map(\.spec))
        // Every session type is one of these two.
        #expect(SessionType.allCases == [.chat, .agent])
    }

    @Test("The system prompt names the working folder and every tool, and says when to stop")
    func systemPrompts() throws {
        for type in [SessionType.agent] {
            let session = try ToolSession.make(in: sandbox, type: type)
            let prompt = session.systemPrompt
            #expect(prompt == session.profile.systemPrompt(workingFolder: sandbox.work))
            #expect(prompt.contains("the working folder:\n\(sandbox.work)\n"), "\(type)")
            for tool in ToolKind.allCases {
                #expect(prompt.contains("\n- \(tool.rawValue): \(tool.brief)\n"), "\(type) \(tool)")
            }
            #expect(prompt.contains("Read a file before you edit it."))
            #expect(prompt.contains("relative to the working folder"))
            #expect(prompt.contains("If one is denied, do not try the same thing again"))
            #expect(prompt.contains("stop calling tools"))
            // No stray indentation or line continuation from the source.
            #expect(!prompt.contains("  "))
            #expect(!prompt.contains("\\"))
            #expect(prompt.count < 2_200, "A small model's context is small")
        }
        let agent = try ToolSession.make(in: sandbox, type: .agent).systemPrompt
        #expect(agent.hasPrefix("You are a coding agent"))
        #expect(agent.contains("Look first."))
        #expect(agent.hasSuffix("If you cannot finish, say what is in the way."))
    }

    // MARK: The tools as the model sees them

    @Test("The last three tools modify; the first three do not")
    func modifies() {
        #expect(
            ToolKind.allCases.map(\.rawValue) == [
                "list_files", "read_file", "search", "write_file", "edit_file", "run_command",
            ]
        )
        #expect(ToolKind.allCases.filter(\.modifies) == [.writeFile, .editFile, .runCommand])
        #expect(ToolKind.allCases.filter { !$0.modifies } == [.listFiles, .readFile, .search])
    }

    @Test("Each tool's parameters are a JSON Schema object with typed, described properties")
    func specs() throws {
        for tool in ToolKind.allCases {
            let spec = tool.spec
            #expect(spec.name == tool.rawValue)
            #expect(spec.description == tool.summary(among: ToolKind.allCases))
            #expect(spec.description.count > 40)
            #expect(spec.parameters["type"] == "object")
            let properties = try #require(spec.parameters["properties"]?.objectValue)
            #expect(Set(properties.keys) == Set(tool.arguments.map(\.name)))
            for argument in tool.arguments {
                let property = try #require(properties[argument.name]?.objectValue)
                #expect(property["type"]?.stringValue == argument.type.rawValue)
                #expect(property["description"]?.stringValue == argument.description)
                #expect(Set(property.keys) == ["type", "description"])
            }
            let required = try #require(spec.parameters["required"]?.arrayValue).compactMap(\.stringValue)
            #expect(required == tool.arguments.filter(\.isRequired).map(\.name))
            #expect(Set(spec.parameters.keys) == ["type", "properties", "required"])
        }
        #expect(ToolKind.readFile.spec.parameters["required"] == ["path"])
        #expect(ToolKind.editFile.spec.parameters["required"] == ["path", "old_text", "new_text"])
        #expect(ToolKind.search.spec.parameters["required"] == [])
        #expect(
            ToolKind.runCommand.usage
                == "Arguments of run_command: command (string, required), timeout_seconds (integer, optional)."
        )
    }

    @Test("The numbers in the descriptions are the limits in force")
    func descriptionsMatchLimits() {
        let limits = ToolLimits()
        #expect(ToolArgument.maxDepth.description.contains("from 1 to \(limits.listMaxDepth)"))
        #expect(ToolArgument.maxDepth.description.contains("Defaults to \(limits.listDefaultDepth)."))
        #expect(ToolArgument.timeoutSeconds.description.contains("from 1 to \(limits.commandMaxTimeoutSeconds)"))
        #expect(ToolArgument.timeoutSeconds.description.contains("Defaults to \(limits.commandDefaultTimeoutSeconds)."))
    }

    @Test("A call's target is its path, pattern or command")
    func targets() {
        func target(_ name: String, _ arguments: [String: JSONValue]) -> String? {
            ToolKind.target(of: ToolCall(name: name, arguments: arguments))
        }
        #expect(target("list_files", [:]) == ".")
        #expect(target("list_files", ["path": "src"]) == "src")
        #expect(target("read_file", ["path": "a.txt"]) == "a.txt")
        #expect(target("write_file", ["path": "b.txt", "content": "x"]) == "b.txt")
        #expect(target("edit_file", ["path": "c.txt"]) == "c.txt")
        #expect(target("search", ["glob": "*.c"]) == "*.c")
        #expect(target("search", ["glob": "*.c", "regex": "main"]) == "main")
        #expect(target("run_command", ["command": "make test"]) == "make test")
        #expect(target("read_file", [:]) == nil)
        #expect(target("read_file", ["path": 3]) == nil)
        #expect(target("no_such_tool", ["path": "a"]) == nil)
    }

    // MARK: One at a time

    @Test("Calls made at the same moment still run one at a time, so the user is asked one thing at a time")
    func callsDoNotOverlap() async throws {
        let open = Mutex(0)
        let overlapped = Mutex(false)
        let prompter = Prompter(.allowOnce, .allowOnce, .allowOnce, .allowOnce) { _ in
            let count = open.withLock { open in
                open += 1
                return open
            }
            if count > 1 { overlapped.withLock { $0 = true } }
            // Give an overlapping prompt, if there could be one, the chance to show itself.
            for _ in 0..<200 { await Task.yield() }
            open.withLock { $0 -= 1 }
        }
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        async let first = session.run("write_file", ["path": "1.txt", "content": "1"], id: "1")
        async let second = session.run("write_file", ["path": "2.txt", "content": "2"], id: "2")
        async let third = session.run("edit_file", ["path": "a.txt", "old_text": "alpha", "new_text": "3"], id: "3")
        async let fourth = session.run("run_command", ["command": "printf 4 > 4.txt"], id: "4")
        let results = await [first, second, third, fourth]

        #expect(overlapped.withLock { $0 } == false)
        #expect(results.map(\.callID) == ["1", "2", "3", "4"])
        #expect(results.allSatisfy { !$0.isError })
        #expect(prompter.requests.count == 4)
        #expect(["1.txt", "2.txt", "a.txt", "4.txt"].map { sandbox.read($0) } == ["1", "2", "3\n", "4"])
    }

    @Test("A call made while another is waiting for the user waits its turn, and then runs")
    func secondCallWaits() async throws {
        let holder = SessionHolder()
        let sandbox = sandbox
        let prompter = Prompter(.allowOnce, .allowOnce) { request in
            guard request.callID == "first", let session = await holder.session else { return }
            // While the first prompt is up, a second call is made.
            Task { await session.run("write_file", ["path": "second.txt", "content": "2"], id: "second") }
            try? await waitUntil { session.callsInFlight == 2 }
            // It is in the queue, and it has neither run nor asked.
            for _ in 0..<200 { await Task.yield() }
            #expect(!sandbox.exists("second.txt"))
        }
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        await holder.hold(session)

        let first = await session.run("write_file", ["path": "first.txt", "content": "1"], id: "first")
        #expect(first.isError == false)
        try await waitUntil { sandbox.exists("second.txt") && session.callsInFlight == 0 }
        #expect(prompter.requests.map(\.callID) == ["first", "second"])
        #expect(await session.changedFiles.map(\.path) == ["first.txt", "second.txt"])
    }

    // MARK: Stop

    @Test("Stop ends the call that is running and the ones waiting behind it; later calls run normally")
    func stopEndsEverythingInFlight() async throws {
        let holder = SessionHolder()
        let queued = Mutex<Task<ToolResult, Never>?>(nil)
        let prompter = Prompter(.allowOnce, .allowOnce, .allowOnce) { request in
            guard request.callID == "first", let session = await holder.session else { return }
            // A second call queues up behind the first, and then the user presses Stop.
            let second = Task { await session.run("write_file", ["path": "second.txt", "content": "2"], id: "second") }
            queued.withLock { $0 = second }
            try? await waitUntil { session.callsInFlight == 2 }
            session.cancel()
        }
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        await holder.hold(session)

        let first = await session.run("write_file", ["path": "first.txt", "content": "1"], id: "first")
        #expect(first.content == "Stopped by the user before it finished.")
        #expect(first.isError)
        let second = try await #require(queued.withLock { $0 }).value
        #expect(second.content == "Stopped by the user before it finished.")
        #expect(second.callID == "second")
        #expect(!sandbox.exists("first.txt"))
        #expect(!sandbox.exists("second.txt"))
        // The queued call was stopped before it got as far as asking.
        #expect(prompter.requests.map(\.callID) == ["first"])
        #expect(session.callsInFlight == 0)

        let after = await session.run("write_file", ["path": "after.txt", "content": "3"], id: "after")
        #expect(after.isError == false)
        #expect(sandbox.read("after.txt") == "3")
    }

    @Test("Stop with nothing running does nothing")
    func stopWhenIdle() async throws {
        let session = try ToolSession.make(in: sandbox)
        session.cancel()
        #expect(await session.run("read_file", ["path": "a.txt"]).content == "1\talpha")
        session.cancel()
        #expect(await session.run("list_files").content == "a.txt")
    }

    @Test("A stopped search or listing is a stopped call")
    func stopsReadingTools() async throws {
        let session = try ToolSession.make(in: sandbox)
        for (tool, arguments) in [("list_files", [:]), ("search", ["glob": "*"]), ("read_file", ["path": "a.txt"])]
            as [(String, [String: JSONValue])]
        {
            let task = Task {
                try? await Task.sleep(for: .seconds(86_400))
                return await session.run(tool, arguments)
            }
            task.cancel()
            let result = await task.value
            #expect(result.content == "Stopped by the user before it finished.", "\(tool)")
            #expect(result.isError)
        }
    }
}
