import AVFoundation
import AppCore
import Foundation
import Inference
import Testing

@testable import AppUI

/// Playing a video held in memory: AVFoundation reads the MP4 through `InMemoryVideo`, from
/// its bytes, with no file written and nothing fetched. See docs/spec/video-generation.md,
/// "In the transcript".
@Suite(.hangBackstop) struct InMemoryVideoTests {
    /// One second of a small video, as the video tool keeps one: an MP4 the app wrote.
    static func mp4(width: Int = 64, height: Int = 48, frames: Int = 24) async throws -> Data {
        var rgb = Data(count: width * height * 3 * frames)
        for index in stride(from: 0, to: rgb.count, by: 3) { rgb[index] = UInt8(index / 3 % 251) }
        let video = GeneratedVideo(width: width, height: height, frameCount: frames, framesPerSecond: 24, rgb: rgb)
        return try #require(await MP4Encoder.encode(video))
    }

    @Test func avFoundationReadsTheVideoFromMemory() async throws {
        let data = try await Self.mp4()
        let video = InMemoryVideo(data)
        #expect(video.data == data)
        #expect(video.asset.url.scheme == "localagent-video")
        #expect(video.asset.url.isFileURL == false)

        let duration = try await video.asset.load(.duration)
        #expect(abs(duration.seconds - 1) < 0.01)
        let track = try #require(try await video.asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 64, height: 48))
        #expect(try await video.asset.load(.isPlayable))
    }

    @Test func eachVideoHasAnAddressOfItsOwn() async throws {
        let data = try await Self.mp4(frames: 4)
        let first = InMemoryVideo(data)
        let second = InMemoryVideo(data)
        #expect(first.asset.url != second.asset.url)
        #expect(first.asset.url.pathExtension == "mp4")
    }

    @Test func aRequestIsAnsweredWithinTheBytesThereAre() {
        #expect(InMemoryVideo.range(offset: 0, length: 10, toEnd: false, of: 100) == 0..<10)
        #expect(InMemoryVideo.range(offset: 90, length: 20, toEnd: false, of: 100) == 90..<100)
        #expect(InMemoryVideo.range(offset: 40, length: 2, toEnd: true, of: 100) == 40..<100)
        #expect(InMemoryVideo.range(offset: -5, length: 3, toEnd: false, of: 100) == 0..<3)
        #expect(InMemoryVideo.range(offset: 100, length: 3, toEnd: false, of: 100).isEmpty)
        #expect(InMemoryVideo.range(offset: 7, length: -1, toEnd: false, of: 100).isEmpty)
        #expect(InMemoryVideo.range(offset: .max, length: 1, toEnd: true, of: 100).isEmpty)
    }
}
