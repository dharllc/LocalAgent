import AppCore
import AppKit
import UniformTypeIdentifiers

/// Saves a generated video with the system's save panel. Window-system glue, like the rest
/// of this folder: it is what `AppEnvironment.videoExporter` is in the app, and tests
/// replace it.
public struct SystemVideoExporter: VideoExporting {
    public init() {}

    @MainActor
    public func save(_ video: Attachment, suggestedName: String) async {
        guard let data = video.data else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        guard await panel.begin() == .OK, let url = panel.url else { return }
        // The user chose the place. A failure leaves nothing behind and is theirs to see
        // in the Finder: the video is still in the chat.
        try? data.write(to: url, options: .atomic)
    }
}
