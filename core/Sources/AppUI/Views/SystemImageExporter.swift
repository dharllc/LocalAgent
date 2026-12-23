import AppCore
import AppKit
import UniformTypeIdentifiers

/// Copies and saves a generated image with the system's pasteboard and save panel.
/// Window-system glue, like the rest of this folder: it is what
/// `AppEnvironment.imageExporter` is in the app, and tests replace it.
public struct SystemImageExporter: ImageExporting {
    public init() {}

    @MainActor
    public func copy(_ image: Attachment) {
        guard let data = image.data else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(data, forType: .png)
    }

    @MainActor
    public func save(_ image: Attachment, suggestedName: String) async {
        guard let data = image.data else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        guard await panel.begin() == .OK, let url = panel.url else { return }
        // The user chose the place. A failure leaves nothing behind and is theirs to see
        // in the Finder: the image is still in the chat.
        try? data.write(to: url, options: .atomic)
    }
}
