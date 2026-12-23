import AgentTools
import AppCore
import Foundation
import Testing

@testable import AppUI

/// Settings > Agent's row for `generate_video`, and where its switch is kept: the same list
/// as the other tools'. See docs/spec/video-generation.md, "Settings".
@MainActor
@Suite("The video tool in Settings", .hangBackstop)
struct VideoToolSettingsTests {
    let harness = Harness(models: [.tools, .videoModel], makesVideos: true)

    @Test("The video tool is on until it is turned off, and is kept in the same list")
    func videoTool() {
        let model = harness.session.makeSettings().agent
        #expect(model.offersVideoTool)
        #expect(model.isVideoToolOn)
        #expect(harness.preferences.isVideoToolEnabled)
        #expect(!model.canResetTools)

        model.setVideoTool(isOn: false)
        #expect(!model.isVideoToolOn)
        #expect(model.canResetTools)
        #expect(!harness.preferences.isVideoToolEnabled)
        #expect(harness.preferences.disabledTools == ["generate_video"])
        // The six basic tools and the image tool are untouched by it, and it by them.
        #expect(harness.preferences.enabledTools == ToolKind.allCases)
        #expect(harness.preferences.isImageToolEnabled)
        model.setTool(.search, isOn: false)
        model.setImageTool(isOn: false)
        #expect(harness.preferences.disabledTools == ["search", "generate_image", "generate_video"])

        // A window opened afterwards starts from what was saved, and Turn All On brings it back.
        let reopened = harness.session.makeSettings().agent
        #expect(!reopened.isVideoToolOn)
        #expect(reopened.canResetTools)
        reopened.resetTools()
        #expect(reopened.isVideoToolOn)
        #expect(harness.preferences.isVideoToolEnabled)
        #expect(!harness.defaultsDump.contains(Preferences.Key.disabledTools))
    }

    @Test("Every tool off means the video tool too, where this copy of the app has it")
    func everyToolOff() {
        let model = harness.session.makeSettings().agent
        for tool in model.tools { model.setTool(tool, isOn: false) }
        model.setImageTool(isOn: false)
        // The video tool is still on, so a chat with a video model still has a tool.
        #expect(model.toolsNote == nil)
        model.setVideoTool(isOn: false)
        #expect(model.toolsNote == AgentSettingsViewModel.noToolsNote)
        #expect(harness.preferences.enabledTools.isEmpty)
        #expect(!harness.preferences.isImageToolEnabled)
        #expect(!harness.preferences.isVideoToolEnabled)

        // In a copy of the app that makes neither, the image and the video tool have no row to
        // switch off and do not count.
        let without = Harness(makesImages: false, makesVideos: false).session.makeSettings().agent
        #expect(!without.offersImageTool && !without.offersVideoTool)
        #expect(without.isImageToolOn && without.isVideoToolOn)
        for tool in without.tools { without.setTool(tool, isOn: false) }
        #expect(without.toolsNote == AgentSettingsViewModel.noToolsNote)
    }

    @Test("The video tool's row says which model it uses, or which two downloads it needs")
    func videoToolNote() async {
        let model = harness.session.makeSettings().agent
        // Before the catalog has been read, no model is known.
        #expect(model.videoToolNote == AgentSettingsViewModel.noVideoModelNote)
        #expect(model.videoToolNeedsModel)
        await model.reload()
        #expect(!model.videoToolNeedsModel)
        #expect(model.videoModelName == "Example/LTX-2.3-FP8")
        #expect(
            model.videoToolNote
                == "Uses Example/LTX-2.3-FP8 with mlx-community/gemma-3-12b-it-4bit. Works without a working folder and runs without asking."
        )

        // A video model without its text encoder is not one the tool can use.
        var undecoded = ModelDescriptor.videoModel
        undecoded.videoEncoders = []
        let alone = Harness(models: [.tools, undecoded], makesVideos: true).session.makeSettings().agent
        await alone.reload()
        #expect(alone.videoModelName == nil)
        #expect(alone.videoToolNeedsModel)
        #expect(
            alone.videoToolNote
                == "Enable a compatible LTX-2.3 video model and an MLX Gemma 3 12B text encoder in Settings > Models."
        )
        #expect(AgentSettingsViewModel.videoToolSummary == "Make a video from a description the model writes")
    }

    @Test("Disabling an encoder changes the pair, its memory estimate and the Agent note")
    func encoderChoice() async throws {
        var video = ModelDescriptor.videoModel
        let first = try #require(video.videoEncoders.first)
        let other = ModelDescriptor.fixture("other-encoder")
        let directory = try #require(other.directory)
        video.videoEncoders.append(VideoEncoder(ref: other.ref, directory: directory, pairMemoryBytes: 42))
        let harness = Harness(models: [video, other], makesVideos: true)
        let settings = harness.session.makeSettings().agent
        await settings.reload()
        let preferences = harness.preferences
        #expect(settings.videoToolNote.contains(first.ref.repoID))
        preferences.setModel(first.ref, enabled: false)
        let chosen = try #require(preferences.preferredVideoModel(in: [video]))
        #expect(chosen.textEncoderDirectory == directory)
        #expect(chosen.memoryBytes == 42)
        #expect(settings.videoToolNote.contains(other.ref.repoID))
        preferences.setModel(other.ref, enabled: false)
        #expect(preferences.preferredVideoModel(in: [video]) == nil)
        #expect(settings.videoToolNeedsModel)
        #expect(settings.videoToolNote == AgentSettingsViewModel.noVideoModelNote)
    }

    @Test("Preferences keep the video tool off by its name, and a relaunch reads it")
    func preferences() {
        let preferences = harness.preferences
        preferences.setEnabledTools([.readFile], imageTool: false, videoTool: false)
        #expect(
            preferences.disabledTools
                == [
                    "list_files", "search", "write_file", "edit_file", "run_command", "generate_image",
                    "generate_video",
                ]
        )
        #expect(!Preferences(defaults: harness.defaults).isVideoToolEnabled)
        // Setting the tools without a word about it turns it on again, as for the image tool.
        preferences.setEnabledTools(Set(ToolKind.allCases))
        #expect(preferences.isVideoToolEnabled)
        #expect(preferences.disabledTools.isEmpty)
    }
}
