import AgentTools
import AppCore
import Foundation
import ModelCatalog
import Observation
import Persistence

/// Settings > Agent: the tools a tool chat offers the model, each of which can be turned
/// off, the image tool and the video tool included; the working folders set to "always
/// allow", each of which can be revoked; and the step limit of an agent chat's turn. See
/// docs/spec/agent-tools.md, "Turning tools off" and "Managing permissions".
///
/// The folders are the saved ones, which are persisted chats' only: an anonymous chat's
/// "always allow" is never saved, so it is never listed here.
@MainActor
@Observable
final class AgentSettingsViewModel {
    static let loadFailure = "The folders set to always allow could not be read."
    static let revokeFailure = "The folder's permission could not be revoked."
    static let emptyMessage = "No folder is set to always allow."
    static let noToolsNote = "With every tool off, an agent chat that uses no MCP server answers like a plain chat."
    static let imageToolSummary = "Make an image from a description the model writes"
    static let imageToolNote = "Choose the image model in Settings > Models. This tool works without a working folder."
    static let videoToolSummary = "Make a video from a description the model writes"
    static let noVideoModelNote =
        "Enable a compatible LTX-2.3 video model and an MLX Gemma 3 12B text encoder in Settings > Models."

    @ObservationIgnored private let catalog: any PermissionCatalog
    @ObservationIgnored private let models: any ModelCatalogProviding
    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private(set) var revokeTask: Task<Void, Never>?

    /// The folders set to "always allow", sorted by path. Folders that no longer exist stay
    /// listed, so they can be revoked.
    private(set) var folders: [String] = []
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false
    /// Whether the image tool has a row: this copy of the app can make images.
    let offersImageTool: Bool
    /// Whether the video tool has a row: this copy of the app can make videos.
    let offersVideoTool: Bool
    private var installedVideoModels: [ModelDescriptor] = []
    private var videoModel: ModelDescriptor? { preferences.preferredVideoModel(in: installedVideoModels) }
    var videoModelName: String? {
        videoModel.map { preferences.modelName($0.ref) }
    }
    /// Whether there is no video model for the video tool to use, and so whether its note is
    /// something to act on.
    var videoToolNeedsModel: Bool { videoModelName == nil }

    init(environment: AppEnvironment) {
        catalog = environment.permissionCatalog
        models = environment.catalog
        preferences = environment.preferences
        offersImageTool = environment.makesImages
        offersVideoTool = environment.makesVideos
    }

    // MARK: Tools

    /// Every tool there is, in the order they are listed.
    var tools: [ToolKind] { ToolKind.allCases }

    /// What a tool does, in a few words, for its row.
    func summary(of tool: ToolKind) -> String {
        switch tool {
        case .listFiles: "See what is in a folder"
        case .readFile: "Read a file"
        case .search: "Find files by name, or text inside files"
        case .writeFile: "Create a file, or replace a whole one"
        case .editFile: "Change part of a file"
        case .runCommand: "Run a shell command in the working folder"
        }
    }

    /// A word for the tools that change things, which go through the permission gate.
    func permissionNote(for tool: ToolKind) -> String? {
        tool.modifies ? "Asks unless allowed" : nil
    }

    // A switch is saved as it is made. It applies from the next message of every tool chat,
    // open ones included.

    func isOn(_ tool: ToolKind) -> Bool { preferences.enabledTools.contains(tool) }
    var isImageToolOn: Bool { preferences.isImageToolEnabled }
    var isVideoToolOn: Bool { preferences.isVideoToolEnabled }

    func setTool(_ tool: ToolKind, isOn: Bool) {
        var tools = Set(preferences.enabledTools)
        if isOn {
            tools.insert(tool)
        } else {
            tools.remove(tool)
        }
        preferences.setEnabledTools(tools, imageTool: isImageToolOn, videoTool: isVideoToolOn)
    }

    func setImageTool(isOn: Bool) {
        preferences.setEnabledTools(Set(preferences.enabledTools), imageTool: isOn, videoTool: isVideoToolOn)
    }

    func setVideoTool(isOn: Bool) {
        preferences.setEnabledTools(Set(preferences.enabledTools), imageTool: isImageToolOn, videoTool: isOn)
    }

    /// What the video tool's row says under its name: which video model it uses, or that
    /// there is none and the two downloads it needs.
    var videoToolNote: String {
        guard let videoModel, let encoder = videoModel.videoEncoders.first else { return Self.noVideoModelNote }
        return "Uses \(preferences.modelName(videoModel.ref)) with \(preferences.modelName(encoder.ref))."
            + " Works without a working folder and runs without asking."
    }

    /// Whether a tool is off, which the app's default is not.
    var canResetTools: Bool { !tools.allSatisfy(isOn) || !isImageToolOn || !isVideoToolOn }

    /// Switches every tool on again.
    func resetTools() {
        preferences.setEnabledTools(Set(tools))
    }

    /// Said under the tools while every one of them is off: what that makes of an agent chat.
    /// The image tool and the video tool count only in a copy of the app that has them:
    /// elsewhere they have no row to switch off.
    var toolsNote: String? {
        let anyOn =
            tools.contains(where: isOn) || (offersImageTool && isImageToolOn) || (offersVideoTool && isVideoToolOn)
        return anyOn ? nil : Self.noToolsNote
    }

    // MARK: Folders

    /// What to say when no folder is listed. `nil` when there are folders, or before the first load.
    var emptyMessage: String? {
        hasLoaded && folders.isEmpty && errorMessage == nil ? Self.emptyMessage : nil
    }

    /// Loads the list and keeps it current until the surrounding task is cancelled: a chat
    /// can grant "always allow", or "Delete everything" remove it, while Settings is open.
    func run() async {
        // Subscribed before the first read, so a change made in between is not missed.
        let changes = catalog.changes()
        await reload()
        for await _ in changes {
            await reload()
        }
    }

    func reload() async {
        installedVideoModels = await models.models().filter(\.isVideoModel)
        do {
            folders = try await catalog.foldersWithAlwaysAllow()
            errorMessage = nil
        } catch {
            errorMessage = Self.loadFailure
        }
        hasLoaded = true
    }

    /// Sets a folder back to "ask". It takes effect at the next modifying call, also in
    /// chats that are already open.
    func revoke(_ folder: String) {
        let previous = revokeTask
        revokeTask = Task {
            await previous?.value
            do {
                try await catalog.revokeAlwaysAllow(forWorkingFolder: folder)
                await reload()
            } catch {
                errorMessage = Self.revokeFailure
            }
        }
    }

    /// The folder's path with the home folder shortened to `~`.
    func displayPath(_ path: String) -> String {
        ModelPickerViewModel.abbreviate(path, home: NSHomeDirectory())
    }

    // MARK: Step limits

    var stepLimitRange: ClosedRange<Int> { ToolSessionProfile.stepLimitRange }

    /// How many steps one turn of an agent chat may take.
    var stepLimit: Int { preferences.stepLimit(for: .agent) }

    /// Changes apply from the next turn of every agent chat.
    func setStepLimit(_ limit: Int) {
        preferences.setStepLimit(limit, for: .agent)
    }

    var stepLimitRangeLabel: String {
        "\(stepLimitRange.lowerBound.formatted()) to \(stepLimitRange.upperBound.formatted())"
    }

    var canResetStepLimits: Bool { preferences.hasCustomStepLimits }

    func resetStepLimits() {
        preferences.resetStepLimits()
    }
}
