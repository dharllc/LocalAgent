import AppCore
import Foundation
import Inference
import Testing

@testable import AgentTools

/// Tools turned off in Settings > Agent: what a profile, a session and a turn then offer.
/// See docs/spec/agent-tools.md, "Turning tools off".
@Suite("Tools turned off")
struct ToolSelectionTests {
    static let folder = "/w"
    static let tools = [
        "- list_files: see what is in a folder",
        "- read_file: read a file, with line numbers",
        "- search: find files by name, or lines of text by regular expression",
        "- write_file: create a file, or replace the whole of one",
        "- edit_file: replace exact text in a file",
        "- run_command: run a shell command (zsh) in the working folder",
    ].joined(separator: "\n")

    /// The agent's prompt with every tool on, word for word. It is the prompt the model
    /// measurements in the spec were made with (as the "coding agent"); building it from
    /// parts, and making the two tool types one, must not change it.
    static func agentPrompt(folder: String, tools: String) -> String {
        [
            "You are a coding agent running on the user's Mac. You work on the files in one folder, the"
                + " working folder:",
            folder,
            "",
            "Your tools:",
            tools,
            "",
            "How to work:",
            "- Look first. Use list_files, search and read_file to find the code the task is about before"
                + " you change anything. Never guess what a file contains or what a command wrote.",
            "- Give paths relative to the working folder, such as src/main.swift. The file tools cannot"
                + " reach outside it.",
            "- Read a file before you edit it. Copy old_text for edit_file from what read_file returned,"
                + " without the line numbers.",
            "- Make small changes with edit_file. Use write_file for a new file, or when most of a file"
                + " changes.",
            "- You can run shell commands: run_command really runs them on this Mac. Use it to build, run"
                + " the tests and check your work, and whenever the user asks you to run something; then report"
                + " what it printed. Never say you cannot run a command, and never guess its output. A command"
                + " gets no input and has a time limit, so do not start anything that waits for a person or never"
                + " ends.",
            "- The user may be asked to approve a change or a command. If one is denied, do not try the same"
                + " thing again: do it another way, or ask the user.",
            "- If a tool returns an error, read it, correct the call and try again. Do not repeat a call"
                + " that failed without changing it.",
            "- When the task is done, stop calling tools and reply with a short summary of what you changed."
                + " If you cannot finish, say what is in the way.",
        ].joined(separator: "\n")
    }

    /// Every way of leaving some tools on.
    static let selections: [[ToolKind]] = (0..<(1 << ToolKind.allCases.count)).map { bits in
        ToolKind.allCases.enumerated().filter { bits & (1 << $0.offset) != 0 }.map(\.element)
    }

    // MARK: The profile

    @Test("With every tool on, the system prompt is what it always was")
    func fullPromptIsUnchanged() {
        let agent = ToolSessionProfile(.agent)
        #expect(
            agent.systemPrompt(workingFolder: Self.folder) == Self.agentPrompt(folder: Self.folder, tools: Self.tools)
        )
        // Naming every tool is the same as naming none.
        #expect(ToolSessionProfile(.agent, offering: ToolKind.allCases) == agent)
        #expect(ToolSessionProfile(.agent, offering: ToolKind.allCases.reversed()) == agent)
    }

    @Test("A profile offers the tools left on, in the usual order, and a plain chat never has any")
    func profileOffersTheToolsLeftOn() {
        let some = ToolSessionProfile(.agent, offering: [.runCommand, .readFile, .readFile])
        #expect(some.tools == [.readFile, .runCommand])
        #expect(some.toolSpecs.map(\.name) == ["read_file", "run_command"])
        #expect(some.stepLimit == ToolSessionProfile(.agent).stepLimit)
        #expect(some.malformedCallRetryLimit == 3)
        #expect(some != ToolSessionProfile(.agent))

        let none = ToolSessionProfile(.agent, offering: [])
        #expect(none.tools.isEmpty)
        #expect(none.toolSpecs.isEmpty)
        #expect(none.stepLimit == ToolSessionProfile(.agent).stepLimit)

        let plain = ToolSessionProfile(.chat, offering: ToolKind.allCases)
        #expect(plain.tools.isEmpty)
        #expect(plain.systemPrompt(workingFolder: Self.folder).isEmpty)
    }

    @Test("With every tool off there is nothing to describe, so there is no session prompt")
    func noToolsNoPrompt() {
        for type in [SessionType.agent] {
            #expect(ToolSessionProfile(type, offering: []).systemPrompt(workingFolder: Self.folder).isEmpty)
        }
    }

    @Test("Whatever is left on, the prompt lists those tools and never names one that is off")
    func promptsNameOnlyTheToolsOffered() {
        #expect(Self.selections.count == 64)
        for type in [SessionType.agent] {
            for selection in Self.selections where !selection.isEmpty {
                let prompt = ToolSessionProfile(type, offering: selection).systemPrompt(workingFolder: Self.folder)
                let label = Comment(rawValue: "\(type) \(selection.map(\.rawValue))")
                for tool in ToolKind.allCases {
                    let isOn = selection.contains(tool)
                    #expect(prompt.contains("\n- \(tool.rawValue): \(tool.brief)\n") == isOn, label)
                    if !isOn {
                        #expect(!prompt.contains(tool.rawValue), label)
                    }
                }
                #expect(prompt.contains("the working folder:\n/w\n\nYour tools:\n- "), label)
                #expect(prompt.contains("stop calling tools"), label)
                #expect(prompt.contains("If a tool returns an error"), label)
                // Put together from parts without gaps or leftovers.
                #expect(!prompt.contains("  "), label)
                #expect(!prompt.contains("\n\n\n"), label)
                #expect(!prompt.contains("- \n"), label)
                #expect(!prompt.hasSuffix("\n"), label)
                #expect(!prompt.contains("nil"), label)
            }
        }
    }

    @Test("A habit is stated only when the tools it is about are offered")
    func habitsFollowTheTools() {
        func agent(_ tools: ToolKind...) -> String {
            ToolSessionProfile(.agent, offering: tools).systemPrompt(workingFolder: Self.folder)
        }

        // Looking first, with the tools there are to look with.
        #expect(agent(.readFile).contains("- Look first. Use read_file to find the code"))
        #expect(agent(.listFiles, .readFile).contains("- Look first. Use list_files and read_file to find the code"))
        #expect(agent(.search, .listFiles).contains("- Look first. Use list_files and search to find the code"))
        #expect(!agent(.writeFile, .runCommand).contains("Look first."))

        // Paths are for the file tools.
        #expect(agent(.search).contains("Give paths relative to the working folder"))
        #expect(!agent(.runCommand).contains("Give paths relative to the working folder"))

        // Reading before editing needs both.
        #expect(agent(.readFile, .editFile).contains("Read a file before you edit it."))
        #expect(!agent(.editFile).contains("Read a file before you edit it."))
        #expect(!agent(.readFile, .writeFile).contains("Read a file before you edit it."))

        // Small edits; whole files only when they can be written.
        #expect(agent(.editFile).contains("- Make small changes with edit_file.\n"))
        #expect(agent(.editFile, .writeFile).contains("edit_file. Use write_file for a new file"))
        #expect(!agent(.writeFile).contains("Make small changes"))

        // Commands.
        #expect(agent(.runCommand).contains("run_command really runs them on this Mac"))
        #expect(!agent(.readFile).contains("You can run shell commands"))

        // Approval is for what goes through the permission gate.
        #expect(agent(.writeFile).contains("asked to approve a change. If one is denied"))
        #expect(agent(.runCommand).contains("asked to approve a command. If one is denied"))
        #expect(agent(.editFile, .runCommand).contains("asked to approve a change or a command. If one is denied"))
        #expect(!agent(.listFiles, .readFile, .search).contains("approve"))
    }

    @Test("A tool's description names another tool only when that tool is on too")
    func descriptionsNameOnlyTheToolsOffered() throws {
        // With every tool on, the two descriptions that name another tool are what they were.
        #expect(
            ToolKind.writeFile.spec.description
                == "Create a file, or replace the whole content of an existing file. Missing folders are created."
                + " To change part of an existing file, use edit_file instead. The user may be asked to"
                + " approve the change first."
        )
        #expect(
            ToolKind.editFile.spec.description
                == "Replace exact text in an existing file. Read the file first. old_text must match the file"
                + " exactly, including spaces and line breaks, without the line numbers read_file shows, and"
                + " must occur exactly once unless replace_all is true. The user may be asked to approve the"
                + " change first."
        )
        #expect(ToolSessionProfile(.agent).toolSpecs == ToolKind.allCases.map(\.spec))

        // Writing without editing, and editing without reading.
        let write = try #require(ToolSessionProfile(.agent, offering: [.writeFile, .readFile]).toolSpecs.last)
        #expect(
            write.description
                == "Create a file, or replace the whole content of an existing file. Missing folders are created."
                + " The user may be asked to approve the change first."
        )
        let edit = try #require(ToolSessionProfile(.agent, offering: [.editFile, .writeFile]).toolSpecs.last)
        #expect(
            edit.description
                == "Replace exact text in an existing file. old_text must match the file exactly, including spaces"
                + " and line breaks, and must occur exactly once unless replace_all is true. The user may be asked"
                + " to approve the change first."
        )

        // Whatever is left on, nothing the model is sent about a tool names one that is off.
        for selection in Self.selections {
            for spec in ToolSessionProfile(.agent, offering: selection).toolSpecs {
                let sent = String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
                for tool in ToolKind.allCases where !selection.contains(tool) {
                    #expect(!sent.contains(tool.rawValue), "\(spec.name) names \(tool.rawValue)")
                }
            }
        }
    }

    @Test("Words are listed the way a sentence lists them")
    func listed() {
        #expect(ToolSessionProfile.listed([]) == "")
        #expect(ToolSessionProfile.listed(["a"]) == "a")
        #expect(ToolSessionProfile.listed(["a", "b"]) == "a and b")
        #expect(ToolSessionProfile.listed(["a", "b", "c"]) == "a, b and c")
    }

    // MARK: The session

    @Test("A session refuses a call to a tool the turn does not offer, and does nothing")
    func theSessionRefusesAToolThatIsOff() async throws {
        let sandbox = try Sandbox()
        try sandbox.write("a.txt", "alpha\n")
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        let write = ToolCall(id: "w", name: "write_file", arguments: ["path": "b.txt", "content": "beta"])
        let read = ToolCall(id: "r", name: "read_file", arguments: ["path": "a.txt"])
        let refusal = "There is no tool named \"write_file\". The tools are: list_files, read_file."

        let refused = await session.execute(write, offered: [.readFile, .listFiles])
        #expect(refused.isError)
        #expect(!refused.wasDenied)
        #expect(refused.content == refusal)
        #expect(session.validate(write, offered: [.readFile, .listFiles])?.content == refusal)
        #expect(!sandbox.exists("b.txt"))
        #expect(prompter.requests.isEmpty, "the user is not asked about a tool that is off")
        #expect(await session.changedFiles.isEmpty)

        // What is offered still runs, and with nothing said every tool is offered.
        #expect(await session.execute(read, offered: [.readFile, .listFiles]).content == "1\talpha")
        #expect(session.validate(read, offered: [.readFile]) == nil)
        #expect(session.validate(write) == nil)
        #expect(await session.execute(write, offered: []).content.hasSuffix("This chat has no tools."))
        #expect(await !session.execute(write).isError)
        #expect(sandbox.exists("b.txt"))
    }

    @Test("Offering tools cannot give a plain chat any")
    func aPlainChatStaysWithoutTools() async throws {
        let sandbox = try Sandbox()
        try sandbox.write("a.txt", "alpha\n")
        let session = try ToolSession.make(in: sandbox, type: .chat)
        let read = ToolCall(id: "r", name: "read_file", arguments: ["path": "a.txt"])

        let refused = await session.execute(read, offered: ToolKind.allCases)
        #expect(refused.isError)
        #expect(refused.content == "There is no tool named \"read_file\". This chat has no tools.")
        #expect(session.validate(read, offered: [.readFile])?.isError == true)
    }

    // MARK: The loop

    @Test("A turn offers the model the tools left on, under a prompt that names only those")
    func aTurnOffersTheToolsLeftOn() async throws {
        let harness = try await LoopHarness([.reply("Hello"), .reply("Again")])
        let offered: [ToolKind] = [.readFile, .listFiles]

        let turn = await record(harness.loop.run(harness.request(), using: harness.model, tools: offered))

        #expect(turn.ending == .answered)
        let profile = ToolSessionProfile(.agent, offering: offered)
        let sent = try #require(harness.inference.requests.first)
        #expect(sent.tools.map(\.name) == ["list_files", "read_file"])
        #expect(sent.tools == profile.toolSpecs)
        #expect(sent.messages.first?.role == .system)
        #expect(sent.messages.first?.content == profile.systemPrompt(workingFolder: harness.sandbox.work))
        #expect(sent.messages.first?.content.contains("run_command") == false)

        // The next turn is told again: with nothing said, it has every tool.
        _ = await harness.turn()
        let next = try #require(harness.inference.requests.last)
        #expect(next.tools == harness.loop.session.toolSpecs)
        #expect(next.messages.first?.content == harness.loop.session.systemPrompt)
    }

    @Test("A model that calls a tool that is off gets an error back, and nothing is done or asked")
    func aCallToAToolThatIsOffIsNotRun() async throws {
        let write = ToolCall.write("a.txt", "one\n")
        let harness = try await LoopHarness([.calling(write), .reply("I cannot write files here.")], allowed: true)

        let turn = await record(
            harness.loop.run(harness.request(), using: harness.model, tools: [.listFiles, .readFile, .search])
        )

        #expect(turn.ending == .answered)
        #expect(turn.started.isEmpty, "the call never started")
        #expect(turn.permissionRequests.isEmpty)
        let result = try #require(turn.results.first)
        #expect(turn.results.count == 1)
        #expect(result.isError)
        #expect(result.toolName == "write_file")
        #expect(
            result.content == "There is no tool named \"write_file\". The tools are: list_files, read_file, search."
        )
        #expect(!harness.sandbox.exists("a.txt"))
        #expect(await harness.loop.session.changedFiles.isEmpty)
        expectCallsAndResultsPaired(turn.messages)
        #expect(turn.replies.last?.content == "I cannot write files here.")
        // For analytics it is a call to `write_file` that was not valid: turning a tool off
        // adds no kind of its own, and the row has no time, since nothing ran.
        #expect(turn.runs == [ToolRun(kind: .writeFile, outcome: .malformed)])
    }

    @Test("With every tool off a tool chat's turn is a plain one: no tools and no session prompt")
    func aTurnWithEveryToolOff() async throws {
        let harness = try await LoopHarness([.reply("Hello")])
        let own = ChatMessage(role: .system, content: "Answer in French.")
        let request = harness.request([own, harness.question])

        let turn = await record(harness.loop.run(request, using: harness.model, tools: []))

        #expect(turn.ending == .answered)
        let sent = try #require(harness.inference.requests.first)
        #expect(sent.tools.isEmpty)
        #expect(sent.messages.map(\.role) == [.system, .user])
        #expect(sent.messages.first?.content == "Answer in French.")
    }
}

/// A session is for one directory, and its permission was given for that directory. If the
/// path stops being it, nothing is read, written, run or asked about any more
/// (docs/spec/agent-tools.md, "A working folder that is no longer in place").
@Suite("A working folder that is no longer in place")
struct WorkingFolderInPlaceTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
        try sandbox.write("inside.txt", "inside\n")
        try sandbox.write("secret.txt", "outside\n", in: sandbox.outside)
    }

    /// Moves the working folder away and puts a link to another directory in its place.
    private func replaceWithLink() throws {
        try FileManager.default.moveItem(atPath: sandbox.work, toPath: sandbox.root + "/moved")
        try FileManager.default.createSymbolicLink(atPath: sandbox.work, withDestinationPath: sandbox.outside)
    }

    @Test("A folder is in place while its path is a directory that leads to itself")
    func isInPlace() throws {
        let folder = try sandbox.folder
        #expect(folder.isInPlace)
        try folder.verifyInPlace()

        // A link to another directory where the folder was: a directory, but not this one.
        try replaceWithLink()
        #expect(!folder.isInPlace)
        #expect(throws: ToolFailure(WorkingFolder.notInPlaceMessage)) { try folder.verifyInPlace() }

        // Gone altogether, and then a file of that name.
        try FileManager.default.removeItem(atPath: sandbox.work)
        #expect(!folder.isInPlace)
        try Data("x".utf8).write(to: URL(filePath: sandbox.work))
        #expect(!folder.isInPlace)

        // Put back, it is in place again.
        try FileManager.default.removeItem(atPath: sandbox.work)
        try FileManager.default.moveItem(atPath: sandbox.root + "/moved", toPath: sandbox.work)
        #expect(folder.isInPlace)
    }

    @Test("With a link put where the folder was, no tool reads, writes or runs in the place it leads to")
    func nothingHappensThroughALink() async throws {
        // "Always allow" was given for the folder. It must not carry over to another place.
        let store = InMemoryPermissionStore()
        await store.setPermissionMode(.alwaysAllow, forWorkingFolder: sandbox.work)
        let prompter = Prompter(.allowOnce, .allowOnce)
        let session = try ToolSession.make(in: sandbox, store: store, prompter: prompter)
        #expect(session.isWorkingFolderInPlace)
        #expect(await session.run("read_file", ["path": "inside.txt"]).content == "1\tinside")

        try replaceWithLink()
        #expect(!session.isWorkingFolderInPlace)

        let calls: [(String, [String: JSONValue])] = [
            ("read_file", ["path": "secret.txt"]),
            ("list_files", [:]),
            ("search", ["glob": "*.txt"]),
            ("write_file", ["path": "new.txt", "content": "written"]),
            ("edit_file", ["path": "secret.txt", "old_text": "outside", "new_text": "changed"]),
            ("run_command", ["command": "echo ran > ran.txt"]),
        ]
        for (tool, arguments) in calls {
            let result = await session.run(tool, arguments)
            #expect(result.isError, "\(tool)")
            #expect(!result.wasDenied, "\(tool)")
            #expect(result.content == WorkingFolder.notInPlaceMessage, "\(tool)")
        }
        // The other directory is as it was, and the user was asked nothing.
        #expect(sandbox.read("secret.txt", in: sandbox.outside) == "outside\n")
        #expect(!sandbox.exists("new.txt", in: sandbox.outside))
        #expect(!sandbox.exists("ran.txt", in: sandbox.outside))
        #expect(prompter.requests.isEmpty)
        #expect(await session.changedFiles.isEmpty)
        // A malformed call is still told what is wrong with it.
        #expect(await session.run("read_file").content != WorkingFolder.notInPlaceMessage)
    }

    @Test("A folder that moves while the user is being asked: what they approved is not carried out")
    func theFolderMovesDuringThePrompt() async throws {
        let sandbox = sandbox
        let prompter = Prompter(.allowOnce, .allowOnce) { _ in
            // While the prompt is on screen.
            if !FileManager.default.fileExists(atPath: sandbox.root + "/moved") {
                try? FileManager.default.moveItem(atPath: sandbox.work, toPath: sandbox.root + "/moved")
                try? FileManager.default.createSymbolicLink(
                    atPath: sandbox.work,
                    withDestinationPath: sandbox.outside
                )
            }
        }
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let written = await session.run("write_file", ["path": "new.txt", "content": "written"])
        #expect(prompter.requests.count == 1, "the user was asked, about the folder as it was")
        #expect(written.isError)
        #expect(written.content == WorkingFolder.notInPlaceMessage)
        #expect(!sandbox.exists("new.txt", in: sandbox.outside))
        #expect(!sandbox.exists("new.txt", in: sandbox.root + "/moved"))
        #expect(await session.changedFiles.isEmpty)
    }
}
