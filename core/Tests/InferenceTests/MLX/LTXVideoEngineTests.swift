import AppCore
import Foundation
import MLX
import ModelCatalog
import Synchronization
import Testing

@testable import Inference

/// The video engine refuses what it cannot do in the app's own words, before anything is
/// read.
struct LTXVideoEngineTests {
    static let request = VideoGenerationRequest(prompt: "a red fox in the snow", shape: .square, seconds: 1, seed: 3)

    @Test func nothingIsMadeWithoutAModel() async throws {
        let engine = MLXVideoEngine()
        await #expect(throws: InferenceError.generationFailed(detail: "no video model is loaded")) {
            try await engine.generate(Self.request) { _ in }
        }
    }

    @Test func missingFilesAreNamedAndNothingIsLoaded() async throws {
        let engine = MLXVideoEngine()
        let nowhere = FileManager.default.temporaryDirectory.appending(path: "ltx-engine-\(UUID().uuidString)")
        await #expect(
            throws: InferenceError.modelFilesMissing(
                detail: "split/diffusion_models/<LTX-2.3 checkpoint>.safetensors,"
                    + " split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors,"
                    + " text_encoder/config.json, text_encoder/model.safetensors, text_encoder/tokenizer.json,"
                    + " text_encoder/tokenizer_config.json"
            )
        ) {
            try await engine.load(nowhere, textEncoder: nowhere) { _ in }
        }
        await engine.unload()
        await #expect(throws: InferenceError.generationFailed(detail: "no video model is loaded")) {
            try await engine.generate(Self.request) { _ in }
        }
    }

    @Test func aLoadFailureIsToldInTheAppsWords() {
        #expect(
            MLXVideoEngine.loadFailure(LTXVideoLoadError.missingWeight("final_conv.weight"))
                == .loadFailed(detail: "the checkpoint has no final_conv.weight")
        )
        #expect(
            MLXVideoEngine.loadFailure(LTXVideoLoadError.wrongTextEncoder(width: 2560, layers: 34))
                == .loadFailed(
                    detail: "the text encoder is not Gemma 3 12B (2560 wide, 34 layers; LTX-2.3 reads 3840 wide, 48"
                        + " layers)"
                )
        )
        #expect(
            MLXVideoEngine.loadFailure(InferenceError.modelFilesMissing(detail: "x")) == .modelFilesMissing(detail: "x")
        )
    }
}

/// The real video model makes a real video with sound. Off by default, like every test that
/// loads a model: run with `LOCALAGENT_MODEL_TESTS=1` (`make test-model`). The model is found
/// the way the app finds it, by the catalog in the Hugging Face cache, with its text encoder.
/// With `LOCALAGENT_SCREENSHOT_DIR` set, the MP4 is written there, to be watched.
@Suite(.enabled(if: ModelTests.isEnabled), .serialized)
struct LTXVideoModelTests {
    static func findModel() async -> ModelDescriptor? {
        let catalog = ModelCatalog(folders: [ModelTests.hubFolder], memoryBytes: MLXSupport.memoryBytes(of:))
        return await catalog.models().first(where: \.isVideoModel)
    }

    @Test(.timeLimit(.minutes(10)))
    func aRealVideoHasMovingPicturesAndSound() async throws {
        guard let model = await Self.findModel(), let directory = model.directory,
            let encoder = model.textEncoderDirectory
        else {
            Issue.record("No video model with its text encoder is installed: nothing was tested.")
            return
        }
        #expect(model.memoryBytes ?? 0 > 30_000_000_000)
        ModelTests.locateMetalLibrary()
        let engine = MLXVideoEngine()
        try await engine.load(directory, textEncoder: encoder) { _ in }
        let request = VideoGenerationRequest(
            prompt: "A man in a grey coat stands on a city street and says to the camera: \"Good morning, everyone.\""
                + " Cars pass behind him.",
            shape: .square,
            seconds: 1,
            seed: 5
        )
        let stages = Mutex<[VideoGenerationProgress]>([])
        let video = try await engine.generate(request) { stage in stages.withLock { $0.append(stage) } }
        await engine.unload()

        #expect(stages.withLock { $0.first } == .encodingPrompt)
        #expect(stages.withLock { $0.last } == .decoding)
        #expect(stages.withLock { $0.filter { if case .denoising = $0 { true } else { false } }.count } == 12)
        #expect(video.width == 640 && video.height == 640 && video.frameCount == 25)
        // The frames are pictures, not one colour, and they change.
        let bytes = [UInt8](video.rgb)
        let frame = video.bytesPerFrame
        let first = Array(bytes[0..<frame])
        let last = Array(bytes[(bytes.count - frame)...])
        #expect(Set(first).count > 64, "the first frame has detail")
        let change = zip(first, last).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        #expect(change > frame, "the last frame differs from the first")
        // The sound is as long as the frames play, and is not silence.
        let sound = try #require(video.sound)
        #expect(sound.sampleRate == 48_000 && sound.channels == 2)
        #expect(sound.frameCount == 50_000)
        let samples = sound.samples.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let rms = (samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count)).squareRoot()
        #expect(rms > 0.01, "the sound is \(rms) loud")

        let mp4 = try #require(await MP4Encoder.encode(video))
        #expect(MP4Encoder.facts(of: mp4)?.hasSound == true)
        if let folder = ProcessInfo.processInfo.environment["LOCALAGENT_SCREENSHOT_DIR"] {
            try mp4.write(to: URL(filePath: folder).appending(path: "ltx-video.mp4"))
        }
    }
}

/// The app's port of each part of LTX-2.3 against the reference port's answers on the released
/// weights (decision 0006, point 5): the same inputs, the reference's outputs from
/// `Fixtures/LTXVideo/make_released_reference.py` (ltx-2-mlx, in 32 bits). Off by default: run
/// with `LOCALAGENT_MODEL_TESTS=1`. Each comparison prints how far apart the two are, which
/// docs/spec/inference.md, "LTX-2.3 (video)", records.
@Suite(.enabled(if: ModelTests.isEnabled), .serialized)
struct LTXVideoReleasedTests {
    /// How far `value` is from `reference`, relative to the reference's size.
    static func distance(_ value: MLXArray, _ reference: MLXArray) -> Float {
        let difference = value.asType(.float32) - reference.asType(.float32)
        return (sqrt((difference * difference).sum()) / sqrt((reference * reference).sum())).item(Float.self)
    }

    static func reference() throws -> [String: MLXArray] {
        let file = try #require(
            Bundle.module.url(forResource: "released", withExtension: "safetensors", subdirectory: "Fixtures/LTXVideo")
        )
        return try loadArrays(url: file)
    }

    static func model() async throws -> LTXVideoModel? {
        guard let descriptor = await LTXVideoModelTests.findModel(), let directory = descriptor.directory,
            let encoder = descriptor.textEncoderDirectory
        else { return nil }
        ModelTests.locateMetalLibrary()
        return try LTXVideoModel.load(
            from: directory,
            textEncoder: encoder,
            tokenizer: try await LTXGemma.tokenizer(in: encoder),
            settings: .released
        ) { _ in }
    }

    @Test(.timeLimit(.minutes(20)))
    func everyPartAgreesWithTheReferenceOnTheReleasedWeights() async throws {
        guard let model = try await Self.model() else {
            Issue.record("No video model with its text encoder is installed: nothing was compared.")
            return
        }
        let reference = try Self.reference()
        func value(_ name: String) throws -> MLXArray { try #require(reference[name]) }
        func check(_ label: String, _ ours: MLXArray, _ theirs: MLXArray, within bound: Float) {
            let apart = Self.distance(ours, theirs)
            print("LTX-2.3 released weights, \(label): \(apart)")
            #expect(apart < bound, "\(label) is \(apart) from the reference")
        }

        // The transformer, in 32 bits as the reference computes, then in bfloat16 as the app does.
        // Over 48 blocks the 32-bit outputs drift apart by under 1e-3 (after 12 blocks, 2e-5);
        // the reference's own bfloat16 run is 0.15 from its 32-bit one, and the app's is as far.
        let video = try value("transformer_video")
        let audio = try value("transformer_audio")
        let prompt = LTXPromptEmbedding(
            video: try value("transformer_video_text"),
            audio: try value("transformer_audio_text")
        )
        let videoPositions = MLXArray(LTXVideoPositions.video(frames: 2, height: 2, width: 3, framesPerSecond: 24))
            .reshaped(1, 12, 3)
        let audioPositions = MLXArray(LTXVideoPositions.audio(tokens: 6)).reshaped(1, 6, 1)
        var wide = model.transformer
        wide.dtype = .float32
        for (label, audioSigma) in [("joint", Float(0.6)), ("kept_sound", Float(0))] {
            for (transformer, bound): (LTXVideoTransformer, Float) in [(wide, 2e-3), (model.transformer, 0.25)] {
                let (v, a) = transformer(
                    video: video,
                    audio: audio,
                    videoSigma: 0.6,
                    audioSigma: audioSigma,
                    prompt: prompt,
                    videoPositions: videoPositions,
                    audioPositions: audioPositions
                )
                let precision = transformer.dtype == .float32 ? "32-bit" : "bfloat16"
                check(
                    "transformer \(label) video, \(precision)",
                    v,
                    try value("transformer_\(label)_video_velocity"),
                    within: bound
                )
                check(
                    "transformer \(label) sound, \(precision)",
                    a,
                    try value("transformer_\(label)_audio_velocity"),
                    within: bound
                )
            }
        }

        // The prompt's projection and connectors, from the real tokens alone where the
        // reference reads them padded to 1,024.
        let parts = try LTXVideoModel.readParts(of: model.checkpoint, keeping: [.textConnector])
        let connector = LTXTextConnector(weights: LTXWeights(arrays: parts.arrays[.textConnector] ?? [:]))
        let states = try value("connector_states")
        let embedding = try connector(
            states: (0..<states.dim(0)).map { states[$0].expandedDimensions(axis: 0) },
            tokens: 1024
        )
        let rows = MLXArray((0..<16).map(Int32.init) + (1008..<1024).map(Int32.init))
        check(
            "connector video",
            embedding.video[0].take(rows, axis: 0),
            try value("connector_video_rows"),
            within: 1e-4
        )
        check(
            "connector sound",
            embedding.audio[0].take(rows, axis: 0),
            try value("connector_audio_rows"),
            within: 1e-4
        )

        // The upscaler and the decoders, in 32 bits.
        check("upscaler", model.upscaler(try value("upscaler_latent")), try value("upscaler_output"), within: 1e-4)
        let latent = try value("video_decoder_latent")
        let windows = LTXDecodeWindow.plan(latentFrames: 2, run: 2, margin: 1)
        let pixels = model.videoDecoder.decode(latent, window: try #require(windows.first))
        check("video decoder", pixels, try value("video_decoder_pixels")[0].transposed(1, 2, 3, 0), within: 1e-4)
        let mel = model.audioDecoder(try value("audio_tokens"))
        check("audio decoder", mel, try value("audio_mel"), within: 1e-4)
        check("vocoder", model.vocoder(try value("audio_mel")), try value("audio_waveform"), within: 1e-4)
    }
}
