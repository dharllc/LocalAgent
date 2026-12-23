import AppKit

/// Shows a file in the Finder. Window-system glue, like the rest of this folder: it is what
/// `AppEnvironment.fileRevealer` is in the app, and tests replace it.
public struct FinderRevealer: FileRevealing {
    public init() {}

    @MainActor
    public func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
