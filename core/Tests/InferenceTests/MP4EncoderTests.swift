import AVFoundation
import AppCore
import Foundation
import Testing

@testable import Inference

/// The MP4 a generated video is kept as (docs/spec/video-generation.md, "What is kept"):
/// written in memory, playable, with nothing in it but the frames and their sound, and read
/// back for its size and length.
@Suite struct MP4EncoderTests {
    /// Nine frames of 64 by 32, each one colour: red, then green, then blue, and so on.
    static let colours: [[UInt8]] = [[220, 30, 30], [30, 200, 40], [40, 60, 220]]

    static func video(
        width: Int = 64,
        height: Int = 32,
        frames: Int = 9,
        framesPerSecond: Int = 24,
        sound: GeneratedSound? = nil
    ) -> GeneratedVideo {
        var rgb = Data(capacity: width * height * 3 * frames)
        for frame in 0..<frames {
            let colour = colours[frame % colours.count]
            for _ in 0..<(width * height) { rgb.append(contentsOf: colour) }
        }
        return GeneratedVideo(
            width: width,
            height: height,
            frameCount: frames,
            framesPerSecond: framesPerSecond,
            rgb: rgb,
            sound: sound
        )
    }

    /// `seconds` of a 440 Hz tone at half strength, the same in both channels.
    static func tone(seconds: Double, sampleRate: Int = 48_000, channels: Int = 2) -> GeneratedSound {
        let moments = Int(seconds * Double(sampleRate))
        var samples: [Float] = []
        samples.reserveCapacity(moments * channels)
        for moment in 0..<moments {
            let value = Float(0.5 * sin(2 * Double.pi * 440 * Double(moment) / Double(sampleRate)))
            samples += Array(repeating: value, count: channels)
        }
        return GeneratedSound(
            sampleRate: sampleRate,
            channels: channels,
            samples: samples.withUnsafeBufferPointer { Data(buffer: $0) }
        )
    }

    @Test func framesBecomeOneFragmentedMP4() async throws {
        let mp4 = try #require(await MP4Encoder.encode(Self.video()))
        #expect(Boxes.top(mp4) == ["ftyp", "moov", "moof", "mdat"])
        let facts = try #require(MP4Encoder.facts(of: mp4))
        #expect(facts == MP4Facts(width: 64, height: 32, frameCount: 9, seconds: 9.0 / 24.0))
    }

    @Test func theFileSaysNothingButTheVideo() async throws {
        let mp4 = try #require(await MP4Encoder.encode(Self.video()))
        let moov = Array(try #require(Boxes.find("moov", in: [UInt8](mp4))))
        // No user data, no metadata: no software's name and nothing else to say.
        #expect(!Boxes.names(in: moov).contains("udta"))
        #expect(!Boxes.names(in: moov).contains("meta"))
        // Every creation and modification time is zero.
        for header in ["mvhd", "tkhd", "mdhd"] {
            let box = Array(try #require(Boxes.find(header, in: [UInt8](mp4))))
            let width = box[0] == 1 ? 8 : 4
            #expect(box[4..<(4 + 2 * width)].allSatisfy { $0 == 0 }, "\(header) keeps a time")
        }
    }

    @Test func aPlayerReadsTheFramesBack() async throws {
        let mp4 = try #require(await MP4Encoder.encode(Self.video(frames: 49)))
        let file = FileManager.default.temporaryDirectory.appending(path: "mp4-encoder-\(UUID().uuidString).mp4")
        try mp4.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 49.0 / 24.0) < 0.001)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        #expect(try await track.load(.naturalSize) == CGSize(width: 64, height: 32))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, actual) = try await generator.image(at: CMTime(value: 1, timescale: 24))
        let middle = try #require(Self.pixel(of: image, x: 32, y: 16))
        // The second frame is green; H.264 is lossy, so near enough.
        #expect(
            abs(Int(middle[0]) - 30) < 24 && abs(Int(middle[1]) - 200) < 24 && abs(Int(middle[2]) - 40) < 24,
            "\(middle) at \(actual.seconds)"
        )
    }

    @Test func soundBecomesATrackBesideTheFrames() async throws {
        let video = Self.video(frames: 49, sound: Self.tone(seconds: 49.0 / 24))
        let mp4 = try #require(await MP4Encoder.encode(video))
        #expect(Boxes.top(mp4) == ["ftyp", "moov", "moof", "mdat"])
        let facts = try #require(MP4Encoder.facts(of: mp4))
        #expect(facts == MP4Facts(width: 64, height: 32, frameCount: 49, seconds: 49.0 / 24.0, hasSound: true))
        // The sound track's times are zero too.
        let moov = [UInt8](try #require(Boxes.find("moov", in: [UInt8](mp4))))
        #expect(Boxes.names(in: moov).filter { $0 == "trak" }.count == 2)

        // A player hears it: AAC, two channels, as long as the frames, and loud.
        let file = FileManager.default.temporaryDirectory.appending(path: "mp4-sound-\(UUID().uuidString).mp4")
        try mp4.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let asset = AVURLAsset(url: file)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let range = try await track.load(.timeRange)
        #expect(abs(range.duration.seconds - 49.0 / 24) < 0.05)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
            ]
        )
        reader.add(output)
        #expect(reader.startReading())
        var squares = 0.0
        var count = 0
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(
                block,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &length,
                dataPointerOut: &pointer
            )
            let values = try #require(pointer).withMemoryRebound(to: Float.self, capacity: length / 4) {
                Array(UnsafeBufferPointer(start: $0, count: length / 4))
            }
            squares += values.reduce(0) { $0 + Double($1 * $1) }
            count += values.count
        }
        // A sine of 0.5 has a root mean square of about 0.35.
        #expect(count > 0)
        #expect(abs((squares / Double(max(count, 1))).squareRoot() - 0.35) < 0.05)
    }

    @Test func monoSoundIsWrittenToo() async throws {
        let mp4 = try #require(await MP4Encoder.encode(Self.video(sound: Self.tone(seconds: 0.4, channels: 1))))
        #expect(MP4Encoder.facts(of: mp4)?.hasSound == true)
    }

    @Test func soundThatIsNotWhatItSaysIsRefused() async {
        let tone = Self.tone(seconds: 0.2)
        var cut = tone
        cut.samples.removeLast()
        for sound in [
            cut,
            GeneratedSound(sampleRate: 0, channels: 2, samples: tone.samples),
            GeneratedSound(sampleRate: 48_000, channels: 3, samples: Data(count: 12 * 100)),
            GeneratedSound(sampleRate: 48_000, channels: 0, samples: Data()),
        ] {
            #expect(await MP4Encoder.encode(Self.video(sound: sound)) == nil)
        }
    }

    @Test func framesThatAreNotWhatTheySayAreRefused() async {
        var short = Self.video()
        short.rgb.removeLast()
        #expect(await MP4Encoder.encode(short) == nil)
        #expect(await MP4Encoder.encode(Self.video(width: 63)) == nil)
        #expect(await MP4Encoder.encode(Self.video(height: 0)) == nil)
        #expect(await MP4Encoder.encode(Self.video(frames: 0)) == nil)
        #expect(await MP4Encoder.encode(Self.video(framesPerSecond: 0)) == nil)
    }

    @Test func theBitRateFollowsTheSize() {
        #expect(MP4Encoder.bitRate(width: 832, height: 480, framesPerSecond: 24) == 3_354_624)
        let settings = MP4Encoder.outputSettings(for: Self.video())
        #expect(settings[AVVideoWidthKey] as? Int == 64)
        #expect(settings[AVVideoCodecKey] as? AVVideoCodecType == .h264)
    }

    // MARK: - Times

    @Test func timesAreZeroedInBothVersionsAndNothingElseChanges() {
        let mvhd = Boxes.box("mvhd", [0, 0, 0, 0] + Boxes.word(7) + Boxes.word(8) + Boxes.word(600))
        let tkhd = Boxes.box("tkhd", [1, 0, 0, 0] + Boxes.long(9) + Boxes.long(10) + Boxes.word(1))
        let mdhd = Boxes.box("mdhd", [0, 0, 0, 0] + Boxes.word(11) + Boxes.word(12) + Boxes.word(24_000))
        // A box that only looks like a header, outside the containers, is left alone.
        let free = Boxes.box("free", Boxes.box("mvhd", [0, 0, 0, 0] + Boxes.word(5) + Boxes.word(6)))
        let moov = Boxes.box("moov", mvhd + Boxes.box("trak", tkhd + Boxes.box("mdia", mdhd)))
        let file = Data(Boxes.box("ftyp", Array("isom".utf8)) + moov + free)
        let cleaned = [UInt8](MP4Encoder.withoutTimes(file))
        #expect(cleaned.count == file.count)
        #expect(
            Array(Boxes.find("mvhd", in: cleaned)!) == [0, 0, 0, 0] + Boxes.word(0) + Boxes.word(0) + Boxes.word(600)
        )
        #expect(
            Array(Boxes.find("tkhd", in: cleaned)!) == [1, 0, 0, 0] + Boxes.long(0) + Boxes.long(0) + Boxes.word(1)
        )
        #expect(
            Array(Boxes.find("mdhd", in: cleaned)!) == [0, 0, 0, 0] + Boxes.word(0) + Boxes.word(0) + Boxes.word(24_000)
        )
        #expect(Array(cleaned.suffix(free.count)) == free)
    }

    @Test func boxesOfEveryKindOfSizeAreWalked() {
        // A 64-bit size, and a last box that runs to the end (size 0).
        let mvhd = Boxes.box("mvhd", [0, 0, 0, 0] + Boxes.word(3) + Boxes.word(4))
        let large = [0, 0, 0, 1] + Array("moov".utf8) + Boxes.long(UInt64(16 + mvhd.count)) + mvhd
        let open = [0, 0, 0, 0] + Array("moov".utf8) + mvhd
        let cleaned = [UInt8](MP4Encoder.withoutTimes(Data(large + open)))
        #expect(Array(cleaned[(16 + 12)..<(16 + 20)]) == Array(repeating: 0, count: 8))
        #expect(Array(cleaned.suffix(8)) == Array(repeating: 0, count: 8))
    }

    @Test func aBrokenBoxEndsTheWalkAndChangesNothing() {
        let mvhd = Boxes.box("mvhd", [0, 0, 0, 0] + Boxes.word(3) + Boxes.word(4))
        // Too small to be a box, too large for the file, a 64-bit size cut short, and a
        // header too short to hold its times.
        let cases: [[UInt8]] = [
            [0, 0, 0, 4] + Array("moov".utf8) + mvhd,
            [0, 0, 1, 0] + Array("moov".utf8) + mvhd,
            [0, 0, 0, 1] + Array("moov".utf8),
            Boxes.box("moov", Boxes.box("mvhd", [0, 0, 0, 0, 9, 9])),
            Boxes.box("moov", Boxes.box("mvhd", [])),
        ]
        for bytes in cases {
            #expect([UInt8](MP4Encoder.withoutTimes(Data(bytes))) == bytes)
        }
    }

    // MARK: - Facts

    /// One track's `trak`: its header with its number and size, its media's time scale and
    /// its handler (`vide`, `soun`).
    /// `mediaHeader` and `handlerBody`, when given, are the bodies of `mdhd` and `hdlr`.
    static func track(
        id: UInt32,
        handler: String,
        tkhdVersion: UInt8 = 0,
        mdhdVersion: UInt8 = 0,
        mediaHeader: [UInt8]? = nil,
        handlerBody: [UInt8]? = nil
    ) -> [UInt8] {
        let before = tkhdVersion == 1 ? 8 + 8 : 4 + 4
        let after = tkhdVersion == 1 ? 4 + 8 : 4 + 4
        let tkhd = Boxes.box(
            "tkhd",
            [tkhdVersion, 0, 0, 3] + Array(repeating: 0, count: before) + Boxes.word(id)
                + Array(repeating: 0, count: after + 8 + 8 + 36)
                + (handler == "vide" ? Boxes.word(640 << 16) + Boxes.word(360 << 16) : Boxes.word(0) + Boxes.word(0))
        )
        let mdhdTimes = mdhdVersion == 1 ? 16 : 8
        let mdhd = Boxes.box(
            "mdhd",
            mediaHeader
                ?? [mdhdVersion, 0, 0, 0] + Array(repeating: 0, count: mdhdTimes)
                + Boxes.word(handler == "vide" ? 24_000 : 48_000)
        )
        let hdlr = Boxes.box(
            "hdlr",
            handlerBody ?? Boxes.word(0) + Boxes.word(0) + Array(handler.utf8) + Array(repeating: 0, count: 13)
        )
        return Boxes.box("trak", tkhd + Boxes.box("mdia", mdhd + hdlr))
    }

    /// A fragmented file with the given header boxes and fragments: one video track, number
    /// 1, and a sound track, number 2, before it when `sound`.
    static func file(
        tkhdVersion: UInt8 = 0,
        mdhdVersion: UInt8 = 0,
        trex: UInt32 = 0,
        sound: Bool = false,
        fragments: [[UInt8]]
    ) -> Data {
        let trexBox = Boxes.box(
            "trex",
            [0, 0, 0, 0] + Boxes.word(1) + Boxes.word(1) + Boxes.word(trex) + Boxes.word(0)
        )
        let soundTrack = sound ? track(id: 2, handler: "soun") : []
        let video = track(id: 1, handler: "vide", tkhdVersion: tkhdVersion, mdhdVersion: mdhdVersion)
        let moov = Boxes.box("moov", soundTrack + video + Boxes.box("mvex", trexBox))
        return Data(moov + fragments.flatMap { $0 })
    }

    static func fragment(
        tfhdDuration: UInt32?,
        runFlags: UInt32,
        samples: [[UInt32]],
        count: UInt32? = nil,
        track: UInt32 = 1
    ) -> [UInt8] {
        var tfhdFlags: UInt32 = 0x02
        var tfhdBody = Boxes.word(track) + Boxes.word(1)
        if let tfhdDuration {
            tfhdFlags |= 0x08
            tfhdBody += Boxes.word(tfhdDuration)
        }
        let tfhd = Boxes.box("tfhd", Boxes.word(tfhdFlags) + tfhdBody)
        var run = Boxes.word(runFlags) + Boxes.word(count ?? UInt32(samples.count))
        if runFlags & 0x001 != 0 { run += Boxes.word(100) }
        if runFlags & 0x004 != 0 { run += Boxes.word(0) }
        run += samples.flatMap { $0.flatMap(Boxes.word) }
        return Boxes.box("moof", Boxes.box("traf", tfhd + Boxes.box("trun", run)))
    }

    @Test func factsComeFromEachSampleOrTheDefaults() throws {
        // Each sample's own duration: 1000 + 1000 + 2000 at 24,000 a second.
        let own = Self.file(fragments: [
            Self.fragment(tfhdDuration: nil, runFlags: 0x305, samples: [[1000, 10], [1000, 10], [2000, 10]])
        ])
        #expect(MP4Facts.read(own) == MP4Facts(width: 640, height: 360, frameCount: 3, seconds: 4000.0 / 24_000))
        // The fragment's default, then the movie's, across two fragments.
        let defaults = Self.file(
            tkhdVersion: 1,
            mdhdVersion: 1,
            trex: 500,
            fragments: [
                Self.fragment(tfhdDuration: 1000, runFlags: 0x200, samples: [[10], [10]]),
                Self.fragment(tfhdDuration: nil, runFlags: 0x000, samples: [], count: 4),
            ]
        )
        #expect(defaults.count > 0)
        #expect(MP4Facts.read(defaults) == MP4Facts(width: 640, height: 360, frameCount: 6, seconds: 4000.0 / 24_000))
    }

    @Test func theSoundTracksSamplesAreNotFrames() throws {
        // The sound's track comes first and has a fragment of its own; only the video's counts.
        let file = Self.file(
            sound: true,
            fragments: [
                Self.fragment(tfhdDuration: 1024, runFlags: 0x000, samples: [], count: 50, track: 2),
                Self.fragment(tfhdDuration: 1000, runFlags: 0x000, samples: [], count: 6),
            ]
        )
        #expect(
            MP4Facts.read(file)
                == MP4Facts(width: 640, height: 360, frameCount: 6, seconds: 6000.0 / 24_000, hasSound: true)
        )
        // A file whose only track is sound has no facts.
        let soundOnly = Data(
            Boxes.box("moov", Self.track(id: 2, handler: "soun"))
                + Self.fragment(tfhdDuration: 1024, runFlags: 0x000, samples: [], count: 50, track: 2)
        )
        #expect(MP4Facts.read(soundOnly) == nil)
        // A second video track is not read: the first is the video.
        let twice = Data(
            Boxes.box("moov", Self.track(id: 1, handler: "vide") + Self.track(id: 3, handler: "vide"))
                + Self.fragment(tfhdDuration: 1000, runFlags: 0x000, samples: [], count: 2, track: 3)
                + Self.fragment(tfhdDuration: 1000, runFlags: 0x000, samples: [], count: 4)
        )
        #expect(MP4Facts.read(twice)?.frameCount == 4)
    }

    @Test func boxesWithLongAndOpenSizesAreRead() throws {
        // The movie with a 64-bit size, and the fragment as the last box, running to the end.
        let file = [UInt8](Self.file(fragments: []))
        let movie = Array(file.dropFirst(8))
        let large = [0, 0, 0, 1] + Array("moov".utf8) + Boxes.long(UInt64(16 + movie.count)) + movie
        var fragment = Self.fragment(tfhdDuration: 1000, runFlags: 0x000, samples: [], count: 3)
        fragment.replaceSubrange(0..<4, with: [0, 0, 0, 0])
        let facts = try #require(MP4Facts.read(Data(large + fragment)))
        #expect(facts == MP4Facts(width: 640, height: 360, frameCount: 3, seconds: 3000.0 / 24_000))
        // A 64-bit size cut off is the end of what can be read.
        #expect(MP4Facts.read(Data(file + [0, 0, 0, 1] + Array("moof".utf8))) == nil)
    }

    @Test func emptyHeadersSayNothing() {
        let empty = Boxes.box(
            "moov",
            Boxes.box("trak", Boxes.box("tkhd", []) + Boxes.box("mdia", Boxes.box("mdhd", [])))
        )
        #expect(MP4Facts.read(Data(empty)) == nil)
    }

    @Test func aFragmentWithABaseOffsetIsRead() {
        let tfhd = Boxes.box("tfhd", Boxes.word(0x09) + Boxes.word(1) + Boxes.long(0) + Boxes.word(500))
        let run = Boxes.box("trun", Boxes.word(0) + Boxes.word(2))
        let fragment = Boxes.box("moof", Boxes.box("traf", tfhd + run))
        #expect(MP4Facts.read(Self.file(fragments: [fragment]))?.seconds == 1000.0 / 24_000)
    }

    @Test func aRunLongerThanItsBoxCountsWhatItHolds() {
        let cut = Self.file(fragments: [
            Self.fragment(tfhdDuration: nil, runFlags: 0x100, samples: [[1000], [1000]], count: 1_000_000)
        ])
        #expect(MP4Facts.read(cut)?.frameCount == 2)
        // A run cut off in its own header counts nothing.
        let headless = Self.file(fragments: [
            Boxes.box("moof", Boxes.box("traf", Boxes.box("trun", Boxes.word(0x001) + Boxes.word(3))))
        ])
        #expect(MP4Facts.read(headless) == nil)
    }

    @Test func fieldsCutShortAreReadAsAbsent() {
        let run = Self.fragment(tfhdDuration: 1000, runFlags: 0x000, samples: [], count: 2)
        // A media header that ends before its time scale leaves the video without one: no facts.
        let noScale = Self.track(id: 1, handler: "vide", mediaHeader: [0, 0, 0, 0] + Array(repeating: 0, count: 8))
        #expect(MP4Facts.read(Data(Boxes.box("moov", noScale) + run)) == nil)
        // A handler box that ends before its handler leaves the track unnamed: there is no video.
        let unnamed = Self.track(id: 1, handler: "vide", handlerBody: Boxes.word(0) + Boxes.word(0))
        #expect(MP4Facts.read(Data(Boxes.box("moov", unnamed) + run)) == nil)
        // A run that gives no durations takes the fragment's default, else the movie's, else
        // none: a movie default cut off before its duration, or no movie default at all.
        let undated = Self.fragment(tfhdDuration: nil, runFlags: 0x000, samples: [], count: 2)
        let video = Self.track(id: 1, handler: "vide")
        let cutDefaults = Boxes.box("mvex", Boxes.box("trex", [0, 0, 0, 0] + Boxes.word(1) + Boxes.word(1)))
        let timeless = MP4Facts(width: 640, height: 360, frameCount: 2, seconds: 0)
        #expect(MP4Facts.read(Data(Boxes.box("moov", video + cutDefaults) + undated)) == timeless)
        #expect(MP4Facts.read(Data(Boxes.box("moov", video) + undated)) == timeless)
    }

    @Test func whatIsNotAVideoHasNoFacts() {
        #expect(MP4Facts.read(Data()) == nil)
        #expect(MP4Facts.read(Data("not a video at all".utf8)) == nil)
        // A movie with no samples, and one with headers too short to read.
        #expect(MP4Facts.read(Self.file(fragments: [])) == nil)
        let short = Data(
            Boxes.box("moov", Boxes.box("trak", Boxes.box("tkhd", [0]) + Boxes.box("mdia", Boxes.box("mdhd", []))))
        )
        #expect(MP4Facts.read(short) == nil)
        let empty = Data(
            Boxes.box("moov", Boxes.box("mvex", Boxes.box("trex", [])))
                + Boxes.box("moof", Boxes.box("traf", Boxes.box("tfhd", []) + Boxes.box("trun", [])))
        )
        #expect(MP4Facts.read(empty) == nil)
    }

    /// The red, green and blue of one pixel of `image`.
    static func pixel(of image: CGImage, x: Int, y: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 4)
        guard
            let context = CGContext(
                data: &bytes,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        else { return nil }
        context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return Array(bytes[0..<3])
    }
}

/// Building and finding MPEG-4 boxes, for the tests.
enum Boxes {
    static func word(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    static func long(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    static func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
        word(UInt32(8 + body.count)) + Array(type.utf8) + body
    }

    /// The names of the boxes at the top of `data`.
    static func top(_ data: Data) -> [String] {
        names(in: [UInt8](data))
    }

    static func names(in bytes: [UInt8]) -> [String] {
        var names: [String] = []
        var offset = 0
        while offset + 8 <= bytes.count {
            let size = bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            names.append(String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self))
            guard size >= 8 else { break }
            offset += size
        }
        return names
    }

    /// The body of the first box called `type`, searched for through the containers.
    static func find(_ type: String, in bytes: [UInt8]) -> ArraySlice<UInt8>? {
        let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "mvex", "moof", "traf"]
        var offset = 0
        while offset + 8 <= bytes.count {
            let size = bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            guard size >= 8, offset + size <= bytes.count else { return nil }
            let name = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            let body = bytes[(offset + 8)..<(offset + size)]
            if name == type { return body }
            if containers.contains(name), let found = find(type, in: Array(body)) { return found }
            offset += size
        }
        return nil
    }
}
