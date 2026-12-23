import AppCore
import Darwin
import Foundation
import Inference
import Testing

@testable import AppUI

/// AGENTS.md, hard rule 1: the app makes no network requests. This is the runtime half of
/// the check, for everything above the engine: a whole chat session through the live
/// wiring, watched for network descriptors. The engine itself, where the dependencies that
/// are able to use the network sit, is covered by the opt-in test in
/// Tests/InferenceTests/MLX/, and the app's own sources by `SourceScanTests`.
///
/// The suite is serialized because the control tests open sockets on purpose, which a
/// session running beside them in this process would see.
@MainActor
@Suite("No network", .serialized, .hangBackstop)
struct NoNetworkTests {
    @Test("The probe sees internet sockets, connected or not, and nothing else")
    func probeSeesInternetSockets() throws {
        let baseline = NetworkProbe.snapshot()

        // Sockets that have not connected to anything yet are already visible.
        let unconnected = [socket(AF_INET, SOCK_STREAM, 0), socket(AF_INET6, SOCK_DGRAM, 0)]
        // A local socket is not networking, and is not reported.
        let local = socket(AF_UNIX, SOCK_STREAM, 0)
        var opened = NetworkProbe.snapshot().subtracting(baseline)
        #expect(opened.count == 2)
        #expect(opened.allSatisfy { $0.kind == .internetSocket })
        #expect(opened.first { $0.descriptor == unconnected[0] }?.detail.hasPrefix("AF_INET stream") == true)
        #expect(opened.first { $0.descriptor == unconnected[1] }?.detail.hasPrefix("AF_INET6 datagram") == true)
        for descriptor in unconnected + [local] {
            close(descriptor)
        }
        #expect(NetworkProbe.snapshot().subtracting(baseline).isEmpty)

        // A connection to a listener on this machine: the listener, and the client with
        // both of its endpoints.
        let listener = try LoopbackListener()
        let client = try listener.connectClient()
        opened = NetworkProbe.snapshot().subtracting(baseline)
        #expect(opened.count == 2)
        #expect(
            opened.first { $0.descriptor == listener.descriptor }?.detail.contains("127.0.0.1:\(listener.port) ->")
                == true
        )
        #expect(opened.first { $0.descriptor == client }?.detail.hasSuffix("-> 127.0.0.1:\(listener.port)") == true)
        #expect(
            NetworkProbe.opened(in: NetworkProbe.snapshot(), since: baseline).count == 2,
            "The report a failing test prints lists both"
        )
        close(client)
        listener.close()
        #expect(NetworkProbe.snapshot().subtracting(baseline).isEmpty)
    }

    /// Two test targets use the probe and each has its own copy of the file.
    @Test("The two copies of the probe are the same")
    func probeCopiesMatch() throws {
        let here = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "NetworkProbe.swift")
        let other = SourceScan.packageRoot.appending(path: "Tests/InferenceTests/MLX/NetworkProbe.swift")
        #expect(try Data(contentsOf: here) == Data(contentsOf: other))
    }

    @Test("A whole chat session, persisted and anonymous, opens no network descriptors")
    func chatSession() async throws {
        let watch = NetworkWatch()

        // Launch: open the database, scan the model folder, apply preferences.
        let sandbox = try LiveSandbox()
        try sandbox.addToolModel()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        watch.look()

        // A persisted chat: load the model, stream a reply, and look while it streams.
        let window = await harness.openWindow()
        let chat = window.chat
        try await harness.selectChatModel(in: chat)
        watch.look()
        let reply = ScriptedEngine.Response.reply("<think>", "Thinking.", "</think>", "Hello ", "there.")
        await harness.engine.enqueue(reply)
        // The hook runs before every chunk and before the response ends.
        await harness.engine.setChunkHook { _ in watch.look() }
        chat.send("Hello")
        await chat.generationTask?.value
        await harness.engine.setChunkHook(nil)
        #expect(chat.messages.last?.content == "Hello there.")
        watch.look()

        // A follow-up, a regenerate, a search, a second chat, and deleting the first one
        // (which compacts the database).
        await harness.exchange(in: chat, "And again?", reply: .reply("Again."))
        await harness.engine.enqueue(.reply("Once more."))
        chat.regenerate()
        await chat.generationTask?.value
        #expect(chat.messages.map(\.content) == ["Hello", "Hello there.", "And again?", "Once more."])
        window.sidebar.searchText = "again"
        await window.sidebar.searchTask?.value
        #expect(window.sidebar.groups.flatMap(\.chats).map(\.id) == [chat.chat.id])
        watch.look()
        let firstChat = chat.chat.id
        window.newChat()
        await chat.closeTask?.value
        await window.chat.loadTask?.value
        window.deleteChat(firstChat)
        await window.deleteTask?.value
        #expect(try sandbox.count("chats") == 0)
        watch.look()

        // An anonymous chat, closed at the end.
        let anonymous = await harness.openAnonymousWindow()
        try await harness.selectChatModel(in: anonymous.chat)
        await harness.exchange(in: anonymous.chat, "Privately?", reply: .reply("<think>", "Hm.", "</think>", "Yes."))
        #expect(anonymous.chat.messages.last?.content == "Yes.")
        watch.look()
        anonymous.close()
        await anonymous.chat.closeTask?.value
        watch.look()

        // A tool chat that calls a tool of an MCP server, through the client and the
        // server manager. The server is scripted: what a server's own process does is that
        // program's business and no part of the app (docs/decisions.md, 0009).
        let notes = MCPServerConfiguration(name: "Notes", command: "notes")
        try await harness.environment.servers.add(notes)
        await harness.environment.servers.reload()
        let toolWindow = await harness.openWindow()
        try await harness.selectChatModel(in: toolWindow.chat, LiveSandbox.toolModel)
        toolWindow.chat.setSessionType(.agent)
        await harness.engine.enqueue(.calling(ToolCall(id: "echo-1", name: "Notes__echo", arguments: ["text": "hi"])))
        await harness.engine.enqueue(.reply("Echoed."))
        toolWindow.chat.send("Echo it")
        await eventually { toolWindow.chat.tools.pendingRequest != nil }
        watch.look()
        toolWindow.chat.answerPermission(.allowOnce)
        await toolWindow.chat.generationTask?.value
        #expect(harness.launcher.calls.map(\.name) == ["echo"])
        watch.look()
        toolWindow.close()
        await toolWindow.chat.closeTask?.value
        await harness.environment.stopServers()
        watch.look()

        // Settings: change the idle time, delete everything. Then the windows close.
        let settings = harness.session.makeSettings()
        await settings.load()
        settings.idleUnload = .never
        await settings.applyTask?.value
        settings.request(.deleteEverything)
        settings.confirmPendingAction()
        await settings.deleteTask?.value
        #expect(try sandbox.count("generations") == 0)
        window.close()
        await window.chat.closeTask?.value
        await harness.environment.inference.unloadModel()
        await harness.endWindowTasks()
        watch.look()

        #expect(await harness.engine.requests.count == 6, "The session really did generate")
        #expect(watch.opened == [], "The chat session opened a network descriptor")

        // The check above can only be trusted if a real request would have tripped it.
        // This comes last, in the same test, because Network.framework's policy descriptor
        // is opened once per process and never closed: once this has run, that part of the
        // probe has nothing left to notice.
        try await assertARequestWouldHaveBeenSeen()
    }

    /// Makes an HTTP request with `URLSession` to a listener on 127.0.0.1 and checks what
    /// the probe sees: an internet socket while the connection is open, and Network.framework's
    /// policy descriptor during and after it, when the connection itself has gone. Then
    /// looks up a host name and checks that the probe sees the resolver connection.
    private func assertARequestWouldHaveBeenSeen() async throws {
        let before = NetworkProbe.snapshot()
        let listener = try LoopbackListener()
        defer { listener.close() }
        let configuration = URLSessionConfiguration.ephemeral
        // No proxy, whatever the machine is set up to use: the request goes to this
        // machine and nowhere else.
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        let url = try #require(URL(string: "http://127.0.0.1:\(listener.port)/"))
        let task = session.dataTask(with: url)
        task.resume()
        let accepted = try await listener.accept()

        let during = NetworkProbe.snapshot()
        #expect(
            during.subtracting(before).contains { socket in
                socket.kind == .internetSocket && socket.detail.hasSuffix("-> 127.0.0.1:\(listener.port)")
            },
            "The request's connection is an internet socket in this process"
        )
        #expect(during.contains { $0.kind == .networkFramework })

        // The request ends and its connection closes.
        task.cancel()
        session.invalidateAndCancel()
        close(accepted)
        while NetworkProbe.snapshot().contains(where: { $0.detail.hasSuffix("-> 127.0.0.1:\(listener.port)") }) {
            await Task.yield()
        }
        #expect(
            NetworkProbe.snapshot().contains { $0.kind == .networkFramework },
            "The policy descriptor outlives the connection, so a request that came and went is still noticed"
        )

        // Looking up a host name connects to the system resolver, and that connection is
        // kept too. The name is this machine's own, which is answered without a query.
        #expect(!before.contains { $0.kind == .resolver })
        var addresses: UnsafeMutablePointer<addrinfo>?
        #expect(getaddrinfo("localhost", nil, nil, &addresses) == 0)
        freeaddrinfo(addresses)
        #expect(NetworkProbe.snapshot().contains { $0.kind == .resolver })
    }
}
