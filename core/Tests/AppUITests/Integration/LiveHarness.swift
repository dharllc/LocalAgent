import AppCore
import AppKit
import Foundation
import Inference
import ModelCatalog
import Persistence
import SQLite3
import Synchronization
import MCPClient
import MCPTestSupport
import Testing

@testable import AppUI

/// What one integration test leaves behind: on disk, a directory holding the database's
/// folder and a model folder; and a private preferences suite, which is kept in memory
/// (`InMemoryDefaults`) and is no file. All of it is removed when released.
///
/// Two `LiveHarness`es over the same sandbox, one after the other, are a relaunch: the
/// second sees only what the first left on disk.
final class LiveSandbox: Sendable {
    /// The fixture model every sandbox starts with.
    static let chatModel = "mlx-community/Fixture-Chat-1B-4bit"
    /// A fixture model whose chat template reads the tools, added with `addToolModel()`.
    static let toolModel = "mlx-community/Fixture-Tools-1B-4bit"
    /// A chat template the catalog reads as having tool support.
    static let toolTemplate = "{% if tools %}{{ tools }}{% endif %}{{ messages }}"
    /// A model whose files describe a vision model of a type the engine library implements.
    static let visionModel = "mlx-community/Fixture-Vision-1B-4bit"
    static let revision = "rev1"

    let root: URL
    let suiteName = "AppUIIntegrationTests.\(UUID().uuidString)"

    /// Holds the database file and anything SQLite puts beside it.
    var databaseDirectory: URL { root.appending(path: "Database", directoryHint: .isDirectory) }
    var databaseURL: URL { databaseDirectory.appending(path: "localagent.sqlite", directoryHint: .notDirectory) }
    var modelFolder: URL { root.appending(path: "Models", directoryHint: .isDirectory) }
    /// The MCP servers file, beside the database, so the byte searches see it.
    var serverFile: URL { databaseDirectory.appending(path: "mcp.json", directoryHint: .notDirectory) }
    /// The skills folder, beside the database too, for a harness that is given one.
    var skillsFolder: URL { databaseDirectory.appending(path: "skills", directoryHint: .isDirectory) }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "AppUIIntegrationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: modelFolder, withIntermediateDirectories: true)
        try addModel(Self.chatModel)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
        InMemoryDefaults.discard(suite: suiteName)
    }

    // MARK: Models

    /// A second model folder inside the sandbox, empty.
    func addModelFolder(_ name: String) throws -> URL {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Writes a made-up model in the Hugging Face cache layout that the real catalog
    /// classifies as a complete MLX conversion with a chat template. There are no weights:
    /// the safetensors file is a valid header and two bytes. Only a scripted engine can
    /// "load" it.
    func addModel(
        _ repoID: String,
        to folder: URL? = nil,
        modelType: String = "llama",
        bits: Int = 4,
        chatTemplate: String = "{{ messages }}",
        vision: Bool = false
    ) throws {
        let repository = (folder ?? modelFolder)
            .appending(path: "models--" + repoID.replacingOccurrences(of: "/", with: "--"), directoryHint: .isDirectory)
        let snapshot = repository.appending(path: "snapshots/\(Self.revision)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: repository.appending(path: "refs", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        try Data(Self.revision.utf8).write(to: repository.appending(path: "refs/main"))

        var config: [String: Any] = [
            "model_type": modelType,
            "quantization": ["group_size": 64, "bits": bits],
            "max_position_embeddings": 4096,
        ]
        if vision {
            config["vision_config"] = ["hidden_size": 8, "patch_size": 14]
        }
        let tokenizerConfig = ["tokenizer_class": "PreTrainedTokenizerFast", "chat_template": chatTemplate]
        let header = try Self.json([
            "__metadata__": ["format": "mlx"],
            "weight": ["dtype": "F16", "shape": [1], "data_offsets": [0, 2]],
        ])
        // A safetensors file: the header's length as a little-endian 64-bit integer, the
        // header, then the tensor data.
        let length = Data((0..<8).map { UInt8(truncatingIfNeeded: UInt64(header.count) >> (8 * UInt64($0))) })
        var files = [
            "config.json": try Self.json(config),
            "tokenizer.json": try Self.json(["version": "1.0"]),
            "tokenizer_config.json": try Self.json(tokenizerConfig),
            "model.safetensors": length + header + Data(repeating: 0, count: 2),
        ]
        if vision {
            files["preprocessor_config.json"] = try Self.json(["processor_class": "Qwen2VLProcessor"])
        }
        for (name, contents) in files {
            try contents.write(to: snapshot.appending(path: name, directoryHint: .notDirectory))
        }
    }

    /// Adds the fixture model that can use tools.
    func addToolModel() throws {
        try addModel(Self.toolModel, chatTemplate: Self.toolTemplate)
    }

    /// Adds the fixture model that takes images: a vision configuration, a processor
    /// configuration, and a model type that the engine library's vision factory implements
    /// (`qwen2_vl`, read from its registry). It can use tools too.
    func addVisionModel() throws {
        try addModel(Self.visionModel, modelType: "qwen2_vl", chatTemplate: Self.toolTemplate, vision: true)
    }

    /// A folder inside the sandbox for a tool chat to work in.
    func makeWorkingFolder(_ name: String) throws -> String {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.path(percentEncoded: false)
    }

    private static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    // MARK: What is on disk

    /// Every regular file under the sandbox, as a path relative to its root.
    func files() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)).sorted().filter { path in
            let attributes = try FileManager.default.attributesOfItem(atPath: root.appending(path: path).path)
            return attributes[.type] as? FileAttributeType == .typeRegular
        }
    }

    /// The names of the files in the database's directory: the database, and any journal,
    /// `-wal` or `-shm` file beside it.
    func databaseFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: databaseDirectory.path(percentEncoded: false)).sorted()
    }

    /// The files whose raw bytes contain `text`, encoded as UTF-8 or as UTF-16 in either
    /// byte order.
    func filesContaining(_ text: String) throws -> [String] {
        try filesContaining(anyOf: [
            Data(text.utf8),
            try #require(text.data(using: .utf16LittleEndian)),
            try #require(text.data(using: .utf16BigEndian)),
        ])
    }

    /// The files whose raw bytes contain any of the byte strings.
    func filesContaining(anyOf needles: [Data]) throws -> [String] {
        try files().filter { path in
            let bytes = try Data(contentsOf: root.appending(path: path, directoryHint: .notDirectory))
            return needles.contains { bytes.range(of: $0) != nil }
        }
    }

    /// Everything saved in the preferences suite, as property-list XML and as a
    /// description, for searching.
    func preferencesDump() throws -> String {
        let domain = InMemoryDefaults(suite: suiteName).persistentDomain(forName: suiteName) ?? [:]
        let xml = try PropertyListSerialization.data(fromPropertyList: domain, format: .xml, options: 0)
        return String(decoding: xml, as: UTF8.self) + "\n" + String(describing: domain)
    }

    // MARK: The database, read independently

    struct DatabaseFailure: Error {
        var code: Int32
    }

    /// Runs `sql` against the database file through SQLite's C API, on a read-only
    /// connection of its own, and returns each row's columns as text (`nil` for NULL).
    /// The assertions made with it do not depend on the code under test.
    func rows(_ sql: String) throws -> [[String?]] {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        var code = sqlite3_open_v2(databaseURL.path(percentEncoded: false), &connection, SQLITE_OPEN_READONLY, nil)
        guard code == SQLITE_OK else { throw DatabaseFailure(code: code) }
        // The app's own connection may be writing at this moment. Wait for it, as the app's
        // pool does, rather than fail with SQLITE_BUSY: on a loaded Mac that happened in
        // full runs, never when the suite ran alone.
        sqlite3_busy_timeout(connection, 5_000)

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        code = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
        guard code == SQLITE_OK else { throw DatabaseFailure(code: code) }

        var rows: [[String?]] = []
        while true {
            code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw DatabaseFailure(code: code) }
            rows.append(
                (0..<sqlite3_column_count(statement)).map { index in
                    sqlite3_column_text(statement, index).map { String(cString: $0) }
                }
            )
        }
    }

    func count(_ table: String) throws -> Int {
        let value = try #require(try rows("SELECT COUNT(*) FROM \(table)").first?.first ?? nil)
        return try #require(Int(value))
    }

    // MARK: The metrics rows

    /// The columns of `generations` that hold text: identifiers of the model and of
    /// software, and two words from fixed lists.
    static let metricsTextColumns: Set<String> = [
        "model_ref", "engine_version", "quantization", "stop_reason", "app_version", "origin",
    ]

    /// What is wrong with the `generations` table as a place that holds only content-free
    /// rows (AGENTS.md, hard rule 4), read from the file itself. Empty when nothing is:
    /// the table has exactly the documented columns, every stored value is a number
    /// except in the six columns that hold identifiers and fixed words, the only binary
    /// value is a row's own id, the stop reason and the origin are words from their lists,
    /// and no count is negative.
    func metricsProblems() throws -> [String] {
        var problems: [String] = []
        let columns = try rows("SELECT name FROM pragma_table_info('generations')").compactMap { $0[0] }
        if columns != GenerationsCSV.columns {
            problems.append("columns: \(columns)")
        }
        let kinds = try rows("SELECT \(columns.map { "typeof(\($0))" }.joined(separator: ", ")) FROM generations")
        for row in kinds {
            for (column, kind) in zip(columns, row) {
                let allowed: Set<String?> =
                    if column == "id" {
                        ["blob"]
                    } else if Self.metricsTextColumns.contains(column) {
                        ["text", "null"]
                    } else {
                        ["integer", "real", "null"]
                    }
                if !allowed.contains(kind) {
                    problems.append("\(column) holds a \(kind ?? "nil")")
                }
            }
        }
        let words = try rows("SELECT DISTINCT stop_reason, origin FROM generations")
        for row in words {
            if StopReason(rawValue: row[0] ?? "") == nil || GenerationOrigin(rawValue: row[1] ?? "") == nil {
                problems.append("words: \(row)")
            }
        }
        let negative = try rows(
            "SELECT COUNT(*) FROM generations WHERE tools_offered < 0 OR tool_calls < 0 "
                + "OR tool_calls_rejected < 0 OR images < 0"
        )
        if negative != [["0"]] {
            problems.append("a negative count")
        }
        return problems
    }

    /// What is wrong with the `tool_runs` table as a place that holds only content-free
    /// rows, read from the file itself. Empty when nothing is: the table has exactly the
    /// documented columns, `kind` and `outcome` are words from their fixed lists, the only
    /// other text is the app's version, the only binary value is a row's own id, and no
    /// duration is negative.
    func toolRunProblems() throws -> [String] {
        var problems: [String] = []
        let columns = try rows("SELECT name FROM pragma_table_info('tool_runs')").compactMap { $0[0] }
        if columns != ToolRunsCSV.columns {
            problems.append("columns: \(columns)")
        }
        let kinds = try rows("SELECT \(columns.map { "typeof(\($0))" }.joined(separator: ", ")) FROM tool_runs")
        let text: Set<String> = ["kind", "outcome", "app_version"]
        for row in kinds {
            for (column, kind) in zip(columns, row) {
                let allowed: Set<String?> =
                    if column == "id" {
                        ["blob"]
                    } else if text.contains(column) {
                        ["text"]
                    } else {
                        ["integer", "real", "null"]
                    }
                if !allowed.contains(kind) {
                    problems.append("\(column) holds a \(kind ?? "nil")")
                }
            }
        }
        for row in try rows("SELECT DISTINCT kind, outcome FROM tool_runs") {
            if ToolRunKind(rawValue: row[0] ?? "") == nil || ToolRunOutcome(rawValue: row[1] ?? "") == nil {
                problems.append("words: \(row)")
            }
        }
        if try rows("SELECT COUNT(*) FROM tool_runs WHERE duration_ms < 0") != [["0"]] {
            problems.append("a negative duration")
        }
        return problems
    }

    /// The counts and the origin of every metrics row, in the order the rows were written:
    /// `anonymous`, `tools_offered`, `tool_calls`, `tool_calls_rejected`, `images`, `origin`.
    func metricsCounts() throws -> [[String?]] {
        try rows(
            "SELECT anonymous, tools_offered, tool_calls, tool_calls_rejected, images, origin "
                + "FROM generations ORDER BY rowid"
        )
    }
}

extension UUID {
    /// How SQLite's `hex()` prints the 16-byte value the database stores for this id.
    var databaseHex: String { uuidString.replacingOccurrences(of: "-", with: "") }

    /// The 16 bytes the database would store for this id.
    var bytes: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}

/// The anonymous stores the live environment has handed out.
final class HandedOutStores: Sendable {
    private let stores = Mutex<[any ChatStore]>([])

    func add(_ store: any ChatStore) {
        stores.withLock { $0.append(store) }
    }

    var all: [any ChatStore] { stores.withLock { $0 } }
}

/// The app as the bridge builds it (`boot` in electron/Bridge/Runtime.swift),
/// `AppEnvironment.live`, over a sandbox: the real inference service, model catalog,
/// database, in-memory anonymous store and preferences, with a scripted engine where the
/// app has MLX.
///
/// Two things are changed after `live` returns, both through the environment's own
/// properties. The frame ticker is one the test advances by hand, so streaming is
/// deterministic. And the anonymous-store factory is wrapped so a test can look inside the
/// store it handed out; the store itself still comes from the live factory.
@MainActor
final class LiveHarness {
    nonisolated static let appVersion = "9.9-integration"

    let sandbox: LiveSandbox
    let engine = ScriptedEngine()
    let ticker = ManualTicker()
    let defaults: UserDefaults
    let pasteboard = NSPasteboard.withUniqueName()
    let anonymousStores = HandedOutStores()
    /// Stands where the app starts child processes: every MCP server here is scripted.
    let launcher = ScriptedLauncher()
    /// Stands where the app watches the servers file's folder: a test says when it changed.
    let fileWatcher = ManualFolderWatcher()
    /// The same for the skills folder.
    let skillsWatcher = ManualFolderWatcher()
    let environment: AppEnvironment
    let session: AppSession
    private var windowTasks: [Task<Void, Never>] = []

    /// - Parameter physicalMemoryBytes: Pretend the Mac has this much memory. Left out, the
    ///   wiring asks the system, as the app does.
    /// - Parameter skills: Whether the app is given its skills folder, as the bridge gives
    ///   it. Off for the tests that are about something else, whose tool chats would
    ///   otherwise all be offered `save_skill`.
    init(
        sandbox: LiveSandbox,
        isArchitectureSupported: @escaping @Sendable (String) async -> Bool = { _ in true },
        takesImages: @escaping @Sendable (ModelDescriptor) async -> Bool = MLXSupport.takesImages,
        physicalMemoryBytes: Int64? = nil,
        skills: Bool = false
    ) async throws {
        self.sandbox = sandbox
        defaults = InMemoryDefaults(suite: sandbox.suiteName)
        let database = try await AppDatabase.open(at: sandbox.databaseURL)
        var environment =
            if let physicalMemoryBytes {
                AppEnvironment.live(
                    database: database,
                    engine: engine,
                    isArchitectureSupported: isArchitectureSupported,
                    takesImages: takesImages,
                    modelFolders: [sandbox.modelFolder],
                    defaults: defaults,
                    appVersion: Self.appVersion,
                    physicalMemory: { physicalMemoryBytes },
                    serverLauncher: launcher,
                    serverFile: sandbox.serverFile,
                    serverFileWatcher: fileWatcher,
                    skillsFolder: skills ? sandbox.skillsFolder : nil,
                    skillsFolderWatcher: skillsWatcher
                )
            } else {
                AppEnvironment.live(
                    database: database,
                    engine: engine,
                    isArchitectureSupported: isArchitectureSupported,
                    takesImages: takesImages,
                    modelFolders: [sandbox.modelFolder],
                    defaults: defaults,
                    appVersion: Self.appVersion,
                    serverLauncher: launcher,
                    serverFile: sandbox.serverFile,
                    serverFileWatcher: fileWatcher,
                    skillsFolder: skills ? sandbox.skillsFolder : nil,
                    skillsFolderWatcher: skillsWatcher
                )
            }
        let ticker = ticker
        environment.makeFrameTicker = { ticker }
        environment.commandShell = .plain
        let makeStore = environment.makeAnonymousStore
        let anonymousStores = anonymousStores
        environment.makeAnonymousStore = {
            let store = makeStore()
            anonymousStores.add(store)
            return store
        }
        self.environment = environment
        session = AppSession(environment: environment, pasteboard: pasteboard)
    }

    isolated deinit {
        pasteboard.releaseGlobally()
    }

    // MARK: Windows

    /// Opens a persisted window the way its scene does, with `run()` in a task, and waits
    /// until the chat, the model list and the sidebar have loaded.
    func openWindow(chatID: UUID = UUID()) async -> ChatWindowModel {
        let window = session.makeWindow(chatID: chatID)
        windowTasks.append(Task { await window.run() })
        await eventually { window.chat.isLoaded && window.picker.hasLoaded && window.sidebar.hasLoaded }
        return window
    }

    func openAnonymousWindow() async -> AnonymousWindowModel {
        let window = session.makeAnonymousWindow()
        windowTasks.append(Task { await window.run() })
        await eventually { window.chat.isLoaded && window.picker.hasLoaded }
        return window
    }

    /// Ends every window's `run()`, as the windows closing does.
    func endWindowTasks() async {
        for task in windowTasks {
            task.cancel()
            await task.value
        }
        windowTasks = []
    }

    // MARK: Chatting

    /// Picks a fixture model in a chat's picker: the plain chat model unless another is named.
    @discardableResult
    func selectChatModel(
        in chat: ChatViewModel,
        _ repoID: String = LiveSandbox.chatModel
    ) async throws -> ModelDescriptor {
        let model = try #require(chat.picker.availableModels.first { $0.ref.repoID == repoID })
        chat.selectModel(model)
        await chat.saveTask?.value
        return model
    }

    /// Types `text` into the composer, sends it, and lets the engine play `reply` to its
    /// end. No frame is delivered on the way, so the text arrives with the final flush.
    func exchange(in chat: ChatViewModel, _ text: String, reply: ScriptedEngine.Response) async {
        await engine.enqueue(reply)
        chat.draft = text
        chat.send()
        await chat.generationTask?.value
    }
}

/// A folder watcher that reports a change when the test says so, and never by itself.
final class ManualFolderWatcher: FolderWatching {
    private let handler = Mutex<(@Sendable () -> Void)?>(nil)

    func watch(_ folders: [URL], onChange: @escaping @Sendable () -> Void) {
        handler.withLock { $0 = onChange }
    }

    func stop() {
        handler.withLock { $0 = nil }
    }

    /// Something in the watched folder changed.
    func fire() {
        handler.withLock { $0 }?()
    }
}
