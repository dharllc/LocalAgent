import AppCore
import Foundation
import Testing

@testable import AgentTools

/// AGENTS.md hard rule 5: anything that modifies needs permission.
@Suite("Permission gate")
struct PermissionGateTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
        try sandbox.write("a.txt", "alpha\n")
    }

    /// One call of each modifying tool. Each leaves a mark in the working folder if it runs.
    static let modifyingCalls: [(tool: String, arguments: [String: JSONValue], mark: String)] = [
        ("write_file", ["path": "written.txt", "content": "x"], "written.txt"),
        ("edit_file", ["path": "a.txt", "old_text": "alpha", "new_text": "edited"], "edited"),
        ("run_command", ["command": "echo ran > ran.txt"], "ran.txt"),
    ]

    // MARK: Ask

    @Test("Under Ask, every modifying call asks first, and a denied call changes nothing")
    func askDeniesByDefault() async throws {
        let prompter = Prompter(.deny, .deny, .deny)
        let store = SpyStore()
        let session = try ToolSession.make(in: sandbox, store: store, prompter: prompter)
        #expect(await session.permissionMode() == .ask)
        let before = try sandbox.snapshot()

        for call in Self.modifyingCalls {
            let result = await session.run(call.tool, call.arguments)
            #expect(result.wasDenied, "\(call.tool)")
            #expect(result.isError, "\(call.tool)")
            #expect(
                result.content
                    == "The user denied permission for this. Do not try the same thing again:"
                    + " do it another way, or ask the user what they want."
            )
        }
        #expect(prompter.requests.map(\.toolName) == ["write_file", "edit_file", "run_command"])
        #expect(try sandbox.snapshot() == before)
        #expect(sandbox.read("a.txt") == "alpha\n")
        #expect(await store.writes.isEmpty)
    }

    @Test("Allow once carries out that call and asks again for the next")
    func allowOnce() async throws {
        let prompter = Prompter(.allowOnce, .allowOnce, .allowOnce, .deny)
        let store = SpyStore()
        let session = try ToolSession.make(in: sandbox, store: store, prompter: prompter)

        for call in Self.modifyingCalls {
            let result = await session.run(call.tool, call.arguments)
            #expect(result.isError == false, "\(call.tool)")
        }
        #expect(sandbox.read("written.txt") == "x")
        #expect(sandbox.read("a.txt") == "edited\n")
        #expect(sandbox.read("ran.txt") == "ran\n")
        #expect(prompter.requests.count == 3)
        #expect(await store.writes.isEmpty)

        let fourth = await session.run("write_file", ["path": "more.txt", "content": "x"])
        #expect(fourth.wasDenied)
        #expect(prompter.requests.count == 4)
        #expect(await session.permissionMode() == .ask)
    }

    @Test("Tools that do not modify never ask, whatever the setting")
    func readingNeverAsks() async throws {
        let prompter = Prompter()
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        #expect(await session.run("list_files").isError == false)
        #expect(await session.run("read_file", ["path": "a.txt"]).isError == false)
        #expect(await session.run("search", ["regex": "alpha"]).isError == false)
        #expect(prompter.requests.isEmpty)
    }

    // MARK: Always allow

    @Test("Always allow is saved for the working folder, and later calls run without asking")
    func alwaysAllow() async throws {
        let prompter = Prompter(.alwaysAllow)
        let store = SpyStore()
        let session = try ToolSession.make(in: sandbox, store: store, prompter: prompter)

        for call in Self.modifyingCalls {
            #expect(await session.run(call.tool, call.arguments).isError == false, "\(call.tool)")
        }
        #expect(prompter.requests.count == 1)
        #expect(sandbox.read("ran.txt") == "ran\n")
        // Saved under the folder's resolved path.
        #expect(await store.writes == [sandbox.work: .alwaysAllow])
        #expect(await session.permissionMode() == .alwaysAllow)

        // Another chat in the same folder finds the setting; one in another folder does not.
        let second = try ToolSession.make(in: sandbox, store: store, prompter: prompter)
        #expect(await second.run("write_file", ["path": "second.txt", "content": "x"]).isError == false)
        #expect(prompter.requests.count == 1)

        let elsewhere = try ToolSession(
            workingFolder: sandbox.outside,
            sessionType: .agent,
            privacyMode: .persisted,
            permissionStore: store,
            askPermission: prompter.ask
        )
        #expect(await elsewhere.run("write_file", ["path": "x.txt", "content": "x"]).wasDenied)
        #expect(prompter.requests.count == 2)
        #expect(prompter.requests.last?.workingFolder == sandbox.outside)
    }

    @Test("A folder already set to always allow never asks; revoking it asks again at once")
    func savedSettingAndRevoking() async throws {
        let prompter = Prompter()
        let store = SpyStore(modes: [sandbox.work: .alwaysAllow])
        let session = try ToolSession.make(in: sandbox, store: store, prompter: prompter)

        #expect(await session.run("write_file", ["path": "one.txt", "content": "x"]).isError == false)
        #expect(prompter.requests.isEmpty)

        // Revoked in Settings, behind the session's back.
        try await store.setPermissionMode(.ask, forWorkingFolder: sandbox.work)
        #expect(await session.run("write_file", ["path": "two.txt", "content": "x"]).wasDenied)
        #expect(prompter.requests.count == 1)

        // Switched from the chat's toolbar, through the session.
        try await session.setPermissionMode(.alwaysAllow)
        #expect(await store.writes == [sandbox.work: .alwaysAllow])
        #expect(await session.run("write_file", ["path": "three.txt", "content": "x"]).isError == false)
        try await session.setPermissionMode(.ask)
        #expect(await session.run("write_file", ["path": "four.txt", "content": "x"]).wasDenied)
        #expect(prompter.requests.count == 2)
    }

    @Test("The setting follows the folder, not the spelling of its path")
    func settingIsPerResolvedFolder() async throws {
        try FileManager.default.createSymbolicLink(atPath: sandbox.root + "/alias", withDestinationPath: sandbox.work)
        let store = SpyStore()
        let prompter = Prompter(.alwaysAllow)
        let viaLink = try ToolSession(
            workingFolder: sandbox.root + "/alias",
            sessionType: .agent,
            privacyMode: .persisted,
            permissionStore: store,
            askPermission: prompter.ask
        )
        #expect(viaLink.workingFolder == sandbox.work)
        _ = await viaLink.run("write_file", ["path": "x.txt", "content": "x"])
        #expect(await store.writes == [sandbox.work: .alwaysAllow])
    }

    // MARK: A store that fails

    @Test("If the setting cannot be read, the session asks")
    func unreadableStoreAsks() async throws {
        let prompter = Prompter(.deny)
        let store = SpyStore(modes: [sandbox.work: .alwaysAllow], failsToRead: true)
        let session = try ToolSession.make(in: sandbox, store: store, prompter: prompter)
        #expect(await session.permissionMode() == .ask)
        #expect(await session.run("write_file", ["path": "x.txt", "content": "x"]).wasDenied)
        #expect(prompter.requests.count == 1)
    }

    @Test("If always allow cannot be saved, the allowed call still runs and the next one asks again")
    func unwritableStore() async throws {
        let prompter = Prompter(.alwaysAllow, .deny)
        let store = SpyStore(failsToWrite: true)
        let session = try ToolSession.make(in: sandbox, store: store, prompter: prompter)

        #expect(await session.run("write_file", ["path": "one.txt", "content": "x"]).isError == false)
        #expect(sandbox.read("one.txt") == "x")
        #expect(await session.run("write_file", ["path": "two.txt", "content": "x"]).wasDenied)
        #expect(prompter.requests.count == 2)

        // Switching the setting directly reports the failure to the caller.
        await #expect(throws: SpyStore.Unavailable.self) { try await session.setPermissionMode(.alwaysAllow) }
    }

    // MARK: Anonymous chats

    @Test("In an anonymous chat, always allow lasts for the chat and never reaches the store")
    func anonymousGrantIsNeverSaved() async throws {
        let prompter = Prompter(.alwaysAllow)
        let store = SpyStore()
        let session = try ToolSession.make(in: sandbox, privacy: .anonymous, store: store, prompter: prompter)
        #expect(session.privacyMode == .anonymous)

        for call in Self.modifyingCalls {
            #expect(await session.run(call.tool, call.arguments).isError == false, "\(call.tool)")
        }
        // Asked once, then allowed for the rest of the chat.
        #expect(prompter.requests.count == 1)
        #expect(await session.permissionMode() == .alwaysAllow)

        // The persistent store was never written, and never even read.
        #expect(await store.writes.isEmpty)
        #expect(await store.reads.isEmpty)
        #expect(await store.useCount == 0)

        // The next anonymous chat in the same folder starts from Ask again.
        let next = try ToolSession.make(in: sandbox, privacy: .anonymous, store: store, prompter: prompter)
        #expect(await next.permissionMode() == .ask)
        #expect(await next.run("write_file", ["path": "next.txt", "content": "x"]).wasDenied)
        #expect(prompter.requests.count == 2)
        #expect(await store.useCount == 0)
    }

    @Test("An anonymous chat does not pick up a saved setting, and switching it from the toolbar saves nothing")
    func anonymousIgnoresTheStore() async throws {
        let prompter = Prompter(.deny)
        let store = SpyStore(modes: [sandbox.work: .alwaysAllow])
        let session = try ToolSession.make(in: sandbox, privacy: .anonymous, store: store, prompter: prompter)

        #expect(await session.permissionMode() == .ask)
        #expect(await session.run("run_command", ["command": "echo ran > ran.txt"]).wasDenied)
        #expect(!sandbox.exists("ran.txt"))

        try await session.setPermissionMode(.alwaysAllow)
        #expect(await session.permissionMode() == .alwaysAllow)
        #expect(await session.run("run_command", ["command": "echo ran > ran.txt"]).isError == false)
        try await session.setPermissionMode(.ask)
        #expect(await session.permissionMode() == .ask)
        #expect(await store.useCount == 0)
    }

    @Test("A persisted chat, by contrast, does use the store")
    func persistedUsesTheStore() async throws {
        let store = SpyStore()
        let session = try ToolSession.make(
            in: sandbox,
            privacy: .persisted,
            store: store,
            prompter: Prompter(.alwaysAllow)
        )
        _ = await session.run("write_file", ["path": "x.txt", "content": "x"])
        #expect(await store.reads == [sandbox.work])
        #expect(await store.writes == [sandbox.work: .alwaysAllow])
    }

    // MARK: Stop while asking

    @Test("A call stopped while the user is being asked is not carried out, whatever the answer")
    func stoppedWhileAsking() async throws {
        let holder = SessionHolder()
        let prompter = Prompter(.allowOnce, .alwaysAllow, .allowOnce) { _ in
            // The user presses Stop with the prompt on screen; the prompt then returns.
            await holder.session?.cancel()
        }
        let store = SpyStore()
        let session = try ToolSession.make(in: sandbox, store: store, prompter: prompter)
        await holder.hold(session)
        let before = try sandbox.snapshot()

        for call in Self.modifyingCalls {
            let result = await session.run(call.tool, call.arguments)
            #expect(result.content == "Stopped by the user before it finished.", "\(call.tool)")
            #expect(result.isError)
            #expect(result.wasDenied == false)
        }
        // Each was asked about, none was carried out, and the "always allow" that the
        // second prompt returned as it closed was not saved.
        #expect(prompter.requests.count == 3)
        #expect(try sandbox.snapshot() == before)
        #expect(sandbox.read("a.txt") == "alpha\n")
        #expect(await session.changedFiles.isEmpty)
        #expect(await store.writes.isEmpty)
        #expect(await session.permissionMode() == .ask)
    }

    // MARK: Parts

    @Test("The in-memory store starts at Ask and keeps what it is given, per folder")
    func inMemoryStore() async {
        let store = InMemoryPermissionStore()
        #expect(await store.permissionMode(forWorkingFolder: "/a") == .ask)
        await store.setPermissionMode(.alwaysAllow, forWorkingFolder: "/a")
        #expect(await store.permissionMode(forWorkingFolder: "/a") == .alwaysAllow)
        #expect(await store.permissionMode(forWorkingFolder: "/b") == .ask)
        await store.setPermissionMode(.ask, forWorkingFolder: "/a")
        #expect(await store.permissionMode(forWorkingFolder: "/a") == .ask)
    }

    @Test("The decisions and the changed-file kinds have fixed vocabularies")
    func vocabularies() {
        #expect(PermissionDecision.allCases.map(\.rawValue) == ["allowOnce", "alwaysAllow", "deny"])
        #expect(ChangedFile(path: "a", change: .created).change.rawValue == "created")
        #expect(ChangedFile.Change.modified.rawValue == "modified")
    }
}

/// Lets a prompt reach the session that is asking it.
///
/// The reference is weak. The session holds the prompt, and the prompt holds this, so a
/// strong one would be a cycle: nothing in it would ever be released, the test's sandbox
/// among it, and its temporary folder would be left behind.
actor SessionHolder {
    private(set) weak var session: ToolSession?

    func hold(_ session: ToolSession) {
        self.session = session
    }
}
