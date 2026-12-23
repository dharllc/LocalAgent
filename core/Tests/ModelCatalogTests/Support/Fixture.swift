import Foundation

@testable import ModelCatalog

/// A temporary directory tree for one test. Builds model folders shaped like the real ones:
/// a Hugging Face cache whose snapshot files are links into `blobs/`, and plain directories.
struct Fixture: Sendable {
    /// The temporary directory. Used as the model folder unless a test makes its own.
    let root: URL

    init() throws {
        let name = "ModelCatalogTests-\(UUID().uuidString)"
        root = ModelFolders.normalized(FileManager.default.temporaryDirectory.appending(path: name))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// A subdirectory of the root, created.
    func folder(_ name: String) throws -> URL {
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The cache directory for a repository: `models--<org>--<name>`.
    func repository(_ repoID: String, in folder: URL? = nil) -> URL {
        let name = "models--" + repoID.replacingOccurrences(of: "/", with: "--")
        return (folder ?? root).appending(path: name, directoryHint: .isDirectory)
    }

    /// Adds a snapshot to a repository in the cache layout: each file is written to
    /// `blobs/` and linked from `snapshots/<revision>/`. Returns the snapshot directory.
    @discardableResult
    func addHubModel(
        _ repoID: String,
        in folder: URL? = nil,
        revision: String = "rev1",
        files: [String: Data],
        refsMain: String? = "rev1"
    ) throws -> URL {
        let repository = repository(repoID, in: folder)
        let snapshot = repository.appending(path: "snapshots/\(revision)", directoryHint: .isDirectory)
        for (name, contents) in files {
            let blob = "\(revision)-\(name.replacingOccurrences(of: "/", with: "_"))"
            try write(contents, to: repository.appending(path: "blobs/\(blob)"))
            let depth = name.split(separator: "/").count + 1
            try link(snapshot.appending(path: name), to: String(repeating: "../", count: depth) + "blobs/\(blob)")
        }
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        if let refsMain {
            try write(Data(refsMain.utf8), to: repository.appending(path: "refs/main"))
        }
        return snapshot
    }

    /// Adds a plain model directory: the files directly inside `<folder>/<name>/`.
    @discardableResult
    func addPlainModel(_ name: String, in folder: URL? = nil, files: [String: Data]) throws -> URL {
        let directory = (folder ?? root).appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (file, contents) in files {
            try write(contents, to: directory.appending(path: file))
        }
        return directory
    }

    func write(_ contents: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: file)
    }

    /// Creates a symbolic link at `link` whose target is `destination`, exactly as written.
    func link(_ link: URL, to destination: String) throws {
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
    }

    func setModified(_ date: Date, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: - Proving nothing changed

    struct Entry: Equatable {
        var type: String
        var size: UInt64
        var modified: Date
        var permissions: Int
        var linkDestination: String?
        var contents: Data?
    }

    /// Everything under the root, links not followed: each path's type, size, modification
    /// time, permissions, link target and contents.
    func treeSnapshot() throws -> [String: Entry] {
        let manager = FileManager.default
        var entries: [String: Entry] = [:]
        let paths = try [""] + manager.subpathsOfDirectory(atPath: root.path)
        for path in paths {
            let full = path.isEmpty ? root.path : root.path + "/" + path
            let attributes = try manager.attributesOfItem(atPath: full)
            let type = attributes[.type] as? FileAttributeType
            entries[path] = Entry(
                type: type?.rawValue ?? "",
                size: (attributes[.size] as? UInt64) ?? 0,
                modified: (attributes[.modificationDate] as? Date) ?? .distantPast,
                permissions: (attributes[.posixPermissions] as? Int) ?? -1,
                linkDestination: type == .typeSymbolicLink ? try manager.destinationOfSymbolicLink(atPath: full) : nil,
                contents: type == .typeRegular ? try Data(contentsOf: URL(fileURLWithPath: full)) : nil
            )
        }
        return entries
    }
}

/// Contents for the files of a made-up model. No real weights: the "safetensors" files are a
/// valid header followed by filler.
enum Sample {
    static func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func config(
        modelType: String? = "llama",
        quantizationBits: Int? = 4,
        contextLength: Int? = 4096
    ) -> Data {
        var object: [String: Any] = ["hidden_size": 16]
        if let modelType { object["model_type"] = modelType }
        if let quantizationBits { object["quantization"] = ["group_size": 64, "bits": quantizationBits] }
        if let contextLength { object["max_position_embeddings"] = contextLength }
        return json(object)
    }

    /// A safetensors file: the header length, the header, then `payload` filler bytes.
    /// `format` goes in the header's `__metadata__`; `nil` leaves the metadata out.
    static func safetensors(format: String? = "mlx", payload: Int = 100) -> Data {
        var object: [String: Any] = ["weight": ["dtype": "F16", "shape": [1], "data_offsets": [0, 2]]]
        if let format { object["__metadata__"] = ["format": format] }
        return safetensors(header: json(object), payload: payload)
    }

    /// A `.safetensors` file whose header carries `metadata` under `__metadata__`.
    static func safetensors(metadata: [String: String], payload: Int = 100) -> Data {
        safetensors(
            header: json([
                "weight": ["dtype": "BF16", "shape": [1], "data_offsets": [0, 2]], "__metadata__": metadata,
            ]),
            payload: payload
        )
    }

    static func safetensors(header: Data, declaredLength: UInt64? = nil, payload: Int = 0) -> Data {
        let length = declaredLength ?? UInt64(header.count)
        return Data((0..<8).map { UInt8(truncatingIfNeeded: length >> (8 * UInt64($0))) }) + header
            + Data(repeating: 0, count: payload)
    }

    static let tokenizer = json(["version": "1.0"])

    static func tokenizerConfig(chatTemplate: Any? = "{{ messages }}") -> Data {
        var object: [String: Any] = ["tokenizer_class": "PreTrainedTokenizerFast"]
        if let chatTemplate { object["chat_template"] = chatTemplate }
        return json(object)
    }

    /// The files of a complete MLX-converted chat model.
    static func mlxModel(
        modelType: String? = "llama",
        quantizationBits: Int? = 4,
        contextLength: Int? = 4096
    ) -> [String: Data] {
        [
            "config.json": config(
                modelType: modelType,
                quantizationBits: quantizationBits,
                contextLength: contextLength
            ),
            "tokenizer.json": tokenizer,
            "tokenizer_config.json": tokenizerConfig(),
            "model.safetensors": safetensors(format: "mlx"),
        ]
    }

    /// The files of a complete model that was never converted for MLX.
    static func plainModel(modelType: String? = "qwen3") -> [String: Data] {
        [
            "config.json": config(modelType: modelType, quantizationBits: nil),
            "tokenizer.json": tokenizer,
            "tokenizer_config.json": tokenizerConfig(chatTemplate: nil),
            "model.safetensors": safetensors(format: "pt"),
        ]
    }
}

extension Dictionary where Key == String, Value == Data {
    /// A copy with some files replaced (`nil` removes the file).
    func with(_ changes: [String: Data?]) -> [String: Data] {
        var copy = self
        for (name, contents) in changes {
            copy[name] = contents
        }
        return copy
    }
}
