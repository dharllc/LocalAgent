import Foundation
import Testing

@testable import Inference

/// Writes small `.safetensors` files for tests.
enum SafetensorsFixture {
    struct Tensor {
        var name: String
        var dtype: String
        var shape: [Int]
        var bytes: [UInt8]
    }

    /// The bytes of a file holding `tensors`, one after another.
    static func file(_ tensors: [Tensor], metadata: Bool = true) -> Data {
        var header: [String: Any] = metadata ? ["__metadata__": ["format": "mlx"]] : [:]
        var offset = 0
        for tensor in tensors {
            header[tensor.name] = [
                "dtype": tensor.dtype, "shape": tensor.shape,
                "data_offsets": [offset, offset + tensor.bytes.count],
            ]
            offset += tensor.bytes.count
        }
        let json = try! JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var data = Data()
        withUnsafeBytes(of: UInt64(json.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(json)
        for tensor in tensors { data.append(contentsOf: tensor.bytes) }
        return data
    }

    /// Bytes `first`, `first + 1`, ... so that every row of a tensor is recognizable.
    static func counting(from first: Int, count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: first + $0) }
    }

    static func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ngram-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

@Suite struct SafetensorsHeaderTests {
    @Test func readsWhereEachTensorIs() throws {
        let directory = try SafetensorsFixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "model.safetensors")
        let data = SafetensorsFixture.file([
            .init(name: "a", dtype: "F32", shape: [1, 2], bytes: Array(repeating: 1, count: 8)),
            .init(name: "b", dtype: "U32", shape: [3], bytes: Array(repeating: 2, count: 12)),
        ])
        try data.write(to: url)

        let header = try SafetensorsHeader(contentsOf: url)

        // The metadata entry is not a tensor.
        #expect(header.tensors.count == 2)
        let dataStart = data.count - 20
        #expect(header.tensors["a"] == .init(dtype: "F32", shape: [1, 2], byteRange: dataStart..<dataStart + 8))
        #expect(header.tensors["b"] == .init(dtype: "U32", shape: [3], byteRange: dataStart + 8..<dataStart + 20))
    }

    @Test func skipsEntriesThatAreNotTensors() throws {
        let json = Data(
            #"{"ok": {"dtype": "F32", "shape": [1], "data_offsets": [0, 4]}, "backwards": {"dtype": "F32", "shape": [1], "data_offsets": [4, 0]}, "short": {"dtype": "F32", "shape": [1], "data_offsets": [4]}, "text": "x"}"#
                .utf8
        )
        let header = try SafetensorsHeader(json: json, dataStart: 100, file: "f")
        #expect(Array(header.tensors.keys) == ["ok"])
        #expect(header.tensors["ok"]?.byteRange == 100..<104)
    }

    @Test func refusesFilesThatAreNotSafetensors() throws {
        let directory = try SafetensorsFixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "weights.safetensors")

        try Data([1, 2, 3]).write(to: url)
        #expect(throws: NGramTableError.malformed("weights.safetensors is too short to be a safetensors file")) {
            try SafetensorsHeader(contentsOf: url)
        }
        // A header length far larger than the file.
        try Data([255, 255, 255, 255, 255, 255, 255, 127]).write(to: url)
        #expect(throws: NGramTableError.malformed("weights.safetensors has an unreadable header")) {
            try SafetensorsHeader(contentsOf: url)
        }
        // A header that is cut short.
        try Data([200, 0, 0, 0, 0, 0, 0, 0, 123]).write(to: url)
        #expect(throws: NGramTableError.malformed("weights.safetensors has an unreadable header")) {
            try SafetensorsHeader(contentsOf: url)
        }
        // A header that is not JSON.
        try Data([2, 0, 0, 0, 0, 0, 0, 0, 1, 2]).write(to: url)
        #expect(throws: NGramTableError.malformed("weights.safetensors has an unreadable header")) {
            try SafetensorsHeader(contentsOf: url)
        }
        #expect(throws: (any Error).self) {
            try SafetensorsHeader(contentsOf: directory.appending(path: "absent.safetensors"))
        }
    }
}

@Suite struct NGramTableReaderTests {
    private let prefix = "language_model.model.layers.1.ple.ple_embedding.ngram_embedding"

    private func write(_ files: [String: Data], index: [String: String]? = nil) throws -> URL {
        let directory = try SafetensorsFixture.temporaryDirectory()
        for (name, data) in files {
            try data.write(to: directory.appending(path: name))
        }
        if let index {
            let json = try JSONSerialization.data(withJSONObject: ["weight_map": index])
            try json.write(to: directory.appending(path: "model.safetensors.index.json"))
        }
        return directory
    }

    /// A plain table of 5 rows of two 32-bit values, in shards of 3 and 2 rows.
    @Test func readsRowsOfAPlainTableInTheOrderAsked() throws {
        let directory = try write([
            "model.safetensors": SafetensorsFixture.file([
                .init(name: "other", dtype: "F32", shape: [1], bytes: [9, 9, 9, 9]),
                .init(
                    name: "\(prefix).shards.0.weight",
                    dtype: "F32",
                    shape: [3, 2],
                    bytes: SafetensorsFixture.counting(from: 0, count: 24)
                ),
                .init(
                    name: "\(prefix).shards.1.weight",
                    dtype: "F32",
                    shape: [2, 2],
                    bytes: SafetensorsFixture.counting(from: 100, count: 16)
                ),
            ])
        ])
        defer { try? FileManager.default.removeItem(at: directory) }

        let table = try NGramTableReader(directory: directory, prefix: prefix, rowCount: 5, width: 2, shardCount: 2)

        #expect(table.rowCount == 5)
        #expect(table.width == 2)
        #expect(table.layout == .init(weightDType: "F32", weightRowBytes: 8, quantization: nil))
        let rows = table.rows([4, 0, 2, 3, 0])
        #expect(rows.count == 5)
        #expect(rows.scales == nil)
        #expect(rows.biases == nil)
        #expect(
            Array(rows.weight)
                == SafetensorsFixture.counting(from: 108, count: 8) + SafetensorsFixture.counting(from: 0, count: 8)
                + SafetensorsFixture.counting(from: 16, count: 8) + SafetensorsFixture.counting(from: 100, count: 8)
                + SafetensorsFixture.counting(from: 0, count: 8)
        )
        #expect(table.rows([]) == .init(count: 0, weight: Data(), scales: nil, biases: nil))
    }

    /// A 5-bit table of width 64 in groups of 32: ten 32-bit words of weight and two
    /// scales and biases per row. Shards of 2, 1 and 1 rows, in two files, the last
    /// under the unconverted spelling of its name.
    @Test func readsRowsOfAQuantizedTableAcrossFiles() throws {
        func shard(_ name: String, rows: Int, seed: Int) -> [SafetensorsFixture.Tensor] {
            [
                .init(
                    name: "\(name).weight",
                    dtype: "U32",
                    shape: [rows, 10],
                    bytes: SafetensorsFixture.counting(from: seed, count: rows * 40)
                ),
                .init(
                    name: "\(name).scales",
                    dtype: "BF16",
                    shape: [rows, 2],
                    bytes: SafetensorsFixture.counting(from: seed + 100, count: rows * 4)
                ),
                .init(
                    name: "\(name).biases",
                    dtype: "BF16",
                    shape: [rows, 2],
                    bytes: SafetensorsFixture.counting(from: seed + 200, count: rows * 4)
                ),
            ]
        }
        let first = shard("\(prefix).shards.0", rows: 2, seed: 0) + shard("\(prefix).shards.1", rows: 1, seed: 80)
        let second = shard("\(prefix).shard_2", rows: 1, seed: 120)
        var index: [String: String] = [:]
        for tensor in first { index[tensor.name] = "model-00001-of-00002.safetensors" }
        for tensor in second { index[tensor.name] = "model-00002-of-00002.safetensors" }
        let directory = try write(
            [
                "model-00001-of-00002.safetensors": SafetensorsFixture.file(first),
                "model-00002-of-00002.safetensors": SafetensorsFixture.file(second, metadata: false),
            ],
            index: index
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let table = try NGramTableReader(directory: directory, prefix: prefix, rowCount: 4, width: 64, shardCount: 3)

        #expect(
            table.layout
                == .init(
                    weightDType: "U32",
                    weightRowBytes: 40,
                    quantization: .init(bits: 5, groupSize: 32, parameterDType: "BF16", parameterRowBytes: 4)
                )
        )
        // Enough rows to be read by more than one thread.
        let indices = Array(repeating: [3, 1, 2, 0], count: 40).flatMap { $0 }
        let rows = table.rows(indices)
        #expect(rows.count == 160)
        let weight = Array(rows.weight)
        let scales = Array(try #require(rows.scales))
        let biases = Array(try #require(rows.biases))
        let expected: [Int: Int] = [0: 0, 1: 40, 2: 80, 3: 120]
        for (position, row) in indices.enumerated() {
            let seed = try #require(expected[row])
            #expect(
                Array(weight[position * 40..<(position + 1) * 40]) == SafetensorsFixture.counting(from: seed, count: 40)
            )
            // Rows 0 and 1 share a shard, so row 1's parameters follow row 0's.
            let parameterSeed = row == 1 ? 4 : row == 0 ? 0 : seed
            #expect(
                Array(scales[position * 4..<(position + 1) * 4])
                    == SafetensorsFixture.counting(from: parameterSeed + 100, count: 4)
            )
            #expect(
                Array(biases[position * 4..<(position + 1) * 4])
                    == SafetensorsFixture.counting(from: parameterSeed + 200, count: 4)
            )
        }
    }

    // MARK: - Tables that are not what the model says

    private func expectFailure(
        _ message: String,
        rowCount: Int = 2,
        width: Int = 2,
        shardCount: Int = 1,
        files: [String: Data],
        index: [String: String]? = nil
    ) throws {
        let directory = try write(files, index: index)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: NGramTableError.malformed(message)) {
            try NGramTableReader(
                directory: directory,
                prefix: prefix,
                rowCount: rowCount,
                width: width,
                shardCount: shardCount
            )
        }
    }

    private func tensor(_ suffix: String, _ dtype: String, _ shape: [Int], bytes: Int) -> SafetensorsFixture.Tensor {
        .init(name: "\(prefix).\(suffix)", dtype: dtype, shape: shape, bytes: Array(repeating: 0, count: bytes))
    }

    @Test func refusesATableWithNoRows() throws {
        try expectFailure("the n-gram table has no rows", rowCount: 1, shardCount: 2, files: [:])
        try expectFailure("the n-gram table has no rows", shardCount: 0, files: [:])
        try expectFailure("the n-gram table has no rows", width: 0, files: [:])
    }

    @Test func refusesAMissingShard() throws {
        try expectFailure(
            "n-gram table shard 1 is missing",
            shardCount: 2,
            files: ["model.safetensors": SafetensorsFixture.file([tensor("shards.0.weight", "F32", [1, 2], bytes: 8)])]
        )
        // With an index, a tensor the index does not list is missing too.
        try expectFailure(
            "n-gram table shard 0 is missing",
            files: [
                "model.safetensors": SafetensorsFixture.file([tensor("shards.0.weight", "F32", [2, 2], bytes: 16)])
            ],
            index: ["something.else": "model.safetensors"]
        )
        // And so is one the index lists in a file that does not hold it.
        try expectFailure(
            "n-gram table shard 0 is missing",
            files: ["model.safetensors": SafetensorsFixture.file([tensor("other", "F32", [2, 2], bytes: 16)])],
            index: ["\(prefix).shards.0.weight": "model.safetensors"]
        )
    }

    @Test func refusesShardsStoredDifferently() throws {
        try expectFailure(
            "n-gram table shard 1 is stored differently from the others",
            shardCount: 2,
            files: [
                "model.safetensors": SafetensorsFixture.file([
                    tensor("shards.0.weight", "F32", [1, 2], bytes: 8),
                    tensor("shards.1.weight", "F16", [1, 2], bytes: 4),
                ])
            ]
        )
    }

    @Test func refusesUnexpectedTensors() throws {
        func files(_ tensors: [SafetensorsFixture.Tensor]) -> [String: Data] {
            ["model.safetensors": SafetensorsFixture.file(tensors)]
        }
        // The wrong number of rows, an unknown type, the wrong size, the wrong width.
        try expectFailure(
            "n-gram table shard 0 has an unexpected weight",
            files: files([tensor("shards.0.weight", "F32", [3, 2], bytes: 24)])
        )
        try expectFailure(
            "n-gram table shard 0 has an unexpected weight",
            files: files([tensor("shards.0.weight", "I64", [2, 2], bytes: 32)])
        )
        try expectFailure(
            "n-gram table shard 0 has an unexpected weight",
            files: files([tensor("shards.0.weight", "F32", [2, 2], bytes: 12)])
        )
        try expectFailure(
            "n-gram table shard 0 has an unexpected weight",
            files: files([tensor("shards.0.weight", "F32", [2, 3], bytes: 24)])
        )
        // Packed words with nothing to decode them by, and scales without biases.
        try expectFailure(
            "n-gram table shard 0 has an unexpected weight",
            files: files([tensor("shards.0.weight", "U32", [2, 2], bytes: 16)])
        )
        try expectFailure(
            "n-gram table shard 0 has an unexpected weight",
            width: 64,
            files: files([
                tensor("shards.0.weight", "U32", [2, 10], bytes: 80),
                tensor("shards.0.scales", "F16", [2, 2], bytes: 8),
            ])
        )
        // Scales of the wrong height, and biases unlike the scales.
        try expectFailure(
            "n-gram table shard 0 has an unexpected scales",
            width: 64,
            files: files([
                tensor("shards.0.weight", "U32", [2, 10], bytes: 80),
                tensor("shards.0.scales", "F16", [1, 2], bytes: 4),
                tensor("shards.0.biases", "F16", [2, 2], bytes: 8),
            ])
        )
        try expectFailure(
            "n-gram table shard 0 has unexpected quantization",
            width: 64,
            files: files([
                tensor("shards.0.weight", "U32", [2, 10], bytes: 80),
                tensor("shards.0.scales", "F16", [2, 2], bytes: 8),
                tensor("shards.0.biases", "F32", [2, 1], bytes: 8),
            ])
        )
        // A weight that is not packed words.
        try expectFailure(
            "n-gram table shard 0 has unexpected quantization",
            width: 64,
            files: files([
                tensor("shards.0.weight", "F32", [2, 10], bytes: 80),
                tensor("shards.0.scales", "F16", [2, 2], bytes: 8),
                tensor("shards.0.biases", "F16", [2, 2], bytes: 8),
            ])
        )
    }

    @Test func refusesUnreadableFiles() throws {
        let name = "\(prefix).shards.0.weight"
        try expectFailure(
            "model.safetensors.index.json could not be read",
            files: ["model.safetensors.index.json": Data("[]".utf8)]
        )
        try expectFailure("absent.safetensors could not be opened", files: [:], index: [name: "absent.safetensors"])
        try expectFailure(
            "empty.safetensors could not be mapped",
            files: ["empty.safetensors": Data()],
            index: [name: "empty.safetensors"]
        )
        // A header that promises more data than the file has.
        let whole = SafetensorsFixture.file([tensor("shards.0.weight", "F32", [2, 2], bytes: 16)])
        try expectFailure(
            "model.safetensors is shorter than its header says",
            files: ["model.safetensors": whole.dropLast(4)]
        )
    }

    @Test func mapsAFullSizeQwen4WeightChunk() throws {
        // Reserve the real chunk size but touch only the first and last pages.
        let size = 32 * 1_250_028 * 24 * MemoryLayout<UInt32>.size
        var buffer = try NGramTableReader.chunkBuffer(byteCount: size)
        #expect(buffer.count == size)
        buffer[0] = 1
        buffer[size - 1] = 2
        #expect(buffer.first == 1)
        #expect(buffer.last == 2)
    }

    @Test func anEmptyChunkNeedsNoMapping() throws {
        #expect(try NGramTableReader.chunkBuffer(byteCount: 0).isEmpty)
    }

    @Test func reportsAnUnavailableChunkMapping() {
        #expect(throws: NGramTableError.chunkMappingFailed) {
            try NGramTableReader.chunkBuffer(byteCount: Int.max)
        }
    }

    /// Reading whole contiguous chunks reproduces the exact table bytes for both plain and
    /// quantized sharded tables.
    @Test func readsContiguousChunksForPlainAndQuantizedTables() throws {
        // Plain table: 5 rows across 2 shards (3 + 2 rows).
        let plainDir = try write([
            "model.safetensors": SafetensorsFixture.file([
                .init(
                    name: "\(prefix).shards.0.weight",
                    dtype: "F32",
                    shape: [3, 2],
                    bytes: SafetensorsFixture.counting(from: 0, count: 24)
                ),
                .init(
                    name: "\(prefix).shards.1.weight",
                    dtype: "F32",
                    shape: [2, 2],
                    bytes: SafetensorsFixture.counting(from: 100, count: 16)
                ),
            ])
        ])
        defer { try? FileManager.default.removeItem(at: plainDir) }

        let plain = try NGramTableReader(directory: plainDir, prefix: prefix, rowCount: 5, width: 2, shardCount: 2)
        #expect(plain.chunkCount(maxChunks: 4) == 2)
        let plain0 = try plain.chunk(at: 0, of: 2)
        let plain1 = try plain.chunk(at: 1, of: 2)
        #expect(plain0.rowOffset == 0 && plain0.rows.count == 3)
        #expect(plain1.rowOffset == 3 && plain1.rows.count == 2)
        #expect(plain0.rows.scales == nil && plain0.rows.biases == nil)
        #expect(Array(plain0.rows.weight) == SafetensorsFixture.counting(from: 0, count: 24))
        #expect(Array(plain1.rows.weight) == SafetensorsFixture.counting(from: 100, count: 16))

        // Quantized table: 4 rows across 3 shards (2 + 1 + 1 rows) read in 2 chunks.
        func shard(_ name: String, rows: Int, seed: Int) -> [SafetensorsFixture.Tensor] {
            [
                .init(
                    name: "\(name).weight",
                    dtype: "U32",
                    shape: [rows, 10],
                    bytes: SafetensorsFixture.counting(from: seed, count: rows * 40)
                ),
                .init(
                    name: "\(name).scales",
                    dtype: "BF16",
                    shape: [rows, 2],
                    bytes: SafetensorsFixture.counting(from: seed + 100, count: rows * 4)
                ),
                .init(
                    name: "\(name).biases",
                    dtype: "BF16",
                    shape: [rows, 2],
                    bytes: SafetensorsFixture.counting(from: seed + 200, count: rows * 4)
                ),
            ]
        }
        let quantDir = try write([
            "model.safetensors": SafetensorsFixture.file(
                shard("\(prefix).shards.0", rows: 2, seed: 10)
                    + shard("\(prefix).shards.1", rows: 1, seed: 40)
                    + shard("\(prefix).shards.2", rows: 1, seed: 70)
            )
        ])
        defer { try? FileManager.default.removeItem(at: quantDir) }

        let quant = try NGramTableReader(directory: quantDir, prefix: prefix, rowCount: 4, width: 64, shardCount: 3)
        #expect(quant.chunkCount(maxChunks: 2) == 2)
        let q0 = try quant.chunk(at: 0, of: 2)
        let q1 = try quant.chunk(at: 1, of: 2)
        #expect(q0.rowOffset == 0 && q0.rows.count == 2)
        #expect(q1.rowOffset == 2 && q1.rows.count == 2)
        let allDirect = quant.rows([0, 1, 2, 3])
        #expect(q0.rows.weight + q1.rows.weight == allDirect.weight)
        #expect(try #require(q0.rows.scales) + #require(q1.rows.scales) == allDirect.scales)
        #expect(try #require(q0.rows.biases) + #require(q1.rows.biases) == allDirect.biases)
    }
}
