import AVFoundation
import Accelerate
import AppCore
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// Writes the frames a video engine made, and their sound, as an MP4. See
/// docs/spec/video-generation.md, "What is kept".
///
/// The file holds the video and its sound and nothing else: H.264, with AAC sound when the
/// video has sound, in a fragmented MPEG-4 file (an initialization segment, then one fragment
/// of everything), no title, no name of the software or the model, nothing of the prompt, and
/// no date: the creation and modification times AVFoundation writes into the movie's, the
/// tracks' and the media's headers are set to zero. Everything happens in memory: AVFoundation
/// hands the file over in segments (`AVAssetWriterDelegate`), so no file is written anywhere,
/// which is what an anonymous chat needs (hard rule 3).
public enum MP4Encoder {
    /// The MP4 for `video`, or `nil` when the frames are not what they say they are (the
    /// bytes are not `width * height * 3 * frameCount`, a side is not positive or not even,
    /// or there is no frame), the sound is not (no rate, not one or two channels, or bytes
    /// that are not whole moments), or the system cannot encode them.
    public static func encode(_ video: GeneratedVideo) async -> Data? {
        guard video.width > 0, video.height > 0, video.width % 2 == 0, video.height % 2 == 0,
            video.frameCount > 0, video.framesPerSecond > 0,
            video.rgb.count == video.bytesPerFrame * video.frameCount
        else { return nil }
        if let sound = video.sound {
            guard sound.sampleRate > 0, (1...2).contains(sound.channels),
                sound.samples.count % (4 * sound.channels) == 0
            else { return nil }
        }
        let collector = SegmentCollector()
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        // One fragment holds everything: the interval is longer than any video can be. The
        // profile for HTTP Live Streaming, unlike the CMAF one, allows the sound's track
        // beside the video's.
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(value: 3600, timescale: 1)
        writer.initialSegmentStartTime = .zero
        writer.delegate = collector
        writer.metadata = []
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings(for: video))
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = CMTimeScale(video.framesPerSecond * 1000)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: video.width,
                kCVPixelBufferHeightKey as String: video.height,
            ]
        )
        // Whatever ends the writing early, the writer is cancelled, so it lets its buffers go.
        var isFinished = false
        defer { if !isFinished, writer.status == .writing { writer.cancelWriting() } }
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        var soundTrack: SoundTrack?
        if let sound = video.sound {
            guard let track = SoundTrack(sound), writer.canAdd(track.input) else { return nil }
            writer.add(track.input)
            soundTrack = track
        }
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        // The frames and the sound are handed over in step, each no more than half a
        // second ahead of the other, whichever the writer is ready for.
        var frame = 0
        while frame < video.frameCount || soundTrack?.isDone == false {
            var moved = false
            let frameTime = Double(frame) / Double(video.framesPerSecond)
            if frame < video.frameCount, input.isReadyForMoreMediaData,
                soundTrack.map({ $0.isDone || frameTime <= $0.time + 0.5 }) ?? true
            {
                let buffer = adaptor.pixelBufferPool.flatMap { pixelBuffer(of: video, frame: frame, from: $0) }
                let time = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(video.framesPerSecond))
                guard let buffer, adaptor.append(buffer, withPresentationTime: time) else { return nil }
                frame += 1
                moved = true
            }
            if let track = soundTrack, !track.isDone, track.input.isReadyForMoreMediaData,
                frame == video.frameCount || track.time <= frameTime + 0.5
            {
                guard track.appendNext() else { return nil }
                moved = true
            }
            if !moved {
                guard writer.status == .writing else { return nil }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        input.markAsFinished()
        soundTrack?.input.markAsFinished()
        await writer.finishWriting()
        isFinished = true
        guard writer.status == .completed else { return nil }
        let data = collector.data
        return data.isEmpty ? nil : withoutTimes(data)
    }

    /// The sound's bit rate: AAC at 96 kilobits a second for each channel.
    static let soundBitRatePerChannel = 96_000

    /// H.264, High profile, a key frame every two seconds, and no frames reordered, so that
    /// any player can show the first frame at once. The bit rate is
    /// ``bitsPerPixel`` of every pixel of every second.
    static func outputSettings(for video: GeneratedVideo) -> [String: Any] {
        [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: video.width,
            AVVideoHeightKey: video.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate(
                    width: video.width,
                    height: video.height,
                    framesPerSecond: video.framesPerSecond
                ),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: video.framesPerSecond,
                AVVideoMaxKeyFrameIntervalKey: video.framesPerSecond * 2,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ]
    }

    /// How many bits a second the video is written at, for each pixel of each frame. A
    /// made video is full of fine detail that changes from frame to frame, so it is given
    /// more than a camera's.
    static let bitsPerPixel = 0.35

    /// The bit rate of a video of this size and frame rate, in bits a second. 896 by 512 at
    /// 24 frames a second is about 3.9 megabits.
    static func bitRate(width: Int, height: Int, framesPerSecond: Int) -> Int {
        Int((Double(width * height * framesPerSecond) * bitsPerPixel).rounded())
    }

    /// One frame of `video` in a buffer from `pool`, as 32-bit BGRA with full alpha.
    private static func pixelBuffer(of video: GeneratedVideo, frame: Int, from pool: CVPixelBufferPool)
        -> CVPixelBuffer?
    {
        var made: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard status == kCVReturnSuccess, let buffer = made else { return nil }
        // The frames are as the video model made them: Rec. 709, as the video it learned from.
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let converted = video.rgb.withUnsafeBytes { rgb -> vImage_Error in
            var source = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: rgb.baseAddress! + frame * video.bytesPerFrame),
                height: vImagePixelCount(video.height),
                width: vImagePixelCount(video.width),
                rowBytes: video.width * 3
            )
            var target = vImage_Buffer(
                data: base,
                height: vImagePixelCount(video.height),
                width: vImagePixelCount(video.width),
                rowBytes: CVPixelBufferGetBytesPerRow(buffer)
            )
            return vImageConvert_RGB888toBGRA8888(&source, nil, 255, &target, false, vImage_Flags(kvImageNoFlags))
        }
        guard converted == kvImageNoError else { return nil }
        return buffer
    }

    /// The boxes whose times are set to zero, and the boxes they are found in.
    private static let timedBoxes: Set<String> = ["mvhd", "tkhd", "mdhd"]
    private static let containerBoxes: Set<String> = ["moov", "trak", "mdia"]

    /// `data` with the creation and modification times of every movie, track and media
    /// header (`mvhd`, `tkhd`, `mdhd`, inside `moov`, `trak` and `mdia`) set to zero, in
    /// either version of those boxes: four bytes each in version 0, eight in version 1.
    /// Every other byte is as it was. A box that does not fit where it says it is ends the
    /// walk at that level, leaving the rest as it was.
    static func withoutTimes(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        zeroTimes(in: &bytes, from: 0, to: bytes.count)
        return Data(bytes)
    }

    private static func zeroTimes(in bytes: inout [UInt8], from start: Int, to end: Int) {
        var offset = start
        while offset + 8 <= end {
            var size = Int(bigEndian(bytes, at: offset, count: 4))
            var header = 8
            if size == 1 {
                guard offset + 16 <= end else { return }
                size = Int(clamping: bigEndian(bytes, at: offset + 8, count: 8))
                header = 16
            } else if size == 0 {
                size = end - offset
            }
            guard size >= header, offset + size <= end else { return }
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            let body = offset + header
            if containerBoxes.contains(type) {
                zeroTimes(in: &bytes, from: body, to: offset + size)
            } else if timedBoxes.contains(type), body < offset + size {
                // A full box: one byte of version and three of flags, then the two times.
                let width = bytes[body] == 1 ? 8 : 4
                let times = body + 4
                if times + 2 * width <= offset + size {
                    for index in times..<(times + 2 * width) { bytes[index] = 0 }
                }
            }
            offset += size
        }
    }

    private static func bigEndian(_ bytes: [UInt8], at offset: Int, count: Int) -> UInt64 {
        bytes[offset..<(offset + count)].reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// A video's sound on its way into the writer: 32-bit samples in, AAC out, a tenth of a
/// second at a time.
private final class SoundTrack {
    let input: AVAssetWriterInput
    private let sound: GeneratedSound
    private let format: CMAudioFormatDescription
    /// The moments handed over so far.
    private var written = 0
    private let chunk: Int

    init?(_ sound: GeneratedSound) {
        var description = AudioStreamBasicDescription(
            mSampleRate: Float64(sound.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * sound.channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * sound.channels),
            mChannelsPerFrame: UInt32(sound.channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var made: CMAudioFormatDescription?
        guard
            CMAudioFormatDescriptionCreate(
                allocator: nil,
                asbd: &description,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &made
            ) == noErr, let made
        else { return nil }
        format = made
        self.sound = sound
        chunk = max(1, sound.sampleRate / 10)
        input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sound.sampleRate,
                AVNumberOfChannelsKey: sound.channels,
                AVEncoderBitRateKey: MP4Encoder.soundBitRatePerChannel * sound.channels,
            ],
            sourceFormatHint: made
        )
        input.expectsMediaDataInRealTime = false
    }

    var isDone: Bool { written >= sound.frameCount }

    /// Where the sound has got to, in seconds.
    var time: Double { Double(written) / Double(sound.sampleRate) }

    /// Hands over the next tenth of a second. False when the system refuses it.
    func appendNext() -> Bool {
        let count = min(chunk, sound.frameCount - written)
        let bytesPerMoment = 4 * sound.channels
        let range = (written * bytesPerMoment)..<((written + count) * bytesPerMoment)
        var block: CMBlockBuffer?
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil,
                memoryBlock: nil,
                blockLength: range.count,
                blockAllocator: nil,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: range.count,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &block
            ) == kCMBlockBufferNoErr, let block
        else { return false }
        let copied = sound.samples.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress! + range.lowerBound,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: range.count
            )
        }
        var sample: CMSampleBuffer?
        guard copied == kCMBlockBufferNoErr,
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil,
                dataBuffer: block,
                formatDescription: format,
                sampleCount: count,
                presentationTimeStamp: CMTime(value: CMTimeValue(written), timescale: CMTimeScale(sound.sampleRate)),
                packetDescriptions: nil,
                sampleBufferOut: &sample
            ) == noErr, let sample, input.append(sample)
        else { return false }
        written += count
        return true
    }
}

/// Collects the segments AVFoundation hands over, in order: the initialization segment,
/// then the fragments.
private final class SegmentCollector: NSObject, AVAssetWriterDelegate, Sendable {
    private let segments = Mutex(Data())

    var data: Data { segments.withLock { $0 } }

    func assetWriter(
        _ writer: AVAssetWriter,
        didOutputSegmentData segmentData: Data,
        segmentType: AVAssetSegmentType,
        segmentReport: AVAssetSegmentReport?
    ) {
        segments.withLock { $0.append(segmentData) }
    }
}
