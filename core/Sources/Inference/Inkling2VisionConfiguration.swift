import Foundation

/// The vision tower of an Inkling 2 checkpoint, as its `config.json` describes it under
/// `vision_config`.
///
/// The tower is a vision transformer. An image is cut into square patches; each patch has a
/// place in a grid, which the tower is told twice over: by an entry of a learned position
/// table, resampled to the image's grid, and by rotating its queries and keys by its row and
/// column. Every `mergeSize` by `mergeSize` patches end up as one image token.
///
/// Field names and defaults follow the reference implementation in oMLX (`VisionArgs` in
/// `omlx/patches/inkling2/vision.py`, Apache-2.0). See `Inkling2VisionTower`.
struct Inkling2VisionConfiguration: Equatable, Sendable {
    var hiddenSize: Int
    var layerCount: Int
    var headCount: Int
    /// The side of a patch, in pixels.
    var patchSize: Int
    /// Patches along one side of the block that becomes one image token.
    var mergeSize: Int
    /// The side of the learned position table.
    var positionGridSize: Int
    /// The width of the projection between the tower and the language model.
    var projectionSize: Int
    var hasProjectorBias: Bool
    var layerNormEps: Float
    var mlpRatio: Double
    var channelCount: Int
    /// The base of the rotation's frequencies.
    var rotaryBase: Float

    var headDim: Int { hiddenSize / headCount }
    /// The side, in pixels, of the block of an image that one image token stands for.
    var blockSize: Int { patchSize * mergeSize }
    /// The values of one patch: every channel of every pixel.
    var patchWidth: Int { channelCount * patchSize * patchSize }
    var mlpSize: Int { Int(exactly: (Double(hiddenSize) * mlpRatio).rounded(.towardZero)) ?? 0 }
    /// What the projection reads: the patches of one block side by side.
    var mergedWidth: Int { mergeSize * mergeSize * hiddenSize }

    /// Checks what the tower's construction relies on.
    func validate() throws {
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Inkling2ConfigurationError.invalid("vision_config: " + message) }
        }
        try require(hiddenSize > 0 && layerCount > 0 && headCount > 0, "sizes must be positive")
        // A head's width is split between columns and rows, and each takes pairs of
        // channels at whole frequencies.
        try require(
            hiddenSize % headCount == 0 && headDim % 4 == 0,
            "the width of an attention head must be a multiple of 4"
        )
        try require(
            patchSize > 0 && mergeSize > 0 && channelCount == 3 && positionGridSize > 0 && projectionSize > 0,
            "patches, merging and the position table must have a size, and images three channels"
        )
        try require(mlpSize > 0, "mlp_ratio must give a positive layer width that fits in an Int")
        try require(rotaryBase > 0, "rope_theta must be positive")
    }
}

extension Inkling2VisionConfiguration: Decodable {
    private enum CodingKeys: String, CodingKey {
        case hiddenSize = "hidden_size"
        case layerCount = "num_hidden_layers"
        case headCount = "num_attention_heads"
        case patchSize = "patch_size"
        case nativePatchSize = "native_patch_size"
        case mergeSize = "spatial_merge_size"
        case adapterMergeSize = "adapter_merge_size"
        case positionGridSize = "posemb_grid_size"
        case projectionSize = "projection_hidden_dim"
        case hasProjectorBias = "projector_bias"
        case layerNormEps = "layer_norm_eps"
        case mlpRatio = "mlp_ratio"
        case channelCount = "num_channels"
        case rotaryBase = "rope_theta"
        case rotaryParameters = "rope_parameters"
    }

    private struct RotaryParameters: Decodable {
        var base: Float?

        private enum CodingKeys: String, CodingKey {
            case base = "rope_theta"
        }
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) throws -> T {
            try values.decodeIfPresent(T.self, forKey: key) ?? fallback
        }
        // A released checkpoint names the patch and the merging its own way; those win.
        let patchSize: Int = try value(.patchSize, 20)
        let mergeSize: Int = try value(.mergeSize, 2)
        let rotaryBase: Float = try value(.rotaryBase, 10_000)
        let parameters = try values.decodeIfPresent(RotaryParameters.self, forKey: .rotaryParameters)
        self.init(
            hiddenSize: try value(.hiddenSize, 1024),
            layerCount: try value(.layerCount, 23),
            headCount: try value(.headCount, 16),
            patchSize: try value(.nativePatchSize, patchSize),
            mergeSize: try value(.adapterMergeSize, mergeSize),
            positionGridSize: try value(.positionGridSize, 32),
            projectionSize: try value(.projectionSize, 4096),
            hasProjectorBias: try value(.hasProjectorBias, false),
            layerNormEps: try value(.layerNormEps, 1e-5),
            mlpRatio: try value(.mlpRatio, 4),
            channelCount: try value(.channelCount, 3),
            rotaryBase: parameters?.base ?? rotaryBase
        )
    }
}

extension Inkling2VisionConfiguration {
    /// What a `vision_config` has to state for it to describe a tower: the three numbers
    /// that give the tower its size. Every released checkpoint states them. The other
    /// settings have the reference's defaults, as before.
    static let requiredKeys = ["hidden_size", "num_hidden_layers", "num_attention_heads"]

    /// The vision tower a `config.json` describes, or `nil` when it describes none.
    ///
    /// **This is the one place that reads `vision_config` as "there is a tower".** A
    /// checkpoint describes a tower when the key holds an object, the object states the
    /// tower's size (`requiredKeys`, each with a value), and all of it can be read as the
    /// tower's settings. Anything else describes none: no key, `null`, something that is
    /// not an object, an empty object (which a text-only conversion of the model can
    /// keep), one without the tower's size, or one with a setting of the wrong kind.
    ///
    /// Whether the described tower can be built (`validate`), and whether the weight files
    /// hold it (`Inkling2Checkpoint.holdsVisionTowerTensors`), are asked separately.
    static func described(in configJSON: Data) -> Inkling2VisionConfiguration? {
        let root = try? JSONSerialization.jsonObject(with: configJSON, options: [.json5Allowed]) as? [String: Any]
        guard let vision = root?["vision_config"] as? [String: Any],
            requiredKeys.allSatisfy({ vision[$0] != nil && !(vision[$0] is NSNull) }),
            let settings = try? JSONSerialization.data(withJSONObject: vision)
        else { return nil }
        return try? JSONDecoder().decode(Inkling2VisionConfiguration.self, from: settings)
    }
}

/// Where the patches of one image sit, and what the tower derives from that: which entries
/// of the position table each patch is given, and how far its queries and keys are rotated.
///
/// The arithmetic is the reference's (`_grid_coords`, `_bilinear_taps` and `_axial_rope` in
/// `omlx/patches/inkling2/vision.py`), in the same 32-bit floats.
struct Inkling2PatchLayout: Equatable, Sendable {
    /// Blocks down and across. Each block is one image token.
    let rows: Int
    let cols: Int
    /// Patches along one side of a block.
    let mergeSize: Int

    var tokenCount: Int { rows * cols }
    var patchRows: Int { rows * mergeSize }
    var patchCols: Int { cols * mergeSize }
    var patchCount: Int { patchRows * patchCols }

    /// The row and column of every patch, in the order the tower takes them: block by
    /// block along the rows of blocks, and inside a block row by row.
    var coordinates: [(row: Int, col: Int)] {
        (0..<patchCount).map { index in
            let inCol = index % mergeSize
            let inRow = (index / mergeSize) % mergeSize
            let blockCol = (index / (mergeSize * mergeSize)) % cols
            let blockRow = index / (mergeSize * mergeSize * cols)
            return (blockRow * mergeSize + inRow, blockCol * mergeSize + inCol)
        }
    }

    /// The two entries of a table `side` long that position `index` of `size` falls
    /// between, and how much of each: linear interpolation with the centres of the cells
    /// aligned, and the table's edge repeated beyond it.
    static func taps(index: Int, of size: Int, side: Int) -> (entries: [Int], weights: [Float]) {
        let source = (Float(index) + 0.5) * Float(side) / Float(size) - 0.5
        let floor = source.rounded(.down)
        let fraction = source - floor
        let first = Int(floor)
        return ([min(max(first, 0), side - 1), min(max(first + 1, 0), side - 1)], [1 - fraction, fraction])
    }

    /// For every patch, the four entries of a `side` by `side` position table it is given
    /// (as rows of the table laid out row by row) and their weights.
    func positionTaps(side: Int) -> (entries: [Int32], weights: [Float]) {
        var entries: [Int32] = []
        var weights: [Float] = []
        entries.reserveCapacity(patchCount * 4)
        weights.reserveCapacity(patchCount * 4)
        for (row, col) in coordinates {
            let down = Self.taps(index: row, of: patchRows, side: side)
            let across = Self.taps(index: col, of: patchCols, side: side)
            for y in 0..<2 {
                for x in 0..<2 {
                    entries.append(Int32(down.entries[y] * side + across.entries[x]))
                    weights.append(down.weights[y] * across.weights[x])
                }
            }
        }
        return (entries, weights)
    }

    /// The cosines and sines a head's queries and keys are rotated by: one row of
    /// `headDim` values for the class token, which sits at row 0 and column 0, and one for
    /// each patch, whose rows and columns count from 1. The first half of a row turns with
    /// the column and the second with the row; each angle serves a pair of channels.
    func rotation(headDim: Int, base: Float) -> (cos: [Float], sin: [Float]) {
        let half = headDim / 2
        let frequencies = stride(from: 0, to: half, by: 2).map { 1 / Foundation.pow(base, Float($0) / Float(half)) }
        var cosines: [Float] = []
        var sines: [Float] = []
        cosines.reserveCapacity((patchCount + 1) * headDim)
        sines.reserveCapacity((patchCount + 1) * headDim)
        let places = [(row: 0, col: 0)] + coordinates.map { (row: $0.row + 1, col: $0.col + 1) }
        for place in places {
            for position in [Float(place.col), Float(place.row)] {
                for frequency in frequencies {
                    let angle = position * frequency
                    cosines += [Foundation.cos(angle), Foundation.cos(angle)]
                    sines += [Foundation.sin(angle), Foundation.sin(angle)]
                }
            }
        }
        return (cosines, sines)
    }
}
