import Foundation

/// The table of contents of a `.safetensors` file: where each tensor's bytes are.
///
/// The format is an 8-byte little-endian length, that many bytes of JSON, then the data.
/// The JSON maps each tensor's name to its type, shape and byte range within the data.
struct SafetensorsHeader: Equatable, Sendable {
    struct Tensor: Equatable, Sendable {
        /// The format's own name for the element type: `F32`, `BF16`, `U32`, ...
        var dtype: String
        var shape: [Int]
        /// Where the tensor's bytes are, counted from the start of the file.
        var byteRange: Range<Int>
    }

    var tensors: [String: Tensor]
    /// The free-form strings under `__metadata__`, which some checkpoints use to say what
    /// they are. Empty when there are none.
    var metadata: [String: String] = [:]

    /// Reads the header of the file at `url` and nothing more.
    init(contentsOf url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let prefix = try handle.read(upToCount: 8), prefix.count == 8 else {
            throw NGramTableError.malformed("\(url.lastPathComponent) is too short to be a safetensors file")
        }
        let length = prefix.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        guard length <= Self.maximumHeaderBytes, let json = try handle.read(upToCount: Int(length)),
            json.count == Int(length)
        else {
            throw NGramTableError.malformed("\(url.lastPathComponent) has an unreadable header")
        }
        try self.init(json: json, dataStart: 8 + Int(length), file: url.lastPathComponent)
    }

    /// - Parameter dataStart: Where the data begins in the file: the end of the header.
    init(json: Data, dataStart: Int, file: String) throws {
        guard let entries = try? JSONDecoder().decode([String: Entry].self, from: json) else {
            throw NGramTableError.malformed("\(file) has an unreadable header")
        }
        tensors = entries.compactMapValues { entry in
            guard let dtype = entry.dtype, let shape = entry.shape, let offsets = entry.dataOffsets,
                offsets.count == 2, offsets[0] >= 0, offsets[0] <= offsets[1]
            else { return nil }
            return Tensor(dtype: dtype, shape: shape, byteRange: dataStart + offsets[0]..<dataStart + offsets[1])
        }
        metadata = (try? JSONDecoder().decode(Metadata.self, from: json))?.values ?? [:]
    }

    /// `__metadata__` alone. A header without one, or with values that are not strings, has none.
    private struct Metadata: Decodable {
        var values: [String: String]

        private enum CodingKeys: String, CodingKey {
            case values = "__metadata__"
        }
    }

    /// Headers are a few megabytes at most; anything far beyond that is not a header.
    private static let maximumHeaderBytes: UInt64 = 1 << 30

    /// One entry of the JSON. `__metadata__` has none of these fields and is skipped.
    private struct Entry: Decodable {
        var dtype: String?
        var shape: [Int]?
        var dataOffsets: [Int]?

        private enum CodingKeys: String, CodingKey {
            case dtype
            case shape
            case dataOffsets = "data_offsets"
        }

        init(from decoder: any Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            dtype = try? container?.decode(String.self, forKey: .dtype)
            shape = try? container?.decode([Int].self, forKey: .shape)
            dataOffsets = try? container?.decode([Int].self, forKey: .dataOffsets)
        }
    }
}

enum NGramTableError: Error, Equatable {
    /// A file is not what the table's layout says it should be. The message names files
    /// and tensors, never their contents.
    case malformed(String)
    /// Temporary storage for a GPU upload was unavailable. The rows remain readable.
    case chunkMappingFailed
}

/// A file mapped into memory read-only. The pages are read from disk as they are touched
/// and can be dropped again by the system at any time, so mapping a file costs no memory
/// of its own.
final class MappedFile: @unchecked Sendable {
    let bytes: UnsafeRawBufferPointer

    init(url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw NGramTableError.malformed("\(url.lastPathComponent) could not be opened")
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_size > 0,
            let base = mmap(nil, Int(status.st_size), PROT_READ, MAP_PRIVATE, descriptor, 0), base != MAP_FAILED
        else {
            throw NGramTableError.malformed("\(url.lastPathComponent) could not be mapped")
        }
        // Rows are read one here, one there; reading ahead around each would be wasted.
        madvise(base, Int(status.st_size), MADV_RANDOM)
        bytes = UnsafeRawBufferPointer(start: base, count: Int(status.st_size))
    }

    deinit {
        munmap(UnsafeMutableRawPointer(mutating: bytes.baseAddress), bytes.count)
    }
}

/// A Qwen4-Exp n-gram embedding table, read from the model's weight files row by row
/// instead of being loaded.
///
/// The table of the released model is 51 billion parameters: 38 GB even at 5 bits a
/// weight, a third of the whole model, of which a response touches a few thousand rows.
/// Keeping it on disk is what lets the model fit a 128 GB Mac. The reference
/// implementation (oMLX) does the same and calls it SSD offload.
///
/// The table is stored as `shardCount` tensors of equal height, each either plain
/// (`weight`) or affine-quantized the way MLX does it (`weight` packed into 32-bit words,
/// with `scales` and `biases` per group). This type finds those tensors, checks that they
/// are laid out as expected, and copies out the rows asked for. Turning the bytes into
/// numbers is the model's job, so there is no MLX here.
struct NGramTableReader: Sendable {
    /// How the rows are stored.
    struct Layout: Equatable, Sendable {
        /// The safetensors type of `weight`.
        var weightDType: String
        /// Bytes of `weight` per row.
        var weightRowBytes: Int
        /// Set when the table is affine-quantized.
        var quantization: Quantization?
    }

    struct Quantization: Equatable, Sendable {
        var bits: Int
        var groupSize: Int
        /// The safetensors type of `scales` and `biases`.
        var parameterDType: String
        /// Bytes of `scales`, and of `biases`, per row.
        var parameterRowBytes: Int
    }

    /// The bytes of some rows, in the order they were asked for.
    struct Rows: Equatable, Sendable {
        var count: Int
        var weight: Data
        var scales: Data?
        var biases: Data?
    }

    let rowCount: Int
    /// Values per row once decoded.
    let width: Int
    let layout: Layout

    private struct Shard: Sendable {
        var weight: Slice
        var scales: Slice?
        var biases: Slice?
    }

    private struct Slice: Sendable {
        var file: MappedFile
        var offset: Int
    }

    private let shards: [Shard]
    private let rowsPerShard: [Int]
    private let shardOffsets: [Int]

    /// - Parameters:
    ///   - directory: The model's folder.
    ///   - prefix: The table's name in the weight files, for example
    ///     `language_model.model.layers.1.ple.ple_embedding.ngram_embedding`. Its shards
    ///     are `<prefix>.shards.<n>` (or `<prefix>.shard_<n>`, the unconverted spelling).
    ///   - rowCount: Rows in the whole table.
    ///   - width: Values per row.
    init(directory: URL, prefix: String, rowCount: Int, width: Int, shardCount: Int) throws {
        guard shardCount > 0, rowCount >= shardCount, width > 0 else {
            throw NGramTableError.malformed("the n-gram table has no rows")
        }
        self.rowCount = rowCount
        self.width = width
        let base = rowCount / shardCount
        rowsPerShard = (0..<shardCount).map { base + ($0 < rowCount % shardCount ? 1 : 0) }
        shardOffsets = rowsPerShard.reduce(into: [0]) { $0.append($0[$0.count - 1] + $1) }

        var files = try WeightFiles(directory: directory)
        var shards: [Shard] = []
        var layout: Layout?
        for (index, rows) in rowsPerShard.enumerated() {
            let names = ["\(prefix).shards.\(index)", "\(prefix).shard_\(index)"]
            guard let name = try names.first(where: { try files.tensor("\($0).weight") != nil }),
                let weight = try files.tensor("\(name).weight")
            else {
                throw NGramTableError.malformed("n-gram table shard \(index) is missing")
            }
            let scales = try files.tensor("\(name).scales")
            let biases = try files.tensor("\(name).biases")
            let shardLayout = try Self.layout(
                weight: weight.tensor,
                scales: scales?.tensor,
                biases: biases?.tensor,
                rows: rows,
                width: width,
                shard: index
            )
            guard layout == nil || layout == shardLayout else {
                throw NGramTableError.malformed("n-gram table shard \(index) is stored differently from the others")
            }
            layout = shardLayout
            shards.append(
                Shard(
                    weight: Slice(file: weight.file, offset: weight.tensor.byteRange.lowerBound),
                    scales: scales.map { Slice(file: $0.file, offset: $0.tensor.byteRange.lowerBound) },
                    biases: biases.map { Slice(file: $0.file, offset: $0.tensor.byteRange.lowerBound) }
                )
            )
        }
        self.shards = shards
        // `shardCount` is positive, so the loop ran and set this.
        self.layout = layout!
    }

    /// Copies out the given rows. Rows are read in parallel: on a cold start nearly every
    /// one is a separate read from disk, and an SSD serves many at once.
    ///
    /// - Precondition: Every index is a row of the table. The model's hashing produces
    ///   nothing else, and the table is checked to have that many rows when it is opened.
    func rows(_ indices: [Int]) -> Rows {
        precondition(indices.allSatisfy { $0 >= 0 && $0 < rowCount })
        let weightBytes = layout.weightRowBytes
        let parameterBytes = layout.quantization?.parameterRowBytes ?? 0
        let weight = UnsafeMutableRawBufferPointer.allocate(byteCount: indices.count * weightBytes, alignment: 16)
        let scales = UnsafeMutableRawBufferPointer.allocate(byteCount: indices.count * parameterBytes, alignment: 16)
        let biases = UnsafeMutableRawBufferPointer.allocate(byteCount: indices.count * parameterBytes, alignment: 16)
        defer {
            weight.deallocate()
            scales.deallocate()
            biases.deallocate()
        }
        // Each batch writes its own stretch of the three buffers and only reads the maps.
        nonisolated(unsafe) let buffers = (weight: weight, scales: scales, biases: biases)
        let batch = Self.rowsPerBatch
        DispatchQueue.concurrentPerform(iterations: (indices.count + batch - 1) / batch) { iteration in
            for position in iteration * batch..<min(indices.count, (iteration + 1) * batch) {
                let (shard, row) = locate(indices[position])
                Self.copy(shard.weight, row: row, size: weightBytes, to: buffers.weight, at: position)
                if let source = shard.scales {
                    Self.copy(source, row: row, size: parameterBytes, to: buffers.scales, at: position)
                }
                if let source = shard.biases {
                    Self.copy(source, row: row, size: parameterBytes, to: buffers.biases, at: position)
                }
            }
        }
        let isQuantized = layout.quantization != nil
        return Rows(
            count: indices.count,
            weight: Data(weight),
            scales: isQuantized ? Data(scales) : nil,
            biases: isQuantized ? Data(biases) : nil
        )
    }

    /// A contiguous slice of the table read into memory whole.
    struct Chunk: Equatable, Sendable {
        /// First global row index held by this chunk.
        var rowOffset: Int
        /// Every row of the chunk, in order.
        var rows: Rows
    }

    /// Number of contiguous chunks `chunk(at:of:)` splits the table into, up to `maxChunks`.
    func chunkCount(maxChunks: Int = 4) -> Int {
        min(max(1, maxChunks), shards.count)
    }

    /// Copies one contiguous chunk of shards sequentially in parallel into `Data` buffers.
    /// Calling this chunk by chunk lets the caller move each chunk to GPU memory and drop
    /// the temporary host buffers before loading the next chunk.
    func chunk(at index: Int, of count: Int) throws -> Chunk {
        precondition(index >= 0 && index < count && count >= 1 && count <= shards.count)
        let startShard = index * shards.count / count
        let endShard = (index + 1) * shards.count / count
        let chunkRowOffset = shardOffsets[startShard]
        let chunkRowCount = shardOffsets[endShard] - chunkRowOffset
        let weightBytes = layout.weightRowBytes
        let parameterBytes = layout.quantization?.parameterRowBytes ?? 0
        let isQuantized = layout.quantization != nil

        var weightData = try Self.chunkBuffer(byteCount: chunkRowCount * weightBytes)
        var scalesData = isQuantized ? try Self.chunkBuffer(byteCount: chunkRowCount * parameterBytes) : Data()
        var biasesData = isQuantized ? try Self.chunkBuffer(byteCount: chunkRowCount * parameterBytes) : Data()

        let shardSpan = endShard - startShard
        weightData.withUnsafeMutableBytes { weightDst in
            scalesData.withUnsafeMutableBytes { scalesDst in
                biasesData.withUnsafeMutableBytes { biasesDst in
                    nonisolated(unsafe) let dst = (weight: weightDst, scales: scalesDst, biases: biasesDst)
                    DispatchQueue.concurrentPerform(iterations: shardSpan) { local in
                        let shardIndex = startShard + local
                        let shard = shards[shardIndex]
                        let rows = rowsPerShard[shardIndex]
                        let localRowOffset = shardOffsets[shardIndex] - chunkRowOffset
                        Self.copySpan(
                            shard.weight,
                            byteCount: rows * weightBytes,
                            to: dst.weight,
                            byteOffset: localRowOffset * weightBytes
                        )
                        if let source = shard.scales {
                            Self.copySpan(
                                source,
                                byteCount: rows * parameterBytes,
                                to: dst.scales,
                                byteOffset: localRowOffset * parameterBytes
                            )
                        }
                        if let source = shard.biases {
                            Self.copySpan(
                                source,
                                byteCount: rows * parameterBytes,
                                to: dst.biases,
                                byteOffset: localRowOffset * parameterBytes
                            )
                        }
                    }
                }
            }
        }
        return Chunk(
            rowOffset: chunkRowOffset,
            rows: Rows(
                count: chunkRowCount,
                weight: weightData,
                scales: isQuantized ? scalesData : nil,
                biases: isQuantized ? biasesData : nil
            )
        )
    }

    /// One Qwen4-35B weight chunk is 3.84 GB. Electron's allocator traps on a heap
    /// allocation that large, even when the model fits. Map the staging memory directly
    /// and let Data unmap it once MLX has copied this chunk.
    static func chunkBuffer(byteCount: Int) throws -> Data {
        if byteCount == 0 { return Data() }
        guard let base = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
            base != MAP_FAILED
        else {
            throw NGramTableError.chunkMappingFailed
        }
        return Data(bytesNoCopy: base, count: byteCount, deallocator: .unmap)
    }

    // MARK: - Finding rows

    private static let rowsPerBatch = 8

    /// The shard a table row is in, and its row there.
    private func locate(_ row: Int) -> (Shard, Int) {
        // The first shard is as tall as any, so this guess is never too high.
        var shard = row / rowsPerShard[0]
        while shardOffsets[shard + 1] <= row { shard += 1 }
        return (shards[shard], row - shardOffsets[shard])
    }

    private static func copy(
        _ slice: Slice,
        row: Int,
        size: Int,
        to buffer: UnsafeMutableRawBufferPointer,
        at position: Int
    ) {
        let source = UnsafeRawBufferPointer(
            rebasing: slice.file.bytes[slice.offset + row * size..<slice.offset + (row + 1) * size]
        )
        UnsafeMutableRawBufferPointer(rebasing: buffer[position * size..<(position + 1) * size]).copyMemory(
            from: source
        )
    }

    private static func copySpan(
        _ slice: Slice,
        byteCount: Int,
        to buffer: UnsafeMutableRawBufferPointer,
        byteOffset: Int
    ) {
        let source = UnsafeRawBufferPointer(
            rebasing: slice.file.bytes[slice.offset..<slice.offset + byteCount]
        )
        UnsafeMutableRawBufferPointer(rebasing: buffer[byteOffset..<byteOffset + byteCount]).copyMemory(
            from: source
        )
    }

    // MARK: - Checking the layout

    private static let elementBytes = ["F32": 4, "F16": 2, "BF16": 2, "U32": 4]

    private static func layout(
        weight: SafetensorsHeader.Tensor,
        scales: SafetensorsHeader.Tensor?,
        biases: SafetensorsHeader.Tensor?,
        rows: Int,
        width: Int,
        shard: Int
    ) throws -> Layout {
        func rowBytes(_ tensor: SafetensorsHeader.Tensor, _ name: String) throws -> Int {
            guard let size = elementBytes[tensor.dtype], tensor.shape.count == 2, tensor.shape[0] == rows,
                tensor.byteRange.count == rows * tensor.shape[1] * size
            else {
                throw NGramTableError.malformed("n-gram table shard \(shard) has an unexpected \(name)")
            }
            return tensor.shape[1] * size
        }
        let weightRowBytes = try rowBytes(weight, "weight")
        guard let scales, let biases else {
            guard scales == nil, biases == nil, weight.dtype != "U32", weight.shape[1] == width else {
                throw NGramTableError.malformed("n-gram table shard \(shard) has an unexpected weight")
            }
            return Layout(weightDType: weight.dtype, weightRowBytes: weightRowBytes, quantization: nil)
        }
        let parameterRowBytes = try rowBytes(scales, "scales")
        let groups = scales.shape[1]
        let packedBits = weight.shape[1] * 32
        guard try rowBytes(biases, "biases") == parameterRowBytes, biases.dtype == scales.dtype,
            scales.dtype != "U32", weight.dtype == "U32", groups > 0, width % groups == 0, packedBits % width == 0
        else {
            throw NGramTableError.malformed("n-gram table shard \(shard) has unexpected quantization")
        }
        return Layout(
            weightDType: weight.dtype,
            weightRowBytes: weightRowBytes,
            quantization: Quantization(
                bits: packedBits / width,
                groupSize: width / groups,
                parameterDType: scales.dtype,
                parameterRowBytes: parameterRowBytes
            )
        )
    }
}

/// The weight files of a model folder, opened as they are needed.
private struct WeightFiles {
    private let directory: URL
    /// Which file each tensor is in, from `model.safetensors.index.json`. Without that
    /// file there is one weight file, `model.safetensors`.
    private let fileOfTensor: [String: String]?
    private var opened: [String: (file: MappedFile, header: SafetensorsHeader)] = [:]

    init(directory: URL) throws {
        self.directory = directory
        let index = directory.appending(path: "model.safetensors.index.json")
        if let data = try? Data(contentsOf: index) {
            guard let decoded = try? JSONDecoder().decode(Index.self, from: data) else {
                throw NGramTableError.malformed("model.safetensors.index.json could not be read")
            }
            fileOfTensor = decoded.weightMap
        } else {
            fileOfTensor = nil
        }
    }

    /// Where a tensor is, or `nil` when the model has no tensor of that name.
    mutating func tensor(_ name: String) throws -> (file: MappedFile, tensor: SafetensorsHeader.Tensor)? {
        let fileName: String
        if let fileOfTensor {
            guard let listed = fileOfTensor[name] else { return nil }
            fileName = listed
        } else {
            fileName = "model.safetensors"
        }
        if opened[fileName] == nil {
            let url = directory.appending(path: fileName)
            opened[fileName] = (try MappedFile(url: url), try SafetensorsHeader(contentsOf: url))
        }
        guard let entry = opened[fileName], let tensor = entry.header.tensors[name] else { return nil }
        guard tensor.byteRange.upperBound <= entry.file.bytes.count else {
            throw NGramTableError.malformed("\(fileName) is shorter than its header says")
        }
        return (entry.file, tensor)
    }

    private struct Index: Decodable {
        var weightMap: [String: String]

        private enum CodingKeys: String, CodingKey {
            case weightMap = "weight_map"
        }
    }
}
