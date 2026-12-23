import AgentTools
import AppCore
import Foundation
import Persistence
import Synchronization
import Testing

@testable import AppUI

/// Tool sessions over the app's real wiring: the live environment's permission store and
/// chat stores, a real `ToolSession`, and a database file in a sandbox.
///
/// The storage tests check each layer alone. These check what sits between them: that the
/// store the environment hands out is the one that saves a persisted chat's "always allow",
/// and that an anonymous chat's session, handed the very same store, leaves nothing in the
/// database (AGENTS.md, hard rule 3; docs/spec/agent-tools.md, "Managing permissions").
@MainActor
@Suite("Tool activity and folder permissions, over the live wiring", .hangBackstop)
struct ToolStorageWiringTests {
    /// The permission prompts a session showed, answered "always allow" every time.
    final class Prompts: Sendable {
        private let asked = Mutex<[String]>([])

        var count: Int { asked.withLock { $0.count } }

        var prompt: PermissionPrompt {
            { request in
                self.asked.withLock { $0.append(request.callID) }
                return .alwaysAllow
            }
        }
    }

    private func makeFolder(_ name: String, in sandbox: LiveSandbox) throws -> String {
        let folder = sandbox.root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.path(percentEncoded: false)
    }

    /// Runs one `write_file` call and saves the call and its result in `store`, as the
    /// agent loop does.
    private func write(
        _ content: String,
        to path: String,
        id: String,
        in session: ToolSession,
        savingTo store: any ChatStore
    ) async throws -> ToolResult {
        let call = ToolCall(
            id: id,
            name: "write_file",
            arguments: ["path": .string(path), "content": .string(content)]
        )
        try await store.append(ChatMessage(role: .assistant, content: "", toolCalls: [call]))
        let result = await session.execute(call)
        try await store.append(ChatMessage(role: .tool, content: "", toolResult: result))
        return result
    }

    @Test(
        "A persisted session saves \"always allow\"; an anonymous one, handed the same store, reads and writes nothing"
    )
    func persistedAndAnonymousSessions() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        let environment = harness.environment
        let database = "Database/localagent.sqlite"

        // A persisted agent chat first. It is the positive control: its folder, its
        // call's arguments and its result must be found by the byte search that then must
        // not find the anonymous session's.
        let persistedFolder = try makeFolder("K7D2-PERSISTED-WORK", in: sandbox)
        let persistedPrompts = Prompts()
        let persisted = try ToolSession(
            workingFolder: persistedFolder,
            sessionType: .agent,
            privacyMode: .persisted,
            permissionStore: environment.permissions,
            askPermission: persistedPrompts.prompt
        )
        let persistedID = UUID()
        let persistedStore = environment.library.store(forChatID: persistedID)
        try await persistedStore.updateChat(
            Chat(id: persistedID, sessionType: .agent, workingDirectory: persisted.workingFolder)
        )
        let first = try await write(
            "K7D2-PERSISTED-CONTENT one",
            to: "K7D2-PERSISTED-FILE.txt",
            id: "K7D2-PERSISTED-CALL-1",
            in: persisted,
            savingTo: persistedStore
        )
        #expect(!first.isError)
        #expect(persistedPrompts.count == 1)
        // The answer was "always allow", and it was saved under the session's folder.
        #expect(
            try sandbox.rows("SELECT working_dir, mode FROM folder_permissions") == [
                [persisted.workingFolder, "always_allow"]
            ]
        )
        #expect(try await environment.permissionCatalog.foldersWithAlwaysAllow() == [persisted.workingFolder])
        let second = try await write(
            "K7D2-PERSISTED-CONTENT two",
            to: "K7D2-PERSISTED-FILE.txt",
            id: "K7D2-PERSISTED-CALL-2",
            in: persisted,
            savingTo: persistedStore
        )
        #expect(!second.isError)
        #expect(persistedPrompts.count == 1, "the saved setting let the second call run without asking")
        // The tool turn was saved whole, and reads back as it was.
        let saved = try await environment.library.store(forChatID: persistedID).messages()
        #expect(saved.count == 4)
        #expect(saved[2].toolCalls.first?.arguments["content"] == "K7D2-PERSISTED-CONTENT two")
        #expect(saved[3].toolResult == second)
        #expect(
            try await environment.library.store(forChatID: persistedID).chat().workingDirectory
                == persisted.workingFolder
        )
        // The search finds all of it in the database file (and the content in the file written).
        #expect(try sandbox.filesContaining("K7D2-PERSISTED-WORK") == [database])
        #expect(try sandbox.filesContaining("K7D2-PERSISTED-CALL-2") == [database])
        #expect(try sandbox.filesContaining("K7D2-PERSISTED-FILE.txt") == [database])
        #expect(
            try sandbox.filesContaining("K7D2-PERSISTED-CONTENT two")
                == [database, "K7D2-PERSISTED-WORK/K7D2-PERSISTED-FILE.txt"]
        )
        #expect(try sandbox.count("chats") == 1)
        #expect(try sandbox.count("messages") == 4)
        #expect(try sandbox.count("folder_permissions") == 1)

        // An anonymous session in the very folder the persisted chat set to "always
        // allow". It is handed the same store and does not read it: it asks.
        let anonymousStore = environment.makeAnonymousStore()
        #expect(anonymousStore is InMemoryChatStore)
        let sameFolderPrompts = Prompts()
        let inSameFolder = try ToolSession(
            workingFolder: persistedFolder,
            sessionType: .agent,
            privacyMode: .anonymous,
            permissionStore: environment.permissions,
            askPermission: sameFolderPrompts.prompt
        )
        #expect(await inSameFolder.permissionMode() == .ask)
        let third = try await write(
            "W5X9-ANON-CONTENT in the granted folder",
            to: "W5X9-ANON-FILE-A.txt",
            id: "W5X9-ANON-CALL-A",
            in: inSameFolder,
            savingTo: anonymousStore
        )
        #expect(!third.isError)
        #expect(sameFolderPrompts.count == 1)

        // And one in a folder of its own, where "always allow" is given in the chat. It
        // holds for the session and is not saved.
        let anonymousFolder = try makeFolder("W5X9-ANON-WORK", in: sandbox)
        let anonymousPrompts = Prompts()
        let anonymous = try ToolSession(
            workingFolder: anonymousFolder,
            sessionType: .agent,
            privacyMode: .anonymous,
            permissionStore: environment.permissions,
            askPermission: anonymousPrompts.prompt
        )
        var anonymousChat = try await anonymousStore.chat()
        anonymousChat.sessionType = .agent
        anonymousChat.workingDirectory = anonymous.workingFolder
        try await anonymousStore.updateChat(anonymousChat)
        for index in 1...2 {
            let result = try await write(
                "W5X9-ANON-CONTENT \(index)",
                to: "W5X9-ANON-FILE-B.txt",
                id: "W5X9-ANON-CALL-B\(index)",
                in: anonymous,
                savingTo: anonymousStore
            )
            #expect(!result.isError)
        }
        #expect(anonymousPrompts.count == 1, "\"always allow\" held for the rest of the session")
        #expect(await anonymous.permissionMode() == .alwaysAllow)
        try await anonymous.setPermissionMode(.alwaysAllow)

        // The anonymous chat's tool turns exist, in memory.
        let held = try await anonymousStore.messages()
        #expect(held.count == 6)
        #expect(held.compactMap(\.toolResult).count == 3)
        #expect(try await anonymousStore.chat().workingDirectory == anonymous.workingFolder)

        // In the database: nothing new. No chat, no message, no permission, and (no model
        // ran here) no metrics row.
        #expect(try sandbox.count("chats") == 1)
        #expect(try sandbox.count("messages") == 4)
        #expect(try sandbox.count("generations") == 0)
        #expect(try sandbox.rows("SELECT working_dir FROM folder_permissions") == [[persisted.workingFolder]])
        #expect(
            try await environment.permissions.permissionMode(forWorkingFolder: anonymous.workingFolder ?? "") == .ask
        )
        #expect(try await environment.permissionCatalog.foldersWithAlwaysAllow() == [persisted.workingFolder])
        #expect(try await environment.library.summaries(matching: "").map(\.id) == [persistedID])
        // In the files: the anonymous folder's path, call ids and file names are nowhere.
        // What the tools wrote is real and is where it was written, and nowhere else.
        for marker in ["W5X9-ANON-WORK", "W5X9-ANON-CALL", "W5X9-ANON-FILE"] {
            #expect(try sandbox.filesContaining(marker).isEmpty, "\(marker)")
        }
        #expect(
            try sandbox.filesContaining("W5X9")
                == ["K7D2-PERSISTED-WORK/W5X9-ANON-FILE-A.txt", "W5X9-ANON-WORK/W5X9-ANON-FILE-B.txt"]
        )
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])
        #expect(try !sandbox.preferencesDump().contains("W5X9"))
        #expect(try !sandbox.preferencesDump().contains("K7D2"))

        // Revoking in Settings takes effect at the persisted chat's next modifying call,
        // though its session is already open. The anonymous session's own grant is its own.
        try await environment.permissionCatalog.revokeAlwaysAllow(forWorkingFolder: persisted.workingFolder ?? "")
        #expect(try sandbox.count("folder_permissions") == 0)
        #expect(await persisted.permissionMode() == .ask)
        let afterRevoke = try await write(
            "K7D2-PERSISTED-CONTENT three",
            to: "K7D2-PERSISTED-FILE.txt",
            id: "K7D2-PERSISTED-CALL-3",
            in: persisted,
            savingTo: persistedStore
        )
        #expect(!afterRevoke.isError)
        #expect(persistedPrompts.count == 2)
        #expect(await anonymous.permissionMode() == .alwaysAllow)
        #expect(try sandbox.count("folder_permissions") == 1)

        // "Delete everything" removes the saved permission and the folder's path with it.
        try await environment.eraser.deleteEverything()
        #expect(try sandbox.count("folder_permissions") == 0)
        #expect(try sandbox.filesContaining("K7D2-PERSISTED-WORK").isEmpty)
        #expect(try sandbox.filesContaining("K7D2-PERSISTED-CALL").isEmpty)
        #expect(await persisted.permissionMode() == .ask)
        // It has no reach into the anonymous chat, which lives in memory.
        #expect(try await anonymousStore.messages().count == 6)
    }
}
