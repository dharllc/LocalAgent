import AppCore
import Foundation
import MLX
import Testing

@testable import Inference

/// Small random LTX-2.3 models against the reference port's own answers (decision 0006,
/// point 2): `Fixtures/LTXVideo/make_fixtures.py` builds them with ltx-2-mlx's classes, stores
/// their weights as the released checkpoint stores them (one transformer block in 8 bits),
/// and records what ltx-2-mlx makes of inputs drawn there, in 32 bits. The weights go
/// through the app's own loader. The decoders and the vocoder have no small form in the
/// reference; they are compared on the released weights (`LTXVideoReleasedTests`).
@Suite(.serialized)
struct LTXVideoReferenceTests {
    static func fixture(_ name: String) throws -> URL {
        try #require(
            Bundle.module.url(forResource: name, withExtension: "safetensors", subdirectory: "Fixtures/LTXVideo")
        )
    }

    static func expected() throws -> [String: MLXArray] {
        try loadArrays(url: try fixture("expected"))
    }

    static func check(_ ours: MLXArray, _ theirs: MLXArray?, _ label: String) throws {
        let reference = try #require(theirs, "\(label) has no reference")
        #expect(ours.shape == reference.shape, "\(label)")
        let apart = LTXVideoReleasedTests.distance(ours, reference)
        #expect(apart < 1e-4, "\(label) is \(apart) from the reference")
    }

    @Test func theTransformerMatchesTheReferenceWithAnEightBitBlock() throws {
        ModelTests.locateMetalLibrary()
        let parts = try LTXVideoModel.readParts(of: try Self.fixture("tiny"), keeping: [.transformer])
        #expect(parts.scales.count == 28, "every matrix of the second block is 8-bit")
        var configuration = LTXTransformerConfiguration()
        configuration.layers = 2
        configuration.videoWidth = 64
        configuration.audioWidth = 32
        configuration.videoHeads = 2
        configuration.videoHeadWidth = 32
        configuration.audioHeads = 2
        configuration.audioHeadWidth = 16
        configuration.crossHeads = 2
        configuration.crossHeadWidth = 16
        let transformer = LTXVideoTransformer(
            weights: LTXWeights(arrays: try #require(parts.arrays[.transformer]), scales: parts.scales),
            configuration: configuration,
            dtype: .float32
        )
        let expected = try Self.expected()
        let prompt = LTXPromptEmbedding(
            video: try #require(expected["transformer_video_text"]),
            audio: try #require(expected["transformer_audio_text"])
        )
        let videoPositions = MLXArray(LTXVideoPositions.video(frames: 2, height: 2, width: 3, framesPerSecond: 24))
            .reshaped(1, 12, 3)
        let audioPositions = MLXArray(LTXVideoPositions.audio(tokens: 5)).reshaped(1, 5, 1)
        for (label, audioSigma) in [("joint", Float(0.6)), ("kept_sound", Float(0))] {
            let (video, audio) = transformer(
                video: try #require(expected["transformer_video"]),
                audio: try #require(expected["transformer_audio"]),
                videoSigma: 0.6,
                audioSigma: audioSigma,
                prompt: prompt,
                videoPositions: videoPositions,
                audioPositions: audioPositions
            )
            try Self.check(video, expected["transformer_\(label)_video_velocity"], "\(label) video")
            try Self.check(audio, expected["transformer_\(label)_audio_velocity"], "\(label) sound")
        }
    }

    @Test func theConnectorsMatchTheReferenceFromTheRealTokensAlone() throws {
        ModelTests.locateMetalLibrary()
        let parts = try LTXVideoModel.readParts(of: try Self.fixture("tiny"), keeping: [.textConnector])
        let connector = LTXTextConnector(
            weights: LTXWeights(arrays: try #require(parts.arrays[.textConnector])),
            videoHeadWidth: 32,
            audioHeadWidth: 16
        )
        let expected = try Self.expected()
        let states = try #require(expected["connector_states"])
        let embedding = try connector(
            states: (0..<states.dim(0)).map { states[$0].expandedDimensions(axis: 0) },
            tokens: 16
        )
        try Self.check(embedding.video, expected["connector_video"], "connector video")
        try Self.check(embedding.audio, expected["connector_audio"], "connector sound")
    }

    @Test func theUpscalerMatchesTheReference() throws {
        ModelTests.locateMetalLibrary()
        var arrays: [String: MLXArray] = [:]
        for (key, array) in try loadArrays(url: try Self.fixture("tiny")) where key.hasPrefix("upscaler.") {
            let name = String(key.dropFirst("upscaler.".count))
            arrays[name] = LTXVideoModel.converted(array, name: name, part: nil)
        }
        let upscaler = LTXLatentUpscaler(weights: LTXWeights(arrays: arrays))
        let expected = try Self.expected()
        try Self.check(upscaler(try #require(expected["upscaler_latent"])), expected["upscaler_output"], "upscaler")
    }
}
