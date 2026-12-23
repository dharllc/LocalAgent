import Foundation

/// The parts of a Qwen4-Exp model's `config.json` that its vision tower is built from, and
/// the tokens an image is written into a prompt with.
///
/// The tower is the one Qwen3-VL and Qwen3.5 have: a transformer over patches of
/// `patchSize` pixels, whose outputs are merged `mergeSize` by `mergeSize` into one vector
/// of the language model's width per image token. Field names and defaults follow the
/// reference implementation (oMLX's `qwen4_exp`, which takes the tower and its
/// configuration from mlx-vlm's `qwen3_vl`).
struct Qwen4ExpVisionConfiguration: Equatable, Sendable {
    var depth: Int
    var hiddenSize: Int
    var heads: Int
    var intermediateSize: Int
    /// The side of a patch, in pixels.
    var patchSize: Int
    /// How many frames a patch spans. A still image is repeated to fill them.
    var temporalPatchSize: Int
    /// Patches are merged in squares of this side: one image token each.
    var mergeSize: Int
    /// The rows of the learned position table: a square grid.
    var positionEmbeddings: Int
    /// The width of an image token, which is the language model's.
    var outputSize: Int
    var channels: Int

    /// The token that stands for one image token's worth of an image (`<|image_pad|>`).
    var imageToken: Int
    /// The tokens the chat template writes before and after an image.
    var visionStartToken: Int
    var visionEndToken: Int

    /// The side of the position table's grid.
    var positionGridSide: Int { Int(Double(positionEmbeddings).squareRoot().rounded()) }
    /// The side, in pixels, of the square one image token stands for.
    var tokenSide: Int { patchSize * mergeSize }
    /// The values in one patch as the tower takes it: every channel of every frame.
    var patchValues: Int { channels * temporalPatchSize * patchSize * patchSize }
}

extension Qwen4ExpVisionConfiguration {
    /// The vision configuration in a `config.json`, or `nil` when it has none: no
    /// `vision_config`, or an empty one, which is what a text-only conversion keeps.
    init?(configJSON: Data) throws {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        guard let file = try? decoder.decode(File.self, from: configJSON) else {
            throw Qwen4ExpConfigurationError.unreadable
        }
        guard let vision = file.vision, let depth = vision.depth, let hiddenSize = vision.hiddenSize,
            let heads = vision.heads, let intermediateSize = vision.intermediateSize,
            let outputSize = vision.outputSize
        else { return nil }
        self.init(
            depth: depth,
            hiddenSize: hiddenSize,
            heads: heads,
            intermediateSize: intermediateSize,
            patchSize: vision.patchSize ?? 16,
            temporalPatchSize: vision.temporalPatchSize ?? 2,
            mergeSize: vision.mergeSize ?? 2,
            positionEmbeddings: vision.positionEmbeddings ?? 2304,
            outputSize: outputSize,
            channels: vision.channels ?? 3,
            imageToken: file.imageToken ?? 248_056,
            visionStartToken: file.visionStartToken ?? 248_053,
            visionEndToken: file.visionEndToken ?? 248_054
        )
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Qwen4ExpConfigurationError.invalid(message) }
        }
        try require(
            depth > 0 && hiddenSize > 0 && heads > 0 && intermediateSize > 0 && outputSize > 0,
            "vision sizes must be positive"
        )
        try require(hiddenSize % heads == 0 && (hiddenSize / heads) % 4 == 0, "vision heads do not divide")
        try require(patchSize > 0 && temporalPatchSize > 0 && mergeSize > 0 && channels == 3, "vision patches")
        try require(
            positionGridSide > 0 && positionGridSide * positionGridSide == positionEmbeddings,
            "num_position_embeddings must be a square"
        )
        // The reference refuses these too: this architecture has no deep-stack features.
        try require(vision.deepStackIndexes?.isEmpty ?? true, "deepstack_visual_indexes must be empty")
        // The reference's tower has one activation built in, whatever the file says.
        try require(
            vision.activation == nil || vision.activation == "gelu_pytorch_tanh",
            "vision hidden_act must be gelu_pytorch_tanh"
        )
    }

    private struct File: Decodable {
        var vision: Vision?
        var imageToken: Int?
        var visionStartToken: Int?
        var visionEndToken: Int?

        private enum CodingKeys: String, CodingKey {
            case vision = "vision_config"
            case imageToken = "image_token_id"
            case visionStartToken = "vision_start_token_id"
            case visionEndToken = "vision_end_token_id"
        }
    }

    private struct Vision: Decodable {
        var depth: Int?
        var hiddenSize: Int?
        var heads: Int?
        var intermediateSize: Int?
        var patchSize: Int?
        var temporalPatchSize: Int?
        var mergeSize: Int?
        var positionEmbeddings: Int?
        var outputSize: Int?
        var channels: Int?
        var deepStackIndexes: [Int]?
        var activation: String?

        private enum CodingKeys: String, CodingKey {
            case depth
            case hiddenSize = "hidden_size"
            case heads = "num_heads"
            case intermediateSize = "intermediate_size"
            case patchSize = "patch_size"
            case temporalPatchSize = "temporal_patch_size"
            case mergeSize = "spatial_merge_size"
            case positionEmbeddings = "num_position_embeddings"
            case outputSize = "out_hidden_size"
            case channels = "in_channels"
            case deepStackIndexes = "deepstack_visual_indexes"
            case activation = "hidden_act"
        }
    }
}

/// How an image is prepared for a Qwen4-Exp model's vision tower: the settings of the
/// model's image processor, from `preprocessor_config.json`.
///
/// The reference reads them the same way (`_qwen_vl_image_kwargs` in mlx-vlm's
/// `processing_qwen3_vl.py`): the pixel limits are `size.shortest_edge` and
/// `size.longest_edge`, which despite their names are areas, unless `min_pixels` and
/// `max_pixels` are given beside them.
struct Qwen4ExpImageSettings: Equatable, Sendable {
    var patchSize = 16
    var temporalPatchSize = 2
    var mergeSize = 2
    /// An image with fewer pixels is scaled up to at least this many.
    var minPixels = 56 * 56
    /// An image with more pixels is scaled down to at most this many.
    var maxPixels = 14 * 14 * 4 * 1280
    var mean: [Float] = [0.5, 0.5, 0.5]
    var std: [Float] = [0.5, 0.5, 0.5]

    /// The side, in pixels, of the square one image token stands for.
    var tokenSide: Int { patchSize * mergeSize }

    init() {}

    /// - Parameter preprocessorJSON: The contents of `preprocessor_config.json`, or `nil`
    ///   when the model has none, which leaves the reference's defaults.
    init(preprocessorJSON: Data?) throws {
        guard let preprocessorJSON else { return }
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        guard let file = try? decoder.decode(File.self, from: preprocessorJSON) else {
            throw Qwen4ExpConfigurationError.invalid("preprocessor_config.json cannot be read")
        }
        patchSize = file.patchSize ?? patchSize
        temporalPatchSize = file.temporalPatchSize ?? temporalPatchSize
        mergeSize = file.mergeSize ?? mergeSize
        minPixels = file.minPixels ?? file.size?.shortestEdge ?? minPixels
        maxPixels = file.maxPixels ?? file.size?.longestEdge ?? maxPixels
        mean = file.mean ?? mean
        std = file.std ?? std
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Qwen4ExpConfigurationError.invalid(message) }
        }
        try require(patchSize > 0 && temporalPatchSize > 0 && mergeSize > 0, "image patch sizes must be positive")
        try require(minPixels > 0 && maxPixels >= minPixels, "image pixel limits are out of order")
        try require(mean.count == 3 && std.count == 3 && !std.contains(0), "image mean and std need three values")
        // Anything the reference's processor would do that this one does not.
        try require(
            file.rescales ?? true && file.normalizes ?? true && file.rescaleFactor.map { $0 == 1.0 / 255.0 } ?? true,
            "image rescaling other than 1/255, or none, is not implemented"
        )
    }

    /// Whether these are the patches `vision`, the model's tower, takes.
    func matches(_ vision: Qwen4ExpVisionConfiguration) -> Bool {
        patchSize == vision.patchSize && temporalPatchSize == vision.temporalPatchSize
            && mergeSize == vision.mergeSize
    }

    private struct File: Decodable {
        struct Size: Decodable {
            var longestEdge: Int?
            var shortestEdge: Int?

            private enum CodingKeys: String, CodingKey {
                case longestEdge = "longest_edge"
                case shortestEdge = "shortest_edge"
            }
        }

        var size: Size?
        var minPixels: Int?
        var maxPixels: Int?
        var patchSize: Int?
        var temporalPatchSize: Int?
        var mergeSize: Int?
        var mean: [Float]?
        var std: [Float]?
        var rescales: Bool?
        var normalizes: Bool?
        var rescaleFactor: Double?

        private enum CodingKeys: String, CodingKey {
            case size
            case minPixels = "min_pixels"
            case maxPixels = "max_pixels"
            case patchSize = "patch_size"
            case temporalPatchSize = "temporal_patch_size"
            case mergeSize = "merge_size"
            case mean = "image_mean"
            case std = "image_std"
            case rescales = "do_rescale"
            case normalizes = "do_normalize"
            case rescaleFactor = "rescale_factor"
        }
    }
}
