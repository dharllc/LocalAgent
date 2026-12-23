import AppCore
import Foundation
import Testing

/// A video's shape and length, as the video tool asks for them: docs/spec/video-generation.md,
/// "The tool".
@Suite struct VideoLengthTests {
    @Test func aRequestPlaysForItsFramesAtItsRate() {
        let five = VideoGenerationRequest(prompt: "a kite", shape: .landscape, seconds: 5, seed: 1)
        #expect(five.width == 896)
        #expect(five.height == 512)
        #expect(five.frameCount == 121)
        #expect(five.framesPerSecond == 24)
        #expect(five.steps == nil)
        #expect(abs(five.seconds - 121.0 / 24) < 1e-9)
    }

    @Test func aLengthIsMadeAsWholeGroupsOfFramesWithinWhatCanBeAskedFor() {
        #expect(VideoLength.frameCount(seconds: 1) == 25)
        // 2.5 seconds is seven and a half groups of eight frames: eight, rounded to even.
        #expect(VideoLength.frameCount(seconds: 2.5) == 65)
        #expect(VideoLength.frameCount(seconds: 3.5) == 81)
        #expect(VideoLength.frameCount(seconds: 10) == 241)
        // Held to 1 ... 10 seconds, and a length that is no number is the standard five.
        #expect(VideoLength.frameCount(seconds: 0) == 25)
        #expect(VideoLength.frameCount(seconds: 60) == 241)
        #expect(VideoLength.frameCount(seconds: .nan) == 121)
        #expect(VideoLength.frameCount(seconds: .infinity) == 121)
        #expect(VideoLength.seconds(frameCount: 48) == 2)
        #expect(VideoLength.seconds(frameCount: 48, framesPerSecond: 0) == 0)
    }

    @Test func everyShapeIsMadeOfWholeLatentTokens() {
        for shape in VideoShape.allCases {
            #expect(shape.width % VideoGeometry.sideMultiple == 0)
            #expect(shape.height % VideoGeometry.sideMultiple == 0)
        }
        #expect(VideoShape.standard == .landscape)
        #expect(VideoShape.allCases.map { [$0.width, $0.height] } == [[896, 512], [512, 896], [640, 640]])
    }

    @Test func aMadeVideoKnowsItsFramesAndItsLength() {
        let video = GeneratedVideo(width: 4, height: 2, frameCount: 48, framesPerSecond: 24, rgb: Data(count: 1_152))
        #expect(video.bytesPerFrame == 24)
        #expect(video.seconds == 2)
        #expect(video.sound == nil)
    }

    @Test func soundKnowsItsMomentsAndItsLength() {
        // Two channels of 32-bit samples: eight bytes a moment.
        let sound = GeneratedSound(sampleRate: 48_000, channels: 2, samples: Data(count: 96_000 * 8))
        #expect(sound.frameCount == 96_000)
        #expect(sound.seconds == 2)
        let video = GeneratedVideo(
            width: 2,
            height: 2,
            frameCount: 1,
            framesPerSecond: 24,
            rgb: Data(count: 12),
            sound: sound
        )
        #expect(video.sound == sound)
        // A sound with no channels or no rate has no length.
        #expect(GeneratedSound(sampleRate: 48_000, channels: 0, samples: Data(count: 8)).frameCount == 0)
        #expect(GeneratedSound(sampleRate: 0, channels: 2, samples: Data(count: 8)).seconds == 0)
    }
}
