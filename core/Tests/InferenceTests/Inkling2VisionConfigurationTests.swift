import Foundation
import Testing

@testable import Inference

@Suite struct Inkling2VisionConfigurationTests {
    /// `vision_config` as Inkling 2 Mini states it.
    static let released: [String: any Sendable] = [
        "model_type": "inkling2_vision",
        "text_hidden_size": 2304,
        "temporal_patch_size": 2,
        "native_patch_size": 20,
        "adapter_merge_size": 2,
        "projection_hidden_dim": 4096,
        "projector_bias": false,
        "hidden_size": 1024,
        "num_hidden_layers": 23,
        "num_attention_heads": 16,
        "mlp_ratio": 4.0,
        "posemb_grid_size": 32,
        "layer_norm_eps": 1e-05,
    ]

    /// A whole `config.json` with the language model of the released checkpoint and the
    /// given `vision_config`.
    static func configJSON(vision: [String: any Sendable]?, imageTokenID: Int? = nil) throws -> Data {
        let text = try #require(
            JSONSerialization.jsonObject(with: Inkling2ConfigurationTests.configJSON()) as? [String: Any]
        )
        var file = text
        file["vision_config"] = vision
        file["image_token_id"] = imageTokenID
        return try JSONSerialization.data(withJSONObject: file)
    }

    @Test func readsTheReleasedTowersSettings() throws {
        let config = try Inkling2Configuration(configJSON: Self.configJSON(vision: Self.released))
        let vision = try #require(config.vision)

        #expect(vision.hiddenSize == 1024)
        #expect(vision.layerCount == 23)
        #expect(vision.headCount == 16)
        #expect(vision.headDim == 64)
        #expect(vision.patchSize == 20)
        #expect(vision.mergeSize == 2)
        #expect(vision.positionGridSize == 32)
        #expect(vision.projectionSize == 4096)
        #expect(!vision.hasProjectorBias)
        #expect(vision.layerNormEps == 1e-5)
        #expect(vision.channelCount == 3)
        #expect(vision.rotaryBase == 10_000)
        // What follows from them: an image token is a block of 40 pixels, a patch is 1,200
        // values, and the projection reads four patches at once.
        #expect(vision.blockSize == 40)
        #expect(vision.patchWidth == 1200)
        #expect(vision.mlpSize == 4096)
        #expect(vision.mergedWidth == 4096)
        // The released config names no image token: it is the reference's default.
        #expect(config.imageTokenID == 200_054)
    }

    /// A checkpoint without a tower is a language model, as before.
    @Test func hasNoTowerWithoutAVisionConfig() throws {
        let config = try Inkling2Configuration(configJSON: Self.configJSON(vision: nil))
        #expect(config.vision == nil)
        #expect(config.imageTokenID == 200_054)
    }

    /// The three numbers that size the tower, which a `vision_config` has to state for it
    /// to describe one.
    static let sized: [String: any Sendable] = [
        "hidden_size": 1024, "num_hidden_layers": 23, "num_attention_heads": 16,
    ]

    /// Every other setting has the reference's default, which is the released tower's. A
    /// patch and its merging have two names each, and the checkpoint's own win; the
    /// rotation's base may come inside `rope_parameters`.
    @Test func fallsBackToTheReferencesDefaultsAndReadsBothNames() throws {
        let defaults = try #require(try Inkling2Configuration(configJSON: Self.configJSON(vision: Self.sized)).vision)
        let released = try #require(
            try Inkling2Configuration(configJSON: Self.configJSON(vision: Self.released)).vision
        )
        #expect(defaults == released)

        let other = try #require(
            try Inkling2Configuration(
                configJSON: Self.configJSON(
                    vision: [
                        "patch_size": 14, "spatial_merge_size": 3, "num_channels": 3, "rope_theta": 100.0,
                        "projector_bias": true, "hidden_size": 64, "num_attention_heads": 4, "mlp_ratio": 2.5,
                        "num_hidden_layers": 2,
                    ],
                    imageTokenID: 7
                )
            ).vision
        )
        #expect(other.patchSize == 14 && other.mergeSize == 3 && other.blockSize == 42)
        #expect(other.rotaryBase == 100 && other.hasProjectorBias)
        #expect(other.mlpSize == 160)

        let both = try #require(
            try Inkling2Configuration(
                configJSON: Self.configJSON(
                    vision: Self.sized.merging([
                        "patch_size": 14, "native_patch_size": 16, "spatial_merge_size": 3, "adapter_merge_size": 4,
                        "rope_theta": 100.0, "rope_parameters": ["rope_theta": 500.0],
                    ]) { _, new in new }
                )
            ).vision
        )
        #expect(both.patchSize == 16 && both.mergeSize == 4 && both.rotaryBase == 500)
        let withoutBase = try #require(
            try Inkling2Configuration(
                configJSON: Self.configJSON(
                    vision: Self.sized.merging(["rope_theta": 100.0, "rope_parameters": ["other": 1]]) { _, new in new }
                )
            ).vision
        )
        #expect(withoutBase.rotaryBase == 100)
    }

    @Test func readsTheImageToken() throws {
        let config = try Inkling2Configuration(configJSON: Self.configJSON(vision: Self.released, imageTokenID: 118))
        #expect(config.imageTokenID == 118)
    }

    @Test(
        arguments: [
            ["hidden_size": 0],
            ["num_hidden_layers": 0],
            ["num_attention_heads": 0],
            // A head's width is shared by columns and rows, in pairs of channels.
            ["hidden_size": 1000],
            ["hidden_size": 96, "num_attention_heads": 16],
            ["native_patch_size": 0],
            ["adapter_merge_size": 0],
            ["num_channels": 4],
            ["posemb_grid_size": 0],
            ["projection_hidden_dim": 0],
            ["mlp_ratio": 0.0],
            ["mlp_ratio": Double(Int.max) / 1024],
            ["mlp_ratio": Double.greatestFiniteMagnitude],
            ["rope_theta": 0.0],
        ] as [[String: any Sendable]]
    )
    func refusesATowerThatCannotBeBuilt(override: [String: any Sendable]) throws {
        let vision = Self.released.merging(override) { _, new in new }
        #expect {
            try Inkling2Configuration(configJSON: Self.configJSON(vision: vision))
        } throws: { error in
            guard case Inkling2ConfigurationError.invalid(let message) = error else { return false }
            return message.hasPrefix("vision_config: ")
        }
    }

    @Test func refusesAnImageTokenOutsideTheVocabulary() throws {
        #expect(throws: Inkling2ConfigurationError.invalid("image_token_id is not in the vocabulary")) {
            try Inkling2Configuration(configJSON: Self.configJSON(vision: Self.released, imageTokenID: 300_000))
        }
        // Without a tower the token is never looked for.
        #expect(
            try Inkling2Configuration(configJSON: Self.configJSON(vision: nil, imageTokenID: 300_000)).vision == nil
        )
    }

    /// A `vision_config` that cannot be read as a tower's settings describes no tower, and
    /// is no reason to refuse the language model beside it.
    @Test func aVisionConfigThatIsNotOneDescribesNoTower() throws {
        let wide = Self.released.merging(["hidden_size": "wide"]) { _, new in new }
        #expect(try Inkling2Configuration(configJSON: Self.configJSON(vision: wide)).vision == nil)
        #expect(try Inkling2Configuration(configJSON: Self.configJSON(vision: ["hidden_size": "wide"])).vision == nil)
    }
}

/// Where patches sit, worked out by hand.
@Suite struct Inkling2PatchLayoutTests {
    /// Two blocks down and three across, each of two by two patches: the patches come
    /// block by block, and inside a block row by row.
    @Test func ordersPatchesBlockByBlock() {
        let layout = Inkling2PatchLayout(rows: 2, cols: 3, mergeSize: 2)
        #expect(layout.tokenCount == 6)
        #expect(layout.patchRows == 4 && layout.patchCols == 6 && layout.patchCount == 24)

        let coordinates = layout.coordinates.map { [$0.row, $0.col] }
        #expect(
            Array(coordinates.prefix(8)) == [
                [0, 0], [0, 1], [1, 0], [1, 1],  // the first block
                [0, 2], [0, 3], [1, 2], [1, 3],  // the block to its right
            ]
        )
        // The second row of blocks starts after the first row's three.
        #expect(Array(coordinates[12..<16]) == [[2, 0], [2, 1], [3, 0], [3, 1]])
        #expect(coordinates.last == [3, 5])
        // Every patch of the grid, once.
        #expect(Set(coordinates).count == 24)
    }

    /// Merging three by three, and one block alone.
    @Test func ordersPatchesForOtherBlockSizes() {
        let layout = Inkling2PatchLayout(rows: 1, cols: 2, mergeSize: 3)
        let coordinates = layout.coordinates.map { [$0.row, $0.col] }
        #expect(Array(coordinates.prefix(4)) == [[0, 0], [0, 1], [0, 2], [1, 0]])
        #expect(Array(coordinates[9..<12]) == [[0, 3], [0, 4], [0, 5]])
        #expect(Inkling2PatchLayout(rows: 1, cols: 1, mergeSize: 1).coordinates.map { [$0.row, $0.col] } == [[0, 0]])
    }

    /// A table as long as the grid is read entry for entry; a longer one is read between
    /// entries; and past either end the last entry stands for what is not there.
    @Test func interpolatesBetweenTheEntriesOfTheTable() {
        // The same length: position 2 of 4 is entry 2 of 4.
        let same = Inkling2PatchLayout.taps(index: 2, of: 4, side: 4)
        #expect(same.entries == [2, 3] && same.weights == [1, 0])

        // A table twice as long: position 0 of 2 falls halfway between entries 0 and 1.
        let longer = Inkling2PatchLayout.taps(index: 0, of: 2, side: 4)
        #expect(longer.entries == [0, 1] && longer.weights == [0.5, 0.5])

        // A table half as long: position 0 of 4 falls a quarter before entry 0, where
        // there is nothing: both taps are entry 0.
        let shorter = Inkling2PatchLayout.taps(index: 0, of: 4, side: 2)
        #expect(shorter.entries == [0, 0] && shorter.weights == [0.25, 0.75])
        // And the last position falls a quarter past the last entry.
        let last = Inkling2PatchLayout.taps(index: 3, of: 4, side: 2)
        #expect(last.entries == [1, 1] && last.weights == [0.75, 0.25])
    }

    /// Four entries of the table for each patch: the two rows it falls between, times the
    /// two columns.
    @Test func givesEachPatchFourEntriesOfTheTable() {
        // One block of two by two patches, and a table of four by four: each patch falls in
        // the middle of four entries.
        let layout = Inkling2PatchLayout(rows: 1, cols: 1, mergeSize: 2)
        let taps = layout.positionTaps(side: 4)
        #expect(taps.entries.count == 16 && taps.weights.count == 16)
        // The first patch, at the top left: rows 0 and 1, columns 0 and 1 of the table.
        #expect(Array(taps.entries.prefix(4)) == [0, 1, 4, 5])
        // The last, at the bottom right: rows 2 and 3, columns 2 and 3.
        #expect(Array(taps.entries.suffix(4)) == [10, 11, 14, 15])
        #expect(taps.weights.allSatisfy { $0 == 0.25 })

        // A grid as large as the table reads it entry for entry: all the weight on one.
        let exact = Inkling2PatchLayout(rows: 2, cols: 2, mergeSize: 2).positionTaps(side: 4)
        // The patches in order: (0,0) (0,1) (1,0) (1,1) of the first block.
        #expect(stride(from: 0, to: 16, by: 4).map { exact.entries[$0] } == [0, 1, 4, 5])
        #expect(stride(from: 0, to: 16, by: 4).map { exact.weights[$0] } == [1, 1, 1, 1])
        #expect(stride(from: 1, to: 16, by: 4).map { exact.weights[$0] } == [0, 0, 0, 0])
    }

    /// The class token is not turned at all; a patch is turned by its column in the first
    /// half of a head and by its row in the second, counting from 1, each angle twice over.
    @Test func turnsQueriesByColumnAndRow() {
        let layout = Inkling2PatchLayout(rows: 1, cols: 2, mergeSize: 1)
        let rotation = layout.rotation(headDim: 8, base: 100)
        #expect(rotation.cos.count == 3 * 8 && rotation.sin.count == 3 * 8)

        // The class token, at row 0 and column 0.
        #expect(rotation.cos.prefix(8).allSatisfy { $0 == 1 })
        #expect(rotation.sin.prefix(8).allSatisfy { $0 == 0 })

        // Two frequencies for a head of 8: 1, and 1 over the square root of the base.
        // The second patch is at row 1 and column 2.
        let second = Array(rotation.sin[16..<24])
        let expected: [Float] = [sin(2), sin(2), sin(0.2), sin(0.2), sin(1), sin(1), sin(0.1), sin(0.1)]
        for (actual, wanted) in zip(second, expected) {
            #expect(abs(actual - wanted) < 1e-6)
        }
        #expect(abs(rotation.cos[16] - cos(Float(2))) < 1e-6)
        // The first patch, at row 1 and column 1: both halves turn alike.
        #expect(Array(rotation.sin[8..<12]) == Array(rotation.sin[12..<16]))
    }
}
